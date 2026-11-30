import Foundation

public enum PortalEdge: String, CaseIterable, Codable, Identifiable, Sendable {
    case left
    case right
    case top

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .left: "Left Edge"
        case .right: "Right Edge"
        case .top: "Top Edge"
        }
    }

    public var shortTitle: String {
        switch self {
        case .left: "Left"
        case .right: "Right"
        case .top: "Top"
        }
    }
}

public enum PortalProtocolVersion {
    public static let minSupported = 1
    public static let current = 2
}

public enum PortalProtocolError: Error, Equatable, Sendable {
    case invalidEncoding
    case missingType
    case unsupportedVersion(Int)
    case missingField(String)
}

public struct PortalHelloPayload: Equatable, Codable, Sendable {
    public let deviceName: String
    public let token: String
    public let deviceId: String?
    public let platform: PortalPlatform?
    public let ed25519Pub: String?
    public let caps: PortalDeviceCapabilities?
    public let protocolVersion: Int?
    public let authSig: String?
    /// Optional app version reporting. Older peers omit these fields; Codable ignores them.
    public let appVersion: String?
    public let versionCode: Int?

    public init(
        deviceName: String,
        token: String,
        deviceId: String? = nil,
        platform: PortalPlatform? = nil,
        ed25519Pub: String? = nil,
        caps: PortalDeviceCapabilities? = nil,
        protocolVersion: Int? = nil,
        authSig: String? = nil,
        appVersion: String? = nil,
        versionCode: Int? = nil
    ) {
        self.deviceName = deviceName
        self.token = token
        self.deviceId = deviceId
        self.platform = platform
        self.ed25519Pub = ed25519Pub
        self.caps = caps
        self.protocolVersion = protocolVersion
        self.authSig = authSig
        self.appVersion = appVersion
        self.versionCode = versionCode
    }
}

public struct PortalDragStartPayload: Equatable, Codable, Sendable {
    public let id: String
    public let name: String
    public let size: Int64
    public let mime: String
    /// Base64-encoded small preview image (or nil if generic file icon should be used).
    public let thumbnail: String?

    public init(id: String, name: String, size: Int64, mime: String, thumbnail: String? = nil) {
        self.id = id
        self.name = name
        self.size = size
        self.mime = mime
        self.thumbnail = thumbnail
    }
}

public struct PortalOpenPayload: Equatable, Codable, Sendable {
    public let id: String
    public let side: PortalEdge
    public let y: Double
    public let targetId: String?
    public let phaseSeed: Double?
    public let mode: PortalAnimationMode?
    public let fileCount: Int?

    public init(
        id: String,
        side: PortalEdge,
        y: Double,
        targetId: String? = nil,
        phaseSeed: Double? = nil,
        mode: PortalAnimationMode? = nil,
        fileCount: Int? = nil
    ) {
        self.id = id
        self.side = side
        self.y = y
        self.targetId = targetId
        self.phaseSeed = phaseSeed
        self.mode = mode
        self.fileCount = fileCount
    }
}

public struct PortalDragMovePayload: Equatable, Codable, Sendable {
    public let id: String
    public let progress: Double
    public let y: Double

    public init(id: String, progress: Double, y: Double) {
        self.id = id
        self.progress = progress
        self.y = y
    }
}

public struct PortalIDPayload: Equatable, Codable, Sendable {
    public let id: String

    public init(id: String) {
        self.id = id
    }
}

public struct PortalTransferProgressPayload: Equatable, Codable, Sendable {
    public let id: String
    public let percent: Int
    public let deviceId: String?
    public let bytesPerSec: Int64?
    public let fileId: String?

    public init(
        id: String,
        percent: Int,
        deviceId: String? = nil,
        bytesPerSec: Int64? = nil,
        fileId: String? = nil
    ) {
        self.id = id
        self.percent = percent
        self.deviceId = deviceId
        self.bytesPerSec = bytesPerSec
        self.fileId = fileId
    }
}

public struct PortalTransferDonePayload: Equatable, Codable, Sendable {
    public let id: String
    public let path: String
    public let deviceId: String?
    public let sha256: String?
    public let fileId: String?

