import CoreGraphics
import Foundation

public enum PortalAnimationMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case auroraIsland = "aurora_island"
    case liquidMerge = "liquid_merge"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .auroraIsland: "Aurora + Island"
        case .liquidMerge: "Liquid Glass Merge"
        }
    }

    public var shortTitle: String {
        switch self {
        case .auroraIsland: "Aurora"
        case .liquidMerge: "Liquid"
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = (try? container.decode(String.self)) ?? ""
        switch raw.lowercased() {
        case "liquid_merge", "liquid_glass_merge":
            self = .liquidMerge
        default:
            self = .auroraIsland
        }
    }
}

public struct PortalFrameBudgetMonitor: Equatable, Sendable {
    public let budgetMs: Double
    public let sustainedWindowSeconds: TimeInterval
    public private(set) var overBudgetSeconds: TimeInterval = 0
    public private(set) var didTriggerDowngrade: Bool = false

    public init(budgetMs: Double = 8.0, sustainedWindowSeconds: TimeInterval = 2.0) {
        self.budgetMs = max(1.0, budgetMs)
        self.sustainedWindowSeconds = max(0.2, sustainedWindowSeconds)
    }

    public mutating func recordFrame(durationMs: Double, frameDtSeconds: TimeInterval) -> Bool {
        guard durationMs.isFinite, frameDtSeconds > 0 else { return didTriggerDowngrade }
        if durationMs > budgetMs {
            overBudgetSeconds += min(0.25, frameDtSeconds)
            if overBudgetSeconds >= sustainedWindowSeconds {
                didTriggerDowngrade = true
            }
        } else {
            overBudgetSeconds = max(0, overBudgetSeconds - frameDtSeconds * 0.5)
        }
        return didTriggerDowngrade
    }

    public mutating func reset() {
        overBudgetSeconds = 0
        didTriggerDowngrade = false
    }
}

public enum PortalCapabilityPolicy {
    public static func resolvedMode(
        requested: PortalAnimationMode,
        metalSupported: Bool,
        is120Hz: Bool = true,
        batterySaver: Bool = false,
        reduceMotion: Bool = false,
        frameBudgetDowngraded: Bool = false
    ) -> PortalAnimationMode {
        guard requested == .liquidMerge else { return requested }
        if !metalSupported || batterySaver || reduceMotion || frameBudgetDowngraded {
            return .auroraIsland
        }
        _ = is120Hz
        return .liquidMerge
    }
}

public enum PortalAnimationState: String, CaseIterable, Codable, Identifiable, Sendable {
    case idle
    case anticipation
    case opening
    case active
    case emerging
    case commit
    case success
    case cancel

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .idle: "Idle"
        case .anticipation: "Anticipation"
        case .opening: "Opening"
        case .active: "Active"
        case .emerging: "Emerging"
        case .commit: "Commit"
        case .success: "Success"
        case .cancel: "Cancel"
        }
    }
}

/// Cross-device animation sync payload containing only state, progress, normalized edge Y,
/// and gradient phase seed (never frame numbers or timestamps).
public struct PortalSyncSnapshot: Equatable, Codable, Sendable {
    public let state: PortalAnimationState
    public let progress: Double
    public let y: Double
    public let gradientPhaseSeed: Double
    public let mode: PortalAnimationMode?
    public let deviceId: String?
    public let fileCount: Int?

    public init(
        state: PortalAnimationState,
        progress: Double,
        y: Double,
        gradientPhaseSeed: Double,
        mode: PortalAnimationMode? = nil,
        deviceId: String? = nil,
        fileCount: Int? = nil
    ) {
        self.state = state
        self.progress = PortalProgressMath.clampedProgress(progress)
        self.y = PortalProgressMath.clampedNormalizedPosition(y)
        self.gradientPhaseSeed = gradientPhaseSeed.isFinite ? gradientPhaseSeed : 0
        self.mode = mode
        self.deviceId = deviceId
        self.fileCount = fileCount
    }
}

public struct PortalRGBAColor: Equatable, Codable, Sendable {
    public let r: Double
    public let g: Double
    public let b: Double
    public let a: Double

    public init(r: Double, g: Double, b: Double, a: Double = 1.0) {
        self.r = r
        self.g = g
        self.b = b
        self.a = a
    }

    public init?(hex: String) {
        let cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
        guard cleaned.count == 6, let raw = UInt32(cleaned, radix: 16) else {
            return nil
        }
        self.r = Double((raw >> 16) & 0xFF) / 255.0
        self.g = Double((raw >> 8) & 0xFF) / 255.0
        self.b = Double(raw & 0xFF) / 255.0
        self.a = 1.0
    }
}

