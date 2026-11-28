import Foundation

public struct EdgeTouchSample: Equatable, Sendable {
    public let id: Int32
    public let x: Float
    public let y: Float
    public let isActive: Bool

    public init(id: Int32, x: Float, y: Float, isActive: Bool) {
        self.id = id
        self.x = x
        self.y = y
        self.isActive = isActive
    }
}

public struct EdgeGestureConfig: Equatable, Sendable {
    public var edgeWidth: Double
    public var sensitivity: Double
    public var invertLeft: Bool
    public var invertRight: Bool
    public var leftEnabled: Bool
    public var rightEnabled: Bool
    public var doubleTapMuteEnabled: Bool

    public init(
        edgeWidth: Double = 0.04,
        sensitivity: Double = 1.0,
        invertLeft: Bool = false,
        invertRight: Bool = false,
        leftEnabled: Bool = true,
        rightEnabled: Bool = true,
        doubleTapMuteEnabled: Bool = true
    ) {
        self.edgeWidth = min(0.10, max(0.015, edgeWidth))
        self.sensitivity = min(2.5, max(0.25, sensitivity))
        self.invertLeft = invertLeft
        self.invertRight = invertRight
        self.leftEnabled = leftEnabled
        self.rightEnabled = rightEnabled
        self.doubleTapMuteEnabled = doubleTapMuteEnabled
    }
}

public enum TouchPhase: String, Equatable, Sendable {
    case idle
    case outsideEdge
    case waitingThreshold
    case sliding
    case blockedMultiTouch
    case blockedOffEdge
    case blockedDisabled
}

public struct TouchTelemetry: Equatable, Sendable {
    public var activeTouchCount: Int = 0
    public var x: Float?
    public var y: Float?
    public var side: EdgeSide?
    public var phase: TouchPhase = .idle
    public var statusNote: String = "No active touch"

    public init(
        activeTouchCount: Int = 0,
        x: Float? = nil,
        y: Float? = nil,
        side: EdgeSide? = nil,
        phase: TouchPhase = .idle,
        statusNote: String = "No active touch"
    ) {
        self.activeTouchCount = activeTouchCount
        self.x = x
        self.y = y
        self.side = side
        self.phase = phase
        self.statusNote = statusNote
    }
}

public enum GestureAction: Equatable, Sendable {
    case none
    case activated(side: EdgeSide, value: Double)
    case adjusted(side: EdgeSide, value: Double)
    case doubleTapped(side: EdgeSide)
    case failedToRead(side: EdgeSide)
}

public struct GestureStepResult: Equatable, Sendable {
    public let action: GestureAction
    public let telemetry: TouchTelemetry
}

/// Deterministic trackpad edge-gesture recognizer with dwell/travel gating,
/// sensitivity scaling, fine-precision support, and safe double-tap detection.
public struct EdgeGestureEngine: Sendable {
    private static let activationTravel: Double = 0.025
    private static let activationDwell: TimeInterval = 0.10
    private static let edgeExitGrace: Double = 0.02
    private static let minStepDelta: Double = 0.002
    private static let finePrecisionScale: Double = 0.25
    private static let maxTapDuration: TimeInterval = 0.25
    private static let maxTapTravel: Double = 0.015
    private static let maxDoubleTapGap: TimeInterval = 0.34
    private static let maxDoubleTapDriftY: Double = 0.08

    private var activeTouchID: Int32?
    private var activeSide: EdgeSide?
    private var startY: Double = 0
    private var startTime: TimeInterval = 0
    private var lastY: Double = 0
    private var maxTravelY: Double = 0
    private var sliding = false
    private var blockedUntilLift = false
    private var slideValue: Double = 0
    private var lastTapLiftTime: TimeInterval?
    private var lastTapSide: EdgeSide?
    private var lastTapY: Double = 0

    public init() {}

    public mutating func reset() {
        clearCurrentTouch()
        lastTapLiftTime = nil
        lastTapSide = nil
        lastTapY = 0
    }

