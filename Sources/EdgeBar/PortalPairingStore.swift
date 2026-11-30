import CryptoKit
import EdgeBarCore
import Foundation
import Observation

struct PairedDeviceRecord: Codable, Equatable, Identifiable, Sendable {
    let id: String
    var name: String
    let tokenHashHex: String
    let pairedAt: Date
    var lastSeenAt: Date
    var platform: PortalPlatform?
    var ed25519Pub: String?
    var x25519Pub: String?
    var tlsFingerprint: String?
    var autoAccept: Bool?
    var arrangement: PortalPeerArrangement?
    var logicalClock: UInt64?

    var effectiveAutoAccept: Bool { autoAccept ?? true }
    var effectivePlatform: PortalPlatform { platform ?? .android }
    var effectiveArrangement: PortalPeerArrangement { arrangement ?? PortalPeerArrangement(edge: .left, slotOrder: 0) }
}

struct PendingDeviceApproval: Identifiable, Equatable {
    let id: String
    let deviceName: String
    let remoteAddress: String
    let sasDigits: String?
}

struct PendingTrustIntroRequest: Identifiable, Equatable {
    let id: String
    let payload: PortalTrustIntroPayload
    let sasDigits: String
}

@MainActor
@Observable
final class PortalPairingStore {
    private static let devicesKey = "edgeportal.pairedDevices"

    var pairedDevices: [PairedDeviceRecord] = []
    var activePairingSecret: String = ""
    var activePairingPin6: String = ""
    var pairingSecretExpiresAt: Date = .distantPast
    var pendingApproval: PendingDeviceApproval?
    var pendingTrustIntros: [PendingTrustIntroRequest] = []
    var failedPinAttempts: Int = 0
    var pinLockedUntil: Date = .distantPast
    var showAPKQR: Bool = false
    var showWindowsQR: Bool = false

    private var approvalContinuation: CheckedContinuation<Bool, Never>?
    private let defaults = UserDefaults.standard

    init() {
        loadDevices()
        rotatePairingSecret()
    }

    func rotatePairingSecret() {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        activePairingSecret = bytes.map { String(format: "%02x", $0) }.joined()

        var pinBytes = [UInt8](repeating: 0, count: 4)
        _ = SecRandomCopyBytes(kSecRandomDefault, pinBytes.count, &pinBytes)
        let num = (UInt32(pinBytes[0]) << 24 | UInt32(pinBytes[1]) << 16 | UInt32(pinBytes[2]) << 8 | UInt32(pinBytes[3])) % 1_000_000
        activePairingPin6 = String(format: "%06u", num)
        pairingSecretExpiresAt = Date().addingTimeInterval(600)
        failedPinAttempts = 0
        pinLockedUntil = .distantPast
    }

    func authenticateToken(_ presentedToken: String) -> PairedDeviceRecord? {
        let hash = Self.sha256Hex(presentedToken)
        guard let idx = pairedDevices.firstIndex(where: { $0.tokenHashHex == hash }) else {
            return nil
        }
        pairedDevices[idx].lastSeenAt = Date()
        saveDevices()
        return pairedDevices[idx]
    }

    func device(byId deviceId: String) -> PairedDeviceRecord? {
        pairedDevices.first { $0.id == deviceId }
    }

    func isValidPairingSecret(_ secret: String) -> Bool {
        guard Date() >= pinLockedUntil,
              !activePairingSecret.isEmpty,
              Date() <= pairingSecretExpiresAt else {
            return false
        }
        let ok = constantTimeEqual(secret, activePairingSecret) || constantTimeEqual(secret, activePairingPin6)
        if !ok {
            failedPinAttempts += 1
            if failedPinAttempts >= 5 {
                pinLockedUntil = Date().addingTimeInterval(60)
            }
        } else {
            failedPinAttempts = 0
        }
        return ok
    }

