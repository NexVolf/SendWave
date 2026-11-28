import Foundation

/// Wraps Apple's private CoreBrightness `KeyboardBrightnessClient` dynamically to adjust
/// built-in MacBook keyboard backlighting when available.
final class KeyboardBrightnessController {
    private typealias CopyIDsFn = @convention(c) (AnyObject, Selector) -> Unmanaged<NSArray>?
    private typealias GetFn = @convention(c) (AnyObject, Selector, UInt64) -> Float
    private typealias SetFn = @convention(c) (AnyObject, Selector, Float, UInt64) -> Bool

    private let handle: UnsafeMutableRawPointer?
    private let client: NSObject?
    private let keyboardID: UInt64?

    var isAvailable: Bool {
        keyboardID != nil && get() != nil
    }

    init() {
        handle = dlopen(
            "/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness",
            RTLD_LAZY
        )
        guard handle != nil,
              let cls = NSClassFromString("KeyboardBrightnessClient") as? NSObject.Type else {
            client = nil
            keyboardID = nil
            return
        }

        let instance = cls.init()
        client = instance

        let idsSel = NSSelectorFromString("copyKeyboardBacklightIDs")
        if instance.responds(to: idsSel) {
            let imp = instance.method(for: idsSel)
            let fn = unsafeBitCast(imp, to: CopyIDsFn.self)
            if let array = fn(instance, idsSel)?.takeRetainedValue() as? [NSNumber],
               let first = array.first {
                keyboardID = first.uint64Value
                return
            }
        }
        keyboardID = 1
    }

    deinit {
        if let handle { dlclose(handle) }
    }

    func get() -> Float? {
        guard let client, let keyboardID else { return nil }
        let sel = NSSelectorFromString("brightnessForKeyboard:")
        guard client.responds(to: sel) else { return nil }
        let imp = client.method(for: sel)
        let fn = unsafeBitCast(imp, to: GetFn.self)
        let value = fn(client, sel, keyboardID)
        guard value.isFinite, value >= 0 else { return nil }
        return min(1, max(0, value))
    }

    @discardableResult
    func set(_ value: Float) -> Bool {
        guard let client, let keyboardID else { return false }
        let sel = NSSelectorFromString("setBrightness:forKeyboard:")
        guard client.responds(to: sel) else { return false }
        let imp = client.method(for: sel)
        let fn = unsafeBitCast(imp, to: SetFn.self)
        return fn(client, sel, min(1, max(0, value)), keyboardID)
    }
}