    public init(
        id: String,
        path: String,
        deviceId: String? = nil,
        sha256: String? = nil,
        fileId: String? = nil
    ) {
        self.id = id
        self.path = path
        self.deviceId = deviceId
        self.sha256 = sha256
        self.fileId = fileId
    }
}

public struct PortalPeerSummary: Equatable, Codable, Sendable, Identifiable {
    public var id: String { deviceId }
    public let deviceId: String
    public var name: String
    public let platform: PortalPlatform
    public var status: PortalPeerStatus
    public var caps: PortalDeviceCapabilities?
    public var edgePlacement: PortalPeerArrangement?
    public var batteryPct: Int?
    public var logicalClock: UInt64

    public init(
        deviceId: String,
        name: String,
        platform: PortalPlatform,
        status: PortalPeerStatus,
        caps: PortalDeviceCapabilities? = nil,
        edgePlacement: PortalPeerArrangement? = nil,
        batteryPct: Int? = nil,
        logicalClock: UInt64 = 0
    ) {
        self.deviceId = deviceId
        self.name = name
        self.platform = platform
        self.status = status
        self.caps = caps
        self.edgePlacement = edgePlacement
        self.batteryPct = batteryPct
        self.logicalClock = logicalClock
    }
}

public struct PortalPeersSnapshotPayload: Equatable, Codable, Sendable {
    public let senderId: String
    public let peers: [PortalPeerSummary]

    public init(senderId: String, peers: [PortalPeerSummary]) {
        self.senderId = senderId
        self.peers = peers
    }
}

public struct PortalPeerUpdatePayload: Equatable, Codable, Sendable {
    public let deviceId: String
    public let status: PortalPeerStatus
    public let logicalClock: UInt64
    public let name: String?
    public let platform: PortalPlatform?
    public let caps: PortalDeviceCapabilities?
    public let edgePlacement: PortalPeerArrangement?
    public let batteryPct: Int?

    public init(
        deviceId: String,
        status: PortalPeerStatus,
        logicalClock: UInt64,
        name: String? = nil,
        platform: PortalPlatform? = nil,
        caps: PortalDeviceCapabilities? = nil,
        edgePlacement: PortalPeerArrangement? = nil,
        batteryPct: Int? = nil
    ) {
        self.deviceId = deviceId
        self.status = status
        self.logicalClock = logicalClock
        self.name = name
        self.platform = platform
        self.caps = caps
        self.edgePlacement = edgePlacement
        self.batteryPct = batteryPct
    }
}

public struct PortalShareFileMeta: Equatable, Codable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let size: Int64
    public let mime: String
    public let sha256Hint: String?
    public let thumbnail: String?

    public init(
        id: String,
        name: String,
        size: Int64,
        mime: String,
        sha256Hint: String? = nil,
        thumbnail: String? = nil
    ) {
        self.id = id
        self.name = name
        self.size = size
        self.mime = mime
        self.sha256Hint = sha256Hint
        self.thumbnail = thumbnail
    }
}

public struct PortalShareOfferPayload: Equatable, Codable, Sendable {
    public let transferId: String
    public let senderId: String
    public let senderName: String?
    public let targets: [String]
    public let files: [PortalShareFileMeta]
    public let animMode: PortalAnimationMode?
    public let clipboardText: String?

    public init(
        transferId: String,
        senderId: String,
        senderName: String? = nil,
        targets: [String],
        files: [PortalShareFileMeta],
        animMode: PortalAnimationMode? = nil,
        clipboardText: String? = nil
    ) {
        self.transferId = transferId
        self.senderId = senderId
        self.senderName = senderName
        self.targets = targets
        self.files = files
        self.animMode = animMode
        self.clipboardText = clipboardText
    }
}

public struct PortalOfferAcceptPayload: Equatable, Codable, Sendable {
    public let transferId: String
    public let deviceId: String
    public let acceptedFileIds: [String]?
    public let resumeOffsets: [String: Int64]?

