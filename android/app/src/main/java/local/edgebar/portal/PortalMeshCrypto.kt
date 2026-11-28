package local.edgebar.portal

import android.content.Context
import android.content.SharedPreferences
import org.bouncycastle.crypto.agreement.X25519Agreement
import org.bouncycastle.crypto.digests.SHA256Digest
import org.bouncycastle.crypto.generators.Ed25519KeyPairGenerator
import org.bouncycastle.crypto.generators.HKDFBytesGenerator
import org.bouncycastle.crypto.generators.X25519KeyPairGenerator
import org.bouncycastle.crypto.params.Ed25519KeyGenerationParameters
import org.bouncycastle.crypto.params.Ed25519PrivateKeyParameters
import org.bouncycastle.crypto.params.Ed25519PublicKeyParameters
import org.bouncycastle.crypto.params.HKDFParameters
import org.bouncycastle.crypto.params.X25519KeyGenerationParameters
import org.bouncycastle.crypto.params.X25519PrivateKeyParameters
import org.bouncycastle.crypto.params.X25519PublicKeyParameters
import org.bouncycastle.crypto.signers.Ed25519Signer
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.security.SecureRandom
import java.util.Base64
import java.util.UUID
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

data class LocalMeshIdentity(
    val deviceId: String,
    val name: String,
    val ed25519PrivateB64: String,
    val ed25519PublicB64: String,
    val x25519PrivateB64: String,
    val x25519PublicB64: String
)

enum class PortalPlatform(val wireValue: String) {
    MAC("mac"),
    WINDOWS("windows"),
    ANDROID("android");

    companion object {
        fun fromWire(raw: String?): PortalPlatform =
            entries.firstOrNull { it.wireValue.equals(raw, ignoreCase = true) } ?: ANDROID
    }
}

enum class PortalPeerStatus(val wireValue: String) {
    ONLINE("online"),
    OFFLINE("offline"),
    BUSY("busy");

    companion object {
        fun fromWire(raw: String?): PortalPeerStatus =
            entries.firstOrNull { it.wireValue.equals(raw, ignoreCase = true) } ?: OFFLINE
    }
}

enum class PortalAnimMode(val wireValue: String, val label: String) {
    AURORA_ISLAND("aurora_island", "Aurora Island"),
    LIQUID_GLASS_MERGE("liquid_merge", "Liquid Glass");

    companion object {
        fun fromWire(raw: String?): PortalAnimMode =
            if (raw.equals("liquid_merge", ignoreCase = true) || raw.equals("liquid_glass_merge", ignoreCase = true)) {
                LIQUID_GLASS_MERGE
            } else {
                AURORA_ISLAND
            }
    }
}

data class PortalPeerArrangement(
    val edge: PortalEdge = PortalEdge.LEFT,
    val slotOrder: Int = 0
) {
    fun normalizedYCenter(totalInEdge: Int): Double {
        val count = maxOf(1, totalInEdge)
        val clamped = slotOrder.coerceIn(0, count - 1)
        return (clamped + 0.5) / count.toDouble()
    }
}

object PortalIdentityCrypto {
    private val b64Enc = Base64.getEncoder()
    private val b64Dec = Base64.getDecoder()
    private val rng = SecureRandom()

    fun generateIdentity(deviceName: String): LocalMeshIdentity {
        val edGen = Ed25519KeyPairGenerator().apply { init(Ed25519KeyGenerationParameters(rng)) }
        val edKp = edGen.generateKeyPair()
        val edPriv = (edKp.private as Ed25519PrivateKeyParameters).encoded
        val edPub = (edKp.public as Ed25519PublicKeyParameters).encoded

        val xGen = X25519KeyPairGenerator().apply { init(X25519KeyGenerationParameters(rng)) }
        val xKp = xGen.generateKeyPair()
        val xPriv = (xKp.private as X25519PrivateKeyParameters).encoded
        val xPub = (xKp.public as X25519PublicKeyParameters).encoded

        return LocalMeshIdentity(
            deviceId = UUID.randomUUID().toString(),
            name = deviceName.ifBlank { "Android Phone" },
            ed25519PrivateB64 = b64Enc.encodeToString(edPriv),
            ed25519PublicB64 = b64Enc.encodeToString(edPub),
            x25519PrivateB64 = b64Enc.encodeToString(xPriv),
            x25519PublicB64 = b64Enc.encodeToString(xPub)
        )
    }

