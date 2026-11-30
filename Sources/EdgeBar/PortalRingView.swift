import AppKit
import EdgeBarCore
import Observation
import SwiftUI

struct PortalCardMetadata: Equatable {
    let id: String
    let name: String
    let sizeBytes: Int64
    let mime: String
    let thumbnailImage: NSImage?
    let badgeText: String

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)
    }
}

@MainActor
@Observable
final class PortalVisualState {
    let driver: PortalSimulationDriver

    var isPresented: Bool = false
    var edge: PortalEdge = .left
    var currentState: PortalAnimationState = .idle
    var transferPercent: Int = 0
    var completedPath: String?
    var card: PortalCardMetadata?
    var debugFPS: Double = 0
    var resolvedMode: PortalAnimationMode = .auroraIsland
    var frameDurationMs: Double = 0
    var didAutoDowngrade: Bool = false
    var latestFrame: PortalRenderFrame

    init(driver: PortalSimulationDriver = PortalSimulationDriver()) {
        self.driver = driver
        self.latestFrame = driver.currentFrame()
    }
}

/// Composite ProMotion 120 Hz EdgePortal view pairing the Liquid Glass Metal ripple shader
/// (`PortalShaders.metal`), subtle water-wave specular crests, and the flush-edge glassy card.
struct PortalRingView: View {
    let state: PortalVisualState

    private let spec = EdgePortalAnimationSpec.shared

    var body: some View {
        GeometryReader { proxy in
            TimelineView(.animation(minimumInterval: 1.0 / 120.0, paused: !state.isPresented)) { timeline in
                PortalStageContent(
                    canvasSize: proxy.size,
                    timeSec: timeline.date.timeIntervalSinceReferenceDate,
                    state: state,
                    spec: spec
                )
            }
        }
    }
}

private struct PortalStageContent: View {
    let canvasSize: CGSize
    let timeSec: TimeInterval
    let state: PortalVisualState
    let spec: EdgePortalAnimationSpec