    public init(
        transferId: String,
        deviceId: String,
        acceptedFileIds: [String]? = nil,
        resumeOffsets: [String: Int64]? = nil
    ) {
        self.transferId = transferId
        self.deviceId = deviceId
        self.acceptedFileIds = acceptedFileIds
        self.resumeOffsets = resumeOffsets
    }
}

public struct PortalOfferDeclinePayload: Equatable, Codable, Sendable {
    public let transferId: String
    public let deviceId: String
    public let code: String
    public let message: String?

    public init(transferId: String, deviceId: String, code: String = "offer_declined", message: String? = nil) {
        self.transferId = transferId
        self.deviceId = deviceId
        self.code = code
        self.message = message
    }
}

public struct PortalChunkAckPayload: Equatable, Codable, Sendable {
    public let transferId: String
    public let fileId: String
    public let deviceId: String
    public let ackedOffset: Int64
    public let windowBytes: Int64?

    public init(transferId: String, fileId: String, deviceId: String, ackedOffset: Int64, windowBytes: Int64? = nil) {
        self.transferId = transferId
        self.fileId = fileId
        self.deviceId = deviceId
        self.ackedOffset = ackedOffset
        self.windowBytes = windowBytes
    }
}

public struct PortalTransferErrorPayload: Equatable, Codable, Sendable {
    public let transferId: String
    public let deviceId: String
    public let fileId: String?
    public let code: String
    public let message: String?
    public let retryable: Bool?

    public init(
        transferId: String,
        deviceId: String,
        fileId: String? = nil,
        code: String,
        message: String? = nil,
        retryable: Bool? = true
    ) {
        self.transferId = transferId
        self.deviceId = deviceId
        self.fileId = fileId
        self.code = code
        self.message = message
        self.retryable = retryable
    }
}

public struct PortalHistoryEventPayload: Equatable, Codable, Sendable, Identifiable {
    public var id: String { eventId }
    public let eventId: String
    public let deviceId: String
    public let logicalClock: UInt64
    public let wallTimeMs: Int64
    public let transferId: String
    public let senderId: String
    public let senderName: String
    public let targetIds: [String]
    public let fileSummary: String
    public let totalBytes: Int64
    public let fileCount: Int
    public let status: String
    public let direction: String?

    public init(
        eventId: String,
        deviceId: String,
        logicalClock: UInt64,
        wallTimeMs: Int64,
        transferId: String,
        senderId: String,
        senderName: String,
        targetIds: [String],
        fileSummary: String,
        totalBytes: Int64,
        fileCount: Int,
        status: String,
        direction: String? = nil
    ) {
        self.eventId = eventId
        self.deviceId = deviceId
        self.logicalClock = logicalClock
        self.wallTimeMs = wallTimeMs
        self.transferId = transferId
        self.senderId = senderId
        self.senderName = senderName
        self.targetIds = targetIds
        self.fileSummary = fileSummary
        self.totalBytes = totalBytes
        self.fileCount = fileCount
        self.status = status
        self.direction = direction
    }
}

public struct PortalSettingsSyncPayload: Equatable, Codable, Sendable {
    public let deviceId: String
    public let logicalClock: UInt64
    public let preferredMode: PortalAnimationMode?
    public let maxFileBytes: Int64?
    public let arrangement: [String: PortalPeerArrangement]?
    public let clipboardEnabled: Bool?

    public init(
        deviceId: String,
        logicalClock: UInt64,
        preferredMode: PortalAnimationMode? = nil,
        maxFileBytes: Int64? = nil,
        arrangement: [String: PortalPeerArrangement]? = nil,
        clipboardEnabled: Bool? = nil
    ) {
        self.deviceId = deviceId
        self.logicalClock = logicalClock
        self.preferredMode = preferredMode
        self.maxFileBytes = maxFileBytes
        self.arrangement = arrangement
        self.clipboardEnabled = clipboardEnabled
    }
}

public struct PortalTrustIntroPayload: Equatable, Codable, Sendable {
    public let candidateId: String
    public let candidateName: String
    public let candidatePlatform: PortalPlatform
    public let candidateEd25519Pub: String
    public let candidateX25519Pub: String
    public let candidateTlsFingerprint: String?
    public let introducedBy: String
    public let introducedByName: String

