import AppKit
import CryptoKit
import EdgeBarCore
import Foundation
import Network
import Observation
import UserNotifications

struct MacMeshIdentity: Codable, Sendable {
    let deviceId: String
    var name: String
    let ed25519PrivateKeyB64: String
    let ed25519PublicKeyB64: String
    let x25519PrivateKeyB64: String
    let x25519PublicKeyB64: String
}

struct DiscoveredMeshPeer: Equatable, Identifiable, Sendable {
    var id: String { deviceId }
    let deviceId: String
    var name: String
    var platform: PortalPlatform
    var host: String
    var wsPort: UInt16
    var httpPort: UInt16
    var tlsFingerprint: String
    var status: PortalPeerStatus
    var batteryPct: Int?
    var ed25519Pub: String?
    var x25519Pub: String?
    var arrangement: PortalPeerArrangement
    var isTrusted: Bool
    var autoAccept: Bool
}

struct TargetTransferProgress: Equatable, Identifiable, Sendable {
    var id: String { targetId }
    let targetId: String
    let targetName: String
    let platform: PortalPlatform
    var percent: Int
    var bytesPerSec: Int64
    var state: String // "queued_offline" | "offered" | "streaming" | "done" | "failed"
    var error: String?
    var resumeOffset: Int64
    var retryable: Bool
}

struct OutgoingBatchTransfer: Equatable, Identifiable, Sendable {
    let id: String
    let fileURLs: [URL]
    let fileSummary: String
    let totalBytes: Int64
    let createdAt: Date
    var targets: [TargetTransferProgress]

    var overallPercent: Int {
        guard !targets.isEmpty else { return 0 }
        return targets.map(\.percent).reduce(0, +) / targets.count
    }
}

struct PendingIncomingOffer: Equatable, Identifiable, Sendable {
    var id: String { offer.transferId }
    let offer: PortalShareOfferPayload
    let senderName: String
    let receivedAt: Date
    private var responseContinuation: CheckedContinuation<Bool, Never>?

    static func == (lhs: PendingIncomingOffer, rhs: PendingIncomingOffer) -> Bool {
        lhs.id == rhs.id && lhs.receivedAt == rhs.receivedAt
    }
}

struct QueuedOfflineShare: Equatable, Identifiable, Sendable {
    let id: String
    let targetId: String
    let fileURLs: [URL]
    let edge: PortalEdge
    let clipboardText: String?
    let queuedAt: Date
}

@MainActor
@Observable
final class PortalMeshManager {
    private static let identityFileName = "mesh-identity.json"
    private static let historyFileName = "mesh-history.json"

    let localIdentity: MacMeshIdentity
    let pairingStore: PortalPairingStore
    private weak var server: PortalServer?

    var editableDeviceName: String {
        didSet {
            var updated = localIdentity
            updated.name = editableDeviceName
            Self.saveIdentity(updated)
        }
    }

    var discoveredEndpoints: [String: (host: String, wsPort: UInt16, httpPort: UInt16, fp: String, name: String, pf: PortalPlatform)] = [:]
    var onlinePeerIds: Set<String> = []
    var busyPeerIds: Set<String> = []
    var peerBatteryById: [String: Int] = [:]
    var pendingOfferPrompts: [(offer: PortalShareOfferPayload, senderName: String, continuation: CheckedContinuation<Bool, Never>)] = []
    var pendingIncomingOfferUI: PortalShareOfferPayload?

    var activeBatches: [OutgoingBatchTransfer] = []
    var offlineQueue: [QueuedOfflineShare] = []
    var historyEvents: [PortalHistoryEventPayload] = []
    var selectedTargetIds: Set<String> = []
    var queueOfflineWhenUnreachable: Bool = true
    var logicalClock: UInt64 = 1

    private var ledger = PortalHistoryLedger()
    private var browser: NWBrowser?
    private var acceptWaiters: [String: CheckedContinuation<Result<PortalOfferAcceptPayload, Error>, Never>] = [:]
    private let settings: EdgeSettings
    private weak var portalHUD: PortalHUDController?

    init(pairingStore: PortalPairingStore, settings: EdgeSettings, portalHUD: PortalHUDController?) {
        let id = Self.loadOrCreateIdentity()
        self.localIdentity = id
        self.editableDeviceName = id.name
        self.pairingStore = pairingStore
        self.settings = settings
        self.portalHUD = portalHUD
        loadPersistedHistory()
    }

    func attachServer(_ server: PortalServer) {
        self.server = server
        startBonjourBrowser()
    }