public struct EdgePortalAnimationSpec: Equatable, Codable, Sendable {
    public struct GlowLayer: Equatable, Codable, Sendable {
        public let name: String
        public let blurRadiusPt: Double
        public let widthMultiplier: Double
        public let opacity: Double
    }

    public struct BreathingSpec: Equatable, Codable, Sendable {
        public let frequencyHz: Double
        public let amplitude: Double
    }

    public struct SpecularSpec: Equatable, Codable, Sendable {
        public let speedRadiansPerSec: Double
        public let arcWidthRadians: Double
        public let intensity: Double
    }

    public struct CardSpec: Equatable, Codable, Sendable {
        public let minScale: Double
        public let maxScale: Double
        public let commitOvershootScale: Double
        public let maxPerspectiveTiltDegrees: Double
        public let maxTravelPt: Double
        public let committedTravelPt: Double
    }

    public struct GeometrySpec: Equatable, Codable, Sendable {
        public let ringSpanPt: Double
        public let ringDepthPt: Double
        public let ringStrokeWidthPt: Double
        public let innerStrokeWidthPx: Double
        public let innerStrokeWhiteOpacity: Double
        public let glowLayers: [GlowLayer]
        public let breathing: BreathingSpec
        public let specular: SpecularSpec
        public let grainAmplitude: Double
        public let card: CardSpec
    }

    public struct AnticipationSpringSpec: Equatable, Codable, Sendable {
        public let response: Double
        public let damping: Double
        public let pulseDurationSec: Double
    }

    public struct OpeningSpringSpec: Equatable, Codable, Sendable {
        public let response: Double
        public let damping: Double
        public let startScale: Double
        public let overshootScale: Double
        public let settleScale: Double
    }

    public struct TrackingSpringSpec: Equatable, Codable, Sendable {
        public let response: Double
        public let damping: Double
    }

    public struct CommitSpringSpec: Equatable, Codable, Sendable {
        public let response: Double
        public let damping: Double
        public let ringPulseScale: Double
        public let cardOvershootScale: Double
    }

    public struct SuccessSpringSpec: Equatable, Codable, Sendable {
        public let checkmarkDurationSec: Double
        public let collapseFlashDurationSec: Double
        public let checkmarkResponse: Double
        public let checkmarkDamping: Double
        public let collapseResponse: Double
        public let collapseDamping: Double
    }

    public struct SpringsSpec: Equatable, Codable, Sendable {
        public let anticipation: AnticipationSpringSpec
        public let opening: OpeningSpringSpec
        public let positionY: TrackingSpringSpec
        public let progress: TrackingSpringSpec
        public let commit: CommitSpringSpec
        public let success: SuccessSpringSpec
        public let cancel: TrackingSpringSpec
    }

    public let version: Int
    public let paletteHex: [String]
    public let rotationPeriodSeconds: Double
    public let geometry: GeometrySpec
    public let springs: SpringsSpec
    public let states: [String]
    public let syncFields: [String]

    public var paletteColors: [PortalRGBAColor] {
        let parsed = paletteHex.compactMap(PortalRGBAColor.init(hex:))
        return parsed.isEmpty ? Self.fallback.paletteColors : parsed
    }

    public static let shared: EdgePortalAnimationSpec = loadBundled() ?? fallback

    public static func loadBundled() -> EdgePortalAnimationSpec? {
        let bundleNames = ["SendWave_EdgeBarCore.bundle", "EdgeBar_EdgeBarCore.bundle"]
        var bundleCandidates: [URL?] = [
            Bundle.main.url(forResource: "EdgePortalAnimationSpec", withExtension: "json")
        ]
        for bundleName in bundleNames {
            bundleCandidates.append(
                Bundle.main.resourceURL?
                    .appendingPathComponent(bundleName)
                    .appendingPathComponent("EdgePortalAnimationSpec.json")
            )
            bundleCandidates.append(
                Bundle.main.bundleURL
                    .appendingPathComponent(bundleName)
                    .appendingPathComponent("EdgePortalAnimationSpec.json")
            )
        }
        for candidate in bundleCandidates {
            if let url = candidate,
               let data = try? Data(contentsOf: url),
               let decoded = try? JSONDecoder().decode(EdgePortalAnimationSpec.self, from: data) {
                return decoded
            }
        }
        #if SWIFT_PACKAGE
        if bundleNames.contains(where: {
            FileManager.default.fileExists(
                atPath: Bundle.main.bundleURL.appendingPathComponent($0).path
            )
        }), let url = Bundle.module.url(forResource: "EdgePortalAnimationSpec", withExtension: "json"),
           let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode(EdgePortalAnimationSpec.self, from: data) {
            return decoded
        }
        #endif
        return nil
    }