    var body: some View {
        // Touch `state.latestFrame.state` so monitor-loop updates also invalidate the view if needed.
        let frame = state.latestFrame.state == .idle
            ? state.driver.stepAndSample()
            : state.driver.stepAndSample()
        let anchor = PortalProgressMath.portalCenter(
            in: canvasSize,
            edge: frame.edge,
            normalizedPosition: frame.normalizedY,
            ringSpan: CGFloat(spec.geometry.ringSpanPt)
        )

        ZStack(alignment: .topLeading) {
            // 1. Primary 120 Hz Metal Liquid Glass / SDF Metaball / Aurora Border shader layer.
            PortalMetalLayerView(driver: state.driver, isActive: state.isPresented)
                .applyOptionalSwiftUIMetalHook(
                    timeSec: timeSec,
                    grainAmp: Float(spec.geometry.grainAmplitude)
                )

            // 2. Subtle synchronized Liquid Glass concentric ripple caustic arcs (Liquid Glass Merge).
            if frame.mode == .liquidMerge, !frame.reduceMotion, !frame.reduceTransparency, frame.ringScale > 0.05 {
                LiquidRippleCrestCanvas(
                    canvasSize: canvasSize,
                    anchor: anchor,
                    edge: frame.edge,
                    elapsedSeconds: frame.elapsedSeconds,
                    ringScale: frame.ringScale,
                    glowIntensity: frame.glowIntensity,
                    splashIntensity: frame.successFlash
                )
                .allowsHitTesting(false)
            }

            // 3. Liquid Glass edge card OR Centered Aurora Island progress & mini-preview card.
            if frame.mode == .auroraIsland, let card = state.card, frame.isVisible {
                AuroraIslandMorphPill(
                    card: card,
                    frame: frame,
                    transferPercent: state.transferPercent
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            } else if let card = state.card, frame.cardOpacity > 0.01 {
                let isCommitted = frame.state == .commit || frame.state == .success
                let cardCenter = liquidDropletCardCenter(
                    anchor: anchor,
                    edge: frame.edge,
                    canvasSize: canvasSize,
                    progress: frame.progress,
                    scale: frame.cardScale,
                    committed: isCommitted
                )

                PortalFileCardView(
                    card: card,
                    frame: frame,
                    transferPercent: state.transferPercent
                )
                .scaleEffect(frame.cardScale)
                .rotation3DEffect(
                    .degrees(tiltSign(for: frame.edge) * frame.cardTiltDegrees * 0.55),
                    axis: tiltAxis(for: frame.edge),
                    perspective: 0.42
                )
                .opacity(frame.cardOpacity)
                .position(cardCenter)
                .mask {
                    Rectangle().frame(width: canvasSize.width, height: canvasSize.height)
                }
            }

            // 4. Floating glass checkmark badge on completion when card settles/clears.
            if (frame.state == .success || frame.checkmarkProgress > 0.02), state.card == nil {
                let badgePos: CGPoint = frame.mode == .auroraIsland
                    ? CGPoint(x: canvasSize.width * 0.5, y: canvasSize.height * 0.5)
                    : CGPoint(
                        x: anchor.x + (frame.edge == .left ? 68 : (frame.edge == .right ? -68 : 0)),
                        y: anchor.y + (frame.edge == .top ? 68 : 0)
                    )
                SuccessCheckmarkBadge(progress: frame.checkmarkProgress)
                    .position(badgePos)
            }
        }
    }

    private func liquidDropletCardCenter(
        anchor: CGPoint,
        edge: PortalEdge,
        canvasSize: CGSize,
        progress: Double,
        scale: Double,
        committed: Bool
    ) -> CGPoint {
        let minDim = min(canvasSize.width, canvasSize.height)
        let stretch = CGFloat(0.04 + 0.32 * min(1.05, max(0.0, progress))) * minDim
        let extraCommit: CGFloat = committed ? 34 : 0
        switch edge {
        case .left:
            return CGPoint(x: max(76 * CGFloat(scale), stretch + extraCommit), y: anchor.y)
        case .right:
            return CGPoint(x: min(canvasSize.width - 76 * CGFloat(scale), canvasSize.width - stretch - extraCommit), y: anchor.y)
        case .top:
            return CGPoint(x: anchor.x, y: max(66 * CGFloat(scale), stretch + extraCommit))
        }
    }

    private func flushCardCenter(
        anchor: CGPoint,
        edge: PortalEdge,
        canvasSize: CGSize,
        slideRatio: Double,
        scale: Double,
        committed: Bool
    ) -> CGPoint {
        let halfCardW: CGFloat = 78 * max(0.35, CGFloat(scale))
        let halfCardH: CGFloat = 68 * max(0.35, CGFloat(scale))
        let p = max(0.0, min(1.15, slideRatio))
        // During drag-in, card kisses/hugs the bezel closely (like macOS right-edge screenshot);
        // on commit/drop it glides fully into view cleanly.
        let inwardOffset: CGFloat = committed
            ? (edge == .top ? halfCardH + 28 : halfCardW + 28)
            : (-halfCardW + 18 + (edge == .top ? (halfCardH + 22) : (halfCardW + 16)) * CGFloat(p))

        switch edge {
        case .left:
            return CGPoint(x: max(halfCardW - 12, inwardOffset), y: anchor.y)
        case .right:
            return CGPoint(x: min(canvasSize.width - halfCardW + 12, canvasSize.width - inwardOffset), y: anchor.y)
        case .top:
            return CGPoint(x: anchor.x, y: max(halfCardH - 12, inwardOffset))
        }
    }

    private func tiltAxis(for edge: PortalEdge) -> (x: CGFloat, y: CGFloat, z: CGFloat) {
        switch edge {
        case .left, .right: (0, 1, 0)
        case .top: (1, 0, 0)
        }
    }

    private func tiltSign(for edge: PortalEdge) -> Double {
        switch edge {
        case .left: 1.0
        case .right: -1.0
        case .top: -1.0
        }
    }
}

/// Renders crisp 120 Hz Apple Bloom Liquid Glass specular water-wave crests & white/rainbow ripples.
private struct LiquidRippleCrestCanvas: View {
    let canvasSize: CGSize
    let anchor: CGPoint
    let edge: PortalEdge
    let elapsedSeconds: Double
    let ringScale: Double
    let glowIntensity: Double
    let splashIntensity: Double

