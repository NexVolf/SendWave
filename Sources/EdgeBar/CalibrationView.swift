import EdgeBarCore
import SwiftUI

/// Displays configured trackpad edge zones, live touch telemetry, and Portal screen-edge selection.
struct CalibrationView: View {
    let telemetry: TouchTelemetry
    let edgeWidth: Double
    let leftRole: EdgeRole
    let rightRole: EdgeRole
    @Binding var portalEdge: PortalEdge

    private let portalRainbow = LinearGradient(
        colors: [.cyan, .blue, .purple, .pink, .orange, .yellow],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(.quaternary.opacity(0.35))
                    .overlay {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(.secondary.opacity(0.3), lineWidth: 1)
                    }

                GeometryReader { proxy in
                    let w = proxy.size.width
                    let h = proxy.size.height
                    let bandWidth = max(6, w * edgeWidth)

                    if leftRole != .off {
                        Rectangle()
                            .fill(roleColor(leftRole).opacity(telemetry.side == .left ? 0.34 : 0.16))
                            .frame(width: bandWidth, height: h)
                            .position(x: bandWidth / 2, y: h / 2)
                    }

                    if rightRole != .off {
                        Rectangle()
                            .fill(roleColor(rightRole).opacity(telemetry.side == .right ? 0.34 : 0.16))
                            .frame(width: bandWidth, height: h)
                            .position(x: w - bandWidth / 2, y: h / 2)
                    }

                    Rectangle()
                        .fill(.secondary.opacity(0.25))
                        .frame(width: 1, height: h)
                        .position(x: bandWidth, y: h / 2)
                    Rectangle()
                        .fill(.secondary.opacity(0.25))
                        .frame(width: 1, height: h)
                        .position(x: w - bandWidth, y: h / 2)

                    // Highlight the active EdgePortal screen entry edge.
                    portalEdgeMarker(width: w, height: h)

                    HStack {
                        Text(leftRole.shortTitle)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(rightRole.shortTitle)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 8)

                    if let x = telemetry.x, let y = telemetry.y {
                        let px = min(max(6, CGFloat(x) * w), w - 6)
                        let py = min(max(6, (1 - CGFloat(y)) * h), h - 6)
                        Circle()
                            .fill(phaseColor(telemetry.phase))
                            .frame(width: 12, height: 12)
                            .overlay(Circle().strokeBorder(.white, lineWidth: 1.5))
                            .shadow(color: phaseColor(telemetry.phase).opacity(0.5), radius: 5)
                            .position(x: px, y: py)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .frame(height: 154)

            HStack {
                Circle()
                    .fill(phaseColor(telemetry.phase))
                    .frame(width: 7, height: 7)
                Text(telemetry.statusNote)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                if let x = telemetry.x, let y = telemetry.y {
                    Text(String(format: "%.2f, %.2f", x, y))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            Divider()

            HStack {
                Text("Portal edge")
                    .font(.caption)
                Spacer()
                Picker("", selection: $portalEdge) {
                    ForEach(PortalEdge.allCases) { edge in
                        Text(edge.shortTitle).tag(edge)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 182)
            }

            Text("Rainbow edge shows where the EdgePortal doorway opens on screen.")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
    }

    @ViewBuilder
    private func portalEdgeMarker(width w: CGFloat, height h: CGFloat) -> some View {
        switch portalEdge {
        case .left:
            Capsule()
                .fill(portalRainbow)
                .frame(width: 4, height: h * 0.52)
                .position(x: 2, y: h / 2)
        case .right:
            Capsule()
                .fill(portalRainbow)
                .frame(width: 4, height: h * 0.52)
                .position(x: w - 2, y: h / 2)
        case .top:
            Capsule()
                .fill(portalRainbow)
                .frame(width: w * 0.44, height: 4)
                .position(x: w / 2, y: 2)
        }
    }

    private func roleColor(_ role: EdgeRole) -> Color {
        switch role {
        case .brightness: Color(red: 1.0, green: 0.78, blue: 0.25)
        case .volume: Color(red: 0.35, green: 0.78, blue: 1.0)
        case .keyboardBrightness: Color(red: 0.78, green: 0.62, blue: 1.0)
        case .off: .secondary
        }
    }

    private func phaseColor(_ phase: TouchPhase) -> Color {
        switch phase {
        case .sliding: .green
        case .waitingThreshold: .yellow
        case .blockedMultiTouch, .blockedOffEdge, .blockedDisabled: .orange
        case .outsideEdge: .secondary
        case .idle: .clear
        }
    }
}
