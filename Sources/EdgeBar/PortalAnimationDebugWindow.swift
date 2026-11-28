import AppKit
import EdgeBarCore
import Observation
import SwiftUI

@MainActor
@Observable
final class PortalDebugStudioState {
    var progressValue: Double = 0.45
    var yValue: Double = 0.48
    var phaseSeed: Double = 0.0
    var fileCount: Int = 1
    var simulateOverBudget: Bool = false
    var simulateJitter: Bool = false
    var forceReduceMotion: Bool = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    var forceReduceTransparency: Bool = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
}

/// Persistent floating inspector window (`EdgePortal Animation Studio`) so users can trigger every
/// state machine transition, scrub `progress` and `y` sliders, simulate 50 ms jitter, and toggle
/// Reduce Motion / Reduce Transparency while watching the `.screenSaver` edge portal live.
@MainActor
final class PortalDebugWindowController {
    private var window: NSWindow?
    private var jitterTask: Task<Void, Never>?
    private let studioState = PortalDebugStudioState()

    func show(model: EdgeBarModel) {
        if let existing = window {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let content = PortalAnimationDebugView(
            model: model,
            studio: studioState,
            onJitterConfigChanged: { [weak self, weak model] enabled in
                guard let self, let model else { return }
                self.updateJitterSimulation(enabled: enabled, model: model)
            }
        )
        let hosting = NSHostingController(rootView: content)
        let win = NSWindow(contentViewController: hosting)
        win.title = "SendWave Animation Studio"
        win.styleMask = [.titled, .closable, .miniaturizable]
        win.setContentSize(NSSize(width: 430, height: 610))
        win.isReleasedWhenClosed = false
        win.center()
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.window = win
    }

    private func updateJitterSimulation(enabled: Bool, model: EdgeBarModel) {
        jitterTask?.cancel()
        jitterTask = nil
        guard enabled else { return }

        jitterTask = Task { @MainActor [weak self, weak model] in
            var step = 0
            while !Task.isCancelled {
                // Deliberately send coarse 50 ms bursts (20 Hz) to verify invisible spring smoothing.
                try? await Task.sleep(for: .milliseconds(50))
                guard !Task.isCancelled, let self, let model else { break }
                step += 1
                let phase = Double(step) * 0.16
                let noisyP = min(1.0, max(0.0, 0.50 + 0.44 * sin(phase)))
                let noisyY = min(0.88, max(0.12, self.studioState.yValue + 0.18 * cos(phase * 0.7)))
                model.portal.scrubDebug(
                    progress: noisyP,
                    y: noisyY,
                    edge: model.settings.portalEdge,
                    seed: self.studioState.phaseSeed
                )
            }
        }
    }
}

private struct PortalAnimationDebugView: View {
    @Bindable var model: EdgeBarModel
    @Bindable var studio: PortalDebugStudioState
    let onJitterConfigChanged: (Bool) -> Void

    private let spec = EdgePortalAnimationSpec.shared

