import AppKit
import EdgeBarCore
import SwiftUI

/// Click-through, `.screenSaver`-level borderless NSPanel hosting the 120 Hz Metal/SwiftUI
/// EdgePortal animation engine and driving live WebSocket + Debug Studio transitions.
@MainActor
final class PortalHUDController {
    let state: PortalVisualState

    private var panel: PortalHUDPanel?
    private var hostingView: NSHostingView<PortalRingView>?
    private var simulationTask: Task<Void, Never>?
    private var monitorTask: Task<Void, Never>?
    private nonisolated(unsafe) var accessibilityObserver: NSObjectProtocol?
    private var demoCounter = 0
    private var inactivityWatchdog = PortalInactivityWatchdog(timeoutSeconds: 5.0)

    var debugReduceMotionOverride: Bool? {
        didSet { applyAccessibilityFlags() }
    }
    var debugReduceTransparencyOverride: Bool? {
        didSet { applyAccessibilityFlags() }
    }

    private let stripDepth: CGFloat = 400

    init() {
        let driver = PortalSimulationDriver(
            edge: .left,
            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
            reduceTransparency: NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        )
        self.state = PortalVisualState(driver: driver)

        accessibilityObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.applyAccessibilityFlags()
            }
        }
    }

    deinit {
        if let accessibilityObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(accessibilityObserver)
        }
    }

    func applyAccessibilityFlags() {
        let rm = debugReduceMotionOverride ?? NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let rt = debugReduceTransparencyOverride ?? NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        state.driver.setAccessibilityFlags(reduceMotion: rm, reduceTransparency: rt)
    }

    func setAnimationMode(_ mode: PortalAnimationMode) {
        state.driver.setMode(mode)
        syncSnapshotFromDriver()
    }

    func setTransferContext(deviceLabel: String?, fileCount: Int) {
        state.driver.setTransferContext(deviceLabel: deviceLabel, fileCount: fileCount)
        syncSnapshotFromDriver()
    }

    func setSimulateOverBudget(_ enabled: Bool) {
        state.driver.setSimulateOverBudget(enabled)
        syncSnapshotFromDriver()
    }

    // MARK: - Phase 1 & Debug Sequence Drivers

    func triggerPhase1Demo(edge: PortalEdge, mode: PortalAnimationMode = .auroraIsland, fileCount: Int = 1, simulateCancel: Bool = false) {
        state.driver.setMode(mode)
        state.driver.setTransferContext(deviceLabel: "To Pixel 9 Pro", fileCount: fileCount)
        if simulateCancel {
            runDebugCancelMidFlight(edge: edge)
        } else {
            runDebugFullSequence(edge: edge)
        }
    }

    func runDebugFullSequence(edge: PortalEdge) {
        simulationTask?.cancel()
        inactivityWatchdog.clear()
        demoCounter &+= 1
        let id = "demo-\(demoCounter)"

        let sampleCard = makeSampleCard(id: id, name: "IMG_4092.heic", sizeBytes: 4_280_000, badge: "HEIC")
        presentEdgeStrip(edge: edge)
        state.card = sampleCard
        state.transferPercent = 0
        state.completedPath = nil
        state.driver.transition(to: .anticipation, progress: 0, y: 0.44, gradientPhaseSeed: state.driver.currentSyncSnapshot().gradientPhaseSeed)
        syncSnapshotFromDriver()
        startMonitorLoop()

        simulationTask = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: .milliseconds(160))
            guard !Task.isCancelled else { return }

            self.handlePortalOpen(id: id, side: edge, y: 0.44)
            try? await Task.sleep(for: .milliseconds(260))
            guard !Task.isCancelled else { return }

            self.state.driver.transition(to: .active, progress: 0, y: 0.44)
            self.syncSnapshotFromDriver()
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }

            let steps = 36
            for i in 1...steps {
                try? await Task.sleep(for: .milliseconds(28))
                guard !Task.isCancelled else { return }
                let t = Double(i) / Double(steps)
                let p = 0.94 * (1 - pow(1 - t, 1.9))
                let y = 0.44 + 0.08 * sin(t * .pi)
                self.handleDragMove(id: id, progress: p, y: y)
            }

            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            self.handleDragDrop(id: id)

            for pct in stride(from: 18, through: 100, by: 16) {
                try? await Task.sleep(for: .milliseconds(70))
                guard !Task.isCancelled else { return }
                self.handleTransferProgress(id: id, percent: min(100, pct))
            }
            self.handleTransferDone(id: id, path: "~/Downloads/Portal/\(sampleCard.name)")
        }
    }

    func runDebugCancelMidFlight(edge: PortalEdge) {
        simulationTask?.cancel()
        demoCounter &+= 1
        let id = "cancel-demo-\(demoCounter)"

        let sampleCard = makeSampleCard(id: id, name: "Draft_Clip_04.mp4", sizeBytes: 18_420_000, badge: "MP4")
        presentEdgeStrip(edge: edge)
        state.card = sampleCard
        state.transferPercent = 0
        state.completedPath = nil
        state.driver.transition(to: .anticipation, progress: 0, y: 0.50)
        syncSnapshotFromDriver()
        startMonitorLoop()

        simulationTask = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: .milliseconds(140))
            guard !Task.isCancelled else { return }
            self.handlePortalOpen(id: id, side: edge, y: 0.50)

            for i in 1...20 {
                try? await Task.sleep(for: .milliseconds(28))
                guard !Task.isCancelled else { return }
                let t = Double(i) / 20.0
                self.handleDragMove(id: id, progress: 0.58 * t, y: 0.50 - 0.05 * t)
            }
            try? await Task.sleep(for: .milliseconds(90))
            guard !Task.isCancelled else { return }
            // Interrupt mid-flight without finishing transfer -> reversible spring slide back.
            self.handleDragCancel(id: id)
        }
    }

    func triggerDebugState(
        _ nextState: PortalAnimationState,
        edge: PortalEdge,
        progress: Double,
        y: Double,
        seed: Double
    ) {
        simulationTask?.cancel()
        inactivityWatchdog.clear()
        presentEdgeStrip(edge: edge)

        if state.card == nil || nextState == .anticipation || nextState == .opening {
            demoCounter &+= 1
            state.card = makeSampleCard(id: "studio-\(demoCounter)", name: "Studio_Preview.png", sizeBytes: 3_410_000, badge: "PNG")
            state.transferPercent = nextState == .commit ? 64 : (nextState == .success ? 100 : 0)
        }

        if nextState == .commit {
            state.transferPercent = 68
        } else if nextState == .success {
            state.transferPercent = 100
        }

        state.driver.setEdge(edge)
        state.driver.transition(
            to: nextState,
            progress: progress,
            y: y,
            gradientPhaseSeed: seed,
            autoDismissOnSuccess: false
        )
        syncSnapshotFromDriver()
        if nextState == .idle && !state.driver.currentFrame().isVisible {
            hideOverlay()
        } else {
            startMonitorLoop()
        }
    }

    func scrubDebug(progress: Double, y: Double, edge: PortalEdge, seed: Double) {
        simulationTask?.cancel()
        inactivityWatchdog.clear()
        presentEdgeStrip(edge: edge)
        if state.card == nil {
            demoCounter &+= 1
            state.card = makeSampleCard(id: "scrub-\(demoCounter)", name: "Screenshot_2026.png", sizeBytes: 2_650_000, badge: "PNG")
        }
        state.driver.setEdge(edge)
        state.driver.transition(
            to: .emerging,
            progress: progress,
            y: y,
            gradientPhaseSeed: seed,
            autoDismissOnSuccess: false
        )
        syncSnapshotFromDriver()
        startMonitorLoop()
    }

    func updateManualPreview(progress: Double, y: Double, edge: PortalEdge) {
        scrubDebug(progress: progress, y: y, edge: edge, seed: state.driver.currentSyncSnapshot().gradientPhaseSeed)
    }

    func finishManualPreview(drop: Bool) {
        guard let id = state.card?.id else { return }
        if drop {
            handleDragDrop(id: id)
            simulationTask?.cancel()
            simulationTask = Task { [weak self] in
                guard let self else { return }
                for pct in [28, 64, 92, 100] {
                    try? await Task.sleep(for: .milliseconds(80))
                    guard !Task.isCancelled else { return }
                    self.handleTransferProgress(id: id, percent: pct)
                }
                self.handleTransferDone(id: id, path: "~/Downloads/Portal/\(self.state.card?.name ?? "file")")
            }
        } else {
            handleDragCancel(id: id)
        }
    }

    // MARK: - Protocol Event Handlers

    func handleDragStart(_ card: PortalCardMetadata) {
        inactivityWatchdog.beginRemoteSession(at: ProcessInfo.processInfo.systemUptime)
        let sameActiveDrag = state.isPresented && state.card?.id == card.id && state.currentState != .idle
        state.card = card
        state.completedPath = nil
        if sameActiveDrag {
            // Preserve active opening/emerging progress when final drop metadata updates thumbnail/size.
            return
        }
        state.transferPercent = 0
        presentEdgeStrip(edge: state.edge)
        state.driver.transition(to: .anticipation)
        syncSnapshotFromDriver()
        startMonitorLoop()
    }

    func handlePortalOpen(id: String, side: PortalEdge, y: Double) {
        inactivityWatchdog.beginRemoteSession(at: ProcessInfo.processInfo.systemUptime)
        presentEdgeStrip(edge: side)
        state.driver.transition(to: .opening, progress: 0, y: y)
        syncSnapshotFromDriver()
        startMonitorLoop()
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
    }

    func handleDragMove(id: String, progress: Double, y: Double) {
        guard state.card?.id == id else { return }
        if !state.isPresented {
            presentEdgeStrip(edge: state.edge)
        }
        inactivityWatchdog.recordActivity(at: ProcessInfo.processInfo.systemUptime)
        state.driver.transition(to: .emerging, progress: progress, y: y)
        syncSnapshotFromDriver()
        startMonitorLoop()
    }

    func handleDragDrop(id: String) {
        guard state.card?.id == id else { return }
        inactivityWatchdog.recordActivity(at: ProcessInfo.processInfo.systemUptime)
        state.transferPercent = 0
        state.driver.transition(to: .commit, progress: 1.0)
        syncSnapshotFromDriver()
        startMonitorLoop()
        NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
    }

    func handleTransferProgress(id: String, percent: Int) {
        guard state.card?.id == id else { return }
        inactivityWatchdog.recordActivity(at: ProcessInfo.processInfo.systemUptime)
        state.transferPercent = min(100, max(0, percent))
    }

    func touchRemoteActivity(id: String) {
        guard state.card?.id == id else { return }
        inactivityWatchdog.recordActivity(at: ProcessInfo.processInfo.systemUptime)
    }

    func handleTransferDone(id: String, path: String) {
        guard state.card?.id == id else { return }
        inactivityWatchdog.clear()
        state.transferPercent = 100
        state.completedPath = path
        state.driver.transition(to: .success, progress: 1.0, autoDismissOnSuccess: true)
        syncSnapshotFromDriver()
        startMonitorLoop()
        NSSound(named: "Pop")?.play()
        NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
    }

    func handleDragCancel(id: String) {
        guard state.card?.id == id else { return }
        inactivityWatchdog.clear()
        state.driver.transition(to: .cancel, progress: 0)
        syncSnapshotFromDriver()
        startMonitorLoop()
    }

    func handlePortalClose(id: String) {
        inactivityWatchdog.clear()
        let current = state.driver.currentFrame().state
        if current != .success && current != .idle {
            state.driver.transition(to: .cancel, progress: 0)
            syncSnapshotFromDriver()
            startMonitorLoop()
        }
    }

    func handleAnimSync(_ snapshot: PortalSyncSnapshot, edge: PortalEdge) {
        let now = ProcessInfo.processInfo.systemUptime
        if snapshot.state != .idle {
            if inactivityWatchdog.isRemoteActive {
                inactivityWatchdog.recordActivity(at: now)
            } else {
                inactivityWatchdog.beginRemoteSession(at: now)
            }
            presentEdgeStrip(edge: edge)
        } else {
            inactivityWatchdog.clear()
        }
        state.driver.applySync(snapshot, edge: edge, autoDismissOnSuccess: true)
        syncSnapshotFromDriver()
        if snapshot.state == .idle && !state.driver.currentFrame().isVisible {
            hideOverlay()
        } else {
            startMonitorLoop()
        }
    }

    private func presentEdgeStrip(edge: PortalEdge) {
        state.edge = edge
        state.driver.setEdge(edge)
        state.isPresented = true
        let panel = ensurePanel(for: edge)
        panel.ignoresMouseEvents = true
        panel.orderFrontRegardless()
    }

    private func hideOverlay() {
        inactivityWatchdog.clear()
        monitorTask?.cancel()
        monitorTask = nil
        state.isPresented = false
        state.currentState = .idle
        state.card = nil
        panel?.ignoresMouseEvents = true
        panel?.orderOut(nil)
    }

    private func startMonitorLoop() {
        guard monitorTask == nil else { return }
        monitorTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(32))
                guard !Task.isCancelled, let self else { break }
                let now = ProcessInfo.processInfo.systemUptime
                // Step physics and publish to the @Observable state so SwiftUI can read.
                let frame = self.state.driver.stepAndSample(at: now)
                self.state.latestFrame = frame
                self.state.currentState = frame.state
                self.state.debugFPS = self.state.driver.measuredFPS()
                let telemetry = self.state.driver.telemetrySnapshot()
                self.state.resolvedMode = telemetry.resolved
                self.state.frameDurationMs = telemetry.lastFrameMs
                self.state.didAutoDowngrade = telemetry.downgraded

                if self.inactivityWatchdog.shouldHideForInactivity(state: frame.state, now: now) {
                    self.inactivityWatchdog.clear()
                    self.state.driver.transition(to: .cancel, progress: 0)
                    self.hideOverlay()
                    break
                }
                if !frame.isVisible && frame.state == .idle {
                    self.hideOverlay()
                    break
                }
            }
            self?.monitorTask = nil
        }
    }

    private func syncSnapshotFromDriver() {
        let frame = state.driver.currentFrame()
        state.latestFrame = frame
        state.currentState = frame.state
    }

    private func makeSampleCard(id: String, name: String, sizeBytes: Int64, badge: String) -> PortalCardMetadata {
        PortalCardMetadata(
            id: id,
            name: name,
            sizeBytes: sizeBytes,
            mime: "image/png",
            thumbnailImage: nil,
            badgeText: badge
        )
    }

    private func ensurePanel(for edge: PortalEdge) -> PortalHUDPanel {
        let panel: PortalHUDPanel
        if let existing = self.panel {
            panel = existing
        } else {
            let view = PortalRingView(state: state)
            let hosting = NSHostingView(rootView: view)
            hosting.sizingOptions = []
            // Force layer-backed transparent rendering so Metal MTKView composites
            // correctly over the transparent NSPanel background.
            hosting.wantsLayer = true
            hosting.layer?.backgroundColor = CGColor.clear
            hosting.layer?.isOpaque = false

            let created = PortalHUDPanel(
                contentRect: NSRect(x: 0, y: 0, width: stripDepth, height: 700),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            created.contentView = hosting
            created.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
            created.hidesOnDeactivate = false
            created.level = .screenSaver
            created.ignoresMouseEvents = true
            created.isOpaque = false
            created.backgroundColor = .clear
            created.hasShadow = false
            created.animationBehavior = .none

            self.hostingView = hosting
            self.panel = created
            panel = created
        }

        panel.setFrame(frameForEdge(edge), display: true)
        return panel
    }

    private func frameForEdge(_ edge: PortalEdge) -> NSRect {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        guard let screen else {
            return NSRect(x: 0, y: 0, width: 1440, height: 900)
        }
        return screen.frame
    }
}

private final class PortalHUDPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}
