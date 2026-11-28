import CoreGraphics
import Foundation

public enum PortalProgressMath {
    public static let minCardScale: Double = 0.30
    public static let maxCardScale: Double = 1.0

    public static func clampedProgress(_ raw: Double) -> Double {
        guard raw.isFinite else { return 0 }
        return min(1, max(0, raw))
    }

    public static func clampedNormalizedPosition(_ raw: Double) -> Double {
        guard raw.isFinite else { return 0.5 }
        return min(1, max(0, raw))
    }

    /// Maps drag progress (0...1) to emerging thumbnail scale (0.30 -> 1.0).
    public static func cardScale(progress: Double, committed: Bool) -> Double {
        if committed { return maxCardScale }
        let p = clampedProgress(progress)
        return minCardScale + (maxCardScale - minCardScale) * p
    }

    /// Computes how far the thumbnail emerges inward from the portal doorway.
    public static func cardSlideOffset(
        progress: Double,
        edge: PortalEdge,
        committed: Bool,
        maxTravel: CGFloat = 148,
        committedTravel: CGFloat = 166
    ) -> CGSize {
        let distance = committed ? committedTravel : maxTravel * CGFloat(clampedProgress(progress))
        switch edge {
        case .left:
            return CGSize(width: distance, height: 0)
        case .right:
            return CGSize(width: -distance, height: 0)
        case .top:
            return CGSize(width: 0, height: distance)
        }
    }

    /// Maps normalized phone position (0...1) to a pixel coordinate inside a portal strip canvas,
    /// keeping the ring inside the visible bounds with a safe corner margin.
    public static func portalCenter(
        in size: CGSize,
        edge: PortalEdge,
        normalizedPosition: Double,
        ringSpan: CGFloat
    ) -> CGPoint {
        let t = CGFloat(clampedNormalizedPosition(normalizedPosition))
        let halfSpan = ringSpan / 2
        switch edge {
        case .left:
            let minY = min(size.height / 2, halfSpan + 24)
            let maxY = max(minY, size.height - halfSpan - 24)
            return CGPoint(x: 0, y: minY + (maxY - minY) * t)
        case .right:
            let minY = min(size.height / 2, halfSpan + 24)
            let maxY = max(minY, size.height - halfSpan - 24)
            return CGPoint(x: size.width, y: minY + (maxY - minY) * t)
        case .top:
            let minX = min(size.width / 2, halfSpan + 24)
            let maxX = max(minX, size.width - halfSpan - 24)
            return CGPoint(x: minX + (maxX - minX) * t, y: 0)
        }
    }

    public static func transferPercent(bytesReceived: Int64, totalBytes: Int64) -> Int {
        guard totalBytes > 0 else { return 0 }
        let ratio = Double(max(0, bytesReceived)) / Double(totalBytes)
        return min(100, max(0, Int((ratio * 100).rounded())))
    }
}

/// Frame-rate-independent exponential smoother so 16-50 ms network updates
/// interpolate fluidly at 60/120 Hz.
public struct PortalSmoother: Equatable, Sendable {
    public private(set) var currentProgress: Double = 0
    public private(set) var targetProgress: Double = 0
    public private(set) var currentY: Double = 0.5
    public private(set) var targetY: Double = 0.5

    private let progressTimeConstant: TimeInterval
    private let positionTimeConstant: TimeInterval

    public init(
        initialProgress: Double = 0,
        initialY: Double = 0.5,
        progressTimeConstant: TimeInterval = 0.045,
        positionTimeConstant: TimeInterval = 0.055
    ) {
        let p = PortalProgressMath.clampedProgress(initialProgress)
        let y = PortalProgressMath.clampedNormalizedPosition(initialY)
        self.currentProgress = p
        self.targetProgress = p
        self.currentY = y
        self.targetY = y
        self.progressTimeConstant = max(0.005, progressTimeConstant)
        self.positionTimeConstant = max(0.005, positionTimeConstant)
    }

    public var isSettled: Bool {
        currentProgress == targetProgress && currentY == targetY
    }

    public mutating func setTargets(progress: Double, y: Double) {
        targetProgress = PortalProgressMath.clampedProgress(progress)
        targetY = PortalProgressMath.clampedNormalizedPosition(y)
    }

    public mutating func snap(progress: Double, y: Double) {
        let p = PortalProgressMath.clampedProgress(progress)
        let ny = PortalProgressMath.clampedNormalizedPosition(y)
        currentProgress = p
        targetProgress = p
        currentY = ny
        targetY = ny
    }

    public mutating func step(dt: TimeInterval) {
        guard dt > 0, dt.isFinite else { return }
        let clampedDt = min(0.1, dt)
        currentProgress = advance(current: currentProgress, target: targetProgress, dt: clampedDt, tau: progressTimeConstant)
        currentY = advance(current: currentY, target: targetY, dt: clampedDt, tau: positionTimeConstant)
    }

    private func advance(current: Double, target: Double, dt: TimeInterval, tau: TimeInterval) -> Double {
        let delta = target - current
        if abs(delta) < 0.0005 {
            return target
        }
        let alpha = 1.0 - exp(-dt / tau)
        return current + delta * alpha
    }
}

