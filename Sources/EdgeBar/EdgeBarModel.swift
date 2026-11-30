import AppKit
import EdgeBarCore
import Foundation
import Observation
import OpenMultitouchSupport

enum MenuTab: String, CaseIterable, Identifiable {
    case controls = "Controls"
    case portal = "Portal"
    case tuning = "Tuning"
    case calibrate = "Calibrate"

    var id: String { rawValue }
}

enum PortalSubTab: String, CaseIterable, Identifiable {
    case devices = "Devices"
    case arrange = "Arrange"
    case history = "History"
    case pair = "Pair"
    case demo = "Studio"

    var id: String { rawValue }
}

@MainActor
@Observable
final class EdgeBarModel: PortalServerDelegate {
    let settings = EdgeSettings()
    let portal = PortalHUDController()
    let pairingStore = PortalPairingStore()
    let mesh: PortalMeshManager
    let dragDetector: MacGlobalDragDetector

    var selectedTab: MenuTab = .controls
    var portalSubTab: PortalSubTab = .devices
    var portalServerStatus = PortalServerStatus()
    var lastPortalTransferNote: String?
    var portalClipboardNote: String = ""
    var editingPeerId: String?
    var editingPeerName: String = ""

    var isListening = false
    var status = "Waiting for trackpad input"
    var brightnessPreview = 0.5
    var volumePreview = 0.5
    var keyboardBrightnessPreview = 0.5
    var keyboardAvailable = false
    var isMuted = false
    var audioDeviceName: String?
    var telemetry = TouchTelemetry()

    // Phase 1 interactive portal scrubber values
    var portalManualProgress: Double = 0.45
    var portalManualY: Double = 0.48

    private let manager = OMSManager.shared
    private let brightness = BrightnessController()
    private let volume = VolumeController()
    private let keyboard = KeyboardBrightnessController()
    private let hud = PreviewHUDController()
    private let portalDebugWindow = PortalDebugWindowController()
    private var portalServer: PortalServer?

    private var engine = EdgeGestureEngine()
    private var audioObserver: AudioDeviceObserver?
    private var hotkey: GlobalHotkey?
    private var streamTask: Task<Void, Never>?

    private var lastHapticValue: Double?
    private var lastHapticTime: TimeInterval = 0
    private var sessionKind: AdjustmentKind?
    private var sessionStartValue: Double = 0
    private var sliderBaseline: [AdjustmentKind: Double] = [:]

    init() {
        let meshManager = PortalMeshManager(pairingStore: pairingStore, settings: settings, portalHUD: portal)
        self.mesh = meshManager
        self.dragDetector = MacGlobalDragDetector(meshManager: meshManager, settings: settings)
        keyboardAvailable = keyboard.isAvailable
        refreshLevels()

        audioObserver = AudioDeviceObserver { [weak self] in
            self?.refreshAudioState()
        }

        let hotkeyManager = GlobalHotkey()
        hotkeyManager.configure(
            toggleEdgeBar: { [weak self] in
                guard let self else { return }
                self.setListeningEnabled(!self.isListening)
            },
            triggerPortalDemo: { [weak self] in
                guard let self else { return }
                self.triggerPortalDropDemo()
            },
            openPortalDebug: { [weak self] in
                guard let self else { return }
                self.openPortalDebugWindow()
            }
        )
        hotkey = hotkeyManager

        let server = PortalServer(delegate: self)
        portalServer = server
        mesh.attachServer(server)
        Task {
            await server.start()
        }

        applyPreferences()
        start()
    }

    func applyPreferences() {
        if !settings.previewEnabled {
            hud.dismissImmediately()
        }
        portal.setAnimationMode(settings.portalAnimationMode)
        hotkey?.setEnabled(.toggleEdgeBar, enabled: settings.hotkeyEnabled)
        hotkey?.setEnabled(.triggerPortalDemo, enabled: settings.portalHotkeyEnabled)
        hotkey?.setEnabled(.openPortalDebug, enabled: settings.portalHotkeyEnabled)
    }

    func openPortalDebugWindow() {
        portalDebugWindow.show(model: self)
    }

    // MARK: - EdgePortal Triggers & Pairing

    func refreshPortalNetwork() {
        Task {
            _ = await portalServer?.refreshNetworkInfo()
            await portalServer?.ensureAPKHTTPServer()
        }
    }

    func ensureAPKServerRunning() {
        Task {
            await portalServer?.ensureAPKHTTPServer()
        }
    }

    func revokePairedDevice(id: String) {
        pairingStore.revokeDevice(id: id)
        Task {
            await portalServer?.disconnectDevice(deviceId: id)
        }
    }

