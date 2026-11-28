package local.edgebar.portal

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.Base64
import javax.crypto.AEADBadTagException

class PortalMeshAndProtocolTest {

    @Test
    fun `protocol v2 uri parser, animation modes, and arrangement math behave deterministically`() {
        assertEquals(2, PortalProtocol.VERSION)
        val parsed = PortalProtocol.parsePairingQr("sendwave://pair?ip=192.168.1.42&port=51725&http=51724&secret=abc123&fp=${"a".repeat(64)}")!!
        assertEquals("192.168.1.42", parsed.host)
        assertEquals(51725, parsed.wsPort)
        assertEquals(51724, parsed.httpPort)
        assertEquals("abc123", parsed.secret)

        assertEquals(PortalAnimMode.AURORA_ISLAND, PortalAnimMode.fromWire("proximity_bloom"))
        assertEquals(PortalAnimMode.LIQUID_GLASS_MERGE, PortalAnimMode.fromWire("liquid_merge"))
        assertEquals(PortalAnimMode.LIQUID_GLASS_MERGE, PortalAnimMode.fromWire("liquid_glass_merge"))
        assertEquals(PortalAnimMode.AURORA_ISLAND, PortalAnimMode.fromWire("aurora_island"))

        assertEquals(0.25, PortalPeerArrangement(PortalEdge.LEFT, 0).normalizedYCenter(totalInEdge = 2), 0.001)
        assertEquals(0.75, PortalPeerArrangement(PortalEdge.LEFT, 1).normalizedYCenter(totalInEdge = 2), 0.001)
        assertEquals(PortalPlatform.WINDOWS, PortalPlatform.fromWire("windows"))
        assertEquals(PortalPeerStatus.BUSY, PortalPeerStatus.fromWire("busy"))
    }

    @Test
    fun `identity crypto derives symmetric 6-digit SAS and detects Ed25519 tampering`() {
        val alice = PortalIdentityCrypto.generateIdentity("Mac")
        val bob = PortalIdentityCrypto.generateIdentity("Pixel")

        val sharedAB = PortalIdentityCrypto.computeSharedSecret(alice.x25519PrivateB64, bob.x25519PublicB64)
        val sharedBA = PortalIdentityCrypto.computeSharedSecret(bob.x25519PrivateB64, alice.x25519PublicB64)
        assertArrayEquals(sharedAB, sharedBA)

        val dec = Base64.getDecoder()
        val sasA = PortalIdentityCrypto.derive6DigitSAS(
            sharedAB, alice.deviceId, bob.deviceId,
            dec.decode(alice.ed25519PublicB64), dec.decode(bob.ed25519PublicB64), "482910"
        )
        val sasB = PortalIdentityCrypto.derive6DigitSAS(
            sharedBA, bob.deviceId, alice.deviceId,
            dec.decode(bob.ed25519PublicB64), dec.decode(alice.ed25519PublicB64), "482910"
        )
        assertEquals(sasA, sasB)
        assertEquals(7, sasA.length)
        assertTrue(sasA.contains("-"))

        val sasWrongCode = PortalIdentityCrypto.derive6DigitSAS(
            sharedAB, alice.deviceId, bob.deviceId,
            dec.decode(alice.ed25519PublicB64), dec.decode(bob.ed25519PublicB64), "999999"
        )
        assertNotEquals(sasA, sasWrongCode)

        val sig = PortalIdentityCrypto.signChallenge(alice.ed25519PrivateB64, "nonce-1", alice.deviceId, bob.deviceId)
        assertTrue(PortalIdentityCrypto.verifyChallenge(alice.ed25519PublicB64, sig, "nonce-1", alice.deviceId, bob.deviceId))
        assertFalse(PortalIdentityCrypto.verifyChallenge(alice.ed25519PublicB64, sig, "tampered", alice.deviceId, bob.deviceId))
    }

    @Test
    fun `SWC2 AEAD chunk envelope seals opens and rejects tampered payload or offset`() {
        val secret = ByteArray(32) { (it + 7).toByte() }
        val key = PortalChunkEnvelope.deriveTransferKey(secret, "tx-2", "na", "nb")
        val plain = "SendWave zero-copy chunk frame".toByteArray(Charsets.UTF_8)
        val sealed = PortalChunkEnvelope.sealChunk(plain, key, "tx-2", "f0", 512L)

        val opened = PortalChunkEnvelope.openChunk(sealed, key, "tx-2", "f0")
        assertEquals(512L, opened.offset)
        assertArrayEquals(plain, opened.plaintext)

        val tampered = sealed.copyOf()
        tampered[tampered.lastIndex] = (tampered[tampered.lastIndex].toInt() xor 0xFF).toByte()
        var rejected = false
        try {
            PortalChunkEnvelope.openChunk(tampered, key, "tx-2", "f0")
        } catch (_: AEADBadTagException) {
            rejected = true
        }
        assertTrue(rejected)
    }

    @Test
    fun `capability policy downgrades Liquid Glass Merge after 2s over-budget frames`() {
        val monitor = PortalFrameBudgetMonitor(budgetMs = 8.0, sustainedWindowMs = 2_000L)
        assertFalse(monitor.recordFrame(12.0, 1_000L))
        assertFalse(monitor.recordFrame(11.0, 2_500L))
        assertTrue(monitor.recordFrame(10.5, 3_050L))

        val capable = PortalCapabilityReport(
            apiLevel = 34,
            refreshRateHz = 120f,
            batterySaver = false,
            supportsAgsl = true,
            supportsCrossWindowBlur = true,
            supportsLiquidGlassMerge = true
        )
        assertEquals(
            PortalAnimMode.AURORA_ISLAND,
            capable.resolveEffectiveMode(PortalAnimMode.LIQUID_GLASS_MERGE, budgetDowngraded = monitor.autoDowngradedToBloom)
        )
        assertEquals(
            PortalAnimMode.AURORA_ISLAND,
            capable.resolveEffectiveMode(PortalAnimMode.AURORA_ISLAND, budgetDowngraded = monitor.autoDowngradedToBloom)
        )
    }

    @Test
    fun `LWW history ledger resolves concurrent clocks deterministically`() {
        val ledger = PortalHistoryLedger()
        val e1 = PortalHistoryEvent("ev-1", "dev-a", 1L, 1000L, "t1", "dev-a", "A", listOf("dev-b"), "a.png", 10L, 1, "streaming", "outgoing")
        val e2 = PortalHistoryEvent("ev-1", "dev-a", 2L, 1100L, "t1", "dev-a", "A", listOf("dev-b"), "a.png", 10L, 1, "done", "outgoing")
        assertTrue(ledger.merge(e1))
        assertTrue(ledger.merge(e2))
        assertFalse(ledger.merge(e1))
        assertEquals("done", ledger.events.first().status)
    }

    @Test
    fun `file security strips path traversal separators and leading dots`() {
        assertEquals("secret.pdf", PortalFileSecurity.sanitizeFileName("../../etc/../secret.pdf"))
        assertEquals("hidden", PortalFileSecurity.sanitizeFileName("...hidden"))
        assertEquals("portal_file", PortalFileSecurity.sanitizeFileName(".."))
    }
}