    public init(
        candidateId: String,
        candidateName: String,
        candidatePlatform: PortalPlatform,
        candidateEd25519Pub: String,
        candidateX25519Pub: String,
        candidateTlsFingerprint: String? = nil,
        introducedBy: String,
        introducedByName: String
    ) {
        self.candidateId = candidateId
        self.candidateName = candidateName
        self.candidatePlatform = candidatePlatform
        self.candidateEd25519Pub = candidateEd25519Pub
        self.candidateX25519Pub = candidateX25519Pub
        self.candidateTlsFingerprint = candidateTlsFingerprint
        self.introducedBy = introducedBy
        self.introducedByName = introducedByName
    }
}

public struct PortalPairRequestPayload: Equatable, Codable, Sendable {
    public let deviceId: String
    public let name: String
    public let platform: PortalPlatform
    public let ed25519Pub: String
    public let x25519Pub: String
    public let code: String
    public let signature: String

    public init(
        deviceId: String,
        name: String,
        platform: PortalPlatform,
        ed25519Pub: String,
        x25519Pub: String,
        code: String,
        signature: String
    ) {
        self.deviceId = deviceId
        self.name = name
        self.platform = platform
        self.ed25519Pub = ed25519Pub
        self.x25519Pub = x25519Pub
        self.code = code
        self.signature = signature
    }
}

public struct PortalPairConfirmPayload: Equatable, Codable, Sendable {
    public let deviceId: String
    public let sasDigits: String
    public let accepted: Bool

    public init(deviceId: String, sasDigits: String, accepted: Bool) {
        self.deviceId = deviceId
        self.sasDigits = sasDigits
        self.accepted = accepted
    }
}

public struct PortalPeerRevokedPayload: Equatable, Codable, Sendable {
    public let deviceId: String
    public let reason: String?

    public init(deviceId: String, reason: String? = nil) {
        self.deviceId = deviceId
        self.reason = reason
    }
}

/// Metadata for the APK currently hosted by the Mac. The phone compares this
/// with its installed build to decide whether to offer an in-app update.
public struct PortalAPKInfoPayload: Equatable, Codable, Sendable {
    public let versionCode: Int
    public let versionName: String
    public let sizeBytes: Int64
    public let sha256: String
    /// Same value as versionName, spelled as the protocol field requested by clients.
    public let appVersion: String?
    /// Plain HTTP download page URL for browsers and QR scans.
    public let downloadURL: String?

    public init(
        versionCode: Int,
        versionName: String,
        sizeBytes: Int64,
        sha256: String,
        appVersion: String? = nil,
        downloadURL: String? = nil
    ) {
        self.versionCode = versionCode
        self.versionName = versionName
        self.sizeBytes = sizeBytes
        self.sha256 = sha256
        self.appVersion = appVersion
        self.downloadURL = downloadURL
    }

    private enum CodingKeys: String, CodingKey {
        case versionCode, versionName, sizeBytes, sha256, appVersion
        case downloadURL = "downloadUrl"
    }
}

public struct PortalHelloAckPayload: Equatable, Codable, Sendable {
    public let accepted: Bool
    public let deviceId: String
    public let deviceToken: String?
    public let httpPort: Int
    public let reason: String?
    public let apk: PortalAPKInfoPayload?

    public init(
        accepted: Bool,
        deviceId: String,
        deviceToken: String? = nil,
        httpPort: Int,
        reason: String? = nil,
        apk: PortalAPKInfoPayload? = nil
    ) {
        self.accepted = accepted
        self.deviceId = deviceId
        self.deviceToken = deviceToken
        self.httpPort = httpPort
        self.reason = reason
        self.apk = apk
    }
}

public struct PortalErrorPayload: Equatable, Codable, Sendable {
    public let id: String?
    public let code: String
    public let message: String

    public init(id: String? = nil, code: String, message: String) {
        self.id = id
        self.code = code
        self.message = message
    }
}

