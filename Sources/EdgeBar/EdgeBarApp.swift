import AppKit
import EdgeBarCore
import SwiftUI

@main
@MainActor
final class SendWaveAppMain: NSObject, NSApplicationDelegate {
    private static var retainedDelegate: SendWaveAppMain?

    private var model: EdgeBarModel?
    private var statusController: StatusBarController?

    static func main() {
        let app = NSApplication.shared
        let delegate = SendWaveAppMain()
        // `NSApplication.delegate` is weak; keep a strong root reference for app lifetime.
        retainedDelegate = delegate
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) {
            app.run()
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let model = EdgeBarModel()
        self.model = model
        self.statusController = StatusBarController(model: model)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        statusController?.openControlWindow()
        return true
    }
}

@MainActor
private final class StatusBarController: NSObject, NSPopoverDelegate {
    private let model: EdgeBarModel
    private let statusItem: NSStatusItem
    private let popover: NSPopover
    private var windowController: SendWaveMainWindowController?
    private var observationTask: Task<Void, Never>?

    init(model: EdgeBarModel) {
        self.model = model
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.popover = NSPopover()
        super.init()

        configureStatusButton()
        configurePopover()
        updateStatusButtonAppearance()
        startObservingStatusBarState()
    }

    deinit {
        observationTask?.cancel()
    }

    private func configureStatusButton() {
        guard let button = statusItem.button else { return }
        button.imagePosition = .imageLeading
        button.target = self
        button.action = #selector(handleStatusItemAction(_:))
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        button.toolTip = "SendWave — Edge controls & file portal"
    }

    private func configurePopover() {
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
        popover.appearance = NSAppearance(named: .vibrantDark)
        let rootView = EdgeBarMenu(
            model: model,
            inStandaloneWindow: false,
            onOpenInWindow: { [weak self] in
                self?.openControlWindow()
            }
        )
        let hosting = NSHostingController(rootView: rootView)
        let popupSize = NSSize(width: 600, height: 644)
        hosting.sizingOptions = []
        hosting.preferredContentSize = popupSize
        popover.contentViewController = hosting
        popover.contentSize = popupSize
    }