    public static let fallback = EdgePortalAnimationSpec(
        version: 1,
        paletteHex: ["#FF6778", "#FFBA71", "#BC82F3", "#8D99FF", "#F5B9EA"],
        rotationPeriodSeconds: 6.0,
        geometry: GeometrySpec(
            ringSpanPt: 244,
            ringDepthPt: 114,
            ringStrokeWidthPt: 5.0,
            innerStrokeWidthPx: 1.0,
            innerStrokeWhiteOpacity: 0.30,
            glowLayers: [
                GlowLayer(name: "tight", blurRadiusPt: 5.0, widthMultiplier: 2.0, opacity: 0.92),
                GlowLayer(name: "medium", blurRadiusPt: 15.0, widthMultiplier: 4.2, opacity: 0.62),
                GlowLayer(name: "wide", blurRadiusPt: 32.0, widthMultiplier: 7.6, opacity: 0.36)
            ],
            breathing: BreathingSpec(frequencyHz: 0.45, amplitude: 0.08),
            specular: SpecularSpec(speedRadiansPerSec: 1.65, arcWidthRadians: 0.56, intensity: 0.62),
            grainAmplitude: 0.014,
            card: CardSpec(
                minScale: 0.30,
                maxScale: 1.0,
                commitOvershootScale: 1.045,
                maxPerspectiveTiltDegrees: 14.0,
                maxTravelPt: 152.0,
                committedTravelPt: 168.0
            )
        ),
        springs: SpringsSpec(
            anticipation: AnticipationSpringSpec(response: 0.16, damping: 0.82, pulseDurationSec: 0.15),
            opening: OpeningSpringSpec(response: 0.45, damping: 0.72, startScale: 0.40, overshootScale: 1.05, settleScale: 1.0),
            positionY: TrackingSpringSpec(response: 0.20, damping: 1.0),
            progress: TrackingSpringSpec(response: 0.19, damping: 0.98),
            commit: CommitSpringSpec(response: 0.34, damping: 0.62, ringPulseScale: 1.08, cardOvershootScale: 1.045),
            success: SuccessSpringSpec(
                checkmarkDurationSec: 0.40,
                collapseFlashDurationSec: 0.35,
                checkmarkResponse: 0.24,
                checkmarkDamping: 0.88,
                collapseResponse: 0.30,
                collapseDamping: 0.86
            ),
            cancel: TrackingSpringSpec(response: 0.36, damping: 0.88)
        ),
        states: PortalAnimationState.allCases.map(\.rawValue),
        syncFields: ["state", "progress", "y", "gradientPhaseSeed"]
    )
}

/// Pure analytical-style sub-stepped spring physics solver parameterized by SwiftUI-compatible
/// `(response, damping)` so Mac (Swift/Metal) and Android (Compose/AGSL) match without linear tweens.
public struct PortalSpringScalar: Equatable, Sendable {
    public private(set) var value: Double
    public private(set) var target: Double
    public private(set) var velocity: Double
    public var response: Double
    public var dampingRatio: Double

    public init(
        value: Double = 0,
        target: Double? = nil,
        velocity: Double = 0,
        response: Double = 0.35,
        dampingRatio: Double = 0.85
    ) {
        self.value = value
        self.target = target ?? value
        self.velocity = velocity
        self.response = max(0.04, response)
        self.dampingRatio = max(0.05, dampingRatio)
    }

    public var isSettled: Bool {
        abs(target - value) < 0.0008 && abs(velocity) < 0.002
    }

    public mutating func snap(to newValue: Double) {
        let safe = newValue.isFinite ? newValue : 0
        value = safe
        target = safe
        velocity = 0
    }

    public mutating func setValuePreservingTarget(_ newValue: Double) {
        guard newValue.isFinite else { return }
        value = newValue
    }

    public mutating func retarget(_ newTarget: Double, response: Double? = nil, dampingRatio: Double? = nil) {
        guard newTarget.isFinite else { return }
        self.target = newTarget
        if let response {
            self.response = max(0.04, response)
        }
        if let dampingRatio {
            self.dampingRatio = max(0.05, dampingRatio)
        }
    }

