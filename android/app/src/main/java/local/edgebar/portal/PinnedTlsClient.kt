package local.edgebar.portal

import okhttp3.OkHttpClient
import java.security.MessageDigest
import java.security.SecureRandom
import java.security.cert.CertificateException
import java.security.cert.X509Certificate
import java.util.concurrent.TimeUnit
import javax.net.ssl.SSLContext
import javax.net.ssl.X509TrustManager

/**
 * Builds an OkHttpClient pinned exclusively to the Mac server's SHA-256 X.509 certificate
 * fingerprint obtained during QR pairing.
 */
object PinnedTlsClient {
    fun build(expectedFingerprintHex: String): OkHttpClient {
        val normalizedPin = expectedFingerprintHex.trim().lowercase()

        val trustManager = object : X509TrustManager {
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

        val sslContext = SSLContext.getInstance("TLS").apply {
            init(null, arrayOf(trustManager), SecureRandom())
        }

        return OkHttpClient.Builder()
            .sslSocketFactory(sslContext.socketFactory, trustManager)
            // LAN connections target ephemeral DHCP IPs while pinning the exact leaf certificate digest.
            .hostnameVerifier { _, _ -> true }
            .connectTimeout(10, TimeUnit.SECONDS)
            .readTimeout(30, TimeUnit.SECONDS)
            .writeTimeout(30, TimeUnit.SECONDS)
            // Hard cap: a dead Mac must never leave a coroutine or overlay alive indefinitely.
            .callTimeout(35, TimeUnit.SECONDS)
            .pingInterval(20, TimeUnit.SECONDS)
            .build()
    }
}