    var body: some View {
        Canvas { context, _ in
            let maxReach = CGFloat(170 + 165 * min(1.15, ringScale))
            for idx in 0..<5 {
                let speed = 0.54
                let phase = (elapsedSeconds * speed + Double(idx) * 0.20).truncatingRemainder(dividingBy: 1.0)
                let r = max(16.0, maxReach * CGFloat(phase))
                let fade = pow(1.0 - phase, 1.45) * min(1.0, glowIntensity) * 0.44
                guard fade > 0.01 else { continue }

                let rect = CGRect(
                    x: anchor.x - r * (edge == .top ? 1.36 : 0.94),
                    y: anchor.y - r * (edge == .top ? 0.94 : 1.36),
                    width: r * 2.0 * (edge == .top ? 1.36 : 0.94),
                    height: r * 2.0 * (edge == .top ? 0.94 : 1.36)
                )
                context.stroke(
                    Path(ellipseIn: rect),
                    with: .linearGradient(
                        Gradient(colors: [
                            Color.white.opacity(fade * 1.25),
                            Color(red: 1.0, green: 0.48, blue: 0.58).opacity(fade * 0.80),
                            Color(red: 0.74, green: 0.51, blue: 0.95).opacity(fade * 0.85),
                            Color(red: 0.55, green: 0.72, blue: 1.00).opacity(fade * 0.85),
                            Color.white.opacity(fade * 0.95)
                        ]),
                        startPoint: CGPoint(x: rect.minX, y: rect.minY),
                        endPoint: CGPoint(x: rect.maxX, y: rect.maxY)
                    ),
                    style: StrokeStyle(lineWidth: idx % 2 == 0 ? 1.8 : 1.15)
                )
            }

            if splashIntensity > 0.02 {
                let rSplash = CGFloat(24.0 + (1.0 - min(1.0, splashIntensity)) * 240.0)
                let rect = CGRect(
                    x: anchor.x - rSplash * (edge == .top ? 1.3 : 0.95),
                    y: anchor.y - rSplash * (edge == .top ? 0.95 : 1.3),
                    width: rSplash * 2.0 * (edge == .top ? 1.3 : 0.95),
                    height: rSplash * 2.0 * (edge == .top ? 0.95 : 1.3)
                )
                context.stroke(
                    Path(ellipseIn: rect),
                    with: .color(.white.opacity(min(0.75, splashIntensity * 0.65))),
                    style: StrokeStyle(lineWidth: 2.5)
                )
            }
        }
        .frame(width: canvasSize.width, height: canvasSize.height)
    }
}

private struct SuccessCheckmarkBadge: View {
    let progress: Double

    var body: some View {
        ZStack {
            Circle()
                .fill(.ultraThinMaterial)
                .overlay {
                    Circle().fill(Color.green.opacity(0.75))
                }
                .overlay {
                    Circle().strokeBorder(.white.opacity(0.65), lineWidth: 1.0)
                }
                .frame(width: 28, height: 28)
                .shadow(color: .black.opacity(0.28), radius: 8, y: 3)

            CheckmarkPath()
                .trim(from: 0, to: min(1, max(0, progress)))
                .stroke(
                    .white,
                    style: StrokeStyle(lineWidth: 2.6, lineCap: .round, lineJoin: .round)
                )
                .frame(width: 14, height: 11)
        }
    }
}

private struct CheckmarkPath: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX + rect.width * 0.06, y: rect.minY + rect.height * 0.52))
        path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.38, y: rect.minY + rect.height * 0.88))
        path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.94, y: rect.minY + rect.height * 0.12))
        return path
    }
}

private struct PortalFileCardView: View {
    let card: PortalCardMetadata
    let frame: PortalRenderFrame
    let transferPercent: Int