public enum PortalMessage: Equatable, Sendable {
    case hello(PortalHelloPayload)
    case helloAck(PortalHelloAckPayload)
    case dragStart(PortalDragStartPayload)
    case portalOpen(PortalOpenPayload)
    case dragMove(PortalDragMovePayload)
    case dragCancel(PortalIDPayload)
    case portalClose(PortalIDPayload)
    case dragDrop(PortalIDPayload)
    case transferProgress(PortalTransferProgressPayload)
    case transferDone(PortalTransferDonePayload)
    case apkUpdate(PortalAPKInfoPayload)
    case animSync(PortalSyncSnapshot)
    case peersSnapshot(PortalPeersSnapshotPayload)
    case peerUpdate(PortalPeerUpdatePayload)
    case shareOffer(PortalShareOfferPayload)
    case offerAccept(PortalOfferAcceptPayload)
    case offerDecline(PortalOfferDeclinePayload)
    case chunkAck(PortalChunkAckPayload)
    case transferError(PortalTransferErrorPayload)
    case historyEvent(PortalHistoryEventPayload)
    case settingsSync(PortalSettingsSyncPayload)
    case trustIntro(PortalTrustIntroPayload)
    case pairRequest(PortalPairRequestPayload)
    case pairConfirm(PortalPairConfirmPayload)
    case peerRevoked(PortalPeerRevokedPayload)
    case error(PortalErrorPayload)
    case unknown(type: String, version: Int)
}

public enum PortalCodec {
    private struct WireEnvelopeHeader: Decodable {
        let v: Int?
        let version: Int?
        let type: String?
    }

    private struct EncodedEnvelope<Payload: Encodable>: Encodable {
        let v: Int
        let type: String
        let payload: Payload
    }

    // Also supports flat JSON keys for ergonomics across Swift/Kotlin clients while ignoring unknown fields.
    private enum CodingKeys: String, CodingKey {
        case v, version, type, payload
    }

