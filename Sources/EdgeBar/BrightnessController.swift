import CoreGraphics
import Darwin
import Foundation

/// Uses DisplayServices dynamically because there is no supported macOS API
/// for changing the built-in Apple Silicon panel backlight.
final class BrightnessController {
    private typealias SetBrightness = @convention(c) (UInt32, Float) -> Int32
    private typealias GetBrightness = @convention(c) (UInt32, UnsafeMutablePointer<Float>) -> Int32

    private let handle: UnsafeMutableRawPointer?
    private let getBrightness: GetBrightness?
    private let setBrightness: SetBrightness?

    init() {
        handle = dlopen(
            "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices",
            RTLD_LAZY
        )
        if let handle {
            getBrightness = dlsym(handle, "DisplayServicesGetBrightness").map {
                unsafeBitCast($0, to: GetBrightness.self)
            }
            setBrightness = dlsym(handle, "DisplayServicesSetBrightness").map {
                unsafeBitCast($0, to: SetBrightness.self)
            }
        } else {
            getBrightness = nil
            setBrightness = nil
        }
    }

    deinit {
        if let handle { dlclose(handle) }
    }

    func get() -> Float? {
        guard let getBrightness else { return nil }
        var value: Float = 0
        guard getBrightness(targetDisplayID(), &value) == 0, value.isFinite else { return nil }
        return min(1, max(0, value))
    }

    @discardableResult
    func set(_ value: Float) -> Bool {
        guard let setBrightness else { return false }
        return setBrightness(targetDisplayID(), min(1, max(0, value))) == 0
    }

    private func targetDisplayID() -> CGDirectDisplayID {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else {
            return CGMainDisplayID()
        }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &displays, &count) == .success else {
            return CGMainDisplayID()
        }
        return displays.prefix(Int(count)).first(where: { CGDisplayIsBuiltin($0) != 0 }) ?? CGMainDisplayID()
    }
}
