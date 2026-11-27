import AudioToolbox
import CoreAudio
import Foundation

/// Execution status reported by `MicStreamKeeper` for a selected device.
enum DeviceExecutionState: Equatable {
    case starting
    case active
    case failed
}

/// Pre-allocated scratch storage and lock-free render counters owned by an active input session.
private final class RenderScratch {
    let unit: AudioUnit
    let maxFrames: UInt32
    let bufferList: UnsafeMutableAudioBufferListPointer
    let stats: UnsafeMutablePointer<MicStayRenderStats>

    init(unit: AudioUnit, channelCount: Int, maxFrames: UInt32) {
        self.unit = unit
        self.maxFrames = maxFrames
        let bytesPerBuffer = maxFrames * UInt32(MemoryLayout<Float>.size)
        bufferList = AudioBufferList.allocate(maximumBuffers: channelCount)
        for index in 0..<channelCount {
            let memory = UnsafeMutableRawPointer.allocate(
                byteCount: Int(bytesPerBuffer),
                alignment: MemoryLayout<Float>.alignment
            )
            bufferList[index] = AudioBuffer(
                mNumberChannels: 1,
                mDataByteSize: bytesPerBuffer,
                mData: memory
            )
        }
        stats = UnsafeMutablePointer<MicStayRenderStats>.allocate(capacity: 1)
        micstay_stats_init(stats)
    }

    deinit {
        for buffer in bufferList {
            buffer.mData?.deallocate()
        }
        bufferList.unsafeMutablePointer.deallocate()
        stats.deinitialize(count: 1)
        stats.deallocate()
    }
}

/// Holds a single AudioUnit HAL input stream open for a specific CoreAudio device ID.
private final class MicStreamSession {
    let device: AudioInputDevice
    let sampleRate: Double
    let channelCount: UInt32
    let createdAt: Date

    private var unit: AudioUnit?
    private let scratch: RenderScratch

    // Health evaluation tracking controlled exclusively on the main thread.
    var hasConfirmedRender = false
    var lastObservedRenderCount: UInt64 = 0
    var stalledTicks = 0

    init(device: AudioInputDevice) throws {
        self.device = device
        self.createdAt = Date()

        var description = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )

        guard let component = AudioComponentFindNext(nil, &description) else {
            throw MicStreamError.componentUnavailable
        }

        var rawUnit: AudioUnit?
        try checkStatus(AudioComponentInstanceNew(component, &rawUnit))
        guard let audioUnit = rawUnit else {
            throw MicStreamError.componentUnavailable
        }

        let hardwareRate: Double
        let hardwareChannels: UInt32
        let allocatedScratch: RenderScratch

        // Phase 1: Configure I/O, target device, and pre-allocated buffers before initializing `self`.
        do {
            var enableInput: UInt32 = 1
            var disableOutput: UInt32 = 0
            try checkStatus(
                AudioUnitSetProperty(
                    audioUnit,
                    kAudioOutputUnitProperty_EnableIO,
                    kAudioUnitScope_Input,
                    1,
                    &enableInput,
                    UInt32(MemoryLayout<UInt32>.size)
                )
            )
            try checkStatus(
                AudioUnitSetProperty(
                    audioUnit,
                    kAudioOutputUnitProperty_EnableIO,
                    kAudioUnitScope_Output,
                    0,
                    &disableOutput,
                    UInt32(MemoryLayout<UInt32>.size)
                )
            )

            var targetID = device.id
            try checkStatus(
                AudioUnitSetProperty(
                    audioUnit,
                    kAudioOutputUnitProperty_CurrentDevice,
                    kAudioUnitScope_Global,
                    0,
                    &targetID,
                    UInt32(MemoryLayout<AudioDeviceID>.size)
                )
            )

            // Match hardware format directly and fail instead of guessing fallback formats.
            var hardwareFormat = AudioStreamBasicDescription()
            var formatSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            try checkStatus(
                AudioUnitGetProperty(
                    audioUnit,
                    kAudioUnitProperty_StreamFormat,
                    kAudioUnitScope_Input,
                    1,
                    &hardwareFormat,
                    &formatSize
                )
            )

            guard hardwareFormat.mSampleRate > 0, hardwareFormat.mChannelsPerFrame > 0 else {
                throw MicStreamError.invalidHardwareFormat
            }

            hardwareChannels = hardwareFormat.mChannelsPerFrame
            hardwareRate = hardwareFormat.mSampleRate

            var clientFormat = AudioStreamBasicDescription(
                mSampleRate: hardwareRate,
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
                mBytesPerPacket: UInt32(MemoryLayout<Float>.size),
                mFramesPerPacket: 1,
                mBytesPerFrame: UInt32(MemoryLayout<Float>.size),
                mChannelsPerFrame: hardwareChannels,
                mBitsPerChannel: UInt32(MemoryLayout<Float>.size * 8),
                mReserved: 0
            )

            try checkStatus(
                AudioUnitSetProperty(
                    audioUnit,
                    kAudioUnitProperty_StreamFormat,
                    kAudioUnitScope_Output,
                    1,
                    &clientFormat,
                    UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
                )
            )

            var sliceFrames: UInt32 = 4096
            var maxFramesSize = UInt32(MemoryLayout<UInt32>.size)
            _ = AudioUnitGetProperty(
                audioUnit,
                kAudioUnitProperty_MaximumFramesPerSlice,
                kAudioUnitScope_Global,
                0,
                &sliceFrames,
                &maxFramesSize
            )

            allocatedScratch = RenderScratch(
                unit: audioUnit,
                channelCount: Int(hardwareChannels),
                maxFrames: max(sliceFrames, 4096)
            )
        } catch {
            _ = AudioComponentInstanceDispose(audioUnit)
            throw error
        }