    var body: some View {
        @Bindable var settings = model.settings
        let frame = model.portal.state.latestFrame

        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("SendWave Animation Studio")
                            .font(.headline)
                        Text("1 rotation / \(String(format: "%.1fs", spec.rotationPeriodSeconds)) · \(spec.paletteHex.count)-stop Apple palette")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Picker("", selection: $settings.portalEdge) {
                        ForEach(PortalEdge.allCases) { edge in
                            Text(edge.shortTitle).tag(edge)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 175)
                }

                GroupBox("Animation Mode (Spec v2 + Capability Auto-Fallback)") {
                    VStack(alignment: .leading, spacing: 8) {
                        Picker("", selection: $settings.portalAnimationMode) {
                            ForEach(PortalAnimationMode.allCases) { mode in
                                Text(mode.title).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .onChange(of: settings.portalAnimationMode) { _, newMode in
                            model.portal.setAnimationMode(newMode)
                        }

                        HStack {
                            Stepper("File stack count: \(studio.fileCount)", value: $studio.fileCount, in: 1...8)
                                .font(.caption)
                                .onChange(of: studio.fileCount) { _, count in
                                    model.portal.setTransferContext(deviceLabel: "To Galaxy S25", fileCount: count)
                                }
                            Spacer()
                            if model.portal.state.didAutoDowngrade {
                                Label("Auto-Fallback -> Aurora", systemImage: "exclamationmark.triangle.fill")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.orange)
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }

                GroupBox("State Machine (Interruptible Springs)") {
                    LazyVGrid(
                        columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())],
                        spacing: 8
                    ) {
                        ForEach(PortalAnimationState.allCases) { st in
                            let isCurrent = model.portal.state.currentState == st
                            Button {
                                studio.simulateJitter = false
                                onJitterConfigChanged(false)
                                model.portal.triggerDebugState(
                                    st,
                                    edge: settings.portalEdge,
                                    progress: studio.progressValue,
                                    y: studio.yValue,
                                    seed: studio.phaseSeed
                                )
                            } label: {
                                Text(st.title)
                                    .font(.caption.weight(isCurrent ? .bold : .medium))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 6)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(isCurrent ? .accentColor : .secondary.opacity(0.32))
                        }
                    }
                    .padding(.vertical, 4)

                    HStack(spacing: 8) {
                        Button {
                            studio.simulateJitter = false
                            onJitterConfigChanged(false)
                            model.portal.runDebugFullSequence(edge: settings.portalEdge)
                        } label: {
                            Label("Play Full Sequence", systemImage: "play.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)

                        Button {
                            studio.simulateJitter = false
                            onJitterConfigChanged(false)
                            model.portal.runDebugCancelMidFlight(edge: settings.portalEdge)
                        } label: {
                            Label("Mid-Flight Cancel", systemImage: "arrow.uturn.backward")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                    }
                    .padding(.top, 4)
                }

                GroupBox("Live Parameters & Phase Sync Seed") {
                    VStack(alignment: .leading, spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text("Progress (Card Scale 0.30 → 1.00)")
                                    .font(.caption)
                                Spacer()
                                Text(String(format: "%.2f", studio.progressValue))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            Slider(value: $studio.progressValue, in: 0...1)
                                .onChange(of: studio.progressValue) { _, newValue in
                                    guard !studio.simulateJitter else { return }
                                    model.portal.scrubDebug(
                                        progress: newValue,
                                        y: studio.yValue,
                                        edge: settings.portalEdge,
                                        seed: studio.phaseSeed
                                    )
                                }
                        }

                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text("Position Y / X (Critically Damped)")
                                    .font(.caption)
                                Spacer()
                                Text(String(format: "%.2f", studio.yValue))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            Slider(value: $studio.yValue, in: 0...1)
                                .onChange(of: studio.yValue) { _, newValue in
                                    guard !studio.simulateJitter else { return }
                                    model.portal.scrubDebug(
                                        progress: studio.progressValue,
                                        y: newValue,
                                        edge: settings.portalEdge,
                                        seed: studio.phaseSeed
                                    )
                                }
                        }

                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text("Gradient Phase Seed (rad)")
                                    .font(.caption)
                                Spacer()
                                Text(String(format: "%.2f", studio.phaseSeed))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                Button("Random") {
                                    studio.phaseSeed = Double.random(in: 0...(2 * .pi))
                                    model.portal.scrubDebug(
                                        progress: studio.progressValue,
                                        y: studio.yValue,
                                        edge: settings.portalEdge,
                                        seed: studio.phaseSeed
                                    )
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                            }
                            Slider(value: $studio.phaseSeed, in: 0...(2 * .pi))
                        }
                    }
                    .padding(.vertical, 4)
                }

                GroupBox("Smoothing & Accessibility Tests") {
                    VStack(alignment: .leading, spacing: 8) {
                        Toggle("Simulate 50 ms network jitter (20 Hz burst stream)", isOn: $studio.simulateJitter)
                            .onChange(of: studio.simulateJitter) { _, enabled in
                                onJitterConfigChanged(enabled)
                            }

                        Toggle("Reduce Motion (override)", isOn: $studio.forceReduceMotion)
                            .onChange(of: studio.forceReduceMotion) { _, val in
                                model.portal.debugReduceMotionOverride = val
                            }

                        Toggle("Reduce Transparency (flat glow override)", isOn: $studio.forceReduceTransparency)
                            .onChange(of: studio.forceReduceTransparency) { _, val in
                                model.portal.debugReduceTransparencyOverride = val
                            }
                        Toggle("Simulate frame overrun (>8 ms for 2 s auto-fallback)", isOn: $studio.simulateOverBudget)
                            .onChange(of: studio.simulateOverBudget) { _, val in
                                model.portal.setSimulateOverBudget(val)
                            }
                    }
                    .font(.caption)
                    .padding(.vertical, 2)
                }

                GroupBox("Live Telemetry") {
                    Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 4) {
                        GridRow {
                            Text("State").foregroundStyle(.secondary)
                            Text(frame.state.rawValue).font(.caption.monospaced())
                            Text("FPS").foregroundStyle(.secondary)
                            Text(String(format: "%.0f Hz", model.portal.state.debugFPS))
                                .font(.caption.monospacedDigit())
                        }
                        GridRow {
                            Text("Mode").foregroundStyle(.secondary)
                            Text(model.portal.state.resolvedMode.shortTitle).font(.caption.monospaced())
                            Text("Frame Time").foregroundStyle(.secondary)
                            Text(String(format: "%.2f ms", model.portal.state.frameDurationMs))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(model.portal.state.frameDurationMs > 8.0 ? .orange : .primary)
                        }
                        GridRow {
                            Text("Ring Scale").foregroundStyle(.secondary)
                            Text(String(format: "%.3f", frame.ringScale)).font(.caption.monospacedDigit())
                            Text("Card Scale").foregroundStyle(.secondary)
                            Text(String(format: "%.3f", frame.cardScale)).font(.caption.monospacedDigit())
                        }
                        GridRow {
                            Text("Glow ×Breath").foregroundStyle(.secondary)
                            Text(String(format: "%.3f", frame.glowIntensity)).font(.caption.monospacedDigit())
                            Text("Checkmark").foregroundStyle(.secondary)
                            Text(String(format: "%.2f", frame.checkmarkProgress)).font(.caption.monospacedDigit())
                        }
                    }
                    .font(.caption)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 2)
                }
            }
            .padding(16)
        }
        .frame(width: 430, height: 610)
    }
}
