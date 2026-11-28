import CryptoKit
import Foundation

public enum PortalPlatform: String, CaseIterable, Codable, Sendable {
    case mac
    case windows
    case android
}

public enum PortalPeerStatus: String, CaseIterable, Codable, Sendable {
    case online
    case offline
    case busy
}

public struct PortalDeviceCapabilities: Equatable, Codable, Sendable {
    public var animationModes: [String]
    public var preferredMode: String
    public var maxParallelTransfers: Int
    public var maxRefreshRateHz: Int
    public var protocolMin: Int
    public var protocolMax: Int
    public var resumableChunks: Bool
    public var clipboardSupported: Bool
    public var clipboardEnabled: Bool

    public init(
        animationModes: [String] = PortalAnimationMode.allCases.map(\.rawValue),
        preferredMode: String = PortalAnimationMode.auroraIsland.rawValue,
        maxParallelTransfers: Int = 3,
        maxRefreshRateHz: Int = 120,
        protocolMin: Int = 1,
        protocolMax: Int = 2,
        resumableChunks: Bool = true,
        clipboardSupported: Bool = true,
        clipboardEnabled: Bool = false
    ) {
        self.animationModes = animationModes
        self.preferredMode = preferredMode
        self.maxParallelTransfers = maxParallelTransfers
        self.maxRefreshRateHz = maxRefreshRateHz
        self.protocolMin = protocolMin
        self.protocolMax = protocolMax
        self.resumableChunks = resumableChunks
        self.clipboardSupported = clipboardSupported
        self.clipboardEnabled = clipboardEnabled
    }
}

public struct PortalPeerArrangement: Equatable, Codable, Sendable {
    public var edge: PortalEdge
    public var slotOrder: Int

    public init(edge: PortalEdge = .left, slotOrder: Int = 0) {
        self.edge = edge
        self.slotOrder = max(0, slotOrder)
    }

    public func normalizedYCenter(totalInEdge: Int) -> Double {
        let count = max(1, totalInEdge)
        let clampedSlot = min(count - 1, max(0, slotOrder))
        return (Double(clampedSlot) + 0.5) / Double(count)
    }
}

public struct PortalIdentityCrypto {
    public static func derive6DigitSAS(
        sharedSecret: Data,
        idA: String,
        idB: String,
        pubA: Data,
        pubB: Data,
        code: String
    ) -> String {
        let (firstId, firstPub, secondId, secondPub) = idA <= idB
            ? (idA, pubA, idB, pubB)
            : (idB, pubB, idA, pubA)

        var info = Data("SendWave-SAS-v2".utf8)
        info.append(Data(firstId.utf8))
        info.append(Data(secondId.utf8))
        info.append(firstPub)
        info.append(secondPub)
        info.append(Data(code.utf8))

        let derived = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: sharedSecret),
            salt: Data("SendWave-Pairing-Salt-v2".utf8),
            info: info,
            outputByteCount: 4
        )
        let raw = derived.withUnsafeBytes { bytes -> UInt32 in
            let b0 = UInt32(bytes[0]) << 24
            let b1 = UInt32(bytes[1]) << 16
            let b2 = UInt32(bytes[2]) << 8
            let b3 = UInt32(bytes[3])
            return b0 | b1 | b2 | b3
        }
        let digits = raw % 1_000_000
        return String(format: "%03u-%03u", digits / 1000, digits % 1000)
    }

    public static func challengeMessage(nonce: String, senderId: String, peerId: String) -> Data {
        Data("SendWave-Auth-v2|\(nonce)|\(senderId)|\(peerId)".utf8)
    }

    public static func signChallenge(
        privateKeyRaw: Data,
        nonce: String,
        senderId: String,
        peerId: String
    ) throws -> String {
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: privateKeyRaw)
        let msg = challengeMessage(nonce: nonce, senderId: senderId, peerId: peerId)
        let sig = try key.signature(for: msg)
        return sig.base64EncodedString()
    }

    public static func verifyChallenge(
        publicKeyB64: String,
        signatureB64: String,
        nonce: String,
        senderId: String,
        peerId: String
    ) -> Bool {
        guard let pubData = Data(base64Encoded: publicKeyB64),
              let sigData = Data(base64Encoded: signatureB64),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: pubData) else {
            return false
        }
        let msg = challengeMessage(nonce: nonce, senderId: senderId, peerId: peerId)
        return key.isValidSignature(sigData, for: msg)
    }
}

public enum PortalChunkCryptoError: Error, Equatable, Sendable {
    case invalidMagic
    case truncatedFrame
    case badSignature
}

/// Sealed binary chunk framing ("SWC2") providing defense-in-depth AEAD confidentiality and
/// chunk offset integrity over TLS 1.3 transport.
public enum PortalChunkEnvelope {
    private static let magic = Data("SWC2".utf8)
    public static let chunkSize = 256 * 1024

