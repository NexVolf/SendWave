package local.edgebar.portal

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.wifi.WifiManager
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withContext
import org.json.JSONObject
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.Inet4Address
import java.net.InetAddress
import java.net.NetworkInterface
import java.util.concurrent.atomic.AtomicInteger
import javax.net.SocketFactory

data class LocalLanInterface(
    val name: String,
    val ip: String,
    val prefixLength: Int,
    val broadcast: String?
)

data class DiscoveredMacEndpoint(
    val host: String,
    val wsPort: Int,
    val httpPort: Int
)

object LanDiscoveryHelper {
    const val DISCOVERY_UDP_PORT = 51726
    const val DEFAULT_WS_PORT = 51725
    const val DEFAULT_HTTP_PORT = 51724
    private const val DISCOVER_MAGIC = "SENDWAVE_DISCOVER_V1"

    fun activeWifiNetwork(context: Context): Network? {
        val cm = context.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager ?: return null
        val candidates = cm.allNetworks.filter { net ->
            val caps = cm.getNetworkCapabilities(net) ?: return@filter false
            caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) &&
                caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN)
        }
        return candidates.firstOrNull { net ->
            cm.getLinkProperties(net)?.linkAddresses?.any { it.address is Inet4Address } == true
        } ?: candidates.firstOrNull()
    }

    fun wifiSocketFactory(context: Context): SocketFactory? =
        activeWifiNetwork(context)?.socketFactory

    fun acquireMulticastLock(context: Context): WifiManager.MulticastLock? {
        return runCatching {
            val wm = context.applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager ?: return null
            wm.createMulticastLock("sendwave_mdns").apply {
                setReferenceCounted(false)
                acquire()
            }
        }.getOrNull()
    }

    fun localLanInterfaces(context: Context): List<LocalLanInterface> {
        val ignoredPrefixes = listOf("lo", "rmnet", "ccmni", "v4-rmnet", "tun", "tap", "ppp", "dummy", "ipsec", "clat")
        val collected = linkedMapOf<String, LocalLanInterface>()

        runCatching {
            val ifaces = NetworkInterface.getNetworkInterfaces() ?: return@runCatching
            for (iface in ifaces) {
                if (!iface.isUp || iface.isLoopback) continue
                val name = iface.name.orEmpty()
                if (ignoredPrefixes.any { name.startsWith(it, ignoreCase = true) }) continue
                for (ia in iface.interfaceAddresses) {
                    val addr = ia.address as? Inet4Address ?: continue
                    if (addr.isLoopbackAddress || addr.isAnyLocalAddress) continue
                    val ip = addr.hostAddress ?: continue
                    val prefix = ia.networkPrefixLength.toInt().coerceIn(8, 32)
                    val bcast = (ia.broadcast as? Inet4Address)?.hostAddress
                    collected.putIfAbsent(ip, LocalLanInterface(name, ip, prefix, bcast))
                }
            }
        }

        val cm = context.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
        val wifiNet = activeWifiNetwork(context)
        if (cm != null && wifiNet != null) {
            runCatching {
                val lp = cm.getLinkProperties(wifiNet)
                val ifaceName = lp?.interfaceName ?: "wlan0"
                lp?.linkAddresses?.forEach { la ->
                    val addr = la.address as? Inet4Address ?: return@forEach
                    if (addr.isLoopbackAddress || addr.isAnyLocalAddress) return@forEach
                    val ip = addr.hostAddress ?: return@forEach
                    val prefix = la.prefixLength.coerceIn(8, 32)
                    collected.putIfAbsent(ip, LocalLanInterface(ifaceName, ip, prefix, computeBroadcast(ip, prefix)))
                }
            }
        }

        return collected.values.sortedBy { ifaceRank(it.name, it.ip) }
    }

    private fun ifaceRank(name: String, ip: String): Int {
        val lower = name.lowercase()
        val nicRank = when {
            lower.startsWith("wlan") -> 0
            lower.startsWith("ap") || lower.startsWith("swlan") || lower.startsWith("softap") -> 5
            lower.startsWith("eth") -> 10
            else -> 30
        }
        val linkLocalPenalty = if (ip.startsWith("169.254.")) 100 else 0
        return nicRank + linkLocalPenalty
    }

    fun isIpInLocalSubnets(ip: String, interfaces: List<LocalLanInterface>): Boolean {
        val target = ipv4ToInt(ip) ?: return false
        return interfaces.any { iface ->
            val local = ipv4ToInt(iface.ip) ?: return@any false
            val mask = prefixToMask(iface.prefixLength)
            (target and mask) == (local and mask)
        }
    }

    fun pickPreferredIp(candidates: List<String>, interfaces: List<LocalLanInterface>): String? {
        val clean = candidates.map { it.trim() }.filter { it.isNotBlank() && ipv4ToInt(it) != null }.distinct()
        return clean.firstOrNull { isIpInLocalSubnets(it, interfaces) } ?: clean.firstOrNull()
    }

    fun orderCandidateHosts(candidates: List<String>, interfaces: List<LocalLanInterface>): List<String> {
        val clean = candidates.map { it.trim() }.filter { it.isNotBlank() }.distinct()
        val sameSubnet = clean.filter { isIpInLocalSubnets(it, interfaces) }
        val others = clean.filterNot { isIpInLocalSubnets(it, interfaces) }
        return sameSubnet + others
    }

    /**
     * Multi-stage LAN discovery across standard Wi-Fi, Mobile-Data + Hotspot phones,
     * and hotspots that block mDNS or UDP broadcast:
     * 1. UDP broadcast + directed unicast spray on 51726 (~750ms)
     * 2. Parallel TCP + pinned TLS handshake scan across the active local subnet(s)
     */
    suspend fun discoverMacEndpoint(
        context: Context,
        expectedFingerprint: String,
        preferredWsPort: Int
    ): DiscoveredMacEndpoint? = withContext(Dispatchers.IO) {
        val normFp = expectedFingerprint.trim().lowercase()
        if (normFp.isBlank()) return@withContext null

        val wifiNet = activeWifiNetwork(context)
        val interfaces = localLanInterfaces(context)
        if (interfaces.isEmpty()) return@withContext null

        val udpMatch = queryMacViaUdp(wifiNet, interfaces, normFp)
        if (udpMatch != null) return@withContext udpMatch

        val wsPort = if (preferredWsPort > 0) preferredWsPort else DEFAULT_WS_PORT
        val httpPort = if (wsPort == DEFAULT_WS_PORT) DEFAULT_HTTP_PORT else wsPort - 1
        val socketFactory = wifiNet?.socketFactory
        val hosts = buildSubnetScanHosts(interfaces)
        val foundHost = scanSubnetForTlsPin(hosts, wsPort, normFp, socketFactory)
            ?: return@withContext null

        DiscoveredMacEndpoint(host = foundHost, wsPort = wsPort, httpPort = httpPort)
    }

    private fun queryMacViaUdp(
        wifiNet: Network?,
        interfaces: List<LocalLanInterface>,
        expectedFingerprint: String
    ): DiscoveredMacEndpoint? {
        val socket = DatagramSocket()
        return try {
            runCatching { wifiNet?.bindSocket(socket) }
            socket.broadcast = true
            socket.soTimeout = 250
            val payload = DISCOVER_MAGIC.toByteArray(Charsets.UTF_8)

            val targets = linkedSetOf("255.255.255.255")
            for (iface in interfaces.take(2)) {
                iface.broadcast?.let { targets.add(it) }
                computeBroadcast(iface.ip, iface.prefixLength)?.let { targets.add(it) }
            }
            for (target in targets) {
                sendUdpQuietly(socket, payload, target, DISCOVERY_UDP_PORT)
            }

            // Unicast UDP spray handles hotspots that filter broadcast/multicast packets.
            for (host in buildSubnetScanHosts(interfaces)) {
                sendUdpQuietly(socket, payload, host, DISCOVERY_UDP_PORT)
            }

            val buf = ByteArray(2048)
            val deadline = System.currentTimeMillis() + 750L
            while (System.currentTimeMillis() < deadline) {
                val packet = DatagramPacket(buf, buf.size)
                try {
                    socket.receive(packet)
                } catch (_: Throwable) {
                    continue
                }
                val text = String(packet.data, packet.offset, packet.length, Charsets.UTF_8)
                val obj = runCatching { JSONObject(text) }.getOrNull() ?: continue
                if (obj.optString("type") != "sendwave_discover_ack") continue
                val fp = obj.optString("fp", "").trim().lowercase()
                if (fp != expectedFingerprint) continue

                val wsPort = obj.optInt("wsPort", DEFAULT_WS_PORT)
                val httpPort = obj.optInt("httpPort", DEFAULT_HTTP_PORT)
                val senderIp = (packet.address as? Inet4Address)?.hostAddress
                val ipsArr = obj.optJSONArray("ips")
                val ips = buildList {
                    if (senderIp != null) add(senderIp)
                    if (ipsArr != null) {
                        for (i in 0 until ipsArr.length()) {
                            ipsArr.optString(i).takeIf { it.isNotBlank() }?.let { add(it) }
                        }
                    }
                }
                val bestHost = pickPreferredIp(ips, interfaces) ?: senderIp ?: continue
                return DiscoveredMacEndpoint(
                    host = bestHost,
                    wsPort = if (wsPort > 0) wsPort else DEFAULT_WS_PORT,
                    httpPort = if (httpPort > 0) httpPort else DEFAULT_HTTP_PORT
                )
            }
            null
        } finally {
            runCatching { socket.close() }
        }
    }

    private fun sendUdpQuietly(socket: DatagramSocket, payload: ByteArray, host: String, port: Int) {
        runCatching {
            val addr = InetAddress.getByName(host)
            socket.send(DatagramPacket(payload, payload.size, addr, port))
        }
    }

    private suspend fun scanSubnetForTlsPin(
        hosts: List<String>,
        wsPort: Int,
        expectedFingerprint: String,
        socketFactory: SocketFactory?
    ): String? = coroutineScope {
        if (hosts.isEmpty()) return@coroutineScope null
        val found = CompletableDeferred<String?>()
        val remaining = AtomicInteger(hosts.size)
        val sem = Semaphore(48)

        val scanJob = launch(Dispatchers.IO) {
            for (host in hosts) {
                if (found.isCompleted) break
                launch {
                    sem.withPermit {
                        if (!found.isCompleted &&
                            PinnedTlsClient.probeTlsFingerprint(host, wsPort, expectedFingerprint, socketFactory, connectTimeoutMs = 450)
                        ) {
                            found.complete(host)
                        }
                    }
                    if (remaining.decrementAndGet() == 0 && !found.isCompleted) {
                        found.complete(null)
                    }
                }
            }
        }
        val winner = found.await()
        scanJob.cancel()
        winner
    }

    fun buildSubnetScanHosts(interfaces: List<LocalLanInterface>): List<String> {
        val result = linkedSetOf<String>()
        for (iface in interfaces.take(2)) {
            val localInt = ipv4ToInt(iface.ip) ?: continue
            // Clamp scan window to at most /24 around the local IP so large /16 or /8 subnets stay fast.
            val scanPrefix = iface.prefixLength.coerceAtLeast(24)
            val mask = prefixToMask(scanPrefix)
            val network = localInt and mask
            val broadcast = network or mask.inv()
            val hostCount = (broadcast - network - 1).coerceIn(0, 254)
            if (hostCount <= 0) continue

            val firstIp = network + 1
            if (firstIp != localInt) result.add(intToIpv4(firstIp))

            for (offset in 2..minOf(60, hostCount)) {
                val candidate = network + offset
                if (candidate != localInt) result.add(intToIpv4(candidate))
            }
            for (offset in 61..hostCount) {
                val candidate = network + offset
                if (candidate != localInt) result.add(intToIpv4(candidate))
            }
        }
        return result.toList()
    }

    private fun computeBroadcast(ip: String, prefixLength: Int): String? {
        val ipInt = ipv4ToInt(ip) ?: return null
        val mask = prefixToMask(prefixLength)
        return intToIpv4((ipInt and mask) or mask.inv())
    }

    private fun prefixToMask(prefixLength: Int): Int {
        if (prefixLength <= 0) return 0
        if (prefixLength >= 32) return -1
        return -1 shl (32 - prefixLength)
    }

    private fun ipv4ToInt(ip: String): Int? {
        val parts = ip.split('.')
        if (parts.size != 4) return null
        var acc = 0
        for (part in parts) {
            val octet = part.toIntOrNull() ?: return null
            if (octet !in 0..255) return null
            acc = (acc shl 8) or octet
        }
        return acc
    }

    private fun intToIpv4(value: Int): String =
        "${(value ushr 24) and 0xFF}.${(value ushr 16) and 0xFF}.${(value ushr 8) and 0xFF}.${value and 0xFF}"
}
