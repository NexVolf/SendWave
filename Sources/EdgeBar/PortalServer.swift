import AppKit
import CryptoKit
import Darwin
import EdgeBarCore
import Foundation
import Network
import os

struct PortalServerStatus: Equatable, Sendable {
    var isRunning: Bool = false
    var lanIP: String?
    var wsPort: UInt16 = 0
    var httpPort: UInt16 = 0
    var apkHttpPort: UInt16 = 0
    var apkAvailable: Bool = false
    var apkVersionCode: Int = 0
    var apkVersionName: String = ""
    var apkSizeBytes: Int64 = 0
    var apkSHA256: String = ""
    var apkServerRunning: Bool = false
    var fingerprint: String = ""
    var connectedDevices: [String] = []
    /// Names of connected peers reporting an older Android build than the hosted APK.
    var outdatedDevices: [String] = []
    var errorMessage: String?
}

struct PortalServerDragMetadata: Sendable {
    let id: String
    let name: String
    let sizeBytes: Int64
    let mime: String
    let thumbnailData: Data?
    let badgeText: String
}

private struct HostedAPKInfo: Sendable {
    let versionCode: Int
    let versionName: String
    let sizeBytes: Int64
    let sha256: String
    let downloadURL: String?
    /// Path + size + mtime fingerprint; lets the watcher detect rebuilt APKs cheaply.
    let revision: String

    var fileName: String { "EdgePortal-\(versionName).apk" }

    var apkFileURL: String? {
        guard let downloadURL else { return nil }
        return downloadURL.hasSuffix("/") ? downloadURL + fileName : downloadURL
    }

    var versionJSON: [String: Any] {
        var dict: [String: Any] = [
            "versionCode": versionCode,
            "versionName": versionName,
            "appVersion": versionName,
            "sizeBytes": sizeBytes,
            "sha256": sha256
        ]
        if let downloadURL { dict["downloadUrl"] = downloadURL }
        return dict
    }

    var wirePayload: PortalAPKInfoPayload {
        PortalAPKInfoPayload(
            versionCode: versionCode,
            versionName: versionName,
            sizeBytes: sizeBytes,
            sha256: sha256,
            appVersion: versionName,
            downloadURL: downloadURL
        )
    }
}

@MainActor
protocol PortalServerDelegate: AnyObject, Sendable {
    func portalServerDidUpdateStatus(_ status: PortalServerStatus)
    func portalServerAuthenticateToken(_ token: String) -> PairedDeviceRecord?
    func portalServerIsValidPairingSecret(_ secret: String) -> Bool
    func portalServerRequestApproval(
        deviceName: String,
        remoteAddress: String,
        preferredDeviceId: String?,
        platform: PortalPlatform,
        ed25519Pub: String?
    ) async -> (record: PairedDeviceRecord, plainToken: String)?
    func portalServerMaxFileBytes() -> Int64
    func portalServerSaveDirectory() -> URL
    func portalServerPreferredEdge() -> PortalEdge
    func portalServerLocalIdentityInfo() -> (deviceId: String, name: String, ed25519Pub: String, caps: PortalDeviceCapabilities)
    func portalServerLookupPeer(deviceId: String) -> PairedDeviceRecord?
    func portalServerSharedSecret(peerX25519Pub: String?) -> Data?
    func portalServerHandlePairRequest(_ request: PortalPairRequestPayload, remoteAddress: String) async -> (accepted: Bool, sasDigits: String, token: String?)
    func portalServerHandlePairConfirm(_ confirm: PortalPairConfirmPayload, deviceId: String?)
    func portalServerHandleShareOffer(_ offer: PortalShareOfferPayload, fromDeviceId: String) async -> PortalOfferAcceptPayload?
    func portalServerHandleV2ControlMessage(_ message: PortalMessage, fromDeviceId: String)
    func portalServerHandleDragStart(_ metadata: PortalServerDragMetadata)
    func portalServerHandlePortalOpen(id: String, side: PortalEdge, y: Double)
    func portalServerHandleDragMove(id: String, progress: Double, y: Double)
    func portalServerHandleDragCancel(id: String)
    func portalServerHandlePortalClose(id: String)
    func portalServerHandleDragDrop(id: String)
    func portalServerHandleTransferProgress(id: String, percent: Int)
    func portalServerHandleTransferDone(id: String, path: String)
    func portalServerHandleAnimSync(_ snapshot: PortalSyncSnapshot, edge: PortalEdge)
    func portalServerTouchActivity(id: String)
}