        self.channelCount = hardwareChannels
        self.sampleRate = hardwareRate
        self.scratch = allocatedScratch

        // Phase 2: All stored properties on `self` are initialized; `unit` stays nil until Start succeeds.
        var hasCallback = false
        var isInitialized = false

        do {
            var callbackStruct = AURenderCallbackStruct(
                inputProc: Self.inputRenderCallback,
                inputProcRefCon: Unmanaged.passUnretained(allocatedScratch).toOpaque()
            )
            try checkStatus(
                AudioUnitSetProperty(
                    audioUnit,
                    kAudioOutputUnitProperty_SetInputCallback,
                    kAudioUnitScope_Global,
                    0,
                    &callbackStruct,
                    UInt32(MemoryLayout<AURenderCallbackStruct>.size)
                )
            )
            hasCallback = true

            try checkStatus(AudioUnitInitialize(audioUnit))
            isInitialized = true

            try checkStatus(AudioOutputUnitStart(audioUnit))

            // Commit ownership only after Start succeeds so init-throw and stop() never double-dispose.
            self.unit = audioUnit
        } catch {
            if hasCallback {
                var emptyCallback = AURenderCallbackStruct(inputProc: nil, inputProcRefCon: nil)
                _ = AudioUnitSetProperty(
                    audioUnit,
                    kAudioOutputUnitProperty_SetInputCallback,
                    kAudioUnitScope_Global,
                    0,
                    &emptyCallback,
                    UInt32(MemoryLayout<AURenderCallbackStruct>.size)
                )
            }
            if isInitialized {
                _ = AudioUnitUninitialize(audioUnit)
            }
            _ = AudioComponentInstanceDispose(audioUnit)
            throw error
        }
    }

    deinit {
        if unit != nil {
            var ignored: [RenderScratch] = []
            _ = stop(retainedUnconfirmedScratches: &ignored)
        }
    }

    /// Stops and disposes the AudioUnit. Returns false if safe teardown could not be confirmed.
    func stop(retainedUnconfirmedScratches: inout [RenderScratch]) -> Bool {
        guard let audioUnit = unit else { return true }
        unit = nil

        let stopStatus = AudioOutputUnitStop(audioUnit)

        var emptyCallback = AURenderCallbackStruct(inputProc: nil, inputProcRefCon: nil)
        _ = AudioUnitSetProperty(
            audioUnit,
            kAudioOutputUnitProperty_SetInputCallback,
            kAudioUnitScope_Global,
            0,
            &emptyCallback,
            UInt32(MemoryLayout<AURenderCallbackStruct>.size)
        )

        _ = AudioUnitUninitialize(audioUnit)
        let disposeStatus = AudioComponentInstanceDispose(audioUnit)

        let confirmedSafe = (stopStatus == noErr && disposeStatus == noErr)
        if !confirmedSafe {
            retainedUnconfirmedScratches.append(scratch)
        }
        return confirmedSafe
    }

    func snapshotStats() -> (renderCount: UInt64, lastStatus: OSStatus, isRunning: Bool) {
        let count = micstay_stats_count(scratch.stats)
        let status = OSStatus(micstay_stats_status(scratch.stats))
        var runningValue: UInt32 = 0
        if let audioUnit = unit {
            var size = UInt32(MemoryLayout<UInt32>.size)
            let propStatus = AudioUnitGetProperty(
                audioUnit,
                kAudioOutputUnitProperty_IsRunning,
                kAudioUnitScope_Global,
                0,
                &runningValue,
                &size
            )
            if propStatus != noErr {
                runningValue = 0
            }
        }
        return (count, status, runningValue != 0)
    }

    private static let inputRenderCallback: AURenderCallback = {
        inRefCon, ioActionFlags, inTimeStamp, inBusNumber, inNumberFrames, _ in
        let scratch = Unmanaged<RenderScratch>.fromOpaque(inRefCon).takeUnretainedValue()

        guard inNumberFrames > 0 else {
            micstay_stats_record(scratch.stats, noErr, false)
            return noErr
        }

        guard inNumberFrames <= scratch.maxFrames else {
            micstay_stats_record(scratch.stats, kAudioUnitErr_TooManyFramesToProcess, false)
            return kAudioUnitErr_TooManyFramesToProcess
        }

        let requestedBytes = inNumberFrames * UInt32(MemoryLayout<Float>.size)
        for index in 0..<scratch.bufferList.count {
            scratch.bufferList[index].mDataByteSize = requestedBytes
        }

        let status = AudioUnitRender(
            scratch.unit,
            ioActionFlags,
            inTimeStamp,
            inBusNumber,
            inNumberFrames,
            scratch.bufferList.unsafeMutablePointer
        )
        let delivered = (status == noErr) && (scratch.bufferList[0].mDataByteSize > 0)
        micstay_stats_record(scratch.stats, status, delivered)
        return status
    }
}