    var body: some View {
        let showStatusPill = frame.state == .commit || frame.state == .success

        ZStack(alignment: .bottom) {
            thumbnailPreview
                .frame(width: 152, height: 132)

            // Liquid Glass specular inner lip illuminated by white light + Apple rainbow glow
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(0.90),
                            Color(red: 1.0, green: 0.45, blue: 0.55).opacity(0.45),
                            Color(red: 0.74, green: 0.51, blue: 0.95).opacity(0.48),
                            Color(red: 0.55, green: 0.68, blue: 1.0).opacity(0.48),
                            Color.white.opacity(0.45)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 1.5
                )

            if showStatusPill {
                HStack(spacing: 6) {
                    if frame.state == .success || frame.checkmarkProgress > 0.05 {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(.green)
                        Text("Saved")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white)
                    } else {
                        ProgressView(value: Double(transferPercent), total: 100)
                            .progressViewStyle(.linear)
                            .tint(Color(red: 0.68, green: 0.89, blue: 1.0))
                            .frame(width: 68)
                        Text("\(transferPercent)%")
                            .font(.system(size: 10.5, weight: .bold).monospacedDigit())
                            .foregroundStyle(.white)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay {
                    Capsule().strokeBorder(.white.opacity(0.35), lineWidth: 0.75)
                }
                .padding(8)
                .transition(.opacity.combined(with: .scale(scale: 0.9)))
            }
        }
        .frame(width: 152, height: 132)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .background {
            if frame.reduceTransparency {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color(red: 0.12, green: 0.13, blue: 0.18))
            } else {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(.ultraThinMaterial)
            }
        }
        .shadow(color: .black.opacity(0.32), radius: 18, y: 8)
    }

    @ViewBuilder
    private var thumbnailPreview: some View {
        if let image = card.thumbnailImage {
            Image(nsImage: image)
                .resizable()
                .scaledToFill()
        } else {
            ZStack {
                LinearGradient(
                    colors: [
                        Color(red: 0.14, green: 0.24, blue: 0.36),
                        Color(red: 0.07, green: 0.11, blue: 0.18),
                        Color(red: 0.20, green: 0.29, blue: 0.42)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )

                VStack(spacing: 4) {
                    Text(card.badgeText)
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(.white.opacity(0.92))
                    Text(card.name)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.75))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .padding(.horizontal, 10)
                }
            }
        }
    }
}

/// Centered `Aurora Edge + Island Morph` floating card with liquid-fill progress ring, percentage, & mini preview.
private struct AuroraIslandMorphPill: View {
    let card: PortalCardMetadata
    let frame: PortalRenderFrame
    let transferPercent: Int

    private let auroraColors = [
        Color(red: 1.0, green: 0.40, blue: 0.47),
        Color(red: 1.0, green: 0.73, blue: 0.44),
        Color(red: 0.74, green: 0.51, blue: 0.95),
        Color(red: 0.55, green: 0.60, blue: 1.00)
    ]

    var body: some View {
        let t = max(0.0, min(1.0, frame.islandMorphProgress))
        let width = 280.0 + 64.0 * t
        let height = 60.0 + 172.0 * t
        let radius = 30.0 - 4.0 * t
        let fillFraction = frame.state == .success
            ? 1.0
            : max(frame.progress, Double(transferPercent) / 100.0)
        let percentInt = Int((min(1.0, max(0.0, fillFraction)) * 100.0).rounded())

        VStack(spacing: t > 0.28 ? 10 : 0) {
            HStack(spacing: 12) {
                ZStack {
                    Circle()
                        .stroke(.white.opacity(0.18), lineWidth: 3.5)
                    Circle()
                        .trim(from: 0, to: CGFloat(max(0.04, min(1.0, fillFraction))))
                        .stroke(
                            AngularGradient(colors: auroraColors, center: .center),
                            style: StrokeStyle(lineWidth: 3.5, lineCap: .round)
                        )
                        .rotationEffect(.degrees(-90))
                    if frame.state == .success {
                        Image(systemName: "checkmark")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(.green)
                    } else {
                        Circle()
                            .fill(Color(red: 0.74, green: 0.51, blue: 0.95).opacity(0.65))
                            .frame(width: 9, height: 9)
                    }
                }
                .frame(width: 30, height: 30)

                VStack(alignment: .leading, spacing: 2) {
                    Text(card.name)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    HStack(spacing: 5) {
                        if let dev = frame.deviceLabel, !dev.isEmpty {
                            Text(dev)
                                .lineLimit(1)
                        }
                        if card.sizeBytes > 0 {
                            Text("· \(card.formattedSize)")
                        }
                    }
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.70))
                }

                Spacer(minLength: 6)

                HStack(spacing: 5) {
                    if frame.fileCount > 1 {
                        Text("×\(frame.fileCount)")
                            .font(.system(size: 11, weight: .bold).monospacedDigit())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3.5)
                            .background(.white.opacity(0.18), in: Capsule())
                    }
                    Text("\(percentInt)%")
                        .font(.system(size: 13, weight: .bold).monospacedDigit())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(
                            LinearGradient(
                                colors: [auroraColors[0].opacity(0.32), auroraColors[3].opacity(0.32)],
                                startPoint: .leading,
                                endPoint: .trailing
                            ),
                            in: Capsule()
                        )
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 56)