    var allMeshPeers: [DiscoveredMeshPeer] {
        var result: [DiscoveredMeshPeer] = []
        for dev in pairingStore.pairedDevices {
            let ep = discoveredEndpoints[dev.id]
            let isOnline = onlinePeerIds.contains(dev.id)
            let status: PortalPeerStatus = busyPeerIds.contains(dev.id)
                ? .busy
                : (isOnline || ep != nil ? .online : .offline)
            result.append(
                DiscoveredMeshPeer(
                    deviceId: dev.id,
                    name: dev.name,
                    platform: dev.effectivePlatform,
                    host: ep?.host ?? "",
                    wsPort: ep?.wsPort ?? 0,
                    httpPort: ep?.httpPort ?? 0,
                    tlsFingerprint: ep?.fp ?? (dev.tlsFingerprint ?? ""),
                    status: status,
                    batteryPct: peerBatteryById[dev.id],
                    ed25519Pub: dev.ed25519Pub,
                    x25519Pub: dev.x25519Pub,
                    arrangement: dev.effectiveArrangement,
                    isTrusted: true,
                    autoAccept: dev.effectiveAutoAccept
                )
            )
        }
        return result
    }

    func arrangedPeers(on edge: PortalEdge) -> [DiscoveredMeshPeer] {
        allMeshPeers
            .filter { $0.arrangement.edge == edge }
            .sorted { $0.arrangement.slotOrder < $1.arrangement.slotOrder }
    }

    func localIdentityInfo() -> (deviceId: String, name: String, ed25519Pub: String, caps: PortalDeviceCapabilities) {
        (
            localIdentity.deviceId,
            editableDeviceName,
            localIdentity.ed25519PublicKeyB64,
            PortalDeviceCapabilities(
                preferredMode: settings.portalAnimationMode.rawValue,
                maxParallelTransfers: 3,
                maxRefreshRateHz: 120,
                clipboardEnabled: settings.clipboardShareEnabled
            )
        )
    }