    func triggerPortalDropDemo() {
        portal.triggerPhase1Demo(edge: settings.portalEdge, mode: settings.portalAnimationMode, simulateCancel: false)
    }

    func triggerPortalCancelDemo() {
        portal.triggerPhase1Demo(edge: settings.portalEdge, mode: settings.portalAnimationMode, simulateCancel: true)
    }

    func updatePortalManualScrub() {
        portal.updateManualPreview(
            progress: portalManualProgress,
            y: portalManualY,
            edge: settings.portalEdge
        )
    }

    func finishPortalManual(drop: Bool) {
        portal.finishManualPreview(drop: drop)
    }

    // MARK: - PortalServerDelegate

    func portalServerDidUpdateStatus(_ status: PortalServerStatus) {
        portalServerStatus = status
    }

    func portalServerAuthenticateToken(_ token: String) -> PairedDeviceRecord? {
        pairingStore.authenticateToken(token)
    }

    func portalServerIsValidPairingSecret(_ secret: String) -> Bool {
        pairingStore.isValidPairingSecret(secret)
    }

    func portalServerRequestApproval(
        deviceName: String,
        remoteAddress: String,
        preferredDeviceId: String?,
        platform: PortalPlatform,
        ed25519Pub: String?
    ) async -> (record: PairedDeviceRecord, plainToken: String)? {
        selectedTab = .portal
        portalSubTab = .pair
        NSSound(named: "Submarine")?.play()
        return await pairingStore.requestDeviceApproval(
            deviceName: deviceName,
            remoteAddress: remoteAddress,
            preferredDeviceId: preferredDeviceId,
            platform: platform,
            ed25519Pub: ed25519Pub
        )
    }

    func portalServerMaxFileBytes() -> Int64 {
        Int64(settings.portalMaxFileSizeMB) * 1024 * 1024
    }

    func portalServerSaveDirectory() -> URL {
        settings.portalSaveDirectory
    }

    func portalServerPreferredEdge() -> PortalEdge {
        settings.portalEdge
    }

    func portalServerHandleDragStart(_ metadata: PortalServerDragMetadata) {
        let card = PortalCardMetadata(
            id: metadata.id,
            name: metadata.name,
            sizeBytes: metadata.sizeBytes,
            mime: metadata.mime,
            thumbnailImage: metadata.thumbnailData.flatMap { NSImage(data: $0) },
            badgeText: metadata.badgeText
        )
        portal.handleDragStart(card)
    }

    func portalServerHandlePortalOpen(id: String, side: PortalEdge, y: Double) {
        portal.handlePortalOpen(id: id, side: side, y: y)
    }

    func portalServerHandleDragMove(id: String, progress: Double, y: Double) {
        portal.handleDragMove(id: id, progress: progress, y: y)
    }

    func portalServerHandleDragCancel(id: String) {
        portal.handleDragCancel(id: id)
    }

    func portalServerHandlePortalClose(id: String) {
        portal.handlePortalClose(id: id)
    }

    func portalServerHandleDragDrop(id: String) {
        portal.handleDragDrop(id: id)
    }

    func portalServerHandleTransferProgress(id: String, percent: Int) {
        portal.handleTransferProgress(id: id, percent: percent)
    }

    func portalServerHandleTransferDone(id: String, path: String) {
        portal.handleTransferDone(id: id, path: path)
        let saved = URL(fileURLWithPath: path)
        lastPortalTransferNote = "Saved \(saved.lastPathComponent) to \(saved.deletingLastPathComponent().lastPathComponent)"
    }

    func portalServerHandleAnimSync(_ snapshot: PortalSyncSnapshot, edge: PortalEdge) {
        portal.handleAnimSync(snapshot, edge: edge)
    }

    func portalServerTouchActivity(id: String) {
        portal.touchRemoteActivity(id: id)
    }

    // MARK: - EdgeBar Controls

    func refreshLevels() {
        if let currentBrightness = brightness.get() {
            brightnessPreview = Double(currentBrightness)
        }
        if let currentKbd = keyboard.get() {
            keyboardAvailable = true
            keyboardBrightnessPreview = Double(currentKbd)
        }
        refreshAudioState()
        settings.refreshLaunchAtLoginStatus()
    }

    func refreshAudioState() {
        audioDeviceName = volume.deviceName()
        isMuted = volume.isMuted()
        if let currentVolume = volume.get() {
            volumePreview = Double(currentVolume)
        }
    }

    func setListeningEnabled(_ enabled: Bool) {
        if enabled {
            start()
        } else {
            stop()
        }
    }