    public mutating func step(dt: TimeInterval) {
        guard dt > 0, dt.isFinite else { return }
        let clampedTotal = min(0.12, dt)
        let maxSubstep = 1.0 / 240.0
        var remaining = clampedTotal

        // omega_n = 2*pi / response  =>  k = omega_n^2, c = 2*zeta*omega_n
        let omega = (2.0 * Double.pi) / response
        let stiffness = omega * omega
        let damping = 2.0 * dampingRatio * omega

        while remaining > 1e-7 {
            let stepDt = min(remaining, maxSubstep)
            let displacement = value - target
            let acceleration = (-stiffness * displacement) - (damping * velocity)
            velocity += acceleration * stepDt
            value += velocity * stepDt
            remaining -= stepDt
        }

        if isSettled {
            value = target
            velocity = 0
        }
    }
}

/// Immutable per-frame visual snapshot read by GPU shader (Metal/AGSL) and card layer at up to 120 Hz.
public struct PortalRenderFrame: Equatable, Sendable {
    public let state: PortalAnimationState
    public let mode: PortalAnimationMode
    public let edge: PortalEdge
    public let isVisible: Bool
    public let normalizedY: Double
    public let progress: Double
    public let ringScale: Double
    public let anticipationLineAmount: Double
    public let glowIntensity: Double
    public let breathingMultiplier: Double
    public let cardScale: Double
    public let cardOpacity: Double
    public let cardTiltDegrees: Double
    public let cardSlideRatio: Double
    public let islandMorphProgress: Double
    public let checkmarkProgress: Double
    public let successFlash: Double
    public let gradientAngleRadians: Double
    public let specularAngleRadians: Double
    public let elapsedSeconds: Double
    public let reduceMotion: Bool
    public let reduceTransparency: Bool
    public let deviceLabel: String?
    public let fileCount: Int
}

/// Interruptible, mid-flight reversible SendWave animation state machine driven purely by springs.
public struct PortalAnimationStateMachine: Equatable, Sendable {
    public let spec: EdgePortalAnimationSpec
    public private(set) var state: PortalAnimationState = .idle
    public var mode: PortalAnimationMode = .auroraIsland
    public var edge: PortalEdge = .left
    public var gradientPhaseSeed: Double = 0
    public var reduceMotion: Bool = false
    public var reduceTransparency: Bool = false
    public var deviceLabel: String?
    public var fileCount: Int = 1

    public private(set) var elapsedSeconds: Double = 0
    public private(set) var stateElapsedSeconds: Double = 0
    public private(set) var autoDismissAfterSuccess: Bool = true

    public private(set) var ringScale: PortalSpringScalar
    public private(set) var anticipationGlow: PortalSpringScalar
    public private(set) var glowAlpha: PortalSpringScalar
    public private(set) var positionY: PortalSpringScalar
    public private(set) var progress: PortalSpringScalar
    public private(set) var cardScale: PortalSpringScalar
    public private(set) var cardSlide: PortalSpringScalar
    public private(set) var cardOpacity: PortalSpringScalar
    public private(set) var checkmark: PortalSpringScalar
    public private(set) var successFlash: PortalSpringScalar
    public private(set) var islandMorph: PortalSpringScalar

    private var openingPeakReached = false
    private var commitPeakReached = false
    private var anticipationSettledPulse = false
    private var successCollapseStarted = false
    private var pendingTargetProgress: Double = 0

    public init(
        spec: EdgePortalAnimationSpec = .shared,
        mode: PortalAnimationMode = .auroraIsland,
        edge: PortalEdge = .left,
        gradientPhaseSeed: Double = 0,
        reduceMotion: Bool = false,
        reduceTransparency: Bool = false
    ) {
        self.spec = spec
        self.mode = mode
        self.edge = edge
        self.gradientPhaseSeed = gradientPhaseSeed
        self.reduceMotion = reduceMotion
        self.reduceTransparency = reduceTransparency

        self.ringScale = PortalSpringScalar(value: 0, response: spec.springs.opening.response, dampingRatio: spec.springs.opening.damping)
        self.anticipationGlow = PortalSpringScalar(value: 0, response: spec.springs.anticipation.response, dampingRatio: spec.springs.anticipation.damping)
        self.glowAlpha = PortalSpringScalar(value: 0, response: 0.24, dampingRatio: 0.92)
        self.positionY = PortalSpringScalar(value: 0.5, response: spec.springs.positionY.response, dampingRatio: spec.springs.positionY.damping)
        self.progress = PortalSpringScalar(value: 0, response: spec.springs.progress.response, dampingRatio: spec.springs.progress.damping)
        self.cardScale = PortalSpringScalar(value: spec.geometry.card.minScale, response: spec.springs.progress.response, dampingRatio: spec.springs.progress.damping)
        self.cardSlide = PortalSpringScalar(value: 0, response: spec.springs.progress.response, dampingRatio: spec.springs.progress.damping)
        self.cardOpacity = PortalSpringScalar(value: 0, response: 0.20, dampingRatio: 0.95)
        self.checkmark = PortalSpringScalar(value: 0, response: spec.springs.success.checkmarkResponse, dampingRatio: spec.springs.success.checkmarkDamping)
        self.successFlash = PortalSpringScalar(value: 0, response: 0.16, dampingRatio: 0.78)
        self.islandMorph = PortalSpringScalar(value: 0, response: 0.42, dampingRatio: 0.78)
    }