    private func startObservingStatusBarState() {
        observationTask?.cancel()
        observationTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { break }
                let didChange = await withCheckedContinuation { continuation in
                    withObservationTracking {
                        _ = self.model.isListening
                        _ = self.model.brightnessPreview
                        _ = self.model.volumePreview
                        _ = self.model.isMuted
                        _ = self.model.settings.menuBarReadoutMode
                    } onChange: {
                        continuation.resume(returning: true)
                    }
                }
                if didChange && !Task.isCancelled {
                    self.updateStatusButtonAppearance()
                }
            }
        }
    }

    private func updateStatusButtonAppearance() {
        guard let button = statusItem.button else { return }
        let symbolName = model.isListening ? "slider.vertical.3" : "pause.circle"
        let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: "SendWave")
        img?.isTemplate = true
        button.image = img

        if model.settings.menuBarReadoutMode == .compact {
            let bPct = Int((model.brightnessPreview * 100).rounded())
            let vPct = Int((model.volumePreview * 100).rounded())
            let volText = model.isMuted ? "Mute" : "\(vPct)%"
            button.title = " \(bPct)% · \(volText)"
            button.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        } else {
            button.title = ""
        }
    }

    @objc private func handleStatusItemAction(_ sender: Any?) {
        if let event = NSApp.currentEvent, event.type == .rightMouseUp || event.modifierFlags.contains(.control) {
            showContextMenu()
            return
        }
        togglePopover()
    }

    func togglePopover() {
        guard let button = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(nil)
            return
        }
        model.dragDetector.teardownDragZones(reason: "popover_opened")
        model.refreshLevels()
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        if let popWindow = popover.contentViewController?.view.window {
            popWindow.makeKeyAndOrderFront(nil)
        }
    }

    func openControlWindow() {
        if popover.isShown {
            popover.performClose(nil)
        }
        model.dragDetector.teardownDragZones(reason: "control_window_opened")
        let controller = windowController ?? SendWaveMainWindowController()
        windowController = controller
        controller.show(model: model)
    }

    private func showContextMenu() {
        guard let button = statusItem.button else { return }
        let menu = NSMenu()
        let openItem = NSMenuItem(title: "Open SendWave Window", action: #selector(menuOpenWindow), keyEquivalent: "")
        openItem.target = self
        menu.addItem(openItem)

        let studioItem = NSMenuItem(title: "Open Animation Studio (⌥⌘D)", action: #selector(menuOpenStudio), keyEquivalent: "")
        studioItem.target = self
        menu.addItem(studioItem)

        let toggleTitle = model.isListening ? "Pause Edge Controls (⌥⌘E)" : "Resume Edge Controls (⌥⌘E)"
        let toggleItem = NSMenuItem(title: toggleTitle, action: #selector(menuToggleListening), keyEquivalent: "")
        toggleItem.target = self
        menu.addItem(toggleItem)

        menu.addItem(.separator())
        let quitItem = NSMenuItem(title: "Quit SendWave", action: #selector(menuQuit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
        button.performClick(nil)
        statusItem.menu = nil
    }

    @objc private func menuOpenWindow() { openControlWindow() }
    @objc private func menuOpenStudio() { model.openPortalDebugWindow() }
    @objc private func menuToggleListening() { model.setListeningEnabled(!model.isListening) }
    @objc private func menuQuit() { NSApplication.shared.terminate(nil) }
}

@MainActor
private final class SendWaveMainWindowController {
    private var window: NSWindow?

    func show(model: EdgeBarModel) {
        if let existing = window {
            model.refreshLevels()
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let hosting = NSHostingController(rootView: EdgeBarMenu(model: model, inStandaloneWindow: true))
        let win = NSWindow(contentViewController: hosting)
        win.title = "SendWave"
        win.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        win.appearance = NSAppearance(named: .darkAqua)
        win.backgroundColor = NSColor(calibratedRed: 0.08, green: 0.09, blue: 0.12, alpha: 0.99)
        win.setContentSize(NSSize(width: 640, height: 660))
        win.minSize = NSSize(width: 500, height: 520)
        win.isReleasedWhenClosed = false
        win.center()
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.window = win
    }
}

struct EdgeBarMenu: View {
    @Bindable var model: EdgeBarModel
    var inStandaloneWindow: Bool = false
    var onOpenInWindow: (() -> Void)? = nil

    private let auroraAccent = LinearGradient(
        colors: [
            Color(red: 1.0, green: 0.40, blue: 0.47),
            Color(red: 1.0, green: 0.73, blue: 0.44),
            Color(red: 0.74, green: 0.51, blue: 0.95),
            Color(red: 0.55, green: 0.60, blue: 1.00)
        ],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )

    var body: some View {
        @Bindable var settings = model.settings

        ZStack(alignment: .topTrailing) {
            // Subtle top atmospheric Aurora halo inside dark frosted canvas
            RadialGradient(
                colors: [
                    Color(red: 0.55, green: 0.60, blue: 1.00).opacity(0.14),
                    Color(red: 0.74, green: 0.51, blue: 0.95).opacity(0.07),
                    Color.clear
                ],
                center: .topTrailing,
                startRadius: 20,
                endRadius: 340
            )
            .allowsHitTesting(false)

            VStack(alignment: .leading, spacing: 14) {
                // Hero Header Bar
                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [
                                        Color(red: 0.36, green: 0.64, blue: 1.0),
                                        Color(red: 0.74, green: 0.46, blue: 0.98)
                                    ],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                            .frame(width: 36, height: 36)
                            .overlay {
                                RoundedRectangle(cornerRadius: 11, style: .continuous)
                                    .strokeBorder(auroraAccent.opacity(0.75), lineWidth: 1.0)
                            }
                            .shadow(color: Color(red: 0.55, green: 0.60, blue: 1.00).opacity(0.32), radius: 8, y: 2)
                        Image(systemName: "waveform.path.ecg.rectangle")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundStyle(.white)
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 7) {
                            Text("SendWave")
                                .font(.system(size: 16, weight: .bold, design: .rounded))
                                .lineLimit(1)
                            Text(settings.portalAnimationMode.shortTitle)
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.85))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(auroraAccent.opacity(0.28), in: Capsule())
                                .fixedSize()
                        }
                        HStack(spacing: 5) {
                            Circle()
                                .fill(model.portalServerStatus.connectedDevices.isEmpty ? Color.secondary.opacity(0.55) : Color.green)
                                .frame(width: 6, height: 6)
                            Text(headerSubtitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                    .layoutPriority(1)

                    Spacer(minLength: 6)

                    let quickTargets = quickSendTargetIds
                    if !quickTargets.isEmpty {
                        Button {
                            let clip = settings.clipboardShareEnabled && !model.portalClipboardNote.isEmpty ? model.portalClipboardNote : nil
                            model.pickAndSendFiles(toTargetIds: quickTargets, clipboardText: clip)
                        } label: {
                            Label("Send Files…", systemImage: "paperplane.fill")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 11)
                                .padding(.vertical, 6)
                                .background(auroraAccent, in: Capsule())
                                .foregroundStyle(.white)
                        }
                        .buttonStyle(.plain)
                        .contentShape(Capsule())
                        .help("Pick files to send to connected/selected devices")
                    }

                    if !inStandaloneWindow, let onOpenInWindow {
                        Button {
                            onOpenInWindow()
                        } label: {
                            Image(systemName: "macwindow.on.rectangle")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(.secondary)
                                .frame(width: 28, height: 28)
                                .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .overlay {
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .strokeBorder(.white.opacity(0.14), lineWidth: 0.75)
                                }
                        }
                        .buttonStyle(.plain)
                        .contentShape(Rectangle())
                        .help("Pop out into standalone window")
                    }

                    Button {
                        model.setListeningEnabled(!model.isListening)
                    } label: {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(model.isListening ? .green : .orange)
                                .frame(width: 7, height: 7)
                            Text(model.isListening ? "Active" : "Paused")
                                .font(.caption.weight(.semibold))
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 5.5)
                        .background(
                            (model.isListening ? Color.green : Color.orange).opacity(0.16),
                            in: Capsule()
                        )
                        .overlay {
                            Capsule()
                                .strokeBorder((model.isListening ? Color.green : Color.orange).opacity(0.38), lineWidth: 0.85)
                        }
                    }
                    .buttonStyle(.plain)
                    .contentShape(Capsule())
                }

                Picker("", selection: $model.selectedTab) {
                    ForEach(MenuTab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .controlSize(.large)
                .labelsHidden()

                ScrollView(.vertical, showsIndicators: false) {
                    switch model.selectedTab {
                    case .controls:
                        controlsTab(settings: settings)
                    case .portal:
                        PortalHubView(model: model, settings: settings)
                    case .tuning:
                        tuningTab(settings: settings)
                    case .calibrate:
                        EdgeGlassCard {
                            CalibrationView(
                                telemetry: model.telemetry,
                                edgeWidth: settings.edgeWidth,
                                leftRole: settings.leftRole,
                                rightRole: settings.rightRole,
                                portalEdge: $settings.portalEdge
                            )
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                HStack(spacing: 10) {
                    Text("⌥⌘E Pause  ·  ⌥⌘P Preview Portal  ·  ⌥⌘D Animation Studio")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Spacer(minLength: 6)
                    Button("Animation Studio") {
                        model.openPortalDebugWindow()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button("Quit") { NSApplication.shared.terminate(nil) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .keyboardShortcut("q")
                }
                .padding(.top, 2)
            }
            .padding(18)
        }
        .frame(
            minWidth: inStandaloneWindow ? 500 : 600,
            idealWidth: inStandaloneWindow ? 640 : 600,
            maxWidth: inStandaloneWindow ? .infinity : 600,
            minHeight: inStandaloneWindow ? 520 : 644,
            idealHeight: inStandaloneWindow ? 660 : 644,
            maxHeight: inStandaloneWindow ? .infinity : 644
        )
        .onAppear {
            model.refreshLevels()
        }
        .onChange(of: settings.previewEnabled) { _, _ in model.applyPreferences() }
        .onChange(of: settings.hotkeyEnabled) { _, _ in model.applyPreferences() }
        .onChange(of: settings.portalHotkeyEnabled) { _, _ in model.applyPreferences() }
    }

    private var quickSendTargetIds: [String] {
        let selected = Array(model.mesh.selectedTargetIds)
        if !selected.isEmpty { return selected }
        return model.mesh.allMeshPeers.filter { $0.status != .offline }.map(\.deviceId)
    }

    private var headerSubtitle: String {
        let onlinePeers = model.mesh.allMeshPeers.filter { $0.status != .offline }
        if !onlinePeers.isEmpty {
            return "Connected · " + onlinePeers.map(\.name).joined(separator: ", ")
        }
        if let first = model.portalServerStatus.connectedDevices.first {
            return "Portal linked · \(first)"
        }
        return model.status
    }

    @ViewBuilder
    private func controlsTab(settings: EdgeSettings) -> some View {
        @Bindable var settings = settings

        VStack(alignment: .leading, spacing: 12) {
            // Top 2-column Bento row: Display Brightness & System Volume
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 240), spacing: 12)],
                alignment: .leading,
                spacing: 12
            ) {
                EdgeGlassCard {
                    levelControl(
                        title: "Brightness",
                        systemImage: AdjustmentKind.brightness.symbolName(for: model.brightnessPreview),
                        tint: Color(red: 1.0, green: 0.78, blue: 0.25),
                        kind: .brightness,
                        value: model.brightnessPreview,
                        subtitle: "Built-in Display",
                        trailingMuteButton: false
                    )
                }

                EdgeGlassCard {
                    levelControl(
                        title: "Volume",
                        systemImage: AdjustmentKind.volume.symbolName(for: model.volumePreview, isMuted: model.isMuted),
                        tint: Color(red: 0.35, green: 0.78, blue: 1.0),
                        kind: .volume,
                        value: model.volumePreview,
                        subtitle: model.audioDeviceName ?? "Audio Output",
                        trailingMuteButton: true
                    )
                }
            }

            if model.keyboardAvailable {
                EdgeGlassCard {
                    levelControl(
                        title: "Keyboard Backlight",
                        systemImage: AdjustmentKind.keyboardBrightness.symbolName(for: model.keyboardBrightnessPreview),
                        tint: Color(red: 0.78, green: 0.62, blue: 1.0),
                        kind: .keyboardBrightness,
                        value: model.keyboardBrightnessPreview,
                        subtitle: "Backlit Keys",
                        trailingMuteButton: false
                    )
                }
            }

            // Bottom 2-column Bento row: Haptics & HUD Preferences
            let hStackCols = [GridItem(.adaptive(minimum: 240), spacing: 12)]
            LazyVGrid(columns: hStackCols, alignment: .leading, spacing: 12) {
                EdgeGlassCard {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Image(systemName: "water.waves")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.purple)
                            Text("Tactile Haptics")
                                .font(.caption.weight(.semibold))
                            Spacer()
                            Toggle("", isOn: $settings.hapticsEnabled)
                                .toggleStyle(.switch)
                                .controlSize(.small)
                                .labelsHidden()
                        }

                        VStack(alignment: .leading, spacing: 5) {
                            Text("Vibration Strength")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Picker("", selection: $settings.hapticIntensity) {
                                ForEach(HapticIntensity.allCases) { level in
                                    Text(level.title).tag(level)
                                }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .controlSize(.small)
                            .disabled(!settings.hapticsEnabled)
                        }
                        .onChange(of: settings.hapticIntensity) { _, _ in
                            model.previewHapticIntensity()
                        }
                    }
                }

                EdgeGlassCard {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Image(systemName: "macwindow.badge.plus")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.cyan)
                            Text("Overlay & Startup")
                                .font(.caption.weight(.semibold))
                        }

                        Toggle("On-top preview HUD pill", isOn: $settings.previewEnabled)
                            .font(.caption)

                        Toggle(
                            "Launch SendWave at login",
                            isOn: Binding(
                                get: { settings.launchAtLoginEnabled },
                                set: { settings.setLaunchAtLogin($0) }
                            )
                        )
                        .font(.caption)

                        if let note = settings.launchAtLoginStatusNote {
                            Text(note)
                                .font(.caption2)
                                .foregroundStyle(.orange)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func tuningTab(settings: EdgeSettings) -> some View {
        @Bindable var settings = settings

        VStack(alignment: .leading, spacing: 12) {
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 240), spacing: 12)],
                alignment: .leading,
                spacing: 12
            ) {
                EdgeGlassCard {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("Left Trackpad Edge")
                                .font(.caption.weight(.semibold))
                            Spacer()
                            Toggle("Invert", isOn: $settings.invertLeft)
                                .toggleStyle(.checkbox)
                                .font(.caption)
                        }
                        Picker("", selection: $settings.leftRole) {
                            ForEach(EdgeRole.allCases) { role in
                                Text(role.title).tag(role)
                            }
                        }
                        .labelsHidden()
                    }
                }

                EdgeGlassCard {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("Right Trackpad Edge")
                                .font(.caption.weight(.semibold))
                            Spacer()
                            Toggle("Invert", isOn: $settings.invertRight)
                                .toggleStyle(.checkbox)
                                .font(.caption)
                        }
                        Picker("", selection: $settings.rightRole) {
                            ForEach(EdgeRole.allCases) { role in
                                Text(role.title).tag(role)
                            }
                        }
                        .labelsHidden()
                    }
                }
            }

            HStack {
                Text("Hold ⌥ Option while sliding on trackpad edges for 0.25× micro-precision.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button {
                    settings.swapEdges()
                } label: {
                    Label("Swap Left & Right", systemImage: "arrow.left.arrow.right")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 240), spacing: 12)],
                alignment: .leading,
                spacing: 12
            ) {
                EdgeGlassCard {
                    VStack(alignment: .leading, spacing: 10) {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("Edge zone width")
                                    .font(.caption.weight(.medium))
                                Spacer()
                                Text("\(Int((settings.edgeWidth * 100).rounded()))%")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            Slider(value: $settings.edgeWidth, in: 0.02...0.08, step: 0.005)
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("Slide sensitivity")
                                    .font(.caption.weight(.medium))
                                Spacer()
                                Text(String(format: "%.2gx", settings.sensitivity))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            Slider(value: $settings.sensitivity, in: 0.5...2.0, step: 0.1)
                        }

                        Toggle("Double-tap volume edge to mute", isOn: $settings.doubleTapMuteEnabled)
                            .font(.caption)
                    }
                }

                EdgeGlassCard {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Menu Bar & Hotkeys")
                            .font(.caption.weight(.semibold))

                        HStack {
                            Text("Icon style")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Picker("", selection: $settings.menuBarReadoutMode) {
                                ForEach(MenuBarReadoutMode.allCases) { mode in
                                    Text(mode.title).tag(mode)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 140)
                        }

                        Toggle("Global pause hotkey (⌥⌘E)", isOn: $settings.hotkeyEnabled)
                            .font(.caption)

                        Toggle("Portal preview hotkey (⌥⌘P)", isOn: $settings.portalHotkeyEnabled)
                            .font(.caption)
                    }
                }
            }
        }
    }

    private func levelControl(
        title: String,
        systemImage: String,
        tint: Color,
        kind: AdjustmentKind,
        value: Double,
        subtitle: String?,
        trailingMuteButton: Bool
    ) -> some View {
        let percent = Int((min(1, max(0, value)) * 100).rounded())
        let binding = Binding<Double>(
            get: { value },
            set: { model.updateSliderAdjustment(for: kind, to: $0) }
        )

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: systemImage)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 28, height: 28)
                    .background(tint.opacity(0.18), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                    if let subtitle {
                        Text(subtitle)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer()

                if trailingMuteButton {
                    Button {
                        model.toggleMute()
                    } label: {
                        Image(systemName: model.isMuted ? "speaker.slash.fill" : "speaker.wave.2")
                            .font(.caption)
                            .foregroundStyle(model.isMuted ? .orange : .secondary)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .help(model.isMuted ? "Unmute" : "Mute")
                }

                Text("\(percent)%")
                    .font(.system(size: 16, weight: .bold, design: .rounded).monospacedDigit())
                    .foregroundStyle(.white)
            }

            Slider(value: binding, in: 0...1) { editing in
                if editing {
                    model.beginSliderAdjustment(for: kind)
                } else {
                    model.endSliderAdjustment(for: kind)
                }
            }
            .tint(tint)
        }
    }
}

private struct EdgeGlassCard<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        content()
            .padding(13)
            .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(.white.opacity(0.065), in: RoundedRectangle(cornerRadius: 15, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 15, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [.white.opacity(0.18), .white.opacity(0.06)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 0.85
                    )
            }
    }
}