    public mutating func process(
        touches: [EdgeTouchSample],
        uptime: TimeInterval,
        finePrecision: Bool = false,
        config: EdgeGestureConfig = EdgeGestureConfig(),
        readCurrentValue: (EdgeSide) -> Double?
    ) -> GestureStepResult {
        let active = touches.filter(\.isActive)
        if active.isEmpty {
            let tapAction = evaluateLiftForDoubleTap(uptime: uptime, config: config)
            clearCurrentTouch()
            return GestureStepResult(
                action: tapAction,
                telemetry: TouchTelemetry(
                    activeTouchCount: 0,
                    x: nil,
                    y: nil,
                    side: nil,
                    phase: .idle,
                    statusNote: "No active touch"
                )
            )
        }

        if blockedUntilLift {
            let first = active.first
            return GestureStepResult(
                action: .none,
                telemetry: TouchTelemetry(
                    activeTouchCount: active.count,
                    x: first?.x,
                    y: first?.y,
                    side: activeSide,
                    phase: active.count > 1 ? .blockedMultiTouch : .outsideEdge,
                    statusNote: active.count > 1 ? "Blocked: multiple fingers" : "Lift finger to reset"
                )
            )
        }

        guard active.count == 1, let touch = active.first else {
            blockedUntilLift = true
            invalidatePendingTap()
            return GestureStepResult(
                action: .none,
                telemetry: TouchTelemetry(
                    activeTouchCount: active.count,
                    x: active.first?.x,
                    y: active.first?.y,
                    side: activeSide,
                    phase: .blockedMultiTouch,
                    statusNote: "Blocked: \(active.count) fingers active"
                )
            )
        }

        let x = Double(touch.x)
        let y = Double(touch.y)
        guard x.isFinite, y.isFinite else {
            blockedUntilLift = true
            invalidatePendingTap()
            return GestureStepResult(
                action: .none,
                telemetry: TouchTelemetry(
                    activeTouchCount: 1,
                    x: touch.x,
                    y: touch.y,
                    side: nil,
                    phase: .outsideEdge,
                    statusNote: "Ignored: invalid touch coordinates"
                )
            )
        }

        if activeTouchID == nil {
            let isLeft = x <= config.edgeWidth
            let isRight = x >= 1.0 - config.edgeWidth
            guard isLeft || isRight else {
                blockedUntilLift = true
                invalidatePendingTap()
                let pct = Int((config.edgeWidth * 100).rounded())
                return GestureStepResult(
                    action: .none,
                    telemetry: TouchTelemetry(
                        activeTouchCount: 1,
                        x: touch.x,
                        y: touch.y,
                        side: nil,
                        phase: .outsideEdge,
                        statusNote: "Outside \(pct)% edge zone"
                    )
                )
            }

            let side: EdgeSide = isLeft ? .left : .right
            let isEnabled = side == .left ? config.leftEnabled : config.rightEnabled
            guard isEnabled else {
                blockedUntilLift = true
                invalidatePendingTap()
                return GestureStepResult(
                    action: .none,
                    telemetry: TouchTelemetry(
                        activeTouchCount: 1,
                        x: touch.x,
                        y: touch.y,
                        side: side,
                        phase: .blockedDisabled,
                        statusNote: "\(side.rawValue.capitalized) edge disabled"
                    )
                )
            }

            activeTouchID = touch.id
            activeSide = side
            startY = y
            lastY = y
            maxTravelY = 0
            startTime = uptime
            return GestureStepResult(
                action: .none,
                telemetry: TouchTelemetry(
                    activeTouchCount: 1,
                    x: touch.x,
                    y: touch.y,
                    side: side,
                    phase: .waitingThreshold,
                    statusNote: "Inside \(side.rawValue) edge — slide to activate"
                )
            )
        }

        guard activeTouchID == touch.id, let side = activeSide else {
            blockedUntilLift = true
            invalidatePendingTap()
            return GestureStepResult(
                action: .none,
                telemetry: TouchTelemetry(
                    activeTouchCount: 1,
                    x: touch.x,
                    y: touch.y,
                    side: activeSide,
                    phase: .blockedMultiTouch,
                    statusNote: "Blocked: finger changed"
                )
            )
        }

        let stillInBand = side == .left
            ? x <= config.edgeWidth + Self.edgeExitGrace
            : x >= 1.0 - config.edgeWidth - Self.edgeExitGrace

        guard stillInBand else {
            blockedUntilLift = true
            invalidatePendingTap()
            return GestureStepResult(
                action: .none,
                telemetry: TouchTelemetry(
                    activeTouchCount: 1,
                    x: touch.x,
                    y: touch.y,
                    side: side,
                    phase: .blockedOffEdge,
                    statusNote: "Moved out of \(side.rawValue) edge band"
                )
            )
        }

        let travel = abs(y - startY)
        maxTravelY = max(maxTravelY, travel)

        if !sliding {
            let elapsed = uptime - startTime
            guard travel >= Self.activationTravel, elapsed >= Self.activationDwell else {
                return GestureStepResult(
                    action: .none,
                    telemetry: TouchTelemetry(
                        activeTouchCount: 1,
                        x: touch.x,
                        y: touch.y,
                        side: side,
                        phase: .waitingThreshold,
                        statusNote: String(format: "Waiting: %.1f%% travel / %d ms", travel * 100, Int(elapsed * 1000))
                    )
                )
            }

            guard let current = readCurrentValue(side) else {
                blockedUntilLift = true
                invalidatePendingTap()
                return GestureStepResult(
                    action: .failedToRead(side: side),
                    telemetry: TouchTelemetry(
                        activeTouchCount: 1,
                        x: touch.x,
                        y: touch.y,
                        side: side,
                        phase: .blockedDisabled,
                        statusNote: "Could not read current level"
                    )
                )
            }

            sliding = true
            invalidatePendingTap()
            slideValue = min(1, max(0, current))
            lastY = y
            return GestureStepResult(
                action: .activated(side: side, value: slideValue),
                telemetry: TouchTelemetry(
                    activeTouchCount: 1,
                    x: touch.x,
                    y: touch.y,
                    side: side,
                    phase: .sliding,
                    statusNote: "Active on \(side.rawValue) edge"
                )
            )
        }

        let rawDelta = y - lastY
        guard abs(rawDelta) >= Self.minStepDelta else {
            return GestureStepResult(
                action: .none,
                telemetry: TouchTelemetry(
                    activeTouchCount: 1,
                    x: touch.x,
                    y: touch.y,
                    side: side,
                    phase: .sliding,
                    statusNote: finePrecision ? "Sliding (\(side.rawValue), fine)" : "Sliding (\(side.rawValue))"
                )
            )
        }

        lastY = y
        let direction = ((side == .left && config.invertLeft) || (side == .right && config.invertRight)) ? -1.0 : 1.0
        let multiplier = config.sensitivity * (finePrecision ? Self.finePrecisionScale : 1.0) * direction
        slideValue = min(1, max(0, slideValue + rawDelta * multiplier))
        return GestureStepResult(
            action: .adjusted(side: side, value: slideValue),
            telemetry: TouchTelemetry(
                activeTouchCount: 1,
                x: touch.x,
                y: touch.y,
                side: side,
                phase: .sliding,
                statusNote: finePrecision ? "Sliding (\(side.rawValue), 0.25x fine)" : "Sliding (\(side.rawValue))"
            )
        )
    }

    private mutating func evaluateLiftForDoubleTap(uptime: TimeInterval, config: EdgeGestureConfig) -> GestureAction {
        guard config.doubleTapMuteEnabled,
              !blockedUntilLift,
              !sliding,
              let side = activeSide,
              uptime - startTime <= Self.maxTapDuration,
              maxTravelY <= Self.maxTapTravel else {
            return .none
        }

        if let prevTime = lastTapLiftTime,
           lastTapSide == side,
           uptime - prevTime <= Self.maxDoubleTapGap,
           abs(startY - lastTapY) <= Self.maxDoubleTapDriftY {
            invalidatePendingTap()
            return .doubleTapped(side: side)
        }

        lastTapLiftTime = uptime
        lastTapSide = side
        lastTapY = startY
        return .none
    }

    private mutating func clearCurrentTouch() {
        activeTouchID = nil
        activeSide = nil
        startY = 0
        startTime = 0
        lastY = 0
        maxTravelY = 0
        sliding = false
        blockedUntilLift = false
    }

    private mutating func invalidatePendingTap() {
        lastTapLiftTime = nil
        lastTapSide = nil
        lastTapY = 0
    }
}

