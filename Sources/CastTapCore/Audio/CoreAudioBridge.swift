import Foundation
import CoreAudio

public struct VirtualAudioDeviceInfo: Equatable {
    public let speakerId: String
    public let outputDeviceID: AudioObjectID
    public let captureDeviceID: AudioObjectID
    public let name: String
}

public final class CoreAudioBridge {
    public static let driverBundleID = "com.casttap.driver"
    public static let expectedDriverVersion = "1.0.0"

    // Custom selectors matching Driver/CastTapDriver.c
    private static let kSelectorDeviceConfig: AudioObjectPropertySelector = 0x63746366  // 'ctcf'
    private static let kSelectorDriverVersion: AudioObjectPropertySelector = 0x63747672 // 'ctvr'
    private static let kSelectorLatencyMs: AudioObjectPropertySelector = 0x63746C74     // 'ctlt'

    public var onDefaultOutputChanged: ((AudioObjectID, String?) -> Void)?
    public var onDeviceRunningChanged: ((String, Bool) -> Void)?
    public var onDeviceVolumeChanged: ((String, Float) -> Void)?
    public var onDeviceMuteChanged: ((String, Bool) -> Void)?
    public var onDevicesListChanged: (() -> Void)?

    private let listenerQueue = DispatchQueue(label: "com.casttap.coreaudio.listeners", qos: .userInitiated)
    private var defaultOutputBlock: AudioObjectPropertyListenerBlock?
    private var devicesListBlock: AudioObjectPropertyListenerBlock?

    private struct DeviceListenerRecord {
        let deviceID: AudioObjectID
        let address: AudioObjectPropertyAddress
        let block: AudioObjectPropertyListenerBlock
    }
    private var deviceListeners: [DeviceListenerRecord] = []

    public init() {}

    deinit {
        stopMonitoring()
    }

    // MARK: - Driver Detection & Configuration Sync