    func start() {
        guard !isListening else { return }
        engine.reset()
        streamTask = Task { [weak self, manager] in
            for await touches in manager.touchDataStream {
                guard !Task.isCancelled else { break }
                self?.consume(touches)
            }
        }
        isListening = manager.startListening()
        if !isListening {
            streamTask?.cancel()
            streamTask = nil
        }
        status = isListening ? "Slide along an edge to adjust" : "Could not start trackpad listener"
    }

    func stop() {
        streamTask?.cancel()
        streamTask = nil
        _ = manager.stopListening()
        engine.reset()
        telemetry = TouchTelemetry()
        lastHapticValue = nil
        isListening = false
        status = "Paused"
    }

    func toggleMute() {
        guard let nextMuted = volume.toggleMute() else {
            status = "Mute unavailable on this output device"
            return
        }
        isMuted = nextMuted
        performHaptic(strong: true)
        status = nextMuted ? "Volume muted" : "Volume unmuted"
        let current = volume.get().map(Double.init) ?? volumePreview
        volumePreview = current
        showPreviewIfEnabled(kind: .volume, value: current, startValue: current)
    }

    func beginSliderAdjustment(for kind: AdjustmentKind) {
        guard sliderBaseline[kind] == nil else { return }
        let current = currentLevel(for: kind)
        sliderBaseline[kind] = baselineValue(for: kind, fallback: current)
        lastHapticValue = current
        performHaptic(strong: true)
    }

    func updateSliderAdjustment(for kind: AdjustmentKind, to value: Double) {
        let clamped = min(1, max(0, value))
        let baseline = sliderBaseline[kind] ?? baselineValue(for: kind, fallback: currentLevel(for: kind))
        sliderBaseline[kind] = baseline
        updateHaptics(clamped, strongBoundary: true)
        apply(value: clamped, for: kind, startValue: baseline, fromSlider: true)
    }

    func endSliderAdjustment(for kind: AdjustmentKind) {
        sliderBaseline.removeValue(forKey: kind)
        lastHapticValue = nil
    }

    func previewHapticIntensity() {
        performHaptic(strong: settings.hapticIntensity.doublePulseOnBoundary)
    }

    private func consume(_ touches: [OMSTouchData]) {
        let samples = touches.map {
            EdgeTouchSample(
                id: $0.id,
                x: $0.position.x,
                y: $0.position.y,
                isActive: $0.state == .touching || $0.state == .making
            )
        }
        let finePrecision = NSEvent.modifierFlags.contains(.option)
        let result = engine.process(
            touches: samples,
            uptime: ProcessInfo.processInfo.systemUptime,
            finePrecision: finePrecision,
            config: settings.gestureConfig,
            readCurrentValue: { [weak self] side in
                guard let self, let kind = self.settings.role(for: side).adjustmentKind else {
                    return nil
                }
                return self.currentLevel(for: kind)
            }
        )

        if telemetry != result.telemetry {
            telemetry = result.telemetry
        }

        switch result.action {
        case .none:
            if result.telemetry.phase == .idle {
                lastHapticValue = nil
            }
        case .activated(let side, let value):
            guard let kind = settings.role(for: side).adjustmentKind else { return }
            lastHapticValue = nil
            sessionKind = kind
            sessionStartValue = baselineValue(for: kind, fallback: value)
            updateHaptics(value, strongBoundary: true)
            showPreviewIfEnabled(kind: kind, value: value, startValue: sessionStartValue)
        case .adjusted(let side, let value):
            guard let kind = settings.role(for: side).adjustmentKind else { return }
            let start = sessionKind == kind ? sessionStartValue : value
            updateHaptics(value, strongBoundary: true)
            apply(value: value, for: kind, startValue: start, fromSlider: false)
        case .doubleTapped(let side):
            if settings.role(for: side) == .volume {
                toggleMute()
            }
        case .failedToRead(let side):
            let role = settings.role(for: side).title
            status = "Could not read \(role.lowercased()) level"
        }
    }

    private func apply(value: Double, for kind: AdjustmentKind, startValue: Double, fromSlider: Bool) {
        switch kind {
        case .brightness:
            brightnessPreview = value
            if brightness.set(Float(value)) {
                status = fromSlider ? "Brightness adjusted" : "Adjusting brightness"
                showPreviewIfEnabled(kind: .brightness, value: value, startValue: startValue)
            } else {
                status = "Brightness unavailable on this display"
            }
        case .volume:
            volumePreview = value
            if volume.set(Float(value)) {
                if value > 0 { isMuted = false }
                status = fromSlider ? "Volume adjusted" : "Adjusting volume"
                showPreviewIfEnabled(kind: .volume, value: value, startValue: startValue)
            } else {
                status = "Volume unavailable on this output device"
            }
        case .keyboardBrightness:
            keyboardBrightnessPreview = value
            if keyboard.set(Float(value)) {
                status = fromSlider ? "Keyboard light adjusted" : "Adjusting keyboard light"
                showPreviewIfEnabled(kind: .keyboardBrightness, value: value, startValue: startValue)
            } else {
                status = "Keyboard backlight unavailable"
            }
        }
    }