    fun loadOrCreateIdentity(context: Context, defaultName: String): LocalMeshIdentity {
        val prefs = context.applicationContext.getSharedPreferences("sendwave_identity_v2", Context.MODE_PRIVATE)
        return loadOrCreateIdentity(prefs, defaultName)
    }

    internal fun loadOrCreateIdentity(prefs: SharedPreferences, defaultName: String): LocalMeshIdentity {
        val id = prefs.getString("deviceId", null)
        val edPriv = prefs.getString("edPriv", null)
        val edPub = prefs.getString("edPub", null)
        val xPriv = prefs.getString("xPriv", null)
        val xPub = prefs.getString("xPub", null)
        val name = prefs.getString("deviceName", null)
        if (!id.isNullOrBlank() && !edPriv.isNullOrBlank() && !edPub.isNullOrBlank() && !xPriv.isNullOrBlank() && !xPub.isNullOrBlank()) {
            return LocalMeshIdentity(
                deviceId = id,
                name = name ?: defaultName,
                ed25519PrivateB64 = edPriv,
                ed25519PublicB64 = edPub,
                x25519PrivateB64 = xPriv,
                x25519PublicB64 = xPub
            )
        }
        val created = generateIdentity(defaultName)
        saveIdentity(prefs, created)
        return created
    }

    fun saveIdentityName(context: Context, name: String) {
        val prefs = context.applicationContext.getSharedPreferences("sendwave_identity_v2", Context.MODE_PRIVATE)
        prefs.edit().putString("deviceName", name.trim().ifBlank { "Android Phone" }).apply()
    }

    private fun saveIdentity(prefs: SharedPreferences, id: LocalMeshIdentity) {
        prefs.edit()
            .putString("deviceId", id.deviceId)
            .putString("deviceName", id.name)
            .putString("edPriv", id.ed25519PrivateB64)
            .putString("edPub", id.ed25519PublicB64)
            .putString("xPriv", id.x25519PrivateB64)
            .putString("xPub", id.x25519PublicB64)
            .apply()
    }

    fun computeSharedSecret(localXPrivB64: String, peerXPubB64: String): ByteArray {
        val priv = X25519PrivateKeyParameters(b64Dec.decode(localXPrivB64), 0)
        val pub = X25519PublicKeyParameters(b64Dec.decode(peerXPubB64), 0)
        val agree = X25519Agreement()
        agree.init(priv)
        val out = ByteArray(agree.agreementSize)
        agree.calculateAgreement(pub, out, 0)
        return out
    }

    internal fun hkdfSha256(ikm: ByteArray, salt: ByteArray, info: ByteArray, outLen: Int): ByteArray {
        val gen = HKDFBytesGenerator(SHA256Digest())
        gen.init(HKDFParameters(ikm, salt, info))
        val out = ByteArray(outLen)
        gen.generateBytes(out, 0, outLen)
        return out
    }

    fun derive6DigitSAS(
        sharedSecret: ByteArray,
        idA: String,
        idB: String,
        pubA: ByteArray,
        pubB: ByteArray,
        code: String
    ): String {
        val (firstId, firstPub, secondId, secondPub) = if (idA <= idB) {
            Quad(idA, pubA, idB, pubB)
        } else {
            Quad(idB, pubB, idA, pubA)
        }
        val prefix = "SendWave-SAS-v2".toByteArray(Charsets.UTF_8)
        val id1Bytes = firstId.toByteArray(Charsets.UTF_8)
        val id2Bytes = secondId.toByteArray(Charsets.UTF_8)
        val codeBytes = code.toByteArray(Charsets.UTF_8)
        val info = ByteArray(prefix.size + id1Bytes.size + id2Bytes.size + firstPub.size + secondPub.size + codeBytes.size)
        var pos = 0
        fun put(src: ByteArray) { System.arraycopy(src, 0, info, pos, src.size); pos += src.size }
        put(prefix); put(id1Bytes); put(id2Bytes); put(firstPub); put(secondPub); put(codeBytes)

        val key4 = hkdfSha256(
            sharedSecret,
            "SendWave-Pairing-Salt-v2".toByteArray(Charsets.UTF_8),
            info,
            4
        )
        val raw = ((key4[0].toLong() and 0xFFL) shl 24) or
            ((key4[1].toLong() and 0xFFL) shl 16) or
            ((key4[2].toLong() and 0xFFL) shl 8) or
            (key4[3].toLong() and 0xFFL)
        val digits = (raw % 1_000_000L).toInt()
        return "%03d-%03d".format(digits / 1000, digits % 1000)
    }