    /// Prompts the Mac user once to approve a new device pairing via QR secret or 6-digit PIN + SAS check.
    func requestDeviceApproval(
        deviceName: String,
        remoteAddress: String,
        preferredDeviceId: String? = nil,
        platform: PortalPlatform = .android,
        ed25519Pub: String? = nil,
        x25519Pub: String? = nil,
        tlsFingerprint: String? = nil,
        sasDigits: String? = nil
    ) async -> (record: PairedDeviceRecord, plainToken: String)? {
        if let existingContinuation = approvalContinuation {
            approvalContinuation = nil
            existingContinuation.resume(returning: false)
        }

        let request = PendingDeviceApproval(
            id: preferredDeviceId ?? UUID().uuidString,
            deviceName: deviceName,
            remoteAddress: remoteAddress,
            sasDigits: sasDigits
        )
        pendingApproval = request

        let approved = await withCheckedContinuation { continuation in
            self.approvalContinuation = continuation
        }
        pendingApproval = nil

        guard approved else { return nil }
        rotatePairingSecret()
        return issueDeviceToken(
            for: deviceName,
            preferredId: preferredDeviceId,
            platform: platform,
            ed25519Pub: ed25519Pub,
            x25519Pub: x25519Pub,
            tlsFingerprint: tlsFingerprint
        )
    }

    func issueDeviceToken(
        for deviceName: String,
        preferredId: String? = nil,
        platform: PortalPlatform = .android,
        ed25519Pub: String? = nil,
        x25519Pub: String? = nil,
        tlsFingerprint: String? = nil
    ) -> (record: PairedDeviceRecord, plainToken: String) {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let plainToken = bytes.map { String(format: "%02x", $0) }.joined()
        let id = preferredId?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? UUID().uuidString
        let existingArrangement = pairedDevices.first {
            $0.id == id ||
            (ed25519Pub?.isEmpty == false && $0.ed25519Pub == ed25519Pub) ||
            ($0.name == deviceName && $0.effectivePlatform == platform && ($0.ed25519Pub?.isEmpty != false || ed25519Pub?.isEmpty != false))
        }?.arrangement
        let slotCount = pairedDevices.filter { $0.effectiveArrangement.edge == .left }.count

        let record = PairedDeviceRecord(
            id: id,
            name: deviceName,
            tokenHashHex: Self.sha256Hex(plainToken),
            pairedAt: Date(),
            lastSeenAt: Date(),
            platform: platform,
            ed25519Pub: ed25519Pub,
            x25519Pub: x25519Pub,
            tlsFingerprint: tlsFingerprint,
            autoAccept: true,
            arrangement: existingArrangement ?? PortalPeerArrangement(edge: .left, slotOrder: slotCount),
            logicalClock: 1
        )
        pairedDevices.removeAll { existing in
            existing.id == id ||
            (ed25519Pub?.isEmpty == false && existing.ed25519Pub == ed25519Pub) ||
            (existing.name == deviceName && existing.effectivePlatform == platform && (existing.ed25519Pub?.isEmpty != false || ed25519Pub?.isEmpty != false))
        }
        pairedDevices.append(record)
        saveDevices()
        return (record, plainToken)
    }

    func addDirectTrustedPeer(
        deviceId: String,
        name: String,
        platform: PortalPlatform,
        ed25519Pub: String,
        x25519Pub: String,
        tlsFingerprint: String?
    ) -> String {
        issueDeviceToken(
            for: name,
            preferredId: deviceId,
            platform: platform,
            ed25519Pub: ed25519Pub,
            x25519Pub: x25519Pub,
            tlsFingerprint: tlsFingerprint
        ).plainToken
    }

    func enqueueTrustIntro(_ intro: PortalTrustIntroPayload, sasDigits: String) {
        guard device(byId: intro.candidateId) == nil,
              !pendingTrustIntros.contains(where: { $0.id == intro.candidateId }) else {
            return
        }
        pendingTrustIntros.append(PendingTrustIntroRequest(id: intro.candidateId, payload: intro, sasDigits: sasDigits))
    }

    func resolveTrustIntro(candidateId: String, accepted: Bool) -> PendingTrustIntroRequest? {
        guard let idx = pendingTrustIntros.firstIndex(where: { $0.id == candidateId }) else { return nil }
        let req = pendingTrustIntros.remove(at: idx)
        if accepted {
            _ = addDirectTrustedPeer(
                deviceId: req.payload.candidateId,
                name: req.payload.candidateName,
                platform: req.payload.candidatePlatform,
                ed25519Pub: req.payload.candidateEd25519Pub,
                x25519Pub: req.payload.candidateX25519Pub,
                tlsFingerprint: req.payload.candidateTlsFingerprint
            )
        }
        return req
    }

    func resolvePendingApproval(approved: Bool) {
        let continuation = approvalContinuation
        approvalContinuation = nil
        pendingApproval = nil
        continuation?.resume(returning: approved)
    }