    func deriveSharedSecret(peerX25519PubB64: String?) -> Data? {
        guard let peerB64 = peerX25519PubB64,
              let peerRaw = Data(base64Encoded: peerB64),
              let privRaw = Data(base64Encoded: localIdentity.x25519PrivateKeyB64),
              let privKey = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: privRaw),
              let peerPub = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerRaw),
              let secret = try? privKey.sharedSecretFromKeyAgreement(with: peerPub) else {
            return nil
        }
        return secret.withUnsafeBytes { Data($0) }
    }

    func computeSAS(peerDeviceId: String, peerEdPubB64: String, peerXPubB64: String, code: String) -> String {
        guard let secret = deriveSharedSecret(peerX25519PubB64: peerXPubB64),
              let localEd = Data(base64Encoded: localIdentity.ed25519PublicKeyB64),
              let peerEd = Data(base64Encoded: peerEdPubB64) else {
            return "000-000"
        }
        return PortalIdentityCrypto.derive6DigitSAS(
            sharedSecret: secret,
            idA: localIdentity.deviceId,
            idB: peerDeviceId,
            pubA: localEd,
            pubB: peerEd,
            code: code
        )
    }

    // MARK: - Discovery & Online Peer Mesh Events

    func startBonjourBrowser() {
        browser?.cancel()
        let params = NWParameters.tcp
        params.includePeerToPeer = true
        let b = NWBrowser(for: .bonjour(type: "_edgeportal._tcp", domain: nil), using: params)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                for item in results {
                    self.ingestBrowseResult(item)
                }
            }
        }
        b.start(queue: .global(qos: .utility))
        browser = b
    }

    private func ingestBrowseResult(_ result: NWBrowser.Result) {
        guard case let .bonjour(txt) = result.metadata else { return }
        let dict = txt.dictionary
        guard let remoteId = dict["id"], remoteId != localIdentity.deviceId else { return }
        let wsPort = UInt16(dict["ws"] ?? "51725") ?? 51725
        let httpPort = UInt16(dict["httpPort"] ?? "51724") ?? 51724
        let fp = dict["fp"] ?? ""
        let pf = PortalPlatform(rawValue: dict["pf"] ?? "") ?? .android
        let name: String
        if case let .service(svcName, _, _, _) = result.endpoint {
            name = svcName
        } else {
            name = "Peer"
        }
        resolveEndpointHost(result.endpoint) { [weak self] host in
            guard let self, let host else { return }
            self.discoveredEndpoints[remoteId] = (host, wsPort, httpPort, fp, name, pf)
            if self.pairingStore.device(byId: remoteId) != nil {
                self.onlinePeerIds.insert(remoteId)
                self.flushOfflineQueue(for: remoteId)
            }
        }
    }

    private nonisolated func resolveEndpointHost(_ endpoint: NWEndpoint, completion: @escaping @MainActor (String?) -> Void) {
        let conn = NWConnection(to: endpoint, using: .tcp)
        conn.stateUpdateHandler = { state in
            if case .ready = state {
                let hostStr: String?
                if let remote = conn.currentPath?.remoteEndpoint, case let .hostPort(host, _) = remote {
                    let raw = "\(host)"
                    hostStr = raw.split(separator: "%").first.map(String.init)
                } else {
                    hostStr = nil
                }
                conn.cancel()
                Task { @MainActor in completion(hostStr) }
            } else if case .failed = state {
                conn.cancel()
                Task { @MainActor in completion(nil) }
            }
        }
        conn.start(queue: .global(qos: .utility))
    }

    func markPeerConnected(_ deviceId: String) {
        onlinePeerIds.insert(deviceId)
        Task {
            await broadcastSnapshotAndHistory(toDeviceId: deviceId)
            await offerTrustIntrosIfEligible(forNewPeerId: deviceId)
            await MainActor.run {
                self.flushOfflineQueue(for: deviceId)
            }
        }
    }

    func broadcastSnapshotAndHistory(toDeviceId targetId: String) async {
        guard let server else { return }
        let summaries = allMeshPeers.map { peer in
            PortalPeerSummary(
                deviceId: peer.deviceId,
                name: peer.name,
                platform: peer.platform,
                status: peer.status,
                caps: nil,
                edgePlacement: peer.arrangement,
                batteryPct: peer.batteryPct,
                logicalClock: logicalClock
            )
        }
        _ = await server.sendControlMessage(
            .peersSnapshot(PortalPeersSnapshotPayload(senderId: localIdentity.deviceId, peers: summaries)),
            toDeviceId: targetId
        )
        for ev in historyEvents.prefix(20) {
            _ = await server.sendControlMessage(.historyEvent(ev), toDeviceId: targetId)
        }
    }

    private func offerTrustIntrosIfEligible(forNewPeerId idA: String) async {
        guard let peerA = pairingStore.device(byId: idA),
              let edA = peerA.ed25519Pub,
              let xA = peerA.x25519Pub else { return }
        for peerC in pairingStore.pairedDevices where peerC.id != idA && onlinePeerIds.contains(peerC.id) {
            guard let edC = peerC.ed25519Pub, let xC = peerC.x25519Pub else { continue }
            let introToA = PortalTrustIntroPayload(
                candidateId: peerC.id,
                candidateName: peerC.name,
                candidatePlatform: peerC.effectivePlatform,
                candidateEd25519Pub: edC,
                candidateX25519Pub: xC,
                candidateTlsFingerprint: peerC.tlsFingerprint,
                introducedBy: localIdentity.deviceId,
                introducedByName: editableDeviceName
            )
            let introToC = PortalTrustIntroPayload(
                candidateId: peerA.id,
                candidateName: peerA.name,
                candidatePlatform: peerA.effectivePlatform,
                candidateEd25519Pub: edA,
                candidateX25519Pub: xA,
                candidateTlsFingerprint: peerA.tlsFingerprint,
                introducedBy: localIdentity.deviceId,
                introducedByName: editableDeviceName
            )
            _ = await server?.sendControlMessage(.trustIntro(introToA), toDeviceId: idA)
            _ = await server?.sendControlMessage(.trustIntro(introToC), toDeviceId: peerC.id)
        }
    }

    // MARK: - Pairing, SAS & Trust Intro Handlers

    func handlePairRequest(_ req: PortalPairRequestPayload, remoteAddress: String) async -> (accepted: Bool, sasDigits: String, token: String?) {
        guard pairingStore.isValidPairingSecret(req.code) else {
            return (false, "000-000", nil)
        }
        let sas = computeSAS(
            peerDeviceId: req.deviceId,
            peerEdPubB64: req.ed25519Pub,
            peerXPubB64: req.x25519Pub,
            code: req.code
        )
        let approved = await pairingStore.requestDeviceApproval(
            deviceName: req.name,
            remoteAddress: remoteAddress,
            preferredDeviceId: req.deviceId,
            platform: req.platform,
            ed25519Pub: req.ed25519Pub,
            x25519Pub: req.x25519Pub,
            tlsFingerprint: nil,
            sasDigits: sas
        )
        if let issued = approved {
            markPeerConnected(issued.record.id)
            return (true, sas, issued.plainToken)
        }
        return (false, sas, nil)
    }

    func handleIncomingShareOffer(_ offer: PortalShareOfferPayload, fromDeviceId: String) async -> PortalOfferAcceptPayload? {
        let maxBytes = Int64(settings.portalMaxFileSizeMB) * 1024 * 1024
        guard offer.files.allSatisfy({ PortalFileSecurity.isAllowedFileSize($0.size, maxBytes: maxBytes) }) else {
            return nil
        }

        let peer = pairingStore.device(byId: fromDeviceId)
        let senderName = offer.senderName ?? peer?.name ?? "Peer"
        if peer?.effectiveAutoAccept == false {
            let approved = await withCheckedContinuation { continuation in
                pendingIncomingOfferUI = offer
                pendingOfferPrompts.append((offer, senderName, continuation))
            }
            pendingIncomingOfferUI = pendingOfferPrompts.first?.offer
            guard approved else { return nil }
        }

        let receiver = FileReceiver(destinationDirectory: settings.portalSaveDirectory, senderName: senderName)
        var offsets: [String: Int64] = [:]
        var acceptedIds: [String] = []
        for f in offer.files {
            acceptedIds.append(f.id)
            offsets[f.id] = receiver.existingPartialOffset(transferId: offer.transferId, fileId: f.id, rawFileName: f.name)
        }

        if let clip = offer.clipboardText, settings.clipboardShareEnabled, !clip.isEmpty {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(String(clip.prefix(32_768)), forType: .string)
        }

        if let first = offer.files.first {
            let card = PortalCardMetadata(
                id: offer.transferId,
                name: first.name,
                sizeBytes: offer.files.reduce(0) { $0 + $1.size },
                mime: first.mime,
                thumbnailImage: first.thumbnail.flatMap { Data(base64Encoded: $0) }.flatMap { NSImage(data: $0) },
                badgeText: (first.name as NSString).pathExtension.uppercased().ifEmpty("FILE")
            )
            portalHUD?.setTransferContext(deviceLabel: "From \(senderName)", fileCount: max(1, offer.files.count))
            portalHUD?.setAnimationMode(offer.animMode ?? settings.portalAnimationMode)
            portalHUD?.handleDragStart(card)
        }

        return PortalOfferAcceptPayload(
            transferId: offer.transferId,
            deviceId: localIdentity.deviceId,
            acceptedFileIds: acceptedIds,
            resumeOffsets: offsets
        )
    }

    func resolvePendingIncomingOffer(transferId: String, accepted: Bool) {
        guard let idx = pendingOfferPrompts.firstIndex(where: { $0.offer.transferId == transferId }) else { return }
        let entry = pendingOfferPrompts.remove(at: idx)
        pendingIncomingOfferUI = pendingOfferPrompts.first?.offer
        entry.continuation.resume(returning: accepted)
    }

    func handleV2ControlMessage(_ message: PortalMessage, fromDeviceId: String) {
        switch message {
        case .offerAccept(let acc):
            let key = "\(acc.transferId)|\(fromDeviceId)"
            acceptWaiters.removeValue(forKey: key)?.resume(returning: .success(acc))

        case .offerDecline(let dec):
            let key = "\(dec.transferId)|\(fromDeviceId)"
            acceptWaiters.removeValue(forKey: key)?.resume(returning: .failure(NSError(domain: "SendWave", code: 403, userInfo: [NSLocalizedDescriptionKey: dec.message ?? dec.code])))

        case .peerUpdate(let u):
            if let pct = u.batteryPct { peerBatteryById[u.deviceId] = pct }
            if u.status == .online {
                if !onlinePeerIds.contains(u.deviceId) {
                    markPeerConnected(u.deviceId)
                } else {
                    flushOfflineQueue(for: u.deviceId)
                }
            } else if u.status == .offline {
                onlinePeerIds.remove(u.deviceId)
            } else if u.status == .busy {
                busyPeerIds.insert(u.deviceId)
            }

        case .trustIntro(let intro):
            let sas = computeSAS(
                peerDeviceId: intro.candidateId,
                peerEdPubB64: intro.candidateEd25519Pub,
                peerXPubB64: intro.candidateX25519Pub,
                code: "intro-\(intro.introducedBy)"
            )
            pairingStore.enqueueTrustIntro(intro, sasDigits: sas)

        case .historyEvent(let ev):
            if ledger.merge(ev) {
                historyEvents = ledger.events
                savePersistedHistory()
            }

        case .settingsSync(let sync):
            if let mode = sync.preferredMode { settings.portalAnimationMode = mode }
            if let arr = sync.arrangement {
                for (devId, place) in arr {
                    pairingStore.setArrangement(id: devId, edge: place.edge, slotOrder: place.slotOrder)
                }
            }

        case .peerRevoked(let rev):
            pairingStore.revokeDevice(id: rev.deviceId)
            onlinePeerIds.remove(rev.deviceId)

        case .transferProgress(let tp):
            portalHUD?.handleTransferProgress(id: tp.id, percent: tp.percent)

        case .transferDone(let td):
            portalHUD?.handleTransferDone(id: td.id, path: td.path)

        default:
            break
        }
    }

    // MARK: - Bidirectional Single-Read Multi-Target Fan-Out Uploader (Mac -> Any Peers)

    func hoverTargetDevices(_ targetIds: [String], progress: Double, y: Double, edge: PortalEdge, previewName: String?) {
        let tid = "hover-\(targetIds.joined(separator: "-"))"
        Task {
            for targetId in targetIds where onlinePeerIds.contains(targetId) {
                let placement = pairingStore.device(byId: targetId)?.effectiveArrangement ?? PortalPeerArrangement(edge: edge, slotOrder: 0)
                let peersOnEdge = max(1, arrangedPeers(on: placement.edge).count)
                let slotY = peersOnEdge > 1 ? placement.normalizedYCenter(totalInEdge: peersOnEdge) : y
                _ = await server?.sendControlMessage(
                    .portalOpen(PortalOpenPayload(
                        id: tid,
                        side: placement.edge,
                        y: slotY,
                        targetId: targetId,
                        phaseSeed: Double.random(in: 0...(2 * .pi)),
                        mode: settings.portalAnimationMode,
                        fileCount: 1
                    )),
                    toDeviceId: targetId
                )
                _ = await server?.sendControlMessage(
                    .dragMove(PortalDragMovePayload(id: tid, progress: progress, y: slotY)),
                    toDeviceId: targetId
                )
            }
        }
    }

    func sendFiles(
        _ urls: [URL],
        toTargetIds rawTargets: [String],
        edge: PortalEdge = .left,
        clipboardText: String? = nil,
        queueOffline: Bool? = nil
    ) {
        let existingUrls = urls.filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !existingUrls.isEmpty || !(clipboardText?.isEmpty ?? true) else { return }

        let targetIds = rawTargets.isEmpty ? Array(selectedTargetIds) : rawTargets
        guard !targetIds.isEmpty else { return }
        selectedTargetIds = Set(targetIds)

        let totalBytes = existingUrls.reduce(Int64(0)) { acc, u in
            let s = (try? FileManager.default.attributesOfItem(atPath: u.path)[.size] as? Int64) ?? 0
            return acc + s
        }
        let summary = existingUrls.count <= 1
            ? (existingUrls.first?.lastPathComponent ?? "Clipboard Note")
            : "\(existingUrls.first?.lastPathComponent ?? "File") +\(existingUrls.count - 1) more"

        let batchId = UUID().uuidString
        let targetProgress = targetIds.compactMap { tid -> TargetTransferProgress? in
            let dev = pairingStore.device(byId: tid)
            let isOnline = onlinePeerIds.contains(tid) && discoveredEndpoints[tid] != nil
            let shouldQueue = queueOffline ?? queueOfflineWhenUnreachable
            if !isOnline && !shouldQueue { return nil }
            return TargetTransferProgress(
                targetId: tid,
                targetName: dev?.name ?? tid,
                platform: dev?.effectivePlatform ?? .android,
                percent: 0,
                bytesPerSec: 0,
                state: isOnline ? "offered" : "queued_offline",
                error: nil,
                resumeOffset: 0,
                retryable: true
            )
        }
        guard !targetProgress.isEmpty else { return }

        for tp in targetProgress where tp.state == "queued_offline" {
            offlineQueue.append(
                QueuedOfflineShare(
                    id: UUID().uuidString,
                    targetId: tp.targetId,
                    fileURLs: existingUrls,
                    edge: edge,
                    clipboardText: clipboardText,
                    queuedAt: Date()
                )
            )
        }

        let batch = OutgoingBatchTransfer(
            id: batchId,
            fileURLs: existingUrls,
            fileSummary: summary,
            totalBytes: totalBytes,
            createdAt: Date(),
            targets: targetProgress
        )
        activeBatches.insert(batch, at: 0)
        recordHistory(transferId: batchId, targetIds: targetIds, summary: summary, totalBytes: totalBytes, fileCount: max(1, existingUrls.count), status: "streaming", direction: "outgoing")

        let onlineTargets = targetProgress.filter { $0.state == "offered" }.map(\.targetId)
        guard !onlineTargets.isEmpty else { return }

        portalHUD?.setTransferContext(
            deviceLabel: onlineTargets.count > 1 ? "\(onlineTargets.count) devices" : "To \(targetProgress.first?.targetName ?? "Device")",
            fileCount: max(1, existingUrls.count)
        )
        portalHUD?.triggerPhase1Demo(edge: edge, mode: settings.portalAnimationMode, fileCount: max(1, existingUrls.count))

        Task {
            await executeFanOut(batchId: batchId, fileURLs: existingUrls, targetIds: onlineTargets, edge: edge, clipboardText: clipboardText)
        }
    }

    func retryTarget(batchId: String, targetId: String) {
        guard let batch = activeBatches.first(where: { $0.id == batchId }) else { return }
        updateTargetProgress(batchId: batchId, targetId: targetId) { tp in
            tp.state = "offered"
            tp.error = nil
        }
        Task {
            await executeFanOut(batchId: batchId, fileURLs: batch.fileURLs, targetIds: [targetId], edge: settings.portalEdge, clipboardText: nil)
        }
    }

    private func executeFanOut(
        batchId: String,
        fileURLs: [URL],
        targetIds: [String],
        edge: PortalEdge,
        clipboardText: String?
    ) async {
        guard let server else { return }

        let filesMeta = fileURLs.enumerated().map { idx, url -> PortalShareFileMeta in
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
            let mime = Self.guessMime(url: url)
            return PortalShareFileMeta(id: "f\(idx)", name: url.lastPathComponent, size: size, mime: mime)
        }

        let offer = PortalShareOfferPayload(
            transferId: batchId,
            senderId: localIdentity.deviceId,
            senderName: editableDeviceName,
            targets: targetIds,
            files: filesMeta,
            animMode: settings.portalAnimationMode,
            clipboardText: clipboardText
        )

        var acceptedMap: [String: PortalOfferAcceptPayload] = [:]
        for tid in targetIds {
            _ = await server.sendControlMessage(
                .portalOpen(PortalOpenPayload(id: batchId, side: edge, y: 0.5, targetId: tid, phaseSeed: 0.4, mode: settings.portalAnimationMode, fileCount: max(1, filesMeta.count))),
                toDeviceId: tid
            )
            let sent = await server.sendControlMessage(.shareOffer(offer), toDeviceId: tid)
            if !sent {
                updateTargetProgress(batchId: batchId, targetId: tid) {
                    $0.state = "failed"
                    $0.error = "Peer offline"
                }
                continue
            }

            let waitRes = await waitForOfferAccept(transferId: batchId, targetId: tid)
            switch waitRes {
            case .success(let acc):
                acceptedMap[tid] = acc
                updateTargetProgress(batchId: batchId, targetId: tid) {
                    $0.state = "streaming"
                    $0.resumeOffset = acc.resumeOffsets?.values.first ?? 0
                }
            case .failure(let err):
                // Fallback for v1 peers or accept timeout: proceed directly via /upload if HTTP endpoint known.
                if let ep = discoveredEndpoints[tid], ep.httpPort > 0 {
                    acceptedMap[tid] = PortalOfferAcceptPayload(transferId: batchId, deviceId: tid)
                    updateTargetProgress(batchId: batchId, targetId: tid) { $0.state = "streaming" }
                } else {
                    updateTargetProgress(batchId: batchId, targetId: tid) {
                        $0.state = "failed"
                        $0.error = err.localizedDescription
                    }
                }
            }
        }

        let activeTargets = Array(acceptedMap.keys)
        guard !activeTargets.isEmpty else { return }

        // Single-read fan-out: stream each file in 256 KB chunks once across all online accepted receivers.
        for (fileIdx, url) in fileURLs.enumerated() {
            let fileId = "f\(fileIdx)"
            let meta = filesMeta[fileIdx]
            let fileSha = await Task.detached(priority: .utility) { IncomingFileStream.computeSHA256(url: url) }.value

            await withTaskGroup(of: Void.self) { group in
                for tid in activeTargets {
                    let resumeOffset = acceptedMap[tid]?.resumeOffsets?[fileId] ?? 0
                    group.addTask { [weak self] in
                        await self?.streamFileToTarget(
                            batchId: batchId,
                            fileId: fileId,
                            url: url,
                            fileSize: meta.size,
                            fileSha256: fileSha,
                            resumeOffset: resumeOffset,
                            targetId: tid
                        )
                    }
                }
            }
        }

        for tid in activeTargets {
            _ = await server.sendControlMessage(.portalClose(PortalIDPayload(id: batchId)), toDeviceId: tid)
        }
        if let batch = activeBatches.first(where: { $0.id == batchId }) {
            let anyFailed = batch.targets.contains { $0.state == "failed" }
            let finalStatus = anyFailed ? "partial_or_failed" : "done"
            recordHistory(transferId: batchId, targetIds: targetIds, summary: batch.fileSummary, totalBytes: batch.totalBytes, fileCount: max(1, fileURLs.count), status: finalStatus, direction: "outgoing")
            notifyUser(title: anyFailed ? "SendWave Partial Transfer" : "Sent via SendWave", body: "\(batch.fileSummary) (\(batch.targets.filter { $0.state == "done" }.count)/\(batch.targets.count) devices)")
        }
    }

    private func waitForOfferAccept(transferId: String, targetId: String) async -> Result<PortalOfferAcceptPayload, Error> {
        let key = "\(transferId)|\(targetId)"
        return await withCheckedContinuation { continuation in
            acceptWaiters[key] = continuation
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(5))
                if let pending = self?.acceptWaiters.removeValue(forKey: key) {
                    pending.resume(returning: .failure(NSError(domain: "SendWave", code: -1, userInfo: [NSLocalizedDescriptionKey: "Offer timeout"])))
                }
            }
        }
    }

    private func streamFileToTarget(
        batchId: String,
        fileId: String,
        url: URL,
        fileSize: Int64,
        fileSha256: String,
        resumeOffset: Int64,
        targetId: String
    ) async {
        guard let ep = discoveredEndpoints[targetId], ep.httpPort > 0 else {
            updateTargetProgress(batchId: batchId, targetId: targetId) {
                $0.state = "failed"
                $0.error = "No HTTP upload endpoint for target"
            }
            return
        }

        let peerRecord = pairingStore.device(byId: targetId)
        let shared = deriveSharedSecret(peerX25519PubB64: peerRecord?.x25519Pub)
        let nonceA = UUID().uuidString
        let nonceB = localIdentity.deviceId

        let result: Result<Void, Error> = await Task.detached(priority: .userInitiated) {
            do {
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                if resumeOffset > 0 {
                    try handle.seek(toOffset: UInt64(resumeOffset))
                }

                // Materialize sealed SWC2 stream into temp pipe file to stream bounded chunks with exact Content-Length
                let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("sw-up-\(UUID().uuidString).bin")
                defer { try? FileManager.default.removeItem(at: tempURL) }
                FileManager.default.createFile(atPath: tempURL.path, contents: nil)
                let outHandle = try FileHandle(forWritingTo: tempURL)
                let key = shared.map { PortalChunkEnvelope.deriveTransferKey(sharedSecret: $0, transferId: batchId, nonceA: nonceA, nonceB: nonceB) }
                var offset = UInt64(max(0, resumeOffset))

                while true {
                    let plain = (try? handle.read(upToCount: PortalChunkEnvelope.chunkSize)) ?? Data()
                    if plain.isEmpty { break }
                    if let key {
                        let sealed = try PortalChunkEnvelope.sealChunk(plaintext: plain, key: key, transferId: batchId, fileId: fileId, offset: offset)
                        try outHandle.write(contentsOf: sealed)
                    } else {
                        try outHandle.write(contentsOf: plain)
                    }
                    offset += UInt64(plain.count)
                }
                try outHandle.close()

                let scheme = "https"
                let endpointPath = key != nil ? "v2/upload" : "upload"
                guard let uploadURL = URL(string: "\(scheme)://\(ep.host):\(ep.httpPort)/\(endpointPath)") else {
                    throw URLError(.badURL)
                }

                var req = URLRequest(url: uploadURL)
                req.httpMethod = "PUT"
                req.setValue(batchId, forHTTPHeaderField: "X-Portal-Transfer-Id")
                req.setValue(fileId, forHTTPHeaderField: "X-Portal-File-Id")
                req.setValue(url.lastPathComponent, forHTTPHeaderField: "X-Portal-Filename")
                req.setValue("\(resumeOffset)", forHTTPHeaderField: "X-Portal-Offset")
                req.setValue(fileSha256, forHTTPHeaderField: "X-Portal-Sha256")
                if key != nil {
                    req.setValue("swc2", forHTTPHeaderField: "X-Portal-Enc")
                    req.setValue(nonceA, forHTTPHeaderField: "X-Portal-Nonce-A")
                    req.setValue(nonceB, forHTTPHeaderField: "X-Portal-Nonce-B")
                }

                let delegate = PinnedUploadSessionDelegate(expectedFingerprint: ep.fp)
                let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
                defer { session.invalidateAndCancel() }
                let (_, response) = try await session.upload(for: req, fromFile: tempURL)
                guard let http = response as? HTTPURLResponse, (200 ..< 300).contains(http.statusCode) else {
                    throw URLError(.badServerResponse)
                }
                return .success(())
            } catch {
                return .failure(error)
            }
        }.value

        switch result {
        case .success:
            updateTargetProgress(batchId: batchId, targetId: targetId) {
                $0.percent = 100
                $0.state = "done"
                $0.error = nil
            }
        case .failure(let err):
            updateTargetProgress(batchId: batchId, targetId: targetId) {
                $0.state = "failed"
                $0.error = err.localizedDescription
                $0.retryable = true
            }
        }
    }

    func flushOfflineQueue(for peerId: String) {
        let ready = offlineQueue.filter { $0.targetId == peerId }
        guard !ready.isEmpty else { return }
        offlineQueue.removeAll { $0.targetId == peerId }
        for item in ready {
            sendFiles(item.fileURLs, toTargetIds: [peerId], edge: item.edge, clipboardText: item.clipboardText, queueOffline: false)
        }
    }

    private func updateTargetProgress(batchId: String, targetId: String, mutate: (inout TargetTransferProgress) -> Void) {
        guard let bIdx = activeBatches.firstIndex(where: { $0.id == batchId }),
              let tIdx = activeBatches[bIdx].targets.firstIndex(where: { $0.targetId == targetId }) else { return }
        mutate(&activeBatches[bIdx].targets[tIdx])
    }

    private func recordHistory(
        transferId: String,
        targetIds: [String],
        summary: String,
        totalBytes: Int64,
        fileCount: Int,
        status: String,
        direction: String
    ) {
        logicalClock &+= 1
        let ev = PortalHistoryEventPayload(
            eventId: "ev-\(transferId)",
            deviceId: localIdentity.deviceId,
            logicalClock: logicalClock,
            wallTimeMs: Int64(Date().timeIntervalSince1970 * 1000.0),
            transferId: transferId,
            senderId: localIdentity.deviceId,
            senderName: editableDeviceName,
            targetIds: targetIds,
            fileSummary: summary,
            totalBytes: totalBytes,
            fileCount: fileCount,
            status: status,
            direction: direction
        )
        if ledger.merge(ev) {
            historyEvents = ledger.events
            savePersistedHistory()
            Task { await server?.broadcastControlMessage(.historyEvent(ev)) }
        }
    }

    func notifyUser(title: String, body: String) {
        guard Bundle.main.bundleIdentifier != nil else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req)
    }

    // MARK: - Persistence Helpers

    private static func supportDirectory() -> URL {
        let url = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first!
            .appendingPathComponent("EdgeBar", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func loadOrCreateIdentity() -> MacMeshIdentity {
        let url = supportDirectory().appendingPathComponent(identityFileName)
        if let data = try? Data(contentsOf: url),
           let loaded = try? JSONDecoder().decode(MacMeshIdentity.self, from: data) {
            return loaded
        }
        let ed = Curve25519.Signing.PrivateKey()
        let x = Curve25519.KeyAgreement.PrivateKey()
        let created = MacMeshIdentity(
            deviceId: UUID().uuidString,
            name: Host.current().localizedName ?? "SendWave Mac",
            ed25519PrivateKeyB64: ed.rawRepresentation.base64EncodedString(),
            ed25519PublicKeyB64: ed.publicKey.rawRepresentation.base64EncodedString(),
            x25519PrivateKeyB64: x.rawRepresentation.base64EncodedString(),
            x25519PublicKeyB64: x.publicKey.rawRepresentation.base64EncodedString()
        )
        saveIdentity(created)
        return created
    }

    private static func saveIdentity(_ id: MacMeshIdentity) {
        let url = supportDirectory().appendingPathComponent(identityFileName)
        if let data = try? JSONEncoder().encode(id) {
            try? data.write(to: url)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }

    private func loadPersistedHistory() {
        let url = Self.supportDirectory().appendingPathComponent(Self.historyFileName)
        guard let data = try? Data(contentsOf: url),
              let saved = try? JSONDecoder().decode([PortalHistoryEventPayload].self, from: data) else { return }
        for ev in saved { _ = ledger.merge(ev) }
        historyEvents = ledger.events
    }

    private func savePersistedHistory() {
        let url = Self.supportDirectory().appendingPathComponent(Self.historyFileName)
        if let data = try? JSONEncoder().encode(historyEvents) {
            try? data.write(to: url)
        }
    }

    private static func guessMime(url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "jpg", "jpeg": "image/jpeg"
        case "png": "image/png"
        case "heic": "image/heic"
        case "mp4", "m4v": "video/mp4"
        case "mov": "video/quicktime"
        case "pdf": "application/pdf"
        default: "application/octet-stream"
        }
    }
}

private final class PinnedUploadSessionDelegate: NSObject, URLSessionDelegate, Sendable {
    private let expectedFingerprint: String

    init(expectedFingerprint: String) {
        self.expectedFingerprint = expectedFingerprint.lowercased()
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard let trust = challenge.protectionSpace.serverTrust,
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        let der = SecCertificateCopyData(leaf) as Data
        let fp = SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined()
        if expectedFingerprint.isEmpty || fp == expectedFingerprint {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }
}

private extension String {
    func ifEmpty(_ fallback: String) -> String { isEmpty ? fallback : self }
}