private enum MicStreamError: Error {
    case componentUnavailable
    case invalidHardwareFormat
    case osStatus(OSStatus)
}

private func checkStatus(_ status: OSStatus) throws {
    guard status == noErr else {
        throw MicStreamError.osStatus(status)
    }
}

/// Manages active keep-alive input sessions keyed by CoreAudio device UID.
final class MicStreamKeeper {
    private var sessions: [String: MicStreamSession] = [:]
    private var retainedUnconfirmedScratches: [RenderScratch] = []
    private(set) var failedUIDs: Set<String> = []
    private(set) var quarantinedUIDs: Set<String> = []

    static let maxUnconfirmedScratches = 3

    var hasReachedTeardownLimit: Bool {
        retainedUnconfirmedScratches.count >= Self.maxUnconfirmedScratches
    }

    var hasSessions: Bool {
        !sessions.isEmpty
    }

    var hasStartingSessions: Bool {
        sessions.values.contains { !$0.hasConfirmedRender }
    }

    var activeSessionCount: Int {
        sessions.values.filter(\.hasConfirmedRender).count
    }

    func executionState(for uid: String) -> DeviceExecutionState? {
        if let session = sessions[uid] {
            return session.hasConfirmedRender ? .active : .starting
        }
        if failedUIDs.contains(uid) || quarantinedUIDs.contains(uid) {
            return .failed
        }
        return nil
    }

    /// Stops sessions for devices no longer in `selectedUIDs` even if a full HAL snapshot is unavailable.
    func stopUnselectedSessions(keeping selectedUIDs: Set<String>) {
        for (uid, session) in Array(sessions) where !selectedUIDs.contains(uid) {
            stopSession(forUID: uid, session: session)
        }
        failedUIDs.formIntersection(selectedUIDs)
    }