    public mutating func transition(
        to nextState: PortalAnimationState,
        progress targetProgress: Double? = nil,
        y targetY: Double? = nil,
        gradientPhaseSeed seed: Double? = nil,
        autoDismissOnSuccess: Bool = true
    ) {
        if let seed, seed.isFinite {
            gradientPhaseSeed = seed
        }
        if let targetY {
            let ny = PortalProgressMath.clampedNormalizedPosition(targetY)
            if state == .idle && (nextState == .anticipation || nextState == .opening || nextState == .active) {
                positionY.snap(to: ny)
            } else {
                positionY.retarget(
                    ny,
                    response: reduceMotion ? 0.14 : spec.springs.positionY.response,
                    dampingRatio: spec.springs.positionY.damping
                )
            }
        }
        if let targetProgress {
            pendingTargetProgress = PortalProgressMath.clampedProgress(targetProgress)
        }
        autoDismissAfterSuccess = autoDismissOnSuccess

        let previousState = state
        let sameState = (previousState == nextState)
        state = nextState
        if !sameState {
            stateElapsedSeconds = 0
        }

        switch nextState {
        case .idle:
            openingPeakReached = false
            commitPeakReached = false
            anticipationSettledPulse = false
            successCollapseStarted = false
            pendingTargetProgress = 0
            progress.retarget(0, response: 0.22, dampingRatio: 1.0)
            ringScale.retarget(0, response: 0.28, dampingRatio: 0.92)
            anticipationGlow.retarget(0, response: 0.16, dampingRatio: 0.92)
            glowAlpha.retarget(0, response: 0.24, dampingRatio: 0.95)
            cardScale.retarget(spec.geometry.card.minScale, response: 0.24, dampingRatio: 0.95)
            cardSlide.retarget(0, response: 0.24, dampingRatio: 0.95)
            cardOpacity.retarget(0, response: 0.18, dampingRatio: 0.98)
            checkmark.retarget(0, response: 0.20, dampingRatio: 1.0)
            successFlash.retarget(0, response: 0.20, dampingRatio: 1.0)
            islandMorph.retarget(0, response: 0.28, dampingRatio: 0.95)

        case .anticipation:
            if !sameState {
                anticipationSettledPulse = false
                openingPeakReached = false
                commitPeakReached = false
                successCollapseStarted = false
                checkmark.retarget(0, response: 0.2, dampingRatio: 1.0)
                successFlash.retarget(0, response: 0.2, dampingRatio: 1.0)
                cardOpacity.retarget(0, response: 0.18, dampingRatio: 1.0)
                ringScale.retarget(0.14, response: spec.springs.anticipation.response, dampingRatio: spec.springs.anticipation.damping)
                anticipationGlow.retarget(1.0, response: spec.springs.anticipation.response, dampingRatio: spec.springs.anticipation.damping)
                glowAlpha.retarget(0.75, response: spec.springs.anticipation.response, dampingRatio: 0.9)
                islandMorph.retarget(0.15, response: 0.26, dampingRatio: 0.86)
            }

        case .opening:
            openingPeakReached = false
            commitPeakReached = false
            successCollapseStarted = false
            checkmark.retarget(0, response: 0.18, dampingRatio: 1.0)
            successFlash.retarget(0, response: 0.18, dampingRatio: 1.0)
            anticipationGlow.retarget(0, response: 0.16, dampingRatio: 0.92)

            // Bloom from startScale (0.4) when starting fresh from idle/anticipation; preserve live momentum on mid-flight reversal.
            if (previousState == .idle || previousState == .anticipation) && ringScale.value < spec.springs.opening.startScale {
                ringScale.setValuePreservingTarget(spec.springs.opening.startScale)
            }
            let target = reduceMotion ? spec.springs.opening.settleScale : spec.springs.opening.overshootScale
            ringScale.retarget(
                target,
                response: spec.springs.opening.response,
                dampingRatio: reduceMotion ? 1.0 : spec.springs.opening.damping
            )
            glowAlpha.retarget(1.0, response: spec.springs.opening.response, dampingRatio: 0.88)
            cardOpacity.retarget(0.15, response: 0.22, dampingRatio: 0.95)

        case .active:
            commitPeakReached = false
            successCollapseStarted = false
            anticipationGlow.retarget(0, response: 0.18, dampingRatio: 0.95)
            glowAlpha.retarget(1.0, response: 0.24, dampingRatio: 0.92)
            ringScale.retarget(spec.springs.opening.settleScale, response: spec.springs.opening.response, dampingRatio: 0.85)
            cardOpacity.retarget(pendingTargetProgress > 0.02 ? 0.5 : 0.0, response: 0.22, dampingRatio: 0.95)

        case .emerging:
            let targetP = pendingTargetProgress
            anticipationGlow.retarget(0, response: 0.16, dampingRatio: 0.95)
            glowAlpha.retarget(1.0, response: 0.22, dampingRatio: 0.95)
            if ringScale.target < 0.99 || stateElapsedSeconds == 0 {
                ringScale.retarget(spec.springs.opening.settleScale, response: spec.springs.opening.response, dampingRatio: 0.86)
            }
            progress.retarget(targetP, response: spec.springs.progress.response, dampingRatio: spec.springs.progress.damping)
            let mappedScale = PortalProgressMath.cardScale(progress: progress.currentOrTarget(targetP), committed: false)
            cardScale.retarget(mappedScale, response: spec.springs.progress.response, dampingRatio: spec.springs.progress.damping)
            cardSlide.retarget(targetP, response: spec.springs.progress.response, dampingRatio: spec.springs.progress.damping)
            cardOpacity.retarget(min(1.0, 0.28 + 0.72 * min(1.0, targetP * 1.4)), response: 0.16, dampingRatio: 0.98)

        case .commit:
            commitPeakReached = false
            successCollapseStarted = false
            anticipationGlow.retarget(0, response: 0.15, dampingRatio: 1.0)
            glowAlpha.retarget(1.12, response: 0.18, dampingRatio: 0.78)
            progress.retarget(1.0, response: 0.18, dampingRatio: 0.92)

            let ringPulse = reduceMotion ? spec.springs.opening.settleScale : spec.springs.commit.ringPulseScale
            let cardPulse = reduceMotion ? spec.geometry.card.maxScale : spec.springs.commit.cardOvershootScale
            ringScale.retarget(
                ringPulse,
                response: spec.springs.commit.response,
                dampingRatio: reduceMotion ? 1.0 : spec.springs.commit.damping
            )
            cardScale.retarget(
                cardPulse,
                response: spec.springs.commit.response,
                dampingRatio: reduceMotion ? 1.0 : spec.springs.commit.damping
            )
            cardSlide.retarget(1.0, response: 0.24, dampingRatio: 0.84)
            cardOpacity.retarget(1.0, response: 0.14, dampingRatio: 1.0)
            islandMorph.retarget(1.0, response: 0.42, dampingRatio: 0.78)

        case .success:
            successCollapseStarted = false
            anticipationGlow.retarget(0, response: 0.15, dampingRatio: 1.0)
            progress.retarget(1.0, response: 0.18, dampingRatio: 0.95)
            cardScale.retarget(spec.geometry.card.maxScale, response: 0.24, dampingRatio: 0.86)
            cardSlide.retarget(1.0, response: 0.22, dampingRatio: 0.90)
            cardOpacity.retarget(1.0, response: 0.14, dampingRatio: 1.0)
            islandMorph.retarget(1.0, response: 0.36, dampingRatio: 0.84)

            // Draw checkmark (~0.40s) and flash/collapse the portal ring (~0.35s).
            checkmark.retarget(
                1.0,
                response: reduceMotion ? 0.14 : spec.springs.success.checkmarkResponse,
                dampingRatio: reduceMotion ? 1.0 : spec.springs.success.checkmarkDamping
            )
            successFlash.retarget(reduceMotion ? 0.25 : 1.0, response: 0.12, dampingRatio: 0.82)
            ringScale.retarget(0.0, response: spec.springs.success.collapseResponse, dampingRatio: spec.springs.success.collapseDamping)
            glowAlpha.retarget(0.0, response: spec.springs.success.collapseResponse, dampingRatio: 0.90)

        case .cancel:
            openingPeakReached = false
            commitPeakReached = false
            anticipationSettledPulse = false
            successCollapseStarted = false
            pendingTargetProgress = 0
            anticipationGlow.retarget(0, response: 0.16, dampingRatio: 0.95)
            checkmark.retarget(0, response: 0.18, dampingRatio: 1.0)
            successFlash.retarget(0, response: 0.18, dampingRatio: 1.0)
            progress.retarget(0, response: spec.springs.cancel.response, dampingRatio: spec.springs.cancel.damping)
            cardScale.retarget(spec.geometry.card.minScale * 0.75, response: spec.springs.cancel.response, dampingRatio: spec.springs.cancel.damping)
            cardSlide.retarget(-0.14, response: spec.springs.cancel.response, dampingRatio: spec.springs.cancel.damping)
            cardOpacity.retarget(0, response: spec.springs.cancel.response * 0.72, dampingRatio: 0.95)
            ringScale.retarget(0, response: spec.springs.cancel.response, dampingRatio: spec.springs.cancel.damping)
            glowAlpha.retarget(0, response: spec.springs.cancel.response, dampingRatio: 0.92)
            islandMorph.retarget(0, response: spec.springs.cancel.response, dampingRatio: 0.90)
        }
    }