    public static func encode(_ message: PortalMessage, version: Int = PortalProtocolVersion.current) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]

        let dict = try encodeToDictionary(message, version: version)
        return try JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys])
    }

    public static func decode(from data: Data) throws -> PortalMessage {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw PortalProtocolError.invalidEncoding
        }

        let version = (json["v"] as? Int) ?? (json["version"] as? Int) ?? PortalProtocolVersion.current
        guard version >= 1 && version <= PortalProtocolVersion.current else {
            throw PortalProtocolError.unsupportedVersion(version)
        }

        guard let type = json["type"] as? String, !type.isEmpty else {
            throw PortalProtocolError.missingType
        }

        // Allow either flat JSON `{v, type, id, ...}` or `{v, type, payload: {...}}`.
        let payloadObject = (json["payload"] as? [String: Any]) ?? json
        let payloadData = try JSONSerialization.data(withJSONObject: payloadObject)
        let decoder = JSONDecoder()

        switch type {
        case "hello":
            return .hello(try decodeStrict(PortalHelloPayload.self, from: payloadData, decoder: decoder))
        case "hello_ack":
            return .helloAck(try decodeStrict(PortalHelloAckPayload.self, from: payloadData, decoder: decoder))
        case "drag_start":
            return .dragStart(try decodeStrict(PortalDragStartPayload.self, from: payloadData, decoder: decoder))
        case "portal_open":
            return .portalOpen(try decodeStrict(PortalOpenPayload.self, from: payloadData, decoder: decoder))
        case "drag_move":
            return .dragMove(try decodeStrict(PortalDragMovePayload.self, from: payloadData, decoder: decoder))
        case "drag_cancel":
            return .dragCancel(try decodeStrict(PortalIDPayload.self, from: payloadData, decoder: decoder))
        case "portal_close":
            return .portalClose(try decodeStrict(PortalIDPayload.self, from: payloadData, decoder: decoder))
        case "drag_drop":
            return .dragDrop(try decodeStrict(PortalIDPayload.self, from: payloadData, decoder: decoder))
        case "transfer_progress":
            return .transferProgress(try decodeStrict(PortalTransferProgressPayload.self, from: payloadData, decoder: decoder))
        case "transfer_done":
            return .transferDone(try decodeStrict(PortalTransferDonePayload.self, from: payloadData, decoder: decoder))
        case "apk_update":
            return .apkUpdate(try decodeStrict(PortalAPKInfoPayload.self, from: payloadData, decoder: decoder))
        case "anim_sync":
            return .animSync(try decodeStrict(PortalSyncSnapshot.self, from: payloadData, decoder: decoder))
        case "peers_snapshot":
            return .peersSnapshot(try decodeStrict(PortalPeersSnapshotPayload.self, from: payloadData, decoder: decoder))
        case "peer_update":
            return .peerUpdate(try decodeStrict(PortalPeerUpdatePayload.self, from: payloadData, decoder: decoder))
        case "share_offer":
            return .shareOffer(try decodeStrict(PortalShareOfferPayload.self, from: payloadData, decoder: decoder))
        case "offer_accept":
            return .offerAccept(try decodeStrict(PortalOfferAcceptPayload.self, from: payloadData, decoder: decoder))
        case "offer_decline":
            return .offerDecline(try decodeStrict(PortalOfferDeclinePayload.self, from: payloadData, decoder: decoder))
        case "chunk_ack":
            return .chunkAck(try decodeStrict(PortalChunkAckPayload.self, from: payloadData, decoder: decoder))
        case "transfer_error":
            return .transferError(try decodeStrict(PortalTransferErrorPayload.self, from: payloadData, decoder: decoder))
        case "history_event":
            return .historyEvent(try decodeStrict(PortalHistoryEventPayload.self, from: payloadData, decoder: decoder))
        case "settings_sync":
            return .settingsSync(try decodeStrict(PortalSettingsSyncPayload.self, from: payloadData, decoder: decoder))
        case "trust_intro":
            return .trustIntro(try decodeStrict(PortalTrustIntroPayload.self, from: payloadData, decoder: decoder))
        case "pair_request":
            return .pairRequest(try decodeStrict(PortalPairRequestPayload.self, from: payloadData, decoder: decoder))
        case "pair_confirm":
            return .pairConfirm(try decodeStrict(PortalPairConfirmPayload.self, from: payloadData, decoder: decoder))
        case "peer_revoked":
            return .peerRevoked(try decodeStrict(PortalPeerRevokedPayload.self, from: payloadData, decoder: decoder))
        case "error":
            return .error(try decodeStrict(PortalErrorPayload.self, from: payloadData, decoder: decoder))
        default:
            return .unknown(type: type, version: version)
        }
    }

    private static func decodeStrict<T: Decodable>(_ type: T.Type, from data: Data, decoder: JSONDecoder) throws -> T {
        do {
            return try decoder.decode(T.self, from: data)
        } catch DecodingError.keyNotFound(let key, _) {
            throw PortalProtocolError.missingField(key.stringValue)
        }
    }

    private static func encodeToDictionary(_ message: PortalMessage, version: Int) throws -> [String: Any] {
        switch message {
        case .hello(let p):
            var dict: [String: Any] = ["v": version, "type": "hello", "deviceName": p.deviceName, "token": p.token]
            if let deviceId = p.deviceId { dict["deviceId"] = deviceId }
            if let platform = p.platform { dict["platform"] = platform.rawValue }
            if let ed25519Pub = p.ed25519Pub { dict["ed25519Pub"] = ed25519Pub }
            if let caps = p.caps { dict["caps"] = encodeCodableDict(caps) }
            if let pv = p.protocolVersion { dict["protocol"] = pv }
            if let sig = p.authSig { dict["authSig"] = sig }
            if let appVersion = p.appVersion { dict["appVersion"] = appVersion }
            if let versionCode = p.versionCode { dict["versionCode"] = versionCode }
            return dict
        case .helloAck(let p):
            var dict: [String: Any] = [
                "v": version,
                "type": "hello_ack",
                "accepted": p.accepted,
                "deviceId": p.deviceId,
                "httpPort": p.httpPort
            ]
            if let token = p.deviceToken { dict["deviceToken"] = token }
            if let reason = p.reason { dict["reason"] = reason }
            if let apk = p.apk {
                var apkDict: [String: Any] = [
                    "versionCode": apk.versionCode,
                    "versionName": apk.versionName,
                    "sizeBytes": apk.sizeBytes,
                    "sha256": apk.sha256,
                    "appVersion": apk.appVersion ?? apk.versionName
                ]
                if let downloadURL = apk.downloadURL { apkDict["downloadUrl"] = downloadURL }
                dict["apk"] = apkDict
            }
            return dict
        case .dragStart(let p):
            var dict: [String: Any] = [
                "v": version,
                "type": "drag_start",
                "id": p.id,
                "name": p.name,
                "size": p.size,
                "mime": p.mime
            ]
            if let thumb = p.thumbnail { dict["thumbnail"] = thumb }
            return dict
        case .portalOpen(let p):
            var dict: [String: Any] = ["v": version, "type": "portal_open", "id": p.id, "side": p.side.rawValue, "y": p.y]
            if let targetId = p.targetId { dict["targetId"] = targetId }
            if let seed = p.phaseSeed { dict["phaseSeed"] = seed }
            if let mode = p.mode { dict["mode"] = mode.rawValue }
            if let count = p.fileCount { dict["fileCount"] = count }
            return dict
        case .dragMove(let p):
            return ["v": version, "type": "drag_move", "id": p.id, "progress": p.progress, "y": p.y]
        case .dragCancel(let p):
            return ["v": version, "type": "drag_cancel", "id": p.id]
        case .portalClose(let p):
            return ["v": version, "type": "portal_close", "id": p.id]
        case .dragDrop(let p):
            return ["v": version, "type": "drag_drop", "id": p.id]
        case .transferProgress(let p):
            var dict: [String: Any] = ["v": version, "type": "transfer_progress", "id": p.id, "percent": p.percent]
            if let dev = p.deviceId { dict["deviceId"] = dev }
            if let bps = p.bytesPerSec { dict["bytesPerSec"] = bps }
            if let fid = p.fileId { dict["fileId"] = fid }
            return dict
        case .transferDone(let p):
            var dict: [String: Any] = ["v": version, "type": "transfer_done", "id": p.id, "path": p.path]
            if let dev = p.deviceId { dict["deviceId"] = dev }
            if let sha = p.sha256 { dict["sha256"] = sha }
            if let fid = p.fileId { dict["fileId"] = fid }
            return dict
        case .peersSnapshot(let p):
            return encodeMessageDict(type: "peers_snapshot", version: version, payload: p)
        case .peerUpdate(let p):
            return encodeMessageDict(type: "peer_update", version: version, payload: p)
        case .shareOffer(let p):
            return encodeMessageDict(type: "share_offer", version: version, payload: p)
        case .offerAccept(let p):
            return encodeMessageDict(type: "offer_accept", version: version, payload: p)
        case .offerDecline(let p):
            return encodeMessageDict(type: "offer_decline", version: version, payload: p)
        case .chunkAck(let p):
            return encodeMessageDict(type: "chunk_ack", version: version, payload: p)
        case .transferError(let p):
            return encodeMessageDict(type: "transfer_error", version: version, payload: p)
        case .historyEvent(let p):
            return encodeMessageDict(type: "history_event", version: version, payload: p)
        case .settingsSync(let p):
            return encodeMessageDict(type: "settings_sync", version: version, payload: p)
        case .trustIntro(let p):
            return encodeMessageDict(type: "trust_intro", version: version, payload: p)
        case .pairRequest(let p):
            return encodeMessageDict(type: "pair_request", version: version, payload: p)
        case .pairConfirm(let p):
            return encodeMessageDict(type: "pair_confirm", version: version, payload: p)
        case .peerRevoked(let p):
            return encodeMessageDict(type: "peer_revoked", version: version, payload: p)
        case .apkUpdate(let p):
            var dict: [String: Any] = [
                "v": version,
                "type": "apk_update",
                "versionCode": p.versionCode,
                "versionName": p.versionName,
                "appVersion": p.appVersion ?? p.versionName,
                "sizeBytes": p.sizeBytes,
                "sha256": p.sha256
            ]
            if let downloadURL = p.downloadURL { dict["downloadUrl"] = downloadURL }
            return dict
        case .animSync(let p):
            var dict: [String: Any] = [
                "v": version,
                "type": "anim_sync",
                "state": p.state.rawValue,
                "progress": p.progress,
                "y": p.y,
                "gradientPhaseSeed": p.gradientPhaseSeed
            ]
            if let mode = p.mode { dict["mode"] = mode.rawValue }
            if let deviceId = p.deviceId { dict["deviceId"] = deviceId }
            if let fileCount = p.fileCount { dict["fileCount"] = fileCount }
            return dict
        case .error(let p):
            var dict: [String: Any] = ["v": version, "type": "error", "code": p.code, "message": p.message]
            if let id = p.id { dict["id"] = id }
            return dict
        case .unknown(let type, let v):
            return ["v": v, "type": type]
        }
    }

    private static func encodeCodableDict<T: Encodable>(_ value: T) -> [String: Any] {
        guard let data = try? JSONEncoder().encode(value),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        return dict
    }

    private static func encodeMessageDict<T: Encodable>(type: String, version: Int, payload: T) -> [String: Any] {
        var dict = encodeCodableDict(payload)
        dict["v"] = version
        dict["type"] = type
        return dict
    }
}

