import AppKit
import EdgeBarCore
import Observation
import SwiftUI

extension AdjustmentKind {
    var accentColor: Color {
        switch self {
        case .brightness: Color(red: 1.0, green: 0.78, blue: 0.25)
        case .volume: Color(red: 0.35, green: 0.78, blue: 1.0)
        case .keyboardBrightness: Color(red: 0.78, green: 0.62, blue: 1.0)
        }
    }
}

@MainActor
@Observable
final class PreviewHUDState {
    var kind: AdjustmentKind = .brightness
    var value: Double = 0
    var startValue: Double = 0
    var isMuted: Bool = false
    var deviceLabel: String?

    var summary: LevelDeltaSummary {
        LevelDeltaSummary.compute(value: value, startValue: startValue)
    }
}

/// Manages a non-activating, always-on-top floating pill HUD showing the active
/// level percentage and how much it changed during the adjustment.
@MainActor
final class PreviewHUDController {
    private let state = PreviewHUDState()
    private var panel: NonActivatingHUDPanel?
    private var hostingView: NSHostingView<FloatingPillHUDView>?
    private var hideTask: Task<Void, Never>?
    private var hideGeneration = 0
    private var visibleKind: AdjustmentKind?

    func isVisible(for kind: AdjustmentKind) -> Bool {
        visibleKind == kind && (panel?.isVisible ?? false)
    }

    func show(
        kind: AdjustmentKind,
        value: Double,
        startValue: Double,
        isMuted: Bool = false,
        deviceLabel: String? = nil
    ) {
        state.kind = kind
        state.value = min(1, max(0, value))
        state.startValue = min(1, max(0, startValue))
        state.isMuted = isMuted
        state.deviceLabel = deviceLabel
        visibleKind = kind

        hideTask?.cancel()
        hideGeneration &+= 1

        let panel = ensurePanel()
        position(panel)

        let shouldFadeIn = !panel.isVisible || panel.alphaValue < 0.99
        panel.orderFrontRegardless()
        if shouldFadeIn {
            if !panel.isVisible { panel.alphaValue = 0 }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.14
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().alphaValue = 1
            }
        }

        scheduleAutoHide()
    }

    func dismissImmediately() {
        hideTask?.cancel()
        hideGeneration &+= 1
        visibleKind = nil
        panel?.orderOut(nil)
    }

    private func scheduleAutoHide() {
        let expectedGeneration = hideGeneration
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1350))
            guard !Task.isCancelled, let self else { return }
            self.fadeOut(generation: expectedGeneration)
        }
    }

    private func fadeOut(generation: Int) {
        guard generation == hideGeneration, let panel, panel.isVisible else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.24
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, generation == self.hideGeneration else { return }
                self.visibleKind = nil
                self.panel?.orderOut(nil)
            }
        }
    }

    private func ensurePanel() -> NonActivatingHUDPanel {
        if let panel {
            return panel
        }

        let hostingView = NSHostingView(rootView: FloatingPillHUDView(state: state))
        hostingView.sizingOptions = []
        let size = CGSize(width: 324, height: 96)

        let panel = NonActivatingHUDPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.contentView = hostingView
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        panel.hidesOnDeactivate = false
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 3)
        panel.ignoresMouseEvents = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.animationBehavior = .none

        self.panel = panel
        self.hostingView = hostingView
        return panel
    }

    private func position(_ panel: NSPanel) {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        guard let screen else { return }

        let visible = screen.visibleFrame
        let size = panel.frame.size
        let x = ((visible.midX - size.width / 2) * 2).rounded() / 2
        let y = ((visible.maxY - size.height - 8) * 2).rounded() / 2
        panel.setFrameOrigin(NSPoint(x: x, y: y))
    }
}

private final class NonActivatingHUDPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private struct FloatingPillHUDView: View {
    let state: PreviewHUDState

    var body: some View {
        let summary = state.summary
        let currentFraction = min(1, max(0, state.value))
        let startFraction = min(1, max(0, state.startValue))

        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 10) {
                Image(systemName: state.kind.symbolName(for: currentFraction, isMuted: state.isMuted))
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(state.kind.accentColor)
                    .frame(width: 22)
                    .contentTransition(.symbolEffect(.replace))

                VStack(alignment: .leading, spacing: 1) {
                    Text(state.kind.title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.primary)
                    if let device = state.deviceLabel, state.kind == .volume {
                        Text(state.isMuted ? "\(device) · Muted" : device)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 8)

                DeltaBadge(delta: summary.deltaPercent)

                Text("\(summary.currentPercent)%")
                    .font(.system(size: 15, weight: .bold).monospacedDigit())
                    .foregroundStyle(.primary)
                    .frame(minWidth: 42, alignment: .trailing)
            }

            GeometryReader { proxy in
                let width = max(1, proxy.size.width)
                let fillWidth = max(currentFraction > 0 ? 6 : 0, width * currentFraction)
                let markerX = min(max(2, width * startFraction), width - 2)

                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(.primary.opacity(0.14))

                    Capsule()
                        .fill(
                            LinearGradient(
                                colors: [state.kind.accentColor.opacity(0.85), state.kind.accentColor],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                        .frame(width: fillWidth)

                    if summary.deltaPercent != 0 {
                        Capsule()
                            .fill(.primary.opacity(0.65))
                            .frame(width: 2, height: 10)
                            .offset(x: markerX - 1)
                    }
                }
            }
            .frame(height: 6)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(width: 292)
        .background {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(.white.opacity(0.22), lineWidth: 0.75)
                }
        }
        .shadow(color: .black.opacity(0.26), radius: 14, y: 6)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(width: 324, height: 96, alignment: .top)
    }
}

private struct DeltaBadge: View {
    let delta: Int

    var body: some View {
        let color: Color = delta > 0 ? .green : (delta < 0 ? .orange : .secondary)
        let prefix = delta > 0 ? "+" : ""
        let icon = delta > 0 ? "arrow.up" : (delta < 0 ? "arrow.down" : "minus")

        HStack(spacing: 3) {
            Image(systemName: icon)
                .font(.system(size: 8.5, weight: .bold))
            Text("\(prefix)\(delta)%")
                .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
        }
        .foregroundStyle(color)
        .padding(.horizontal, 6)
        .padding(.vertical, 2.5)
        .background(color.opacity(0.16), in: Capsule())
    }
}
