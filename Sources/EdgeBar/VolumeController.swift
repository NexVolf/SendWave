import AudioToolbox
import CoreAudio
import Foundation

/// Reads and writes output volume, mute state, and active device info on the default Core Audio device.
struct VolumeController {
    func deviceName() -> String? {
        guard let device = defaultOutputDevice() else { return nil }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(device, &address) else { return nil }
        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &name) == noErr,
              let resolved = name?.takeRetainedValue() else {
            return nil
        }
        return resolved as String
    }

    func get() -> Float? {
        guard let device = defaultOutputDevice() else { return nil }
        let candidates: [AudioObjectPropertyAddress] = [
            outputAddress(kAudioHardwareServiceDeviceProperty_VirtualMainVolume),
            outputAddress(kAudioDevicePropertyVolumeScalar)
        ]
        for var address in candidates {
            if let value = readFloat(device: device, address: &address) {
                return min(1, max(0, value))
            }
        }
        let channels = [UInt32(1), UInt32(2)].compactMap { element -> Float? in
            var address = outputAddress(kAudioDevicePropertyVolumeScalar, element: element)
            return readFloat(device: device, address: &address)
        }
        guard !channels.isEmpty else { return nil }
        let average = channels.reduce(0, +) / Float(channels.count)
        return min(1, max(0, average))
    }

    @discardableResult
    func set(_ value: Float) -> Bool {
        guard let device = defaultOutputDevice() else { return false }
        let clamped = min(1, max(0, value))

        var wrote = false
        let candidates: [AudioObjectPropertyAddress] = [
            outputAddress(kAudioHardwareServiceDeviceProperty_VirtualMainVolume),
            outputAddress(kAudioDevicePropertyVolumeScalar)
        ]
        for var address in candidates where writeFloat(clamped, device: device, address: &address) {
            wrote = true
            break
        }

        if !wrote {
            for element in [UInt32(1), UInt32(2)] {
                var address = outputAddress(kAudioDevicePropertyVolumeScalar, element: element)
                if writeFloat(clamped, device: device, address: &address) {
                    wrote = true
                }
            }
        }

        if wrote && clamped > 0 {
            _ = setMuted(false, device: device)
        }
        return wrote
    }

    func isMuted() -> Bool {
        guard let device = defaultOutputDevice() else { return false }
        return readMuteState(device: device) ?? false
    }

    @discardableResult
    func setMuted(_ muted: Bool) -> Bool {
        guard let device = defaultOutputDevice() else { return false }
        return setMuted(muted, device: device)
    }

    @discardableResult
    func toggleMute() -> Bool? {
        guard let device = defaultOutputDevice() else { return nil }
        let current = readMuteState(device: device) ?? false
        let next = !current
        return setMuted(next, device: device) ? next : nil
    }

    fileprivate func defaultOutputDevice() -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var device = AudioObjectID(0)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device
        ) == noErr, device != 0 else {
            return nil
        }
        return device
    }

    private func outputAddress(
        _ selector: AudioObjectPropertySelector,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: element
        )
    }

    private func readFloat(device: AudioObjectID, address: inout AudioObjectPropertyAddress) -> Float? {
        guard AudioObjectHasProperty(device, &address) else { return nil }
        var value: Float = 0
        var size = UInt32(MemoryLayout<Float>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr,
              value.isFinite else {
            return nil
        }
        return value
    }

    private func writeFloat(
        _ value: Float,
        device: AudioObjectID,
        address: inout AudioObjectPropertyAddress
    ) -> Bool {
        guard AudioObjectHasProperty(device, &address) else { return false }
        var isSettable: DarwinBoolean = false
        guard AudioObjectIsPropertySettable(device, &address, &isSettable) == noErr,
              isSettable.boolValue else {
            return false
        }
        var mutable = value
        return AudioObjectSetPropertyData(
            device, &address, 0, nil,
            UInt32(MemoryLayout<Float>.size), &mutable
        ) == noErr
    }

    private func readMuteState(device: AudioObjectID) -> Bool? {
        var muteAddress = outputAddress(kAudioDevicePropertyMute)
        guard AudioObjectHasProperty(device, &muteAddress) else { return nil }
        var muted: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(device, &muteAddress, 0, nil, &size, &muted) == noErr else {
            return nil
        }
        return muted != 0
    }

    private func setMuted(_ muted: Bool, device: AudioObjectID) -> Bool {
        var muteAddress = outputAddress(kAudioDevicePropertyMute)
        guard AudioObjectHasProperty(device, &muteAddress) else { return false }
        var isSettable: DarwinBoolean = false
        guard AudioObjectIsPropertySettable(device, &muteAddress, &isSettable) == noErr,
              isSettable.boolValue else {
            return false
        }
        var value: UInt32 = muted ? 1 : 0
        let size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectSetPropertyData(device, &muteAddress, 0, nil, size, &value) == noErr
    }
}

/// Observes Core Audio default output device switches and external volume/mute updates.
@MainActor
final class AudioDeviceObserver {
    private let controller = VolumeController()
    private let onChange: @MainActor () -> Void

    private var defaultDeviceBlock: AudioObjectPropertyListenerBlock?
    private var deviceListenerBlock: AudioObjectPropertyListenerBlock?
    private var observedDevice: AudioObjectID?

    private let systemObject = AudioObjectID(kAudioObjectSystemObject)
    private var defaultDeviceAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )

    init(onChange: @escaping @MainActor () -> Void) {
        self.onChange = onChange
        startObserving()
    }

    func invalidate() {
        if let defaultDeviceBlock {
            AudioObjectRemovePropertyListenerBlock(
                systemObject,
                &defaultDeviceAddress,
                DispatchQueue.main,
                defaultDeviceBlock
            )
            self.defaultDeviceBlock = nil
        }
        if let device = observedDevice, let deviceListenerBlock {
            for var addr in Self.devicePropertyAddresses() {
                AudioObjectRemovePropertyListenerBlock(device, &addr, DispatchQueue.main, deviceListenerBlock)
            }
            self.deviceListenerBlock = nil
            self.observedDevice = nil
        }
    }

    private func startObserving() {
        let systemBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.rebindDeviceListeners()
                self.onChange()
            }
        }
        defaultDeviceBlock = systemBlock
        AudioObjectAddPropertyListenerBlock(
            systemObject,
            &defaultDeviceAddress,
            DispatchQueue.main,
            systemBlock
        )
        rebindDeviceListeners()
    }

    private func rebindDeviceListeners() {
        if let previous = observedDevice, let deviceListenerBlock {
            for var addr in Self.devicePropertyAddresses() {
                AudioObjectRemovePropertyListenerBlock(previous, &addr, DispatchQueue.main, deviceListenerBlock)
            }
        }
        observedDevice = controller.defaultOutputDevice()
        guard let device = observedDevice else { return }

        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.onChange()
            }
        }
        deviceListenerBlock = block
        for var addr in Self.devicePropertyAddresses() where AudioObjectHasProperty(device, &addr) {
            AudioObjectAddPropertyListenerBlock(device, &addr, DispatchQueue.main, block)
        }
    }

    nonisolated private static func devicePropertyAddresses() -> [AudioObjectPropertyAddress] {
        [
            AudioObjectPropertyAddress(
                mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            ),
            AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            ),
            AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyMute,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
        ]
    }
}