public enum PortalFileSecurity {
    public static let defaultMaxFileBytes: Int64 = 512 * 1024 * 1024 // 512 MB

    /// Strips traversal segments, directory separators, control characters, and leading dots.
    public static func sanitizeFileName(_ rawName: String) -> String {
        let normalizedSeparators = rawName.replacingOccurrences(of: "\\", with: "/")
        let lastComponent = normalizedSeparators
            .split(separator: "/", omittingEmptySubsequences: true)
            .last
            .map(String.init) ?? ""

        let strippedControls = String(
            lastComponent.unicodeScalars.filter { scalar in
                !CharacterSet.controlCharacters.contains(scalar) && scalar != ":"
            }
        )
        .trimmingCharacters(in: .whitespacesAndNewlines)

        var cleaned = strippedControls
        while cleaned.hasPrefix(".") {
            cleaned.removeFirst()
        }

        if cleaned.isEmpty || cleaned == "." || cleaned == ".." {
            return "portal_file"
        }

        // Clamp filename length to 180 UTF-16 units while preserving extension.
        if cleaned.count > 180 {
            let ns = cleaned as NSString
            let ext = ns.pathExtension
            let stem = ns.deletingPathExtension
            if !ext.isEmpty && ext.count < 24 {
                let maxStem = max(1, 180 - ext.count - 1)
                return "\(String(stem.prefix(maxStem))).\(ext)"
            }
            return String(cleaned.prefix(180))
        }
        return cleaned
    }

    public static func isAllowedFileSize(_ size: Int64, maxBytes: Int64 = defaultMaxFileBytes) -> Bool {
        size >= 0 && size <= maxBytes
    }

    public static func uniqueDestinationURL(
        in directory: URL,
        sanitizedName: String,
        fileExists: (URL) -> Bool
    ) -> URL {
        let baseURL = directory.appendingPathComponent(sanitizedName, isDirectory: false)
        if !fileExists(baseURL) {
            return baseURL
        }

        let nsName = sanitizedName as NSString
        let ext = nsName.pathExtension
        let stem = nsName.deletingPathExtension

        var counter = 2
        while counter < 10_000 {
            let candidateName = ext.isEmpty ? "\(stem) (\(counter))" : "\(stem) (\(counter)).\(ext)"
            let candidateURL = directory.appendingPathComponent(candidateName, isDirectory: false)
            if !fileExists(candidateURL) {
                return candidateURL
            }
            counter += 1
        }
        return directory.appendingPathComponent("\(UUID().uuidString)-\(sanitizedName)", isDirectory: false)
    }
}