    /// Reconciles active audio units using only current raw snapshot devices to open or replace sessions.
    /// When the snapshot is incomplete, existing running sessions are retained until confirmed disconnected.
    /// Returns the set of UIDs for which `MicStreamSession` construction was actually attempted.
    @discardableResult
    func reconcile(
        enabled: Bool,
        selectedUIDs: Set<String>,
        rawInputDevices: [AudioInputDevice],
        isSnapshotComplete: Bool,
        forceRecreateAll: Bool = false,
        skipCreationForUIDs: Set<String> = []
    ) -> Set<String> {
        guard enabled else {
            stopAll()
            failedUIDs.removeAll()
            return []
        }

        let targetByUID = Dictionary(
            uniqueKeysWithValues: rawInputDevices
                .filter { selectedUIDs.contains($0.uid) }
                .map { ($0.uid, $0) }
        )

        // Stop sessions for deselected devices, confirmed disconnects, or valid format/ID changes.
        for (uid, session) in Array(sessions) {
            if !selectedUIDs.contains(uid) {
                stopSession(forUID: uid, session: session)
                continue
            }

            guard let device = targetByUID[uid] else {
                // On incomplete snapshots, keep running sessions intact until confirmed disconnected.
                if !isSnapshotComplete {
                    continue
                }
                stopSession(forUID: uid, session: session)
                continue
            }

            // A transient `nominalSampleRate == 0` read on the same device must not kill a running session.
            let rateMatchesOrTransientZero = (device.nominalSampleRate == 0 || device.nominalSampleRate == session.sampleRate)
            let isUnchanged = !forceRecreateAll
                && device.id == session.device.id
                && UInt32(device.inputChannels) == session.channelCount
                && rateMatchesOrTransientZero

            if isUnchanged {
                continue
            }
            stopSession(forUID: uid, session: session)
        }

        failedUIDs.formIntersection(selectedUIDs)

        var attemptedUIDs: Set<String> = []
        for (uid, device) in targetByUID {
            if sessions[uid] != nil || skipCreationForUIDs.contains(uid) {
                continue
            }
            guard device.hasValidInputFormat else {
                continue
            }
            if quarantinedUIDs.contains(uid) || hasReachedTeardownLimit {
                failedUIDs.insert(uid)
                continue
            }

            attemptedUIDs.insert(uid)
            do {
                sessions[uid] = try MicStreamSession(device: device)
                failedUIDs.remove(uid)
            } catch {
                failedUIDs.insert(uid)
            }
        }
        return attemptedUIDs
    }

    /// Quickly promotes any `.starting` sessions whose atomic render count already shows non-empty delivery.
    @discardableResult
    func confirmActiveRenders() -> Bool {
        var becameActive = false
        for session in sessions.values where !session.hasConfirmedRender {
            let stats = session.snapshotStats()
            if stats.renderCount > session.lastObservedRenderCount {
                session.lastObservedRenderCount = stats.renderCount
                session.stalledTicks = 0
                session.hasConfirmedRender = true
                becameActive = true
            }
        }
        return becameActive
    }

    /// Evaluates active and starting sessions using atomic render counts; returns newly confirmed or failed UIDs.
    func evaluateHealth(startupGraceSeconds: TimeInterval = 4.0) -> (becameActive: Bool, failedUIDs: [String]) {
        var becameActive = false
        var newlyFailedUIDs: [String] = []
        let now = Date()

        for (uid, session) in Array(sessions) {
            let stats = session.snapshotStats()

            if !stats.isRunning && now.timeIntervalSince(session.createdAt) >= startupGraceSeconds {
                stopAndRecordFailure(uid: uid, session: session)
                newlyFailedUIDs.append(uid)
                continue
            }

            if stats.renderCount > session.lastObservedRenderCount {
                session.lastObservedRenderCount = stats.renderCount
                session.stalledTicks = 0
                if !session.hasConfirmedRender {
                    session.hasConfirmedRender = true
                    becameActive = true
                }
                continue
            }

            if !session.hasConfirmedRender {
                if now.timeIntervalSince(session.createdAt) >= startupGraceSeconds {
                    stopAndRecordFailure(uid: uid, session: session)
                    newlyFailedUIDs.append(uid)
                }
                continue
            }

            // Already confirmed active earlier, but count did not advance during this interval.
            session.stalledTicks += 1
            if session.stalledTicks >= 2 || (stats.lastStatus != noErr && session.stalledTicks >= 1) {
                stopAndRecordFailure(uid: uid, session: session)
                newlyFailedUIDs.append(uid)
            }
        }

        return (becameActive, newlyFailedUIDs)
    }

    func stopAll() {
        for (uid, session) in Array(sessions) {
            stopSession(forUID: uid, session: session)
        }
    }

    private func stopSession(forUID uid: String, session: MicStreamSession) {
        let confirmedSafe = session.stop(retainedUnconfirmedScratches: &retainedUnconfirmedScratches)
        if !confirmedSafe {
            quarantinedUIDs.insert(uid)
        }
        sessions.removeValue(forKey: uid)
    }

    private func stopAndRecordFailure(uid: String, session: MicStreamSession) {
        stopSession(forUID: uid, session: session)
        failedUIDs.insert(uid)
    }
}