            if t > 0.22 {
                VStack(spacing: 8) {
                    Group {
                        if let img = card.thumbnailImage {
                            Image(nsImage: img)
                                .resizable()
                                .scaledToFill()
                        } else {
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .fill(.white.opacity(0.08))
                                .overlay {
                                    VStack(spacing: 5) {
                                        Image(systemName: frame.state == .success ? "checkmark.seal.fill" : "doc.richtext.fill")
                                            .font(.system(size: 26, weight: .semibold))
                                            .foregroundStyle(
                                                LinearGradient(colors: auroraColors, startPoint: .topLeading, endPoint: .bottomTrailing)
                                            )
                                        Text(card.badgeText)
                                            .font(.system(size: 15, weight: .bold))
                                            .foregroundStyle(.white)
                                        Text(card.formattedSize)
                                            .font(.system(size: 11))
                                            .foregroundStyle(.white.opacity(0.72))
                                    }
                                }
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: max(1, 134 * t))
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(.white.opacity(0.16), lineWidth: 0.75)
                    }

                    // Slim live download/transfer bar
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(.white.opacity(0.12))
                            Capsule()
                                .fill(LinearGradient(colors: auroraColors, startPoint: .leading, endPoint: .trailing))
                                .frame(width: max(6, geo.size.width * CGFloat(max(0.02, min(1.0, fillFraction)))))
                        }
                    }
                    .frame(height: 5)
                }
                .padding([.horizontal, .bottom], 12)
                .opacity(max(0, (t - 0.22) / 0.78))
            }
        }
        .frame(width: width, height: height, alignment: .top)
        .background {
            if frame.reduceTransparency {
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(Color(red: 0.09, green: 0.10, blue: 0.14))
            } else {
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(.ultraThinMaterial)
                    .overlay {
                        RoundedRectangle(cornerRadius: radius, style: .continuous)
                            .fill(Color.black.opacity(0.32))
                    }
            }
        }
        .overlay {
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [
                            auroraColors[0].opacity(0.55),
                            auroraColors[1].opacity(0.45),
                            auroraColors[2].opacity(0.55),
                            auroraColors[3].opacity(0.55)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 1.25
                )
        }
        .shadow(color: .black.opacity(0.42), radius: 28, y: 12)
        .scaleEffect(0.94 + 0.06 * min(1.0, frame.ringScale))
    }
}

private extension View {
    /// Applies compiled SwiftUI `.colorEffect` grain/shimmer when Xcode compiled a `default.metallib`;
    /// on Command Line Tools builds the GPU fragment shader already executes directly inside `PortalMetalLayerView`.
    @ViewBuilder
    func applyOptionalSwiftUIMetalHook(timeSec: TimeInterval, grainAmp: Float) -> some View {
        if Bundle.main.url(forResource: "default", withExtension: "metallib") != nil {
            self.colorEffect(
                Shader(
                    function: ShaderFunction(library: .bundle(.main), name: "portalColorEffect"),
                    arguments: [
                        .boundingRect,
                        .float(Float(timeSec.truncatingRemainder(dividingBy: 3600))),
                        .float(grainAmp)
                    ]
                )
            )
        } else {
            self
        }
    }
}