    private func baselineValue(for kind: AdjustmentKind, fallback: Double) -> Double {
        if hud.isVisible(for: kind), sessionKind == kind {
            return sessionStartValue
        }
        sessionKind = kind
        sessionStartValue = fallback
        return fallback
    }

    private func currentLevel(for kind: AdjustmentKind) -> Double {
        switch kind {
        case .brightness:
            return brightness.get().map(Double.init) ?? brightnessPreview
        case .volume:
            return volume.get().map(Double.init) ?? volumePreview
        case .keyboardBrightness:
            return keyboard.get().map(Double.init) ?? keyboardBrightnessPreview
        }
    }

    private func showPreviewIfEnabled(kind: AdjustmentKind, value: Double, startValue: Double) {
        guard settings.previewEnabled else { return }
        hud.show(
            kind: kind,
            value: value,
            startValue: startValue,
            isMuted: kind == .volume ? isMuted : false,
            deviceLabel: kind == .volume ? audioDeviceName : nil
        )
    }

    private func updateHaptics(_ value: Double, strongBoundary: Bool = false) {
        guard value.isFinite else { return }
        let clamped = min(1, max(0, value))
        let intensity = settings.hapticIntensity
        let now = ProcessInfo.processInfo.systemUptime
        let prev = lastHapticValue
        let isActivation = prev == nil
        let hitEndpoint = (clamped <= 0.002 && (prev ?? 1.0) > 0.002)
            || (clamped >= 0.998 && (prev ?? 0.0) < 0.998)
        let movedEnough = abs(clamped - (prev ?? clamped)) >= intensity.stepThreshold

        guard isActivation || hitEndpoint || (movedEnough && now - lastHapticTime >= intensity.cooldownSeconds) else {
            return
        }
        lastHapticValue = clamped
        lastHapticTime = now
        let doublePulse = intensity.doublePulseOnStep
            || (strongBoundary && intensity.doublePulseOnBoundary && (isActivation || hitEndpoint))
        performHaptic(strong: doublePulse)
    }

    private func performHaptic(strong: Bool = false) {
        guard settings.hapticsEnabled else { return }
        let performer = NSHapticFeedbackManager.defaultPerformer
        let primaryPattern: NSHapticFeedbackManager.FeedbackPattern =
            settings.hapticIntensity == .soft ? .alignment : .levelChange
        performer.perform(primaryPattern, performanceTime: .now)
        if strong {
            let gapMs = settings.hapticIntensity == .max ? 12 : 16
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(gapMs))
                guard let self, self.settings.hapticsEnabled else { return }
                NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
            }
        }
    }

    // MARK: - PortalServerDelegate v2 Mesh Extensions

    func portalServerLocalIdentityInfo() -> (deviceId: String, name: String, ed25519Pub: String, caps: PortalDeviceCapabilities) {
        mesh.localIdentityInfo()
    }

    func portalServerLookupPeer(deviceId: String) -> PairedDeviceRecord? {
        pairingStore.device(byId: deviceId)
    }

    func portalServerSharedSecret(peerX25519Pub: String?) -> Data? {
        mesh.deriveSharedSecret(peerX25519PubB64: peerX25519Pub)
    }

    func portalServerHandlePairRequest(_ request: PortalPairRequestPayload, remoteAddress: String) async -> (accepted: Bool, sasDigits: String, token: String?) {
        await mesh.handlePairRequest(request, remoteAddress: remoteAddress)
    }

    func portalServerHandlePairConfirm(_ confirm: PortalPairConfirmPayload, deviceId: String?) {
        _ = confirm
        if let deviceId {
            mesh.markPeerConnected(deviceId)
        }
    }

    func portalServerHandleShareOffer(_ offer: PortalShareOfferPayload, fromDeviceId: String) async -> PortalOfferAcceptPayload? {
        await mesh.handleIncomingShareOffer(offer, fromDeviceId: fromDeviceId)
    }

    func portalServerHandleV2ControlMessage(_ message: PortalMessage, fromDeviceId: String) {
        mesh.handleV2ControlMessage(message, fromDeviceId: fromDeviceId)
    }

    func pickAndSendFiles(toTargetIds targetIds: [String], clipboardText: String? = nil) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.prompt = "Send via SendWave"
        if panel.runModal() == .OK, !panel.urls.isEmpty {
            mesh.sendFiles(
                panel.urls,
                toTargetIds: targetIds,
                edge: settings.portalEdge,
                clipboardText: clipboardText
            )
        }
    }
}