    public mutating func applySync(_ snapshot: PortalSyncSnapshot, edge: PortalEdge, autoDismissOnSuccess: Bool = true) {
        self.edge = edge
        if let syncedMode = snapshot.mode {
            self.mode = syncedMode
        }
        if let count = snapshot.fileCount {
            self.fileCount = max(1, count)
        }
        transition(
            to: snapshot.state,
            progress: snapshot.progress,
            y: snapshot.y,
            gradientPhaseSeed: snapshot.gradientPhaseSeed,
            autoDismissOnSuccess: autoDismissOnSuccess
        )
    }

    public func syncSnapshot() -> PortalSyncSnapshot {
        PortalSyncSnapshot(
            state: state,
            progress: progress.target,
            y: positionY.target,
            gradientPhaseSeed: gradientPhaseSeed,
            mode: mode,
            fileCount: fileCount
        )
    }

    public mutating func step(dt: TimeInterval) {
        guard dt > 0, dt.isFinite else { return }
        let clampedDt = min(0.1, dt)
        elapsedSeconds += clampedDt
        stateElapsedSeconds += clampedDt

        // State micro-beats driven solely by spring retargets (never linear tweens).
        switch state {
        case .anticipation:
            if !anticipationSettledPulse && stateElapsedSeconds >= spec.springs.anticipation.pulseDurationSec * 0.5 {
                anticipationSettledPulse = true
                anticipationGlow.retarget(0.45, response: spec.springs.anticipation.response, dampingRatio: 0.9)
            }
        case .opening:
            if !reduceMotion && !openingPeakReached && (ringScale.value >= spec.springs.opening.overshootScale - 0.015 || stateElapsedSeconds > 0.24) {
                openingPeakReached = true
                ringScale.retarget(
                    spec.springs.opening.settleScale,
                    response: spec.springs.opening.response,
                    dampingRatio: spec.springs.opening.damping
                )
            }
        case .emerging:
            let p = max(0, min(1, progress.value))
            let targetCardScale = PortalProgressMath.cardScale(progress: progress.target, committed: false)
            cardScale.retarget(targetCardScale, response: spec.springs.progress.response, dampingRatio: spec.springs.progress.damping)
            cardSlide.retarget(progress.target, response: spec.springs.progress.response, dampingRatio: spec.springs.progress.damping)
            cardOpacity.retarget(min(1.0, 0.25 + 0.75 * min(1.0, p * 1.4)), response: 0.14, dampingRatio: 0.98)
        case .commit:
            if !commitPeakReached && (ringScale.value >= spec.springs.commit.ringPulseScale - 0.018 || stateElapsedSeconds > 0.16) {
                commitPeakReached = true
                ringScale.retarget(spec.springs.opening.settleScale, response: spec.springs.commit.response, dampingRatio: 0.80)
                cardScale.retarget(spec.geometry.card.maxScale, response: spec.springs.commit.response, dampingRatio: 0.80)
                glowAlpha.retarget(1.0, response: 0.26, dampingRatio: 0.90)
            }
        case .success:
            if !successCollapseStarted && stateElapsedSeconds >= spec.springs.success.collapseFlashDurationSec * 0.35 {
                successCollapseStarted = true
                successFlash.retarget(0.0, response: spec.springs.success.collapseResponse, dampingRatio: 0.92)
            }
            if autoDismissAfterSuccess && stateElapsedSeconds >= 1.25 {
                transition(to: .idle)
            }
        case .cancel:
            if ringScale.value <= 0.015 && cardOpacity.value <= 0.02 && stateElapsedSeconds >= 0.42 {
                state = .idle
                stateElapsedSeconds = 0
                ringScale.snap(to: 0)
                glowAlpha.snap(to: 0)
                cardOpacity.snap(to: 0)
            }
        case .idle, .active:
            break
        }

        ringScale.step(dt: clampedDt)
        anticipationGlow.step(dt: clampedDt)
        glowAlpha.step(dt: clampedDt)
        positionY.step(dt: clampedDt)
        progress.step(dt: clampedDt)
        cardScale.step(dt: clampedDt)
        cardSlide.step(dt: clampedDt)
        cardOpacity.step(dt: clampedDt)
        checkmark.step(dt: clampedDt)
        successFlash.step(dt: clampedDt)
        islandMorph.step(dt: clampedDt)
    }