    public static func deriveTransferKey(
        sharedSecret: Data,
        transferId: String,
        nonceA: String,
        nonceB: String
    ) -> SymmetricKey {
        let info = Data("SendWave-Chunk-v2|\(transferId)|\(nonceA)|\(nonceB)".utf8)
        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: sharedSecret),
            salt: Data("SendWave-Data-Salt-v2".utf8),
            info: info,
            outputByteCount: 32
        )
    }

    public static func aad(transferId: String, fileId: String, offset: UInt64) -> Data {
        var out = Data(transferId.utf8)
        out.append(0x7C)
        out.append(Data(fileId.utf8))
        out.append(0x7C)
        var be = offset.bigEndian
        out.append(Data(bytes: &be, count: 8))
        return out
    }

    public static func sealChunk(
        plaintext: Data,
        key: SymmetricKey,
        transferId: String,
        fileId: String,
        offset: UInt64
    ) throws -> Data {
        let nonce = AES.GCM.Nonce()
        let sealed = try AES.GCM.seal(
            plaintext,
            using: key,
            nonce: nonce,
            authenticating: aad(transferId: transferId, fileId: fileId, offset: offset)
        )
        let cipherAndTag = sealed.ciphertext + sealed.tag
        var frame = Data(capacity: 28 + cipherAndTag.count)
        frame.append(magic)
        var offsetBE = offset.bigEndian
        frame.append(Data(bytes: &offsetBE, count: 8))
        var lenBE = UInt32(cipherAndTag.count).bigEndian
        frame.append(Data(bytes: &lenBE, count: 4))
        frame.append(contentsOf: nonce)
        frame.append(cipherAndTag)
        return frame
    }

    public static func openChunk(
        _ frame: Data,
        key: SymmetricKey,
        transferId: String,
        fileId: String
    ) throws -> (offset: UInt64, plaintext: Data) {
        guard frame.count >= 28 else { throw PortalChunkCryptoError.truncatedFrame }
        let start = frame.startIndex
        guard frame[start ..< start + 4] == magic else {
            throw PortalChunkCryptoError.invalidMagic
        }
        let offset = frame[start + 4 ..< start + 12].withUnsafeBytes { ptr -> UInt64 in
            ptr.loadUnaligned(as: UInt64.self).bigEndian
        }
        let cipherLen = Int(frame[start + 12 ..< start + 16].withUnsafeBytes { ptr -> UInt32 in
            ptr.loadUnaligned(as: UInt32.self).bigEndian
        })
        guard cipherLen >= 16, frame.count >= 28 + cipherLen else {
            throw PortalChunkCryptoError.truncatedFrame
        }
        let nonceData = frame[start + 16 ..< start + 28]
        let payload = frame[start + 28 ..< start + 28 + cipherLen]
        let ciphertext = payload.dropLast(16)
        let tag = payload.suffix(16)

        do {
            let nonce = try AES.GCM.Nonce(data: nonceData)
            let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
            let plain = try AES.GCM.open(
                box,
                using: key,
                authenticating: aad(transferId: transferId, fileId: fileId, offset: offset)
            )
            return (offset, plain)
        } catch {
            throw PortalChunkCryptoError.badSignature
        }
    }
}

/// Deterministic Last-Writer-Wins history ledger keyed by `eventId` and resolved via `(logicalClock, deviceId)`.
public struct PortalHistoryLedger: Equatable, Sendable {
    public private(set) var events: [PortalHistoryEventPayload] = []
    public let maxEntries: Int

    public init(maxEntries: Int = 200, initial: [PortalHistoryEventPayload] = []) {
        self.maxEntries = max(16, maxEntries)
        for ev in initial {
            _ = merge(ev)
        }
    }

    @discardableResult
    public mutating func merge(_ candidate: PortalHistoryEventPayload) -> Bool {
        if let idx = events.firstIndex(where: { $0.eventId == candidate.eventId }) {
            let existing = events[idx]
            let candidateNewer = (candidate.logicalClock, candidate.deviceId) > (existing.logicalClock, existing.deviceId)
            guard candidateNewer else { return false }
            events[idx] = candidate
        } else {
            events.append(candidate)
        }
        events.sort {
            if $0.wallTimeMs != $1.wallTimeMs {
                return $0.wallTimeMs > $1.wallTimeMs
            }
            return ($0.logicalClock, $0.deviceId) > ($1.logicalClock, $1.deviceId)
        }
        if events.count > maxEntries {
            events.removeLast(events.count - maxEntries)
        }
        return true
    }
}

public enum PortalMeshDialPolicy {
    /// Deterministic initiator rule so only one side dials persistent mesh WebSockets while allowing inbound fallback.
    public static func shouldInitiateConnection(localDeviceId: String, remoteDeviceId: String) -> Bool {
        localDeviceId.lowercased() < remoteDeviceId.lowercased()
    }

    public static func reconnectBackoffSeconds(attempt: Int, jitterUnit: Double = 0.0) -> TimeInterval {
        let base = min(30.0, pow(2.0, Double(max(0, attempt))))
        let clampedJitter = min(1.0, max(-1.0, jitterUnit))
        return max(0.5, base * (1.0 + clampedJitter * 0.25))
    }
}

