import Carbon.HIToolbox
import Foundation

/// Registers system-wide Carbon hotkeys without requiring Accessibility permission.
@MainActor
final class GlobalHotkey {
    enum Action: UInt32, CaseIterable {
        case toggleEdgeBar = 1   // ⌥⌘E
        case triggerPortalDemo = 2 // ⌥⌘P
        case openPortalDebug = 3 // ⌥⌘D
    }

    private nonisolated(unsafe) var hotKeyRefs: [UInt32: EventHotKeyRef] = [:]
    private nonisolated(unsafe) var eventHandlerRef: EventHandlerRef?
    private var handlers: [UInt32: @MainActor () -> Void] = [:]

    deinit {
        for (_, ref) in hotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
        }
    }

    func configure(
        toggleEdgeBar: (@MainActor () -> Void)?,
        triggerPortalDemo: (@MainActor () -> Void)?,
        openPortalDebug: (@MainActor () -> Void)? = nil
    ) {
        if let toggleEdgeBar {
            handlers[Action.toggleEdgeBar.rawValue] = toggleEdgeBar
        }
        if let triggerPortalDemo {
            handlers[Action.triggerPortalDemo.rawValue] = triggerPortalDemo
        }
        if let openPortalDebug {
            handlers[Action.openPortalDebug.rawValue] = openPortalDebug
        }
    }

    func setEnabled(_ action: Action, enabled: Bool) {
        if enabled {
            installHandlerIfNeeded()
            register(action)
        } else {
            unregister(action)
        }
    }

    private func installHandlerIfNeeded() {
        guard eventHandlerRef == nil else { return }

        var eventSpec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let selfPointer = UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())

        InstallEventHandler(
            GetApplicationEventTarget(),
            { _, eventRef, userData in
                guard let userData, let eventRef else { return noErr }
                var hotKeyID = EventHotKeyID()
                let status = GetEventParameter(
                    eventRef,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotKeyID
                )
                guard status == noErr else { return noErr }
                let id = hotKeyID.id
                let manager = Unmanaged<GlobalHotkey>.fromOpaque(userData).takeUnretainedValue()
                Task { @MainActor in
                    manager.dispatch(id: id)
                }
                return noErr
            },
            1,
            &eventSpec,
            selfPointer,
            &eventHandlerRef
        )
    }

    private func dispatch(id: UInt32) {
        handlers[id]?()
    }

    private func register(_ action: Action) {
        guard hotKeyRefs[action.rawValue] == nil else { return }
        let keyCode: UInt32
        switch action {
        case .toggleEdgeBar:
            keyCode = UInt32(kVK_ANSI_E)
        case .triggerPortalDemo:
            keyCode = UInt32(kVK_ANSI_P)
        case .openPortalDebug:
            keyCode = UInt32(kVK_ANSI_D)
        }

        let hotKeyID = EventHotKeyID(signature: OSType(0x45444742), id: action.rawValue) // 'EDGB'
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            keyCode,
            UInt32(optionKey | cmdKey),
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &ref
        )
        if status == noErr, let ref {
            hotKeyRefs[action.rawValue] = ref
        }
    }

    private func unregister(_ action: Action) {
        if let ref = hotKeyRefs.removeValue(forKey: action.rawValue) {
            UnregisterEventHotKey(ref)
        }
    }
}