    func renameDevice(id: String, newName: String) {
        let cleaned = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, let idx = pairedDevices.firstIndex(where: { $0.id == id }) else { return }
        pairedDevices[idx].name = String(cleaned.prefix(48))
        pairedDevices[idx].logicalClock = (pairedDevices[idx].logicalClock ?? 0) + 1
        saveDevices()
    }

    func setAutoAccept(id: String, autoAccept: Bool) {
        guard let idx = pairedDevices.firstIndex(where: { $0.id == id }) else { return }
        pairedDevices[idx].autoAccept = autoAccept
        saveDevices()
    }

    func setArrangement(id: String, edge: PortalEdge, slotOrder: Int? = nil) {
        guard let idx = pairedDevices.firstIndex(where: { $0.id == id }) else { return }
        let order = slotOrder ?? pairedDevices.filter { $0.id != id && $0.effectiveArrangement.edge == edge }.count
        pairedDevices[idx].arrangement = PortalPeerArrangement(edge: edge, slotOrder: order)
        saveDevices()
    }

    func updatePeerMetadata(
        id: String,
        platform: PortalPlatform? = nil,
        ed25519Pub: String? = nil,
        x25519Pub: String? = nil
    ) {
        guard let idx = pairedDevices.firstIndex(where: { $0.id == id }) else { return }
        if let platform { pairedDevices[idx].platform = platform }
        if let ed25519Pub, !ed25519Pub.isEmpty { pairedDevices[idx].ed25519Pub = ed25519Pub }
        if let x25519Pub, !x25519Pub.isEmpty { pairedDevices[idx].x25519Pub = x25519Pub }
        pairedDevices[idx].lastSeenAt = Date()
        saveDevices()
    }

    func revokeDevice(id: String) {
        pairedDevices.removeAll { $0.id == id }
        saveDevices()
    }

    private func loadDevices() {
        if let data = defaults.data(forKey: Self.devicesKey),
           let decoded = try? JSONDecoder().decode([PairedDeviceRecord].self, from: data),
           !decoded.isEmpty {
            let deduped = Self.deduplicateDevices(decoded)
            pairedDevices = deduped
            if deduped.count != decoded.count {
                saveDevices()
            }
            return
        }
        // Migrate paired devices from legacy EdgeBar bundle identifier when SendWave store is empty.
        if Bundle.main.bundleIdentifier != "local.edgebar.app",
           let legacy = UserDefaults(suiteName: "local.edgebar.app"),
           let legacyData = legacy.data(forKey: Self.devicesKey),
           let decoded = try? JSONDecoder().decode([PairedDeviceRecord].self, from: legacyData),
           !decoded.isEmpty {
            pairedDevices = Self.deduplicateDevices(decoded)
            saveDevices()
            return
        }
        pairedDevices = []
    }

    /// Collapses duplicate device records created by repeated QR re-pairings while keeping the latest entry.
    private static func deduplicateDevices(_ devices: [PairedDeviceRecord]) -> [PairedDeviceRecord] {
        let sorted = devices.sorted {
            max($0.lastSeenAt, $0.pairedAt) > max($1.lastSeenAt, $1.pairedAt)
        }
        var kept: [PairedDeviceRecord] = []
        for dev in sorted {
            let isDuplicate = kept.contains { existing in
                if existing.id == dev.id { return true }
                if let eKey = existing.ed25519Pub, let dKey = dev.ed25519Pub, !eKey.isEmpty, !dKey.isEmpty {
                    return eKey == dKey
                }
                return existing.name == dev.name &&
                    existing.effectivePlatform == dev.effectivePlatform &&
                    ((existing.ed25519Pub?.isEmpty != false) || (dev.ed25519Pub?.isEmpty != false))
            }
            if !isDuplicate {
                kept.append(dev)
            }
        }
        return kept
    }

    private func saveDevices() {
        if let data = try? JSONEncoder().encode(pairedDevices) {
            defaults.set(data, forKey: Self.devicesKey)
        }
    }

    private func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let lhs = Array(a.utf8)
        let rhs = Array(b.utf8)
        guard lhs.count == rhs.count else { return false }
        var diff: UInt8 = 0
        for (x, y) in zip(lhs, rhs) {
            diff |= (x ^ y)
        }
        return diff == 0
    }

    private static func sha256Hex(_ input: String) -> String {
        SHA256.hash(data: Data(input.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