    public func renderFrame() -> PortalRenderFrame {
        let breathAmp = (reduceMotion || reduceTransparency) ? 0.0 : spec.geometry.breathing.amplitude
        let breath = 1.0 + breathAmp * sin(elapsedSeconds * 2.0 * Double.pi * spec.geometry.breathing.frequencyHz)
        let angularRate = reduceMotion ? 0.18 : ((2.0 * Double.pi) / max(0.5, spec.rotationPeriodSeconds))
        let gradientAngle = (gradientPhaseSeed + elapsedSeconds * angularRate)
            .truncatingRemainder(dividingBy: 2.0 * Double.pi)
        let specularAngle = (gradientPhaseSeed * 0.5 + elapsedSeconds * (reduceMotion ? 0.0 : spec.geometry.specular.speedRadiansPerSec))
            .truncatingRemainder(dividingBy: 2.0 * Double.pi)

        let smoothProgress = min(1.0, max(0.0, progress.value))
        let cardTilt: Double
        if reduceMotion || state == .commit || state == .success || state == .cancel {
            cardTilt = 0
        } else {
            cardTilt = sin(smoothProgress * Double.pi) * spec.geometry.card.maxPerspectiveTiltDegrees
        }

        let visible = state != .idle
            || ringScale.value > 0.004
            || anticipationGlow.value > 0.004
            || glowAlpha.value > 0.004
            || cardOpacity.value > 0.004
            || islandMorph.value > 0.004

        return PortalRenderFrame(
            state: state,
            mode: mode,
            edge: edge,
            isVisible: visible,
            normalizedY: PortalProgressMath.clampedNormalizedPosition(positionY.value),
            progress: smoothProgress,
            ringScale: max(0.0, ringScale.value),
            anticipationLineAmount: max(0.0, min(1.2, anticipationGlow.value)),
            glowIntensity: max(0.0, glowAlpha.value) * breath,
            breathingMultiplier: breath,
            cardScale: max(0.05, cardScale.value),
            cardOpacity: max(0.0, min(1.0, cardOpacity.value)),
            cardTiltDegrees: cardTilt,
            cardSlideRatio: max(-0.25, min(1.25, cardSlide.value)),
            islandMorphProgress: max(0.0, min(1.15, islandMorph.value)),
            checkmarkProgress: max(0.0, min(1.0, checkmark.value)),
            successFlash: max(0.0, min(1.0, successFlash.value)),
            gradientAngleRadians: gradientAngle,
            specularAngleRadians: specularAngle,
            elapsedSeconds: elapsedSeconds,
            reduceMotion: reduceMotion,
            reduceTransparency: reduceTransparency,
            deviceLabel: deviceLabel,
            fileCount: max(1, fileCount)
        )
    }
}

