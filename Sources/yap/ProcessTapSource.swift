import ArgumentParser
@preconcurrency import AVFoundation
import CoreAudio

// MARK: - AudioCapture

/// How system audio is captured.
enum AudioCapture: String, ExpressibleByArgument, CaseIterable {
    /// A Core Audio process tap: audio only, so protected (DRM) video keeps its picture.
    case tap
    /// ScreenCaptureKit, which records the display to get its sound. Streaming services black out
    /// their video while it runs.
    case screen
}

// MARK: - ProcessTapAudioSource

/// System audio captured with a Core Audio process tap.
///
/// The tap mixes what every other process plays into one stream. It is read through a private
/// aggregate device, and both are rebuilt when the default output changes (headphones plugged in,
/// AirPods connecting) or its sample rate does (a Bluetooth headset going into call mode). Unlike ScreenCaptureKit this records no
/// video, so streaming services don't black out their picture, and it needs System Audio Recording
/// permission rather than Screen Recording.
final class ProcessTapAudioSource: LiveAudioSource, @unchecked Sendable {
    // MARK: Lifecycle

    init(format: AVAudioFormat, notify: @escaping @Sendable (String) -> Void, onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws {
        delegate = AudioStreamDelegate(targetFormat: format, onBuffer: onBuffer)
        self.notify = notify

        try createTap()
    }

    deinit {
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
    }

    // MARK: Internal

    var queue: DispatchQueue { delegate.queue }

    func start(onEnd _: @escaping @Sendable () async -> Void) async throws {
        try control.sync {
            try startDevice()
            var address = Self.defaultOutputAddress
            let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.outputChanged() }
            if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, control, listener) == noErr {
                outputListener = listener
            }
        }
        delegate.startSilencePadding()
    }

    func stop() async {
        control.sync {
            stopped = true
            if let outputListener {
                var address = Self.defaultOutputAddress
                AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, control, outputListener)
                self.outputListener = nil
            }
            stopWatchingRate()
            stopDevice()
        }
        delegate.stopSilencePadding()
    }

    // MARK: Private

    private static let sampleRateAddress = address(kAudioDevicePropertyNominalSampleRate)

    private static let defaultOutputAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )

    /// Seconds of digital silence after which yap checks whether something else is playing.
    private static let silenceCheckInterval = 5.0

    private let delegate: AudioStreamDelegate
    private let notify: @Sendable (String) -> Void
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var tapUID = ""
    private var tapFormat: AVAudioFormat!
    /// Serial queue for setting up and tearing down the device. Not the IOProc's queue, which
    /// AudioDeviceStop waits on.
    private let control = DispatchQueue(label: "yap.listen.tap.control")
    private let io = DispatchQueue(label: "yap.listen.tap.io", qos: .userInteractive)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var outputListener: AudioObjectPropertyListenerBlock?
    private var stopped = false
    /// The default output whose sample rate is watched, and the rate capture was started at.
    private var watchedOutput = AudioObjectID(kAudioObjectUnknown)
    private var watchedRate = 0.0
    private var rateListener: AudioObjectPropertyListenerBlock?
    /// Counts output changes, so that a burst of them leads to one rebuild.
    private var outputChanges = 0
    // On `queue`
    private var silentSeconds = 0.0
    private var nextSilenceCheck = silenceCheckInterval
    private var warnedSilent = false

    /// Creates the tap, in the format the system mixes in now. In `init`, then on `control`.
    private func createTap() throws {
        // Leave out yap's own sound, as ScreenCaptureKit's excludesCurrentProcessAudio did
        let own = (try? Self.processObject(for: getpid())).map { [$0] } ?? []
        let description = delegate.targetFormat.channelCount == 1
            ? CATapDescription(monoGlobalTapButExcludeProcesses: own)
            : CATapDescription(stereoGlobalTapButExcludeProcesses: own)
        description.name = "yap"
        description.isPrivate = true
        description.muteBehavior = .unmuted

        var tap = AudioObjectID(kAudioObjectUnknown)
        try check(AudioHardwareCreateProcessTap(description, &tap), "create the audio tap")
        tapID = tap
        do {
            tapUID = try Self.string(tap, kAudioTapPropertyUID)
            var streamDescription: AudioStreamBasicDescription = try Self.value(tap, kAudioTapPropertyFormat)
            guard let tapFormat = AVAudioFormat(streamDescription: &streamDescription) else {
                throw ListenError.noCompatibleAudioFormat
            }
            self.tapFormat = tapFormat
        } catch {
            destroyTap()
            throw error
        }
    }

    /// On `control`, with the device stopped.
    private func destroyTap() {
        guard tapID != kAudioObjectUnknown else { return }
        AudioHardwareDestroyProcessTap(tapID)
        tapID = AudioObjectID(kAudioObjectUnknown)
    }

    /// Creates the aggregate device for the current default output and starts reading the tap. On `control`.
    private func startDevice() throws {
        let outputID: AudioObjectID = try Self.value(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice)
        watchRate(of: outputID)
        let outputUID = try Self.string(Self.clockDevice(for: outputID), kAudioDevicePropertyDeviceUID)
        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "yap system audio",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: tapUID, kAudioSubTapDriftCompensationKey: true]],
        ]
        var aggregate = AudioObjectID(kAudioObjectUnknown)
        try check(AudioHardwareCreateAggregateDevice(description as CFDictionary, &aggregate), "create the capture device")
        aggregateID = aggregate

        var procID: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcIDWithBlock(&procID, aggregate, io) { [weak self] _, input, _, _, _ in
            self?.receive(input)
        }
        guard status == noErr, let procID else {
            stopDevice()
            throw ListenError.audioCaptureFailed("read the capture device", status: status)
        }
        ioProcID = procID
        let started = AudioDeviceStart(aggregate, procID)
        guard started == noErr else {
            stopDevice()
            throw ListenError.audioCaptureFailed("start the capture device", status: started)
        }
    }

    /// On `control`.
    private func stopDevice() {
        guard aggregateID != kAudioObjectUnknown else { return }
        if let ioProcID {
            AudioDeviceStop(aggregateID, ioProcID)
            AudioDeviceDestroyIOProcID(aggregateID, ioProcID)
            self.ioProcID = nil
        }
        AudioHardwareDestroyAggregateDevice(aggregateID)
        aggregateID = AudioObjectID(kAudioObjectUnknown)
    }

    /// Rebuilds the capture once the output has settled: a headset changing mode reports several
    /// changes in a row. On `control`.
    private func outputChanged() {
        outputChanges += 1
        scheduleRebuild(for: outputChanges, attemptsLeft: 5)
    }

    private func scheduleRebuild(for change: Int, attemptsLeft: Int) {
        control.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self, !stopped, change == outputChanges else { return }
            // The old output may be gone, and with it the aggregate's clock. The tap keeps the format
            // it was created with, so it is made anew too.
            stopDevice()
            destroyTap()
            do {
                try createTap()
                try startDevice()
            } catch {
                if attemptsLeft > 1 {
                    scheduleRebuild(for: change, attemptsLeft: attemptsLeft - 1)
                } else {
                    notify("System audio capture stopped when the sound output changed: \(error.localizedDescription)")
                }
            }
        }
    }

    /// Watches the sample rate of the default output `device`. On `control`.
    private func watchRate(of device: AudioObjectID) {
        watchedRate = (try? Self.value(device, kAudioDevicePropertyNominalSampleRate)) ?? 0
        guard device != watchedOutput else { return }
        stopWatchingRate()
        var address = Self.sampleRateAddress
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self, let rate: Double = try? Self.value(watchedOutput, kAudioDevicePropertyNominalSampleRate),
                  rate != watchedRate else { return }
            outputChanged()
        }
        if AudioObjectAddPropertyListenerBlock(device, &address, control, listener) == noErr {
            watchedOutput = device
            rateListener = listener
        }
    }

    /// On `control`.
    private func stopWatchingRate() {
        guard let rateListener else { return }
        var address = Self.sampleRateAddress
        AudioObjectRemovePropertyListenerBlock(watchedOutput, &address, control, rateListener)
        self.rateListener = nil
        watchedOutput = AudioObjectID(kAudioObjectUnknown)
    }

    /// The device that clocks the aggregate: `output`, or the built-in speakers when `output` is a
    /// Bluetooth device, whose clock changes with its mode. The tap hears every output either way.
    private static func clockDevice(for output: AudioObjectID) -> AudioObjectID {
        func transport(_ device: AudioObjectID) -> UInt32? { try? value(device, kAudioDevicePropertyTransportType) }
        guard let type = transport(output),
              type == kAudioDeviceTransportTypeBluetooth || type == kAudioDeviceTransportTypeBluetoothLE else { return output }
        let system = AudioObjectID(kAudioObjectSystemObject)
        var list = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &list, 0, nil, &size) == noErr, size > 0 else { return output }
        var devices = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &list, 0, nil, &size, &devices) == noErr else { return output }
        return devices.first { device in
            var streams = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreams,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            var streamsSize: UInt32 = 0
            return transport(device) == kAudioDeviceTransportTypeBuiltIn
                && AudioObjectGetPropertyDataSize(device, &streams, 0, nil, &streamsSize) == noErr && streamsSize > 0
        } ?? output
    }

    /// Copies the tap's samples out of the IOProc and converts them on `queue`. On `io`.
    private func receive(_ input: UnsafePointer<AudioBufferList>) {
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        let needed = tapFormat.isInterleaved ? 1 : Int(tapFormat.channelCount)
        // The aggregate's input streams are the output device's own (if it has any, like an audio
        // interface with inputs), then the tap's
        guard buffers.count >= needed else { return }
        let source = buffers.suffix(needed)
        let bytesPerFrame = tapFormat.streamDescription.pointee.mBytesPerFrame
        guard bytesPerFrame > 0, let first = source.first else { return }
        let frames = first.mDataByteSize / bytesPerFrame
        guard frames > 0, let copy = AVAudioPCMBuffer(pcmFormat: tapFormat, frameCapacity: frames) else { return }
        copy.frameLength = frames

        let destination = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        var silent = true
        for (index, buffer) in source.enumerated() where index < destination.count {
            guard let from = buffer.mData, let to = destination[index].mData else { continue }
            let bytes = Int(min(buffer.mDataByteSize, destination[index].mDataByteSize))
            memcpy(to, from, bytes)
            if silent, tapFormat.commonFormat == .pcmFormatFloat32 {
                silent = !UnsafeBufferPointer(start: from.assumingMemoryBound(to: Float.self), count: bytes / 4).contains { $0 != 0 }
            }
        }
        if tapFormat.commonFormat != .pcmFormatFloat32 { silent = false }

        nonisolated(unsafe) let buffer = copy
        let wasSilent = silent
        let seconds = Double(frames) / tapFormat.sampleRate
        queue.async { [self] in
            delegate.deliver(buffer)
            trackSilence(wasSilent, seconds: seconds)
        }
    }

    /// Without System Audio Recording permission a tap doesn't fail: it delivers silence. Says so
    /// once if the tap stays silent while another app has sound playing. On `queue`.
    private func trackSilence(_ silent: Bool, seconds: Double) {
        guard !warnedSilent else { return }
        guard silent else {
            silentSeconds = 0
            nextSilenceCheck = Self.silenceCheckInterval
            return
        }
        silentSeconds += seconds
        guard silentSeconds >= nextSilenceCheck else { return }
        nextSilenceCheck += Self.silenceCheckInterval
        guard Self.anotherProcessIsPlaying() else { return }
        warnedSilent = true
        notify(
            "System audio has been silent for \(Int(silentSeconds)) s while another app is playing sound. "
                + "If that app isn't just playing silence, allow your terminal app under System Audio Recording Only in "
                + "System Settings > Privacy & Security > Screen & System Audio Recording, then restart it, or use --capture screen."
        )
    }

    // MARK: Core Audio properties

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    private static func value<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) throws -> T {
        var address = address(selector)
        var size = UInt32(MemoryLayout<T>.size)
        let pointer = UnsafeMutableRawPointer.allocate(byteCount: MemoryLayout<T>.size, alignment: MemoryLayout<T>.alignment)
        defer { pointer.deallocate() }
        try check(AudioObjectGetPropertyData(object, &address, 0, nil, &size, pointer), "read audio property \(fourCC(selector))")
        return pointer.load(as: T.self)
    }

    private static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) throws -> String {
        var address = address(selector)
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var value: Unmanaged<CFString>?
        try check(AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value), "read audio property \(fourCC(selector))")
        guard let value else { throw ListenError.audioCaptureFailed("read audio property \(fourCC(selector))", status: 0) }
        return value.takeRetainedValue() as String
    }

    private static func processObject(for pid: pid_t) throws -> AudioObjectID {
        var address = address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var pid = pid
        var object = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        try check(
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object),
            "find yap's audio process"
        )
        guard object != kAudioObjectUnknown else { throw ListenError.audioCaptureFailed("find yap's audio process", status: 0) }
        return object
    }

    /// Whether a process other than yap has audio output running.
    private static func anotherProcessIsPlaying() -> Bool {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = address(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return false }
        var processes = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &processes) == noErr else { return false }
        let own = getpid()
        return processes.contains { process in
            guard let pid: pid_t = try? value(process, kAudioProcessPropertyPID), pid != own,
                  let running: UInt32 = try? value(process, kAudioProcessPropertyIsRunningOutput) else { return false }
            return running != 0
        }
    }

    private static func fourCC(_ code: UInt32) -> String {
        let bytes = [24, 16, 8, 0].map { UInt8((code >> $0) & 0xFF) }
        return bytes.allSatisfy { $0 >= 32 && $0 < 127 } ? "'\(String(decoding: bytes, as: UTF8.self))'" : String(code)
    }
}

private func check(_ status: OSStatus, _ step: String) throws {
    guard status == noErr else { throw ListenError.audioCaptureFailed(step, status: status) }
}
