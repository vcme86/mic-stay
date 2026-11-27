import CoreAudio
import Foundation

/// Transport categories derived directly from CoreAudio `kAudioDevicePropertyTransportType`.
enum AudioTransportKind: String, Codable, Equatable {
    case bluetooth
    case usb
    case builtIn
    case virtual
    case continuity
    case aggregate
    case pci
    case other

    var sfSymbolName: String {
        switch self {
        case .bluetooth:
            return "headphones"
        case .usb:
            return "cable.connector"
        case .builtIn:
            return "laptopcomputer"
        case .virtual:
            return "waveform"
        case .continuity:
            return "iphone"
        case .aggregate:
            return "square.stack.3d.up"
        case .pci:
            return "cpu"
        case .other:
            return "mic"
        }
    }
}

/// Metadata describing an available macOS audio input device.
struct AudioInputDevice: Equatable {
    let id: AudioDeviceID
    let uid: String
    let name: String
    let transport: AudioTransportKind
    let inputChannels: Int
    let nominalSampleRate: Double

    var hasValidInputFormat: Bool {
        inputChannels > 0 && nominalSampleRate > 0
    }
}

/// Result of enumerating CoreAudio devices, preserving completeness status alongside connected UIDs.
struct AudioHardwareSnapshot {
    let inputDevices: [AudioInputDevice]
    let allDeviceIDsByUID: [String: AudioDeviceID]
    let isComplete: Bool
}

/// Retains previously known devices for display when the current snapshot is incomplete.
func mergeHardwareSnapshot(previous: AudioHardwareSnapshot, current: AudioHardwareSnapshot) -> AudioHardwareSnapshot {
    guard !current.isComplete else { return current }

    var devicesByUID = current.allDeviceIDsByUID
    for (uid, id) in previous.allDeviceIDsByUID where devicesByUID[uid] == nil {
        devicesByUID[uid] = id
    }

    var inputsByUID = Dictionary(uniqueKeysWithValues: current.inputDevices.map { ($0.uid, $0) })
    for device in previous.inputDevices where inputsByUID[device.uid] == nil {
        inputsByUID[device.uid] = device
    }

    let sortedInputs = inputsByUID.values.sorted { lhs, rhs in
        let order = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
        if order != .orderedSame {
            return order == .orderedAscending
        }
        return lhs.uid < rhs.uid
    }

    return AudioHardwareSnapshot(
        inputDevices: sortedInputs,
        allDeviceIDsByUID: devicesByUID,
        isComplete: false
    )
}

enum AudioHardwareEvent {
    case devicesChanged
    case serviceRestarted
    case targetDeviceChanged
}

/// Enumerates CoreAudio input devices and manages C-callback property listeners cleanly.
final class AudioDeviceCatalog {
    private var onEvent: ((AudioHardwareEvent) -> Void)?
    private var hasDevicesListener = false
    private var hasServiceRestartedListener = false
    private var monitoredTargetDeviceIDs: Set<AudioDeviceID> = []

    private var isMonitoringActive: Bool {
        hasDevicesListener || hasServiceRestartedListener
    }

    deinit {
        stopMonitoring()
    }