    public func findDriverPlugInObjectID() -> AudioObjectID? {
        var bundleID: CFString = Self.driverBundleID as CFString
        var plugInID: AudioObjectID = kAudioObjectUnknown
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslateBundleIDToPlugIn,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafePointer(to: &bundleID) { qualPtr in
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                UInt32(MemoryLayout<CFString>.size),
                qualPtr,
                &size,
                &plugInID
            )
        }
        guard status == noErr, plugInID != kAudioObjectUnknown else {
            return nil
        }
        return plugInID
    }

    public func isDriverInstalled() -> Bool {
        findDriverPlugInObjectID() != nil
    }

    public func installedDriverVersion() -> String? {
        guard let plugInID = findDriverPlugInObjectID() else { return nil }
        var address = AudioObjectPropertyAddress(
            mSelector: Self.kSelectorDriverVersion,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(plugInID, &address, 0, nil, &size, &cfStr)
        guard status == noErr, let str = cfStr?.takeRetainedValue() else { return nil }
        return str as String
    }

    public static func serializeDriverConfig(_ speakers: [SavedSpeaker]) -> String {
        speakers
            .filter { $0.isEnabled }
            .map { speaker in
                let safeId = SavedSpeaker.sanitizeIdentifier(speaker.id)
                let safeName = speaker.effectiveDisplayName
                    .replacingOccurrences(of: "\t", with: " ")
                    .replacingOccurrences(of: "\n", with: " ")
                    .replacingOccurrences(of: "\r", with: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let finalName = safeName.isEmpty ? "Cast Speaker" : safeName
                return "\(safeId)\t\(finalName)"
            }
            .joined(separator: "\n")
    }

    @discardableResult
    public func syncVirtualDevices(_ speakers: [SavedSpeaker]) -> Bool {
        guard let plugInID = findDriverPlugInObjectID() else { return false }
        let configText = Self.serializeDriverConfig(speakers)
        var cfStr: CFString = configText as CFString
        var address = AudioObjectPropertyAddress(
            mSelector: Self.kSelectorDeviceConfig,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = withUnsafePointer(to: &cfStr) { ptr in
            AudioObjectSetPropertyData(
                plugInID,
                &address,
                0,
                nil,
                UInt32(MemoryLayout<CFString>.size),
                ptr
            )
        }
        return status == noErr
    }

    @discardableResult
    public func syncLatencyMs(_ ms: Int) -> Bool {
        guard let plugInID = findDriverPlugInObjectID() else { return false }
        let clamped = max(0, min(5000, ms))
        var cfStr: CFString = "\(clamped)" as CFString
        var address = AudioObjectPropertyAddress(
            mSelector: Self.kSelectorLatencyMs,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = withUnsafePointer(to: &cfStr) { ptr in
            AudioObjectSetPropertyData(
                plugInID,
                &address,
                0,
                nil,
                UInt32(MemoryLayout<CFString>.size),
                ptr
            )
        }
        return status == noErr
    }

    // MARK: - Device Lookup & Control

    public func deviceID(forUID uid: String) -> AudioObjectID? {
        var cfUID: CFString = uid as CFString
        var deviceID: AudioObjectID = kAudioObjectUnknown
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafePointer(to: &cfUID) { qualPtr in
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                UInt32(MemoryLayout<CFString>.size),
                qualPtr,
                &size,
                &deviceID
            )
        }
        guard status == noErr, deviceID != kAudioObjectUnknown else {
            return nil
        }
        return deviceID
    }

    public func deviceUID(forDeviceID deviceID: AudioObjectID) -> String? {
        guard deviceID != kAudioObjectUnknown else { return nil }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &cfStr)
        guard status == noErr, let str = cfStr?.takeRetainedValue() else { return nil }
        return str as String
    }

    public func defaultOutputDeviceID() -> AudioObjectID {
        var deviceID: AudioObjectID = kAudioObjectUnknown
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        )
        return status == noErr ? deviceID : kAudioObjectUnknown
    }

    @discardableResult
    public func setDefaultOutputDevice(_ deviceID: AudioObjectID) -> Bool {
        var id = deviceID
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectSetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            UInt32(MemoryLayout<AudioObjectID>.size),
            &id
        )
        return status == noErr
    }

    public func isDeviceRunningSomewhere(_ deviceID: AudioObjectID) -> Bool {
        var running: UInt32 = 0
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &running)
        return status == noErr && running != 0
    }

    public func outputVolume(forDeviceID deviceID: AudioObjectID) -> Float? {
        var volume: Float32 = 0
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size = UInt32(MemoryLayout<Float32>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &volume)
        return status == noErr ? volume : nil
    }

    @discardableResult
    public func setOutputVolume(_ volume: Float, forDeviceID deviceID: AudioObjectID) -> Bool {
        var val = Float32(max(0.0, min(1.0, volume)))
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectSetPropertyData(
            deviceID,
            &address,
            0,
            nil,
            UInt32(MemoryLayout<Float32>.size),
            &val
        )
        return status == noErr
    }

    public func outputMute(forDeviceID deviceID: AudioObjectID) -> Bool? {
        var muted: UInt32 = 0
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &muted)
        return status == noErr ? (muted != 0) : nil
    }

    @discardableResult
    public func setOutputMute(_ muted: Bool, forDeviceID deviceID: AudioObjectID) -> Bool {
        var val: UInt32 = muted ? 1 : 0
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectSetPropertyData(
            deviceID,
            &address,
            0,
            nil,
            UInt32(MemoryLayout<UInt32>.size),
            &val
        )
        return status == noErr
    }

    public func speakerId(fromOutputDeviceUID uid: String?) -> String? {
        guard let uid, uid.hasPrefix("com.casttap.output.") else { return nil }
        return String(uid.dropFirst("com.casttap.output.".count))
    }

    // MARK: - Property Monitoring

    public func startMonitoring() {
        stopMonitoring()

        var defaultAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let defaultBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            let devID = self.defaultOutputDeviceID()
            let uid = self.deviceUID(forDeviceID: devID)
            self.onDefaultOutputChanged?(devID, uid)
        }
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &defaultAddr,
            listenerQueue,
            defaultBlock
        )
        defaultOutputBlock = defaultBlock

        var devicesAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let devicesBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.onDevicesListChanged?()
        }
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &devicesAddr,
            listenerQueue,
            devicesBlock
        )
        devicesListBlock = devicesBlock
    }

    public func stopMonitoring() {
        if let block = defaultOutputBlock {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &addr,
                listenerQueue,
                block
            )
            defaultOutputBlock = nil
        }

        if let block = devicesListBlock {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDevices,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &addr,
                listenerQueue,
                block
            )
            devicesListBlock = nil
        }

        removeAllDeviceListeners()
    }

    public func refreshDeviceListeners(for speakers: [SavedSpeaker]) {
        removeAllDeviceListeners()

        for speaker in speakers where speaker.isEnabled {
            guard let outDevID = deviceID(forUID: speaker.outputDeviceUID) else { continue }
            let speakerId = speaker.id

            // Running state listener
            var runAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            let runBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                guard let self else { return }
                let running = self.isDeviceRunningSomewhere(outDevID)
                self.onDeviceRunningChanged?(speakerId, running)
            }
            if AudioObjectAddPropertyListenerBlock(outDevID, &runAddr, listenerQueue, runBlock) == noErr {
                deviceListeners.append(DeviceListenerRecord(deviceID: outDevID, address: runAddr, block: runBlock))
            }

            // Volume listener
            var volAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            let volBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                guard let self, let vol = self.outputVolume(forDeviceID: outDevID) else { return }
                self.onDeviceVolumeChanged?(speakerId, vol)
            }
            if AudioObjectAddPropertyListenerBlock(outDevID, &volAddr, listenerQueue, volBlock) == noErr {
                deviceListeners.append(DeviceListenerRecord(deviceID: outDevID, address: volAddr, block: volBlock))
            }

            // Mute listener
            var muteAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyMute,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            let muteBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                guard let self, let muted = self.outputMute(forDeviceID: outDevID) else { return }
                self.onDeviceMuteChanged?(speakerId, muted)
            }
            if AudioObjectAddPropertyListenerBlock(outDevID, &muteAddr, listenerQueue, muteBlock) == noErr {
                deviceListeners.append(DeviceListenerRecord(deviceID: outDevID, address: muteAddr, block: muteBlock))
            }
        }
    }

    private func removeAllDeviceListeners() {
        for rec in deviceListeners {
            var addr = rec.address
            AudioObjectRemovePropertyListenerBlock(rec.deviceID, &addr, listenerQueue, rec.block)
        }
        deviceListeners.removeAll()
    }
}