private extension PortalSpringScalar {
    func currentOrTarget(_ fallback: Double) -> Double {
        fallback.isFinite ? fallback : value
    }
}

/// Enforces the 5-second Mac HUD inactivity cap so a dead/disconnected phone can never leave
/// the Mac overlay stuck open if `portal_close` fails to arrive.
public struct PortalInactivityWatchdog: Equatable, Sendable {
    public let timeoutSeconds: TimeInterval
    public private(set) var isRemoteActive: Bool = false
    public private(set) var lastEventUptime: TimeInterval = 0

    public init(timeoutSeconds: TimeInterval = 5.0) {
        self.timeoutSeconds = max(0.5, timeoutSeconds)
    }

    public mutating func beginRemoteSession(at uptime: TimeInterval) {
        isRemoteActive = true
        lastEventUptime = uptime
    }

    public mutating func recordActivity(at uptime: TimeInterval) {
        guard isRemoteActive else { return }
        lastEventUptime = uptime
    }

    public mutating func clear() {
        isRemoteActive = false
        lastEventUptime = 0
    }

    public func shouldHideForInactivity(state: PortalAnimationState, now: TimeInterval) -> Bool {
        guard isRemoteActive, state != .idle else { return false }
        return (now - lastEventUptime) >= timeoutSeconds
    }
}