/// Hosts the LAN-only TLS WebSocket control server (Bonjour `_edgeportal._tcp`),
/// the pinned TLS HTTPS upload server, and a LAN-only read-only HTTP APK bootstrap
/// server so phone browsers can download EdgePortal.apk without untrusted-CA blocks.
actor PortalServer {
    private static let preferredApkHttpPort: UInt16 = 51723
    private static let preferredHttpsPort: UInt16 = 51724
    private static let preferredWssPort: UInt16 = 51725
    private static let discoveryUdpPort: UInt16 = 51726
    private static let apkIdleTimeout: TimeInterval = 10 * 60
    /// Larger reads mean fewer Network.framework callbacks per megabyte.
    private static let transferChunkSize = 256 * 1024

    private struct SessionEntry {
        let id: UUID
        var deviceId: String?
        var deviceName: String?
        var appVersion: String?
        var versionCode: Int?
        let connection: NWConnection
    }

    private struct PendingDrag {
        let id: String
        let sessionID: UUID
        let deviceId: String
        let name: String
        let size: Int64
        let mime: String
    }

    private weak var delegate: PortalServerDelegate?

    private var identity: PortalTLSIdentity?
    private var wsListener: NWListener?
    private var httpListener: NWListener?
    private var apkHttpListener: NWListener?
    private var udpDiscovery: PortalUDPDiscoveryResponder?
    private var pathMonitor: NWPathMonitor?
    private var apkWatchTask: Task<Void, Never>?
    private var apkIdleTask: Task<Void, Never>?
    private var lastAPKDownloadAt = Date()
    private var hostedAPK: HostedAPKInfo?
    private var lastKnownLANIPs: [String] = []
    private var sessions: [UUID: SessionEntry] = [:]
    private var pendingDrags: [String: PendingDrag] = [:]
    private var status = PortalServerStatus()

    init(delegate: PortalServerDelegate) {
        self.delegate = delegate
    }

    func start() async {
        guard wsListener == nil else { return }

        do {
            let lanIPs = PortalIdentityManager.allLANIPv4s()
            let lanIP = lanIPs.first
            self.lastKnownLANIPs = lanIPs
            let loadedIdentity = try PortalIdentityManager.loadOrCreateIdentity(lanIP: lanIP)
            self.identity = loadedIdentity

            guard let httpTLS = loadedIdentity.makeTLSOptions(),
                  let wsTLS = loadedIdentity.makeTLSOptions() else {
                await publishError("Failed to initialize TLS options")
                return
            }

            // 1. Plain LAN HTTP listener dedicated ONLY to the versioned APK, its checksum, and the download page.
            let apkPort = try await startAPKHTTPListener()

            // 2. Pinned TLS HTTPS listener for uploads and paired-phone version polling.
            let httpsParams = NWParameters(tls: httpTLS, tcp: .init())
            httpsParams.includePeerToPeer = true
            let (httpsListener, httpPort) = try await startListenerWithPreferredPort(
                preferred: Self.preferredHttpsPort,
                params: httpsParams
            ) { [weak self] conn in
                Task { await self?.acceptHTTPConnection(conn, apkOnly: false) }
            }
            self.httpListener = httpsListener

            // 3. Pinned TLS WebSocket listener + Bonjour `_edgeportal._tcp`.
            let wsParams = NWParameters(tls: wsTLS, tcp: .init())
            wsParams.includePeerToPeer = true
            let wsOptions = NWProtocolWebSocket.Options()
            wsOptions.autoReplyPing = true
            wsOptions.maximumMessageSize = 2 * 1024 * 1024
            wsParams.defaultProtocolStack.applicationProtocols.insert(wsOptions, at: 0)

            let idInfo = await delegate?.portalServerLocalIdentityInfo()
            let bonjourService = makeBonjourService(
                httpPort: httpPort,
                fingerprint: loadedIdentity.sha256Fingerprint,
                idInfo: idInfo,
                ips: lanIPs
            )

            let (ws, wsPort) = try await startListenerWithPreferredPort(
                preferred: Self.preferredWssPort,
                params: wsParams,
                service: bonjourService
            ) { [weak self] conn in
                Task { await self?.acceptWebSocketConnection(conn) }
            }
            self.wsListener = ws

            let newStatus = PortalServerStatus(
                isRunning: true,
                lanIP: lanIP,
                wsPort: wsPort,
                httpPort: httpPort,
                apkHttpPort: apkPort,
                apkServerRunning: true,
                fingerprint: loadedIdentity.sha256Fingerprint,
                connectedDevices: currentConnectedDeviceNames(),
                errorMessage: nil
            )
            self.status = newStatus
            await startUDPDiscoveryResponder()
            await notifyStatus(newStatus)
            startPathMonitor()
            startAPKWatch()
        } catch {
            await publishError(error.localizedDescription)
            stop()
        }
    }

    func stop() {
        pathMonitor?.cancel()
        pathMonitor = nil
        udpDiscovery?.stop()
        udpDiscovery = nil
        apkWatchTask?.cancel()
        apkWatchTask = nil
        apkIdleTask?.cancel()
        apkIdleTask = nil
        wsListener?.cancel()
        httpListener?.cancel()
        apkHttpListener?.cancel()
        wsListener = nil
        httpListener = nil
        apkHttpListener = nil
        for (_, session) in sessions {
            session.connection.cancel()
        }
        sessions.removeAll()
        pendingDrags.removeAll()
        status = PortalServerStatus()
        Task { await notifyStatus(PortalServerStatus()) }
    }

    func refreshNetworkInfo() async -> PortalServerStatus {
        let lanIPs = PortalIdentityManager.allLANIPv4s()
        status.lanIP = lanIPs.first
        status.connectedDevices = currentConnectedDeviceNames()
        if lanIPs != lastKnownLANIPs {
            lastKnownLANIPs = lanIPs
            if let wsListener, let identity {
                let idInfo = await delegate?.portalServerLocalIdentityInfo()
                wsListener.service = makeBonjourService(
                    httpPort: status.httpPort,
                    fingerprint: identity.sha256Fingerprint,
                    idInfo: idInfo,
                    ips: lanIPs
                )
            }
            await updateUDPDiscoveryPayload()
        }
        await refreshHostedAPK(broadcast: false)
        await refreshOutdatedDevices()
        await notifyStatus(status)
        return status
    }

    func disconnectDevice(deviceId: String) async {
        let matchingIDs = sessions.values.filter { $0.deviceId == deviceId }.map(\.id)
        for sid in matchingIDs {
            if let entry = sessions.removeValue(forKey: sid) {
                entry.connection.cancel()
            }
        }
        _ = await refreshNetworkInfo()
    }

    private func startPathMonitor() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] _ in
            Task {
                _ = await self?.refreshNetworkInfo()
            }
        }
        monitor.start(queue: DispatchQueue(label: "local.edgebar.portal.path"))
        pathMonitor = monitor
    }

    // MARK: - LAN APK download server lifecycle

    /// Starts (or restarts) the plain-HTTP APK bootstrap listener. It is deliberately
    /// separate from the TLS/WebSocket listeners so it can idle out on its own.
    @discardableResult
    private func startAPKHTTPListener() async throws -> UInt16 {
        if let apkHttpListener {
            return apkHttpListener.port?.rawValue ?? status.apkHttpPort
        }
        let params = NWParameters.tcp
        let (listener, boundPort) = try await startListenerWithPreferredPort(
            preferred: Self.preferredApkHttpPort,
            params: params
        ) { [weak self] conn in
            Task { await self?.acceptHTTPConnection(conn, apkOnly: true) }
        }
        apkHttpListener = listener
        lastAPKDownloadAt = Date()
        status.apkHttpPort = boundPort
        status.apkServerRunning = true
        scheduleAPKIdleTimer()
        return boundPort
    }

    /// Public entry point for the Pair / Update phone UI; restarts after idle shutdown.
    func ensureAPKHTTPServer() async {
        guard apkHttpListener == nil else { return }
        do {
            let port = try await startAPKHTTPListener()
            status.apkHttpPort = port
            status.apkServerRunning = true
            await refreshHostedAPK(broadcast: false)
            await notifyStatus(status)
        } catch {
            status.errorMessage = "APK server failed: \(error.localizedDescription)"
            await notifyStatus(status)
        }
    }

    private func scheduleAPKIdleTimer() {
        apkIdleTask?.cancel()
        apkIdleTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled else { break }
                let elapsed = await self.apkIdleElapsed()
                if elapsed >= Self.apkIdleTimeout {
                    await self.stopAPKHTTPServerForIdle()
                    break
                }
            }
        }
    }

    private func apkIdleElapsed() -> TimeInterval {
        Date().timeIntervalSince(lastAPKDownloadAt)
    }

    private func noteAPKDownload() {
        lastAPKDownloadAt = Date()
        scheduleAPKIdleTimer()
    }

    private func stopAPKHTTPServerForIdle() async {
        apkHttpListener?.cancel()
        apkHttpListener = nil
        apkIdleTask = nil
        status.apkHttpPort = 0
        status.apkServerRunning = false
        await refreshHostedAPK(broadcast: false)
        await notifyStatus(status)
    }

    private func startListenerWithPreferredPort(
        preferred: UInt16,
        params: NWParameters,
        service: NWListener.Service? = nil,
        onConnection: @escaping @Sendable (NWConnection) -> Void
    ) async throws -> (NWListener, UInt16) {
        if let port = NWEndpoint.Port(rawValue: preferred) {
            do {
                let listener = try NWListener(using: params, on: port)
                if let service { listener.service = service }
                let bound = try await startListener(listener, onConnection: onConnection)
                return (listener, bound)
            } catch {
                // Fall back to ephemeral port if preferred port is occupied.
            }
        }
        let listener = try NWListener(using: params, on: .any)
        if let service { listener.service = service }
        let bound = try await startListener(listener, onConnection: onConnection)
        return (listener, bound)
    }

    private func startListener(
        _ listener: NWListener,
        onConnection: @escaping @Sendable (NWConnection) -> Void
    ) async throws -> UInt16 {
        let queue = DispatchQueue(label: "local.edgebar.portal.listener.\(UUID().uuidString)")
        listener.newConnectionHandler = onConnection

        return try await withCheckedThrowingContinuation { continuation in
            let stateLock = OSAllocatedUnfairLock<Bool>(initialState: false)

            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    let shouldResume = stateLock.withLock { done -> Bool in
                        guard !done else { return false }
                        done = true
                        return true
                    }
                    if shouldResume {
                        continuation.resume(returning: listener.port?.rawValue ?? 0)
                    }
                case .failed(let error):
                    let shouldResume = stateLock.withLock { done -> Bool in
                        guard !done else { return false }
                        done = true
                        return true
                    }
                    if shouldResume {
                        continuation.resume(throwing: error)
                    }
                case .cancelled:
                    let shouldResume = stateLock.withLock { done -> Bool in
                        guard !done else { return false }
                        done = true
                        return true
                    }
                    if shouldResume {
                        continuation.resume(throwing: CancellationError())
                    }
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
    }

    // MARK: - WebSocket Session Handling

    private func acceptWebSocketConnection(_ connection: NWConnection) {
        guard isAllowedLANPeer(connection) else {
            connection.cancel()
            return
        }

        let sessionID = UUID()
        sessions[sessionID] = SessionEntry(
            id: sessionID,
            deviceId: nil,
            deviceName: nil,
            appVersion: nil,
            versionCode: nil,
            connection: connection
        )

        let queue = DispatchQueue(label: "local.edgebar.portal.ws.\(sessionID.uuidString)")
        connection.stateUpdateHandler = { [weak self] state in
            if case .failed = state {
                Task { await self?.removeSession(sessionID) }
            } else if case .cancelled = state {
                Task { await self?.removeSession(sessionID) }
            }
        }
        connection.start(queue: queue)
        scheduleReceiveWebSocketMessage(sessionID: sessionID, connection: connection)
    }

    private func scheduleReceiveWebSocketMessage(sessionID: UUID, connection: NWConnection) {
        connection.receiveMessage { [weak self] content, context, _, error in
            guard let self else { return }
            if error != nil {
                Task { await self.removeSession(sessionID) }
                return
            }

            if let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata,
               metadata.opcode == .close {
                Task { await self.removeSession(sessionID) }
                return
            }

            Task {
                if let content, !content.isEmpty {
                    await self.handleWebSocketPayload(content, sessionID: sessionID)
                }
                await self.scheduleReceiveWebSocketMessageIfActive(sessionID: sessionID)
            }
        }
    }

    private func scheduleReceiveWebSocketMessageIfActive(sessionID: UUID) {
        guard let session = sessions[sessionID] else { return }
        scheduleReceiveWebSocketMessage(sessionID: sessionID, connection: session.connection)
    }

    private func handleWebSocketPayload(_ data: Data, sessionID: UUID) async {
        guard let session = sessions[sessionID] else { return }
        do {
            let message = try PortalCodec.decode(from: data)
            switch message {
            case .hello(let payload):
                await handleHello(payload, sessionID: sessionID, connection: session.connection)

            case .dragStart(let payload):
                guard let deviceId = session.deviceId else {
                    await sendError(code: "unauthorized", message: "Authenticate first", id: payload.id, over: session.connection)
                    return
                }
                let maxBytes = await delegateMaxBytes()
                guard PortalFileSecurity.isAllowedFileSize(payload.size, maxBytes: maxBytes) else {
                    await sendError(code: "file_too_large", message: "File exceeds max size limit", id: payload.id, over: session.connection)
                    return
                }
                let safeName = PortalFileSecurity.sanitizeFileName(payload.name)
                pendingDrags[payload.id] = PendingDrag(
                    id: payload.id,
                    sessionID: sessionID,
                    deviceId: deviceId,
                    name: safeName,
                    size: payload.size,
                    mime: payload.mime
                )
                let thumbData = payload.thumbnail.flatMap { Data(base64Encoded: $0) }
                let card = PortalServerDragMetadata(
                    id: payload.id,
                    name: safeName,
                    sizeBytes: payload.size,
                    mime: payload.mime,
                    thumbnailData: thumbData,
                    badgeText: badgeText(for: safeName, mime: payload.mime)
                )
                await delegate?.portalServerHandleDragStart(card)

            case .portalOpen(let payload):
                guard session.deviceId != nil else { return }
                let preferredEdge = await delegate?.portalServerPreferredEdge() ?? payload.side
                await delegate?.portalServerHandlePortalOpen(id: payload.id, side: preferredEdge, y: payload.y)

            case .dragMove(let payload):
                guard session.deviceId != nil else { return }
                await delegate?.portalServerHandleDragMove(id: payload.id, progress: payload.progress, y: payload.y)

            case .dragCancel(let payload):
                guard session.deviceId != nil else { return }
                pendingDrags.removeValue(forKey: payload.id)
                await delegate?.portalServerHandleDragCancel(id: payload.id)

            case .portalClose(let payload):
                guard session.deviceId != nil else { return }
                await delegate?.portalServerHandlePortalClose(id: payload.id)

            case .dragDrop(let payload):
                guard session.deviceId != nil else { return }
                await delegate?.portalServerHandleDragDrop(id: payload.id)

            case .animSync(let snapshot):
                guard session.deviceId != nil else { return }
                let preferredEdge = await delegate?.portalServerPreferredEdge() ?? .left
                await delegate?.portalServerHandleAnimSync(snapshot, edge: preferredEdge)

            case .pairRequest(let req):
                let remote = remoteHostString(session.connection)
                if let res = await delegate?.portalServerHandlePairRequest(req, remoteAddress: remote) {
                    let idInfo = await delegate?.portalServerLocalIdentityInfo()
                    let confirm = PortalMessage.pairConfirm(
                        PortalPairConfirmPayload(deviceId: idInfo?.deviceId ?? "", sasDigits: res.sasDigits, accepted: res.accepted)
                    )
                    await send(confirm, over: session.connection)
                    if res.accepted, let tok = res.token {
                        sessions[sessionID]?.deviceId = req.deviceId
                        sessions[sessionID]?.deviceName = req.name
                        await refreshHostedAPK(broadcast: false)
                        let ack = PortalMessage.helloAck(
                            PortalHelloAckPayload(
                                accepted: true,
                                deviceId: idInfo?.deviceId ?? req.deviceId,
                                deviceToken: tok,
                                httpPort: Int(status.httpPort),
                                apk: hostedAPK?.wirePayload
                            )
                        )
                        await send(ack, over: session.connection)
                        _ = await refreshNetworkInfo()
                    }
                }

            case .pairConfirm(let confirm):
                await delegate?.portalServerHandlePairConfirm(confirm, deviceId: session.deviceId)

            case .shareOffer(let offer):
                guard let devId = session.deviceId else {
                    await sendError(code: "unauthorized", message: "Authenticate first", id: offer.transferId, over: session.connection)
                    return
                }
                if let accept = await delegate?.portalServerHandleShareOffer(offer, fromDeviceId: devId) {
                    await send(.offerAccept(accept), over: session.connection)
                } else {
                    let localId = await delegate?.portalServerLocalIdentityInfo().deviceId ?? "mac"
                    await send(.offerDecline(PortalOfferDeclinePayload(transferId: offer.transferId, deviceId: localId)), over: session.connection)
                }

            case .peersSnapshot, .peerUpdate, .offerAccept, .offerDecline, .chunkAck, .transferError, .historyEvent, .settingsSync, .trustIntro, .peerRevoked:
                if let devId = session.deviceId {
                    await delegate?.portalServerHandleV2ControlMessage(message, fromDeviceId: devId)
                }

            case .helloAck, .transferProgress, .transferDone, .apkUpdate, .error, .unknown:
                if case .transferProgress(let tp) = message, let devId = session.deviceId {
                    await delegate?.portalServerHandleV2ControlMessage(.transferProgress(tp), fromDeviceId: devId)
                } else if case .transferDone(let td) = message, let devId = session.deviceId {
                    await delegate?.portalServerHandleV2ControlMessage(.transferDone(td), fromDeviceId: devId)
                }
            }
        } catch {
            await sendError(code: "bad_message", message: error.localizedDescription, id: nil, over: session.connection)
        }
    }

    private func handleHello(_ payload: PortalHelloPayload, sessionID: UUID, connection: NWConnection) async {
        guard let delegate else { return }

        if let existing = await delegate.portalServerAuthenticateToken(payload.token) {
            sessions[sessionID]?.deviceId = existing.id
            sessions[sessionID]?.deviceName = existing.name
            sessions[sessionID]?.appVersion = payload.appVersion
            sessions[sessionID]?.versionCode = payload.versionCode
            await refreshHostedAPK(broadcast: false)
            await refreshOutdatedDevices()
            let ack = PortalMessage.helloAck(
                PortalHelloAckPayload(
                    accepted: true,
                    deviceId: existing.id,
                    deviceToken: nil,
                    httpPort: Int(status.httpPort),
                    apk: hostedAPK?.wirePayload
                )
            )
            await send(ack, over: connection)
            await delegate.portalServerHandleV2ControlMessage(
                .peerUpdate(PortalPeerUpdatePayload(deviceId: existing.id, status: .online, logicalClock: 1, name: existing.name)),
                fromDeviceId: existing.id
            )
            _ = await refreshNetworkInfo()
            return
        }

        if await delegate.portalServerIsValidPairingSecret(payload.token) {
            let remote = remoteHostString(connection)
            if let issued = await delegate.portalServerRequestApproval(
                deviceName: payload.deviceName,
                remoteAddress: remote,
                preferredDeviceId: payload.deviceId,
                platform: payload.platform ?? .android,
                ed25519Pub: payload.ed25519Pub
            ) {
                sessions[sessionID]?.deviceId = issued.record.id
                sessions[sessionID]?.deviceName = issued.record.name
                sessions[sessionID]?.appVersion = payload.appVersion
                sessions[sessionID]?.versionCode = payload.versionCode
                await refreshHostedAPK(broadcast: false)
                await refreshOutdatedDevices()
                let ack = PortalMessage.helloAck(
                    PortalHelloAckPayload(
                        accepted: true,
                        deviceId: issued.record.id,
                        deviceToken: issued.plainToken,
                        httpPort: Int(status.httpPort),
                        apk: hostedAPK?.wirePayload
                    )
                )
                await send(ack, over: connection)
                _ = await refreshNetworkInfo()
                return
            }
        }

        let ack = PortalMessage.helloAck(
            PortalHelloAckPayload(
                accepted: false,
                deviceId: "",
                deviceToken: nil,
                httpPort: Int(status.httpPort),
                reason: "Invalid token or pairing denied"
            )
        )
        // Wait for ack delivery before closing so the client actually receives the reason instead of TCP RST.
        await sendAndClose(ack, over: connection)
        sessions.removeValue(forKey: sessionID)
        _ = await refreshNetworkInfo()
    }

    private func removeSession(_ sessionID: UUID) async {
        if let removed = sessions.removeValue(forKey: sessionID) {
            removed.connection.cancel()
        }
        let orphaned = pendingDrags.filter { $0.value.sessionID == sessionID }.map(\.key)
        for dragID in orphaned {
            pendingDrags.removeValue(forKey: dragID)
            await delegate?.portalServerHandlePortalClose(id: dragID)
        }
        _ = await refreshNetworkInfo()
    }

    func sendControlMessage(_ message: PortalMessage, toDeviceId deviceId: String) async -> Bool {
        guard let entry = sessions.values.first(where: { $0.deviceId == deviceId }) else {
            return false
        }
        await send(message, over: entry.connection)
        return true
    }

    func broadcastControlMessage(_ message: PortalMessage) async {
        for entry in sessions.values where entry.deviceId != nil {
            await send(message, over: entry.connection)
        }
    }

    private func send(_ message: PortalMessage, over connection: NWConnection) async {
        guard let data = try? PortalCodec.encode(message) else { return }
        let meta = NWProtocolWebSocket.Metadata(opcode: .text)
        let context = NWConnection.ContentContext(identifier: "portal-ws-send", metadata: [meta])
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            connection.send(content: data, contentContext: context, isComplete: true, completion: .contentProcessed { _ in
                continuation.resume()
            })
        }
    }

    private func sendAndClose(_ message: PortalMessage, over connection: NWConnection) async {
        await send(message, over: connection)
        let closeMeta = NWProtocolWebSocket.Metadata(opcode: .close)
        let closeContext = NWConnection.ContentContext(identifier: "portal-ws-close", metadata: [closeMeta])
        connection.send(content: nil, contentContext: closeContext, isComplete: true, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private func sendError(code: String, message: String, id: String?, over connection: NWConnection) async {
        await send(.error(PortalErrorPayload(id: id, code: code, message: message)), over: connection)
    }

    // MARK: - HTTP / HTTPS Upload & APK Server

    private func acceptHTTPConnection(_ connection: NWConnection, apkOnly: Bool) {
        guard isAllowedLANPeer(connection) else {
            connection.cancel()
            return
        }
        let queue = DispatchQueue(label: "local.edgebar.portal.http.\(UUID().uuidString)")
        connection.start(queue: queue)
        readHTTPHeader(connection: connection, buffer: Data(), apkOnly: apkOnly)
    }

    private func readHTTPHeader(connection: NWConnection, buffer: Data, apkOnly: Bool) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if error != nil {
                connection.cancel()
                return
            }
            var accumulated = buffer
            if let data { accumulated.append(data) }

            let separator = Data([13, 10, 13, 10]) // \r\n\r\n
            if let range = accumulated.range(of: separator) {
                let headerData = accumulated[..<range.lowerBound]
                let initialBody = Data(accumulated[range.upperBound...])
                Task {
                    await self.handleHTTPRequest(
                        headerData: Data(headerData),
                        initialBody: initialBody,
                        connection: connection,
                        apkOnly: apkOnly
                    )
                }
                return
            }

            if accumulated.count > 32 * 1024 || isComplete {
                connection.cancel()
                return
            }
            Task {
                await self.readHTTPHeader(connection: connection, buffer: accumulated, apkOnly: apkOnly)
            }
        }
    }

    private func handleHTTPRequest(
        headerData: Data,
        initialBody: Data,
        connection: NWConnection,
        apkOnly: Bool
    ) async {
        guard let headerString = String(data: headerData, encoding: .utf8) else {
            await sendHTTPResponse(status: "400 Bad Request", body: "Invalid headers", connection: connection)
            return
        }
        let lines = headerString.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            await sendHTTPResponse(status: "400 Bad Request", body: "Empty request", connection: connection)
            return
        }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else {
            await sendHTTPResponse(status: "400 Bad Request", body: "Malformed request line", connection: connection)
            return
        }

        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])
        let components = URLComponents(string: "https://localhost\(rawTarget)")
        let path = components?.path ?? rawTarget
        let queryItems = Dictionary(
            (components?.queryItems ?? []).compactMap { item in item.value.map { (item.name, $0) } },
            uniquingKeysWith: { first, _ in first }
        )

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let idx = line.firstIndex(of: ":") {
                let k = line[..<idx].trimmingCharacters(in: .whitespaces).lowercased()
                let v = line[line.index(after: idx)...].trimmingCharacters(in: .whitespaces)
                headers[k] = v
            }
        }

        await refreshHostedAPK(broadcast: false)

        // Plain HTTP listener: ONLY the download page, the exact versioned APK,
        // and its checksum file. Everything else returns 404.
        if apkOnly {
            guard let apk = hostedAPK, !apk.sha256.isEmpty else {
                await sendHTTPResponse(status: "404 Not Found", body: "APK unavailable", connection: connection)
                return
            }
            let apkPath = "/\(apk.fileName)"
            if method == "GET" && path == "/" {
                await sendHTTPResponse(
                    status: "200 OK",
                    contentType: "text/html; charset=utf-8",
                    body: apkDownloadPage(apk: apk),
                    connection: connection
                )
                return
            }
            if (method == "GET" || method == "HEAD") && path == apkPath {
                if method == "GET" { noteAPKDownload() }
                await serveAPK(over: connection, headOnly: method == "HEAD", fileName: apk.fileName)
                return
            }
            if method == "GET" && path == "\(apkPath).sha256" {
                await sendHTTPResponse(
                    status: "200 OK",
                    body: "\(apk.sha256)  \(apk.fileName)\n",
                    connection: connection
                )
                return
            }
            await sendHTTPResponse(status: "404 Not Found", body: "Not found", connection: connection)
            return
        }

        // Pinned HTTPS listener keeps the versioned page/APK plus legacy paths for
        // already-paired phones, and exposes the paired-phone version endpoint.
        if method == "GET" && path == "/" {
            let body: String
            if let apk = hostedAPK {
                body = apkDownloadPage(apk: apk)
            } else {
                body = "<!doctype html><title>SendWave</title><p>APK unavailable.</p>"
            }
            await sendHTTPResponse(status: "200 OK", contentType: "text/html; charset=utf-8", body: body, connection: connection)
            return
        }

        if (method == "GET" || method == "HEAD") {
            let versionedPaths = hostedAPK.map { ["/\($0.fileName)", "/\($0.fileName).sha256"] } ?? []
            if versionedPaths.contains(path) {
                if path.hasSuffix(".sha256"), method == "GET", let apk = hostedAPK {
                    await sendHTTPResponse(status: "200 OK", body: "\(apk.sha256)  \(apk.fileName)\n", connection: connection)
                } else if let apk = hostedAPK {
                    if method == "GET" { noteAPKDownload() }
                    await serveAPK(over: connection, headOnly: method == "HEAD", fileName: apk.fileName)
                } else {
                    await sendHTTPResponse(status: "404 Not Found", body: "APK unavailable", connection: connection)
                }
                return
            }
            if path == "/sendwave.apk" || path == "/edgeportal.apk" || path == "/apk" {
                if method == "GET" { noteAPKDownload() }
                await serveAPK(over: connection, headOnly: method == "HEAD", fileName: hostedAPK?.fileName ?? "SendWave.apk")
                return
            }
        }

        // Pinned HTTPS metadata endpoint: the phone checks this on launch/resume and
        // as a fallback if a WebSocket apk_update push was missed.
        if method == "GET" && (path == "/sendwave/version" || path == "/edgeportal/version" || path == "/version") {
            guard let apk = hostedAPK, !apk.sha256.isEmpty else {
                await sendHTTPResponse(status: "404 Not Found", body: "APK unavailable", connection: connection)
                return
            }
            let payload = try? JSONSerialization.data(withJSONObject: apk.versionJSON)
            let body = payload.flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            await sendHTTPResponse(status: "200 OK", contentType: "application/json", body: body, connection: connection)
            return
        }

        if (method == "PUT" || method == "POST") && (path == "/upload" || path == "/v2/upload") {
            let dragID = headers["x-portal-id"] ?? headers["x-portal-transfer-id"] ?? queryItems["id"] ?? ""
            let fileID = headers["x-portal-file-id"] ?? queryItems["fileId"] ?? "0"
            let resumeOffset = headers["x-portal-offset"].flatMap(Int64.init) ?? 0
            let expectedSha = headers["x-portal-sha256"]?.lowercased()
            let bearer = headers["authorization"].flatMap { value -> String? in
                value.lowercased().hasPrefix("bearer ") ? String(value.dropFirst(7)) : nil
            }
            let token = headers["x-portal-token"] ?? bearer ?? queryItems["token"] ?? ""
            let contentLength = headers["content-length"].flatMap(Int64.init) ?? -1

            guard let device = await delegate?.portalServerAuthenticateToken(token) else {
                await sendHTTPResponse(status: "401 Unauthorized", body: "Unauthorized", connection: connection)
                return
            }

            let pending = pendingDrags[dragID]
            let rawName = pending?.name ?? headers["x-portal-filename"] ?? "portal_file"
            let expectedSize = (contentLength >= 0 ? (resumeOffset + contentLength) : (pending?.size ?? 0))
            let maxBytes = await delegateMaxBytes()

            let saveDirectory = await delegate?.portalServerSaveDirectory() ?? FileReceiver.defaultDirectory()
            let receiver = FileReceiver(destinationDirectory: saveDirectory, senderName: device.name)
            let stream: IncomingFileStream
            do {
                stream = try receiver.beginStream(
                    rawFileName: rawName,
                    expectedSize: expectedSize,
                    maxBytes: maxBytes,
                    transferId: path == "/v2/upload" ? dragID : nil,
                    fileId: fileID,
                    resumeFromOffset: resumeOffset,
                    expectedSha256: expectedSha
                )
            } catch {
                var status = "500 Internal Server Error"
                if case .fileTooLarge = (error as? FileReceiver.ReceiveError) {
                    status = "413 Payload Too Large"
                } else if case .insufficientStorage = (error as? FileReceiver.ReceiveError) {
                    status = "507 Insufficient Storage"
                }
                await sendHTTPResponse(status: status, body: error.localizedDescription, connection: connection)
                return
            }

            let swc2Key: SymmetricKey?
            if path == "/v2/upload", headers["x-portal-enc"] == "swc2",
               let nonceA = headers["x-portal-nonce-a"],
               let nonceB = headers["x-portal-nonce-b"],
               let shared = await delegate?.portalServerSharedSecret(peerX25519Pub: device.x25519Pub) {
                swc2Key = PortalChunkEnvelope.deriveTransferKey(
                    sharedSecret: shared,
                    transferId: dragID,
                    nonceA: nonceA,
                    nonceB: nonceB
                )
            } else {
                swc2Key = nil
            }

            if headers["expect"]?.lowercased().contains("100-continue") == true {
                await sendRawData(Data("HTTP/1.1 100 Continue\r\n\r\n".utf8), over: connection)
            }

            await streamUploadBody(
                dragID: dragID,
                fileID: fileID,
                deviceId: device.id,
                sessionID: pending?.sessionID,
                expectedLength: contentLength,
                initialBody: initialBody,
                stream: stream,
                swc2Key: swc2Key,
                connection: connection
            )
            return
        }

        await sendHTTPResponse(status: "404 Not Found", body: "Not found", connection: connection)
    }

    private func streamUploadBody(
        dragID: String,
        fileID: String,
        deviceId: String,
        sessionID: UUID?,
        expectedLength: Int64,
        initialBody: Data,
        stream: IncomingFileStream,
        swc2Key: SymmetricKey?,
        connection: NWConnection
    ) async {
        var lastReportedPercent = -1
        var totalWireBytes: Int64 = 0
        var swc2Buffer = Data()

        func processIncomingData(_ raw: Data) throws -> Int? {
            totalWireBytes += Int64(raw.count)
            guard let key = swc2Key else {
                return try stream.append(raw)
            }
            swc2Buffer.append(raw)
            var latestPct: Int?
            while swc2Buffer.count >= 16 {
                let len = Int(swc2Buffer.subdata(in: 12 ..< 16).withUnsafeBytes {
                    $0.loadUnaligned(as: UInt32.self).bigEndian
                })
                let frameTotal = 28 + len
                guard swc2Buffer.count >= frameTotal else { break }
                let frame = swc2Buffer.prefix(frameTotal)
                swc2Buffer.removeFirst(frameTotal)
                let (_, plaintext) = try PortalChunkEnvelope.openChunk(
                    Data(frame),
                    key: key,
                    transferId: dragID,
                    fileId: fileID
                )
                latestPct = try stream.append(plaintext)
            }
            return latestPct
        }

        do {
            if !initialBody.isEmpty {
                if let pct = try processIncomingData(initialBody), shouldReport(pct, last: lastReportedPercent) {
                    lastReportedPercent = pct
                    await emitTransferProgress(dragID: dragID, sessionID: sessionID, percent: pct)
                }
            }

            while expectedLength < 0 || totalWireBytes < expectedLength {
                let chunkSize = Int64(Self.transferChunkSize)
                let remaining = expectedLength > 0
                    ? Int(min(chunkSize, expectedLength - totalWireBytes))
                    : Self.transferChunkSize
                if remaining <= 0 { break }

                let (chunk, isComplete) = try await receiveChunk(connection: connection, maxLength: remaining)
                if let chunk, !chunk.isEmpty {
                    if let pct = try processIncomingData(chunk) {
                        await delegate?.portalServerTouchActivity(id: dragID)
                        if shouldReport(pct, last: lastReportedPercent) {
                            lastReportedPercent = pct
                            await emitTransferProgress(dragID: dragID, sessionID: sessionID, percent: pct)
                        }
                    }
                }
                if isComplete {
                    break
                }
            }

            if expectedLength > 0 && totalWireBytes < expectedLength {
                stream.abort(preservePartialForResume: swc2Key != nil)
                pendingDrags.removeValue(forKey: dragID)
                await delegate?.portalServerHandleDragCancel(id: dragID)
                await sendHTTPResponse(status: "400 Bad Request", body: "Incomplete upload", connection: connection)
                return
            }

            let finalized = try stream.finalize()
            pendingDrags.removeValue(forKey: dragID)
            await delegate?.portalServerHandleTransferDone(id: dragID, path: finalized.url.path)
            if let sessionID, let wsConn = sessions[sessionID]?.connection {
                await send(.transferDone(PortalTransferDonePayload(id: dragID, path: finalized.url.path, sha256: finalized.sha256, fileId: fileID)), over: wsConn)
            }

            let payload = try? JSONSerialization.data(withJSONObject: ["path": finalized.url.path, "sha256": finalized.sha256])
            let body = payload.flatMap { String(data: $0, encoding: .utf8) } ?? "{\"ok\":true}"
            await sendHTTPResponse(status: "200 OK", contentType: "application/json", body: body, connection: connection)
        } catch {
            stream.abort(preservePartialForResume: swc2Key != nil)
            pendingDrags.removeValue(forKey: dragID)
            await delegate?.portalServerHandleDragCancel(id: dragID)
            if let sessionID, let wsConn = sessions[sessionID]?.connection {
                await sendError(code: "checksum_mismatch", message: error.localizedDescription, id: dragID, over: wsConn)
            }
            await sendHTTPResponse(status: "500 Internal Server Error", body: error.localizedDescription, connection: connection)
        }
    }

    private func shouldReport(_ pct: Int, last: Int) -> Bool {
        pct != last && (pct == 100 || pct - last >= 3)
    }

    private func emitTransferProgress(dragID: String, sessionID: UUID?, percent: Int) async {
        await delegate?.portalServerHandleTransferProgress(id: dragID, percent: percent)
        if let sessionID, let wsConn = sessions[sessionID]?.connection {
            await send(.transferProgress(PortalTransferProgressPayload(id: dragID, percent: percent)), over: wsConn)
        }
    }

    private func receiveChunk(connection: NWConnection, maxLength: Int) async throws -> (Data?, Bool) {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: maxLength) { data, _, isComplete, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: (data, isComplete))
                }
            }
        }
    }

    private func apkDownloadPage(apk: HostedAPKInfo) -> String {
        let pageURL = apk.downloadURL ?? "http://\(status.lanIP ?? "127.0.0.1"):\(status.apkHttpPort)/"
        let fileURL = apk.apkFileURL ?? "\(pageURL)\(apk.fileName)"
        return """
        <!doctype html>
        <html><head><meta name="viewport" content="width=device-width,initial-scale=1">
        <title>SendWave Android Update</title>
        <style>body{font-family:-apple-system,sans-serif;background:#f2f2f7;color:#1c1c1e;padding:28px;max-width:480px;margin:auto}
        .card{background:#fff;border-radius:24px;padding:22px;box-shadow:0 6px 24px rgba(0,0,0,0.08)}
        a.btn{display:inline-block;padding:13px 22px;background:#007aff;color:#fff;text-decoration:none;border-radius:999px;font-weight:600;margin-top:14px}
        code{background:#e5e5ea;padding:3px 6px;border-radius:6px;word-break:break-all;font-size:12px}
        li{font-size:13px;color:#6e6e73;margin-bottom:5px}</style></head>
        <body><div class="card">
        <h2>SendWave / EdgePortal \(apk.versionName)</h2>
        <p>Install this build on your Android phone, then open the app. Pairing is kept.</p>
        <a class="btn" href="/\(apk.fileName)">Download \(apk.fileName)</a>
        <ol><li>Tap the downloaded file.</li><li>Allow “Install unknown apps” once if asked.</li><li>Tap Update / Install, then open the app.</li></ol>
        <p style="color:#6e6e73;font-size:13px;margin-top:14px">SHA-256<br><code>\(apk.sha256)</code></p>
        <p style="color:#6e6e73;font-size:12px">Direct URL<br><code>\(fileURL)</code></p>
        <p style="color:#6e6e73;font-size:12px">This page<br><code>\(pageURL)</code></p>
        </div></body></html>
        """
    }

    private func serveAPK(over connection: NWConnection, headOnly: Bool, fileName: String) async {
        guard let apkURL = locateBundledAPK(),
              let attrs = try? FileManager.default.attributesOfItem(atPath: apkURL.path),
              let fileSize = attrs[.size] as? Int64,
              let handle = try? FileHandle(forReadingFrom: apkURL) else {
            await sendHTTPResponse(
                status: "404 Not Found",
                body: "EdgePortal.apk is not bundled in this build yet.",
                connection: connection
            )
            return
        }

        let safeFileName = fileName.replacingOccurrences(of: "\"", with: "")
        let header = "HTTP/1.1 200 OK\r\nContent-Type: application/vnd.android.package-archive\r\nContent-Disposition: attachment; filename=\"\(safeFileName)\"\r\nContent-Length: \(fileSize)\r\nConnection: close\r\n\r\n"
        if headOnly {
            try? handle.close()
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                connection.send(content: Data(header.utf8), contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                    continuation.resume()
                })
            }
            try? await Task.sleep(for: .milliseconds(50))
            connection.cancel()
            return
        }
        await sendRawData(Data(header.utf8), over: connection)
        streamFileHandle(handle, connection: connection)
    }

    nonisolated private func streamFileHandle(_ handle: FileHandle, connection: NWConnection) {
        let chunk = (try? handle.read(upToCount: PortalServer.transferChunkSize)) ?? Data()
        if chunk.isEmpty {
            try? handle.close()
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                connection.cancel()
            })
            return
        }
        connection.send(content: chunk, isComplete: false, completion: .contentProcessed { error in
            if error != nil {
                try? handle.close()
                connection.cancel()
                return
            }
            self.streamFileHandle(handle, connection: connection)
        })
    }

    private func locateBundledAPK() -> URL? {
        var bundled: [URL] = []
        if let resources = Bundle.main.resourceURL,
           let names = try? FileManager.default.contentsOfDirectory(atPath: resources.path) {
            for name in names where name.hasPrefix("EdgePortal-") && name.hasSuffix(".apk") {
                bundled.append(resources.appendingPathComponent(name))
            }
        }
        if let bundledSendWave = Bundle.main.url(forResource: "SendWave", withExtension: "apk") {
            bundled.append(bundledSendWave)
        }
        if let bundledLegacy = Bundle.main.url(forResource: "EdgePortal", withExtension: "apk") {
            bundled.append(bundledLegacy)
        }

        let existingBundled = bundled.filter { FileManager.default.fileExists(atPath: $0.path) }
        if let bundledAPK = existingBundled.max(by: { Self.modificationDate(of: $0) < Self.modificationDate(of: $1) }) {
            return bundledAPK
        }

        // Development fallback derived from this source file at compile time; the
        // installed app uses only its own bundled resources above.
        let sourceRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let devCandidates = [
            sourceRoot.appendingPathComponent("android/app/build/outputs/apk/release/app-release.apk"),
            sourceRoot.appendingPathComponent("android/app/build/outputs/apk/debug/app-debug.apk")
        ]
        return devCandidates
            .filter { FileManager.default.fileExists(atPath: $0.path) }
            .max { Self.modificationDate(of: $0) < Self.modificationDate(of: $1) }
    }

    private func sendRawData(_ data: Data, over connection: NWConnection) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            connection.send(content: data, isComplete: false, completion: .contentProcessed { _ in
                continuation.resume()
            })
        }
    }

    private func sendHTTPResponse(
        status: String,
        contentType: String = "text/plain; charset=utf-8",
        body: String,
        connection: NWConnection
    ) async {
        let bodyData = Data(body.utf8)
        let response = "HTTP/1.1 \(status)\r\nContent-Type: \(contentType)\r\nContent-Length: \(bodyData.count)\r\nConnection: close\r\n\r\n"
        var full = Data(response.utf8)
        full.append(bodyData)

        // Send final HTTP response and let client close cleanly (graceful EOF instead of abrupt RST).
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            connection.send(content: full, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                continuation.resume()
            })
        }
        try? await Task.sleep(for: .milliseconds(50))
        connection.cancel()
    }

    private func currentConnectedDeviceNames() -> [String] {
        sessions.values.compactMap(\.deviceName)
    }

    private func isAllowedLANPeer(_ connection: NWConnection) -> Bool {
        guard case .hostPort(let host, _) = connection.endpoint else {
            return false
        }
        return PortalIdentityManager.isLANHost("\(host)")
    }

    private func remoteHostString(_ connection: NWConnection) -> String {
        if case .hostPort(let host, _) = connection.endpoint {
            return "\(host)"
        }
        return "LAN device"
    }

    private func delegateMaxBytes() async -> Int64 {
        await delegate?.portalServerMaxFileBytes() ?? PortalFileSecurity.defaultMaxFileBytes
    }

    private func notifyStatus(_ status: PortalServerStatus) async {
        await delegate?.portalServerDidUpdateStatus(status)
    }

    private func publishError(_ message: String) async {
        var s = status
        s.isRunning = false
        s.errorMessage = message
        status = s
        await notifyStatus(s)
    }

    // MARK: - Hosted APK version watcher

    /// Polls cheap file attributes; hashes and notifies paired phones only when the
    /// hosted APK actually changes (e.g. after a new Gradle build).
    private func startAPKWatch() {
        apkWatchTask?.cancel()
        apkWatchTask = Task { [weak self] in
            await self?.refreshHostedAPK(broadcast: false)
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled else { break }
                await self?.refreshHostedAPK(broadcast: true)
            }
        }
    }

    private func refreshHostedAPK(broadcast: Bool) async {
        guard let apkURL = locateBundledAPK() else { return }
        let fileSize: Int64
        do {
            let attrs = try FileManager.default.attributesOfItem(atPath: apkURL.path)
            fileSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        } catch {
            return
        }
        let metadataURL = apkURL.deletingLastPathComponent().appendingPathComponent("edgeportal-apk.json")
        let downloadURL: String? = status.apkHttpPort > 0
            ? "http://\(status.lanIP ?? "127.0.0.1"):\(status.apkHttpPort)/"
            : nil
        let revision = [
            apkURL.path,
            "\(fileSize)",
            "\(Self.modificationDate(of: apkURL).timeIntervalSince1970)",
            "\(Self.modificationDate(of: metadataURL).timeIntervalSince1970)",
            downloadURL ?? "no-http"
        ].joined(separator: "|")
        guard hostedAPK?.revision != revision else { return }
        guard let sha = Self.sha256(of: apkURL), !sha.isEmpty else { return }

        let (versionCode, versionName) = Self.readAPKMetadata(nextTo: apkURL)
        let info = HostedAPKInfo(
            versionCode: versionCode,
            versionName: versionName,
            sizeBytes: fileSize,
            sha256: sha,
            downloadURL: downloadURL,
            revision: revision
        )
        let isChange = hostedAPK != nil
        hostedAPK = info

        status.apkAvailable = true
        status.apkVersionCode = info.versionCode
        status.apkVersionName = info.versionName
        status.apkSizeBytes = info.sizeBytes
        status.apkSHA256 = info.sha256
        await refreshOutdatedDevices()
        await notifyStatus(status)

        if broadcast && isChange {
            let update = PortalMessage.apkUpdate(info.wirePayload)
            for entry in sessions.values where entry.deviceId != nil {
                await send(update, over: entry.connection)
            }
        }
    }

    /// Shows “Update available for <device>” in the Mac UI when a connected peer
    /// reports an older Android versionCode than the bundled APK.
    private func refreshOutdatedDevices() async {
        guard let apk = hostedAPK, apk.versionCode > 0 else {
            if !status.outdatedDevices.isEmpty {
                status.outdatedDevices = []
                await notifyStatus(status)
            }
            return
        }
        let outdated = sessions.values.compactMap { entry -> String? in
            guard let name = entry.deviceName, entry.deviceId != nil else { return nil }
            if let code = entry.versionCode, code > 0 {
                return code < apk.versionCode ? name : nil
            }
            if let appVersion = entry.appVersion, !appVersion.isEmpty {
                return appVersion != apk.versionName ? name : nil
            }
            return nil
        }
        let unique = Array(Set(outdated)).sorted()
        if status.outdatedDevices != unique {
            status.outdatedDevices = unique
            await notifyStatus(status)
        }
    }

    nonisolated private static func modificationDate(of url: URL) -> Date {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else {
            return .distantPast
        }
        return (attrs[.modificationDate] as? Date) ?? .distantPast
    }

    nonisolated private static func sha256(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try? handle.read(upToCount: 256 * 1024), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Gradle writes `edgeportal-apk.json` next to the APK during assemble.
    nonisolated private static func readAPKMetadata(nextTo apkURL: URL) -> (Int, String) {
        let sidecar = apkURL.deletingLastPathComponent().appendingPathComponent("edgeportal-apk.json")
        guard let data = try? Data(contentsOf: sidecar),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return (0, "unknown")
        }
        let code = (json["versionCode"] as? NSNumber)?.intValue ?? 0
        let name = json["versionName"] as? String ?? "unknown"
        return (code, name)
    }

    private func badgeText(for fileName: String, mime: String) -> String {
        let ext = (fileName as NSString).pathExtension.uppercased()
        if !ext.isEmpty && ext.count <= 5 { return ext }
        return mime.split(separator: "/").last.map { String($0).uppercased() } ?? "FILE"
    }

    private func makeBonjourService(
        httpPort: UInt16,
        fingerprint: String,
        idInfo: (deviceId: String, name: String, ed25519Pub: String, caps: PortalDeviceCapabilities)?,
        ips: [String]
    ) -> NWListener.Service {
        var txt = NWTXTRecord()
        txt["httpPort"] = "\(httpPort)"
        txt["fp"] = fingerprint
        txt["v"] = "\(PortalProtocolVersion.current)"
        if !ips.isEmpty {
            txt["ips"] = String(ips.joined(separator: ",").prefix(200))
        }
        if let idInfo {
            txt["id"] = idInfo.deviceId
            txt["pf"] = PortalPlatform.mac.rawValue
            let edHash = SHA256.hash(data: Data(idInfo.ed25519Pub.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
            txt["ed"] = edHash
        }
        let serviceName = idInfo?.name ?? Host.current().localizedName ?? "SendWave Mac"
        return NWListener.Service(
            name: serviceName,
            type: "_edgeportal._tcp",
            domain: nil,
            txtRecord: txt
        )
    }

    private func startUDPDiscoveryResponder() async {
        guard udpDiscovery == nil else {
            await updateUDPDiscoveryPayload()
            return
        }
        let responder = PortalUDPDiscoveryResponder(port: Self.discoveryUdpPort)
        responder.start()
        udpDiscovery = responder
        await updateUDPDiscoveryPayload()
    }

    private func updateUDPDiscoveryPayload() async {
        guard let udpDiscovery, let identity else { return }
        let idInfo = await delegate?.portalServerLocalIdentityInfo()
        let obj: [String: Any] = [
            "type": "sendwave_discover_ack",
            "id": idInfo?.deviceId ?? "",
            "name": idInfo?.name ?? Host.current().localizedName ?? "SendWave Mac",
            "wsPort": Int(status.wsPort),
            "httpPort": Int(status.httpPort),
            "fp": identity.sha256Fingerprint,
            "ips": lastKnownLANIPs
        ]
        if let data = try? JSONSerialization.data(withJSONObject: obj) {
            udpDiscovery.updateReplyData(data)
        }
    }
}

/// Lightweight LAN UDP responder so phones on hotspots or multicast-restricted Wi-Fi
/// can discover this Mac even when mDNS/Bonjour fails.
private final class PortalUDPDiscoveryResponder: @unchecked Sendable {
    private let port: UInt16
    private let queue = DispatchQueue(label: "local.edgebar.portal.udp.discover")
    private var fd: Int32 = -1
    private var readSource: DispatchSourceRead?
    private var replyData = Data()

    init(port: UInt16) {
        self.port = port
    }

    func updateReplyData(_ data: Data) {
        queue.async {
            self.replyData = data
        }
    }

    func start() {
        queue.async { [self] in
            guard self.fd < 0 else { return }
            let sock = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            guard sock >= 0 else { return }

            var reuse: Int32 = 1
            setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(sock, SOL_SOCKET, SO_REUSEPORT, &reuse, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(sock, SOL_SOCKET, SO_BROADCAST, &reuse, socklen_t(MemoryLayout<Int32>.size))

            let flags = fcntl(sock, F_GETFL, 0)
            if flags >= 0 {
                _ = fcntl(sock, F_SETFL, flags | O_NONBLOCK)
            }

            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = self.port.bigEndian
            addr.sin_addr = in_addr(s_addr: INADDR_ANY.bigEndian)

            let bound = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bound == 0 else {
                Darwin.close(sock)
                return
            }

            self.fd = sock
            let source = DispatchSource.makeReadSource(fileDescriptor: sock, queue: self.queue)
            source.setEventHandler { [weak self] in
                self?.drainPackets()
            }
            source.setCancelHandler { [sock] in
                Darwin.close(sock)
            }
            self.readSource = source
            source.resume()
        }
    }

    func stop() {
        queue.async {
            self.readSource?.cancel()
            self.readSource = nil
            self.fd = -1
        }
    }

    private func drainPackets() {
        guard fd >= 0 else { return }
        var buf = [UInt8](repeating: 0, count: 1024)
        while true {
            var sender = sockaddr_in()
            var senderLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let received = withUnsafeMutablePointer(to: &sender) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.recvfrom(fd, &buf, buf.count, 0, $0, &senderLen)
                }
            }
            if received <= 0 { break }
            let packet = Data(buf.prefix(received))
            guard let text = String(data: packet, encoding: .utf8),
                  text.hasPrefix("SENDWAVE_DISCOVER"),
                  !replyData.isEmpty else {
                continue
            }
            var ipBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            var addrCopy = sender.sin_addr
            if inet_ntop(AF_INET, &addrCopy, &ipBuf, socklen_t(INET_ADDRSTRLEN)) != nil {
                let utf8Bytes = ipBuf.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
                let senderIP = String(decoding: utf8Bytes, as: UTF8.self)
                guard PortalIdentityManager.isLANHost(senderIP) else { continue }
            }
            _ = replyData.withUnsafeBytes { rawBuf in
                withUnsafePointer(to: &sender) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.sendto(fd, rawBuf.baseAddress, replyData.count, 0, $0, senderLen)
                    }
                }
            }
        }
    }
}