    /// Instructs CoreAudio that this process permits CPU idle sleep while audio I/O is active.
    @discardableResult
    static func configureSleepingIsAllowed() -> OSStatus {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertySleepingIsAllowed,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var allowed: UInt32 = 1
        return AudioObjectSetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            UInt32(MemoryLayout<UInt32>.size),
            &allowed
        )
    }

    /// Registers C-function CoreAudio listeners for device list changes and service restarts.
    func startMonitoring(onEvent: @escaping (AudioHardwareEvent) -> Void) {
        stopMonitoring()
        self.onEvent = onEvent
        installSystemListeners()
    }

    /// Re-registers system listeners and clears stale target device tracking after coreaudiod restarts.
    func resetMonitoringAfterServiceRestart() {
        let savedHandler = onEvent
        stopMonitoring()
        onEvent = savedHandler
        if onEvent != nil {
            installSystemListeners()
        }
    }

    /// Synchronizes property listeners for the currently selected/monitored target AudioDeviceIDs.
    func updateTargetDeviceListeners(_ targetDeviceIDs: Set<AudioDeviceID>, removeMissing: Bool = true) {
        guard isMonitoringActive else { return }

        let removed = removeMissing ? monitoredTargetDeviceIDs.subtracting(targetDeviceIDs) : []
        let added = targetDeviceIDs.subtracting(monitoredTargetDeviceIDs)

        for deviceID in removed {
            removeTargetListeners(from: deviceID)
            monitoredTargetDeviceIDs.remove(deviceID)
        }
        for deviceID in added {
            if addTargetListeners(to: deviceID) {
                monitoredTargetDeviceIDs.insert(deviceID)
            }
        }
    }

    /// Unregisters all CoreAudio hardware and per-device listeners.
    func stopMonitoring() {
        for deviceID in monitoredTargetDeviceIDs {
            removeTargetListeners(from: deviceID)
        }
        monitoredTargetDeviceIDs.removeAll()

        if hasDevicesListener {
            var devicesAddress = Self.systemDevicesAddress
            AudioObjectRemovePropertyListener(
                AudioObjectID(kAudioObjectSystemObject),
                &devicesAddress,
                Self.hardwareListenerProc,
                Unmanaged.passUnretained(self).toOpaque()
            )
            hasDevicesListener = false
        }

        if hasServiceRestartedListener {
            var restartAddress = Self.serviceRestartedAddress
            AudioObjectRemovePropertyListener(
                AudioObjectID(kAudioObjectSystemObject),
                &restartAddress,
                Self.hardwareListenerProc,
                Unmanaged.passUnretained(self).toOpaque()
            )
            hasServiceRestartedListener = false
        }
        onEvent = nil
    }

    /// Captures all available input devices and connected system device UIDs while distinguishing API failures.
    func snapshot() -> AudioHardwareSnapshot {
        var address = Self.systemDevicesAddress
        var dataSize: UInt32 = 0
        let sizeStatus = AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize
        )
        guard sizeStatus == noErr else {
            return AudioHardwareSnapshot(inputDevices: [], allDeviceIDsByUID: [:], isComplete: false)
        }
        guard dataSize > 0 else {
            return AudioHardwareSnapshot(inputDevices: [], allDeviceIDsByUID: [:], isComplete: true)
        }

        let expectedCount = Int(dataSize) / MemoryLayout<AudioDeviceID>.stride
        var deviceIDs = [AudioDeviceID](repeating: 0, count: expectedCount)
        var actualSize = dataSize
        let dataStatus = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &actualSize,
            &deviceIDs
        )
        guard dataStatus == noErr else {
            return AudioHardwareSnapshot(inputDevices: [], allDeviceIDsByUID: [:], isComplete: false)
        }

        let actualCount = min(expectedCount, Int(actualSize) / MemoryLayout<AudioDeviceID>.stride)
        let activeIDs = deviceIDs.prefix(actualCount)

        var allDeviceIDsByUID: [String: AudioDeviceID] = [:]
        var inputs: [AudioInputDevice] = []
        var complete = true

        for deviceID in activeIDs {
            guard let uid = copyStringProperty(kAudioDevicePropertyDeviceUID, on: deviceID) else {
                complete = false
                continue
            }
            allDeviceIDsByUID[uid] = deviceID

            guard let channels = inputChannelCount(for: deviceID) else {
                complete = false
                continue
            }
            guard channels > 0 else { continue }
            guard let name = copyStringProperty(kAudioObjectPropertyName, on: deviceID) else {
                complete = false
                continue
            }

            let transport = transportKind(for: deviceID)
            let sampleRate = nominalSampleRate(for: deviceID) ?? 0
            inputs.append(
                AudioInputDevice(
                    id: deviceID,
                    uid: uid,
                    name: name,
                    transport: transport,
                    inputChannels: channels,
                    nominalSampleRate: sampleRate
                )
            )
        }

        inputs.sort { lhs, rhs in
            let order = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            if order != .orderedSame {
                return order == .orderedAscending
            }
            return lhs.uid < rhs.uid
        }

        return AudioHardwareSnapshot(
            inputDevices: inputs,
            allDeviceIDsByUID: allDeviceIDsByUID,
            isComplete: complete
        )
    }

    // MARK: - Listener Registration

    private func installSystemListeners() {
        let clientData = Unmanaged.passUnretained(self).toOpaque()
        var devicesAddress = Self.systemDevicesAddress
        let devicesStatus = AudioObjectAddPropertyListener(
            AudioObjectID(kAudioObjectSystemObject),
            &devicesAddress,
            Self.hardwareListenerProc,
            clientData
        )

        var restartAddress = Self.serviceRestartedAddress
        let restartStatus = AudioObjectAddPropertyListener(
            AudioObjectID(kAudioObjectSystemObject),
            &restartAddress,
            Self.hardwareListenerProc,
            clientData
        )

        hasDevicesListener = (devicesStatus == noErr)
        hasServiceRestartedListener = (restartStatus == noErr)
    }

    private func addTargetListeners(to deviceID: AudioDeviceID) -> Bool {
        let clientData = Unmanaged.passUnretained(self).toOpaque()
        var anyAdded = false
        for var address in Self.targetDeviceAddresses {
            let status = AudioObjectAddPropertyListener(
                deviceID,
                &address,
                Self.hardwareListenerProc,
                clientData
            )
            if status == noErr {
                anyAdded = true
            }
        }
        return anyAdded
    }

    private func removeTargetListeners(from deviceID: AudioDeviceID) {
        let clientData = Unmanaged.passUnretained(self).toOpaque()
        for var address in Self.targetDeviceAddresses {
            AudioObjectRemovePropertyListener(
                deviceID,
                &address,
                Self.hardwareListenerProc,
                clientData
            )
        }
    }

    private static let hardwareListenerProc: AudioObjectPropertyListenerProc = {
        objectID, numberAddresses, addresses, clientData in
        guard let clientData else { return noErr }
        let catalog = Unmanaged<AudioDeviceCatalog>.fromOpaque(clientData).takeUnretainedValue()

        let addressBuffer = UnsafeBufferPointer(start: addresses, count: Int(numberAddresses))
        var hasServiceRestarted = false
        var hasDevicesChanged = false

        for address in addressBuffer {
            if address.mSelector == kAudioHardwarePropertyServiceRestarted {
                hasServiceRestarted = true
            } else if address.mSelector == kAudioHardwarePropertyDevices {
                hasDevicesChanged = true
            }
        }

        DispatchQueue.main.async { [weak catalog] in
            guard let catalog, catalog.isMonitoringActive else { return }
            if hasServiceRestarted {
                catalog.onEvent?(.serviceRestarted)
            } else if hasDevicesChanged || objectID == AudioObjectID(kAudioObjectSystemObject) {
                catalog.onEvent?(.devicesChanged)
            } else {
                catalog.onEvent?(.targetDeviceChanged)
            }
        }
        return noErr
    }

    // MARK: - CoreAudio Property Readers

    private func inputChannelCount(for deviceID: AudioDeviceID) -> Int? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )

        var dataSize: UInt32 = 0
        let sizeStatus = AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &dataSize)
        guard sizeStatus == noErr else { return nil }
        guard dataSize >= UInt32(MemoryLayout<AudioBufferList>.size) else { return 0 }

        let rawMemory = UnsafeMutableRawPointer.allocate(
            byteCount: Int(dataSize),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { rawMemory.deallocate() }

        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, rawMemory)
        guard status == noErr else { return nil }

        let bufferList = UnsafeMutableAudioBufferListPointer(
            rawMemory.assumingMemoryBound(to: AudioBufferList.self)
        )
        return bufferList.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private func nominalSampleRate(for deviceID: AudioDeviceID) -> Double? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var rate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &rate)
        guard status == noErr else { return nil }
        return rate
    }

    private func transportKind(for deviceID: AudioDeviceID) -> AudioTransportKind {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        var transportType: UInt32 = 0
        var dataSize = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, &transportType)
        guard status == noErr else { return .other }

        switch transportType {
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE:
            return .bluetooth
        case kAudioDeviceTransportTypeUSB:
            return .usb
        case kAudioDeviceTransportTypeBuiltIn:
            return .builtIn
        case kAudioDeviceTransportTypeVirtual:
            return .virtual
        case kAudioDeviceTransportTypeContinuityCaptureWired,
             kAudioDeviceTransportTypeContinuityCaptureWireless:
            return .continuity
        case kAudioDeviceTransportTypeAggregate, kAudioDeviceTransportTypeAutoAggregate:
            return .aggregate
        case kAudioDeviceTransportTypePCI, kAudioDeviceTransportTypeThunderbolt:
            return .pci
        default:
            return .other
        }
    }

    private func copyStringProperty(_ selector: AudioObjectPropertySelector, on deviceID: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        // CoreAudio writes a +1 retained CFStringRef into the provided storage.
        var unmanagedString: Unmanaged<CFString>?
        var dataSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)

        let status = withUnsafeMutablePointer(to: &unmanagedString) { pointer in
            AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, pointer)
        }
        guard status == noErr, let cfString = unmanagedString?.takeRetainedValue() else {
            return nil
        }
        return cfString as String
    }

    // MARK: - Property Addresses

    private static let systemDevicesAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDevices,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )

    private static let serviceRestartedAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyServiceRestarted,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )

    private static let targetDeviceAddresses: [AudioObjectPropertyAddress] = [
        AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        ),
        AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        ),
        AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyIOStoppedAbnormally,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
    ]
}
