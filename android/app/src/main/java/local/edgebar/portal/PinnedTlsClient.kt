package local.edgebar.portal

import okhttp3.OkHttpClient
import java.net.InetSocketAddress
import java.net.Socket
import java.security.MessageDigest
import java.security.SecureRandom
import java.security.cert.CertificateException
import java.security.cert.X509Certificate
import java.util.concurrent.TimeUnit
import javax.net.SocketFactory
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLSocket
import javax.net.ssl.X509TrustManager

/**
 * Builds an OkHttpClient pinned exclusively to the Mac server's SHA-256 X.509 certificate
 * fingerprint obtained during QR pairing.
 */
object PinnedTlsClient {
    fun build(
        expectedFingerprintHex: String,
        socketFactory: SocketFactory? = null,
        connectTimeoutSeconds: Long = 4L
    ): OkHttpClient {
        val trustManager = createTrustManager(expectedFingerprintHex)
        val sslContext = SSLContext.getInstance("TLS").apply {
            init(null, arrayOf(trustManager), SecureRandom())
        }

        return OkHttpClient.Builder()
            .apply {
                if (socketFactory != null) {
                    socketFactory(socketFactory)
                }
            }
            .sslSocketFactory(sslContext.socketFactory, trustManager)
            // LAN connections target ephemeral DHCP IPs while pinning the exact leaf certificate digest.
            .hostnameVerifier { _, _ -> true }
            .connectTimeout(connectTimeoutSeconds, TimeUnit.SECONDS)
            .readTimeout(30, TimeUnit.SECONDS)
            .writeTimeout(30, TimeUnit.SECONDS)
            // Hard cap: a dead Mac must never leave a coroutine or overlay alive indefinitely.
            .callTimeout(35, TimeUnit.SECONDS)
            .pingInterval(20, TimeUnit.SECONDS)
            .build()
    }

    /**
     * Fast TCP + TLS certificate pin probe used as a hotspot/subnet fallback when mDNS
     * and UDP broadcast are blocked by the Wi-Fi AP.
     */
    fun probeTlsFingerprint(
        host: String,
        port: Int,
        expectedFingerprintHex: String,
        socketFactory: SocketFactory? = null,
        connectTimeoutMs: Int = 450
    ): Boolean {
        if (port <= 0) return false
        val trustManager = createTrustManager(expectedFingerprintHex)
        val sslContext = SSLContext.getInstance("TLS").apply {
            init(null, arrayOf(trustManager), SecureRandom())
        }
        val rawSocket = runCatching { socketFactory?.createSocket() ?: Socket() }.getOrNull() ?: return false
        return try {
            rawSocket.connect(InetSocketAddress(host, port), connectTimeoutMs)
            val sslSocket = sslContext.socketFactory.createSocket(rawSocket, host, port, true) as SSLSocket
            sslSocket.soTimeout = 1000
            sslSocket.use {
                it.startHandshake()
                true
            }
        } catch (_: Throwable) {
            runCatching { rawSocket.close() }
            false
        }
    }

    private fun createTrustManager(expectedFingerprintHex: String): X509TrustManager {
        val normalizedPin = expectedFingerprintHex.trim().lowercase()
        return object : X509TrustManager {
            override fun checkClientTrusted(chain: Array<out X509Certificate>?, authType: String?) = Unit

            override fun checkServerTrusted(chain: Array<out X509Certificate>?, authType: String?) {
                val leaf = chain?.firstOrNull()
                    ?: throw CertificateException("Server presented no X.509 certificate")
                val digest = MessageDigest.getInstance("SHA-256").digest(leaf.encoded)
                val hex = digest.joinToString("") { "%02x".format(it) }
                if (hex != normalizedPin) {
                    throw CertificateException("Pinned certificate mismatch: expected $normalizedPin, got $hex")
                }
            }

            override fun getAcceptedIssuers(): Array<X509Certificate> = emptyArray()
        }
    }
}