    fun signChallenge(edPrivB64: String, nonce: String, senderId: String, peerId: String): String {
        val priv = Ed25519PrivateKeyParameters(b64Dec.decode(edPrivB64), 0)
        val msg = "SendWave-Auth-v2|$nonce|$senderId|$peerId".toByteArray(Charsets.UTF_8)
        val signer = Ed25519Signer()
        signer.init(true, priv)
        signer.update(msg, 0, msg.size)
        return b64Enc.encodeToString(signer.generateSignature())
    }

    fun verifyChallenge(edPubB64: String, sigB64: String, nonce: String, senderId: String, peerId: String): Boolean {
        return runCatching {
            val pub = Ed25519PublicKeyParameters(b64Dec.decode(edPubB64), 0)
            val msg = "SendWave-Auth-v2|$nonce|$senderId|$peerId".toByteArray(Charsets.UTF_8)
            val verifier = Ed25519Signer()
            verifier.init(false, pub)
            verifier.update(msg, 0, msg.size)
            verifier.verifySignature(b64Dec.decode(sigB64))
        }.getOrDefault(false)
    }

    private data class Quad<A, B, C, D>(val a: A, val b: B, val c: C, val d: D)
}

/**
 * Binary AEAD envelope ("SWC2") matching Swift `PortalChunkEnvelope` and Windows `PortalChunkEnvelope`
 * byte-for-byte over TLS 1.3:
 *   4B "SWC2" | 8B BE offset | 4B BE (ciphertext+tag len) | 12B IV | ciphertext+16B GCM tag
 */
object PortalChunkEnvelope {
    const val CHUNK_SIZE = 256 * 1024
    private val MAGIC = byteArrayOf('S'.code.toByte(), 'W'.code.toByte(), 'C'.code.toByte(), '2'.code.toByte())
    private val rng = SecureRandom()

    fun deriveTransferKey(sharedSecret: ByteArray, transferId: String, nonceA: String, nonceB: String): ByteArray {
        val info = "SendWave-Chunk-v2|$transferId|$nonceA|$nonceB".toByteArray(Charsets.UTF_8)
        return PortalIdentityCrypto.hkdfSha256(
            sharedSecret,
            "SendWave-Data-Salt-v2".toByteArray(Charsets.UTF_8),
            info,
            32
        )
    }

    fun buildAad(transferId: String, fileId: String, offset: Long): ByteArray {
        val prefix = "$transferId|$fileId|".toByteArray(Charsets.UTF_8)
        val out = ByteBuffer.allocate(prefix.size + 8).order(ByteOrder.BIG_ENDIAN)
        out.put(prefix)
        out.putLong(offset)
        return out.array()
    }

    fun sealChunk(
        plaintext: ByteArray,
        transferKey: ByteArray,
        transferId: String,
        fileId: String,
        offset: Long
    ): ByteArray {
        val nonce = ByteArray(12).also { rng.nextBytes(it) }
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, SecretKeySpec(transferKey, "AES"), GCMParameterSpec(128, nonce))
        cipher.updateAAD(buildAad(transferId, fileId, offset))
        val cipherAndTag = cipher.doFinal(plaintext)

        val buf = ByteBuffer.allocate(28 + cipherAndTag.size).order(ByteOrder.BIG_ENDIAN)
        buf.put(MAGIC)
        buf.putLong(offset)
        buf.putInt(cipherAndTag.size)
        buf.put(nonce)
        buf.put(cipherAndTag)
        return buf.array()
    }

    data class DecryptedChunk(val offset: Long, val plaintext: ByteArray)

    fun openChunk(
        frame: ByteArray,
        transferKey: ByteArray,
        transferId: String,
        fileId: String
    ): DecryptedChunk {
        require(frame.size >= 28) { "truncated_frame" }
        for (i in 0 until 4) {
            require(frame[i] == MAGIC[i]) { "invalid_magic" }
        }
        val header = ByteBuffer.wrap(frame, 4, 12).order(ByteOrder.BIG_ENDIAN)
        val offset = header.long
        val cipherLen = header.int
        require(cipherLen >= 16 && frame.size >= 28 + cipherLen) { "truncated_frame" }

        val nonce = frame.copyOfRange(16, 28)
        val cipherAndTag = frame.copyOfRange(28, 28 + cipherLen)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, SecretKeySpec(transferKey, "AES"), GCMParameterSpec(128, nonce))
        cipher.updateAAD(buildAad(transferId, fileId, offset))
        val plain = cipher.doFinal(cipherAndTag)
        return DecryptedChunk(offset, plain)
    }
}
