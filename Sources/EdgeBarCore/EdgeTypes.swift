import Foundation

public enum EdgeSide: String, Sendable, Equatable {
    case left
    case right
}

public enum EdgeRole: String, CaseIterable, Codable, Identifiable, Sendable {
    case brightness
    case volume
    case keyboardBrightness
    case off

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .brightness: "Brightness"
        case .volume: "Volume"
        case .keyboardBrightness: "Keyboard Light"
        case .off: "Off"
        }
    }

    public var shortTitle: String {
        switch self {
        case .brightness: "Bright"
        case .volume: "Vol"
        case .keyboardBrightness: "Keys"
        case .off: "Off"
        }
    }

    public var systemImage: String {
        switch self {
        case .brightness: "sun.max"
        case .volume: "speaker.wave.2"
        case .keyboardBrightness: "light.max"
        case .off: "nosign"
        }
    }

    public var adjustmentKind: AdjustmentKind? {
        switch self {
        case .brightness: .brightness
        case .volume: .volume
        case .keyboardBrightness: .keyboardBrightness
        case .off: nil
        }
    }
}

public enum AdjustmentKind: String, Equatable, Sendable {
    case brightness
    case volume
    case keyboardBrightness

    public var title: String {
        switch self {
        case .brightness: "Brightness"
        case .volume: "Volume"
        case .keyboardBrightness: "Keyboard Light"
        }
    }

    public func symbolName(for value: Double, isMuted: Bool = false) -> String {
        switch self {
        case .brightness:
            return value < 0.35 ? "sun.min.fill" : "sun.max.fill"
        case .volume:
            if isMuted || value <= 0.005 { return "speaker.slash.fill" }
            if value < 0.34 { return "speaker.wave.1.fill" }
            if value < 0.67 { return "speaker.wave.2.fill" }
            return "speaker.wave.3.fill"
        case .keyboardBrightness:
            return value <= 0.005 ? "light.min" : "light.max"
        }
    }
}

public enum MenuBarReadoutMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case iconOnly
    case compact

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .iconOnly: "Icon Only"
        case .compact: "Icon + %"
        }
    }
}

public enum HapticIntensity: String, CaseIterable, Codable, Identifiable, Sendable {
    case soft
    case medium
    case strong
    case max

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .soft: "Soft"
        case .medium: "Med"
        case .strong: "Strong"
        case .max: "Max"
        }
    }

    public var stepThreshold: Double {
        switch self {
        case .soft: 0.08
        case .medium: 0.05
        case .strong: 0.035
        case .max: 0.025
        }
    }

    public var cooldownSeconds: TimeInterval {
        switch self {
        case .soft: 0.070
        case .medium: 0.045
        case .strong: 0.030
        case .max: 0.024
        }
    }

    public var doublePulseOnStep: Bool {
        self == .max
    }

    public var doublePulseOnBoundary: Bool {
        self == .strong || self == .max
    }
}

public struct LevelDeltaSummary: Equatable, Sendable {
    public let currentPercent: Int
    public let startPercent: Int
    public let deltaPercent: Int

    public static func compute(value: Double, startValue: Double) -> LevelDeltaSummary {
        let clampedValue = min(1, max(0, value))
        let clampedStart = min(1, max(0, startValue))
        let currentPercent = Int((clampedValue * 100).rounded())
        let startPercent = Int((clampedStart * 100).rounded())
        return LevelDeltaSummary(
            currentPercent: currentPercent,
            startPercent: startPercent,
            deltaPercent: currentPercent - startPercent
        )
    }
}
