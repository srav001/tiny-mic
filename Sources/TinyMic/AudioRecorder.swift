import AudioToolbox
import CoreAudio
import Dispatch
import Synchronization

enum AudioRecorderError: Error {
    /// There is no default input device, or it reports no usable format (zero sample rate or channels). Nothing is opened.
    case noInputDevice
    /// The audio unit refused the device or the format, or no converter can turn the device rate into 16 kHz.
    case unsupportedInputFormat(OSStatus)
    /// The audio unit failed to start. The microphone is not opened.
    case startFailed(OSStatus)
}

/// Records the default input device as 16 kHz mono Float32 samples in [-1, 1] — the transcription engine's input format.
/// The microphone is open only between start() and stop().
///
/// The input device is driven directly by an AUHAL audio unit that is created and initialized once (by the first
/// prepareForNextStart(), never before Microphone is granted: initializing an input unit while the permission prompt
/// is pending blocks until the user answers) and then only started and stopped per recording. Measured against
/// AVAudioEngine on the built-in microphone: audio lost at the start of a recording drops from a median of about 82 ms
/// (first recording after launch: 135-190 ms) to about 50 ms (first: 35-56 ms). That is the hardware's own start-up:
/// `AudioOutputUnitStart` blocks about 50 ms and the first sample arrives as it returns. Requesting smaller device
/// buffers (64-256 frames instead of 512) changed it by under 1.5 ms.
///
/// stop() returns in about 0.1 ms: it closes the capture gate, copies the samples out and lets `AudioOutputUnitStop`
/// (about 15 ms, blocking) finish on a background queue; the next start() waits for it.
///
/// Concurrency: main-actor isolated. The audio thread runs only `IOContext.capture`, which touches the sample buffer
/// only while the capture gate is open; the gate is opened by start() and closed, with a wait for a callback that is
/// still running, by stop().
@MainActor
final class AudioRecorder {
    /// Longest recording the sample buffer holds; later samples are dropped.
    nonisolated static let maxDuration = Duration.seconds(600)
    private var configured: (device: AudioDeviceID, rate: Double)?
    private var isRecording = false
    private let io = IOContext()
    /// Loudness of the current recording, for the overlay's waves. Readable from any thread.
    nonisolated var level: AudioLevel { io.level }
    /// Runs `AudioOutputUnitStop`, which blocks about 15 ms, off the main thread.
    private let stopQueue = DispatchQueue(label: "tinymic.audio-stop", qos: .userInteractive)

    /// Opens the microphone and starts recording. Blocks about 50 ms while the hardware starts.
    /// Call only when not recording. Throws `noInputDevice` when there is no usable input device; nothing is opened
    /// then. Microphone permission is requested elsewhere: if access is denied, start() does not check it, and the
    /// device records silence.
    func start() throws {
        let unit = try configuredUnit()
        io.begin()
        let status = AudioOutputUnitStart(unit)
        guard status == noErr else {
            _ = io.end()
            throw AudioRecorderError.startFailed(status)
        }
        isRecording = true
    }

    /// Stops recording, closes the microphone and returns everything recorded since start(). Call only while recording.
    func stop() -> [Float] {
        isRecording = false
        let samples = io.end()
        stopQueue.async { [io] in io.stopUnit() }
        return samples
    }

    /// Sets up the audio unit (about 80 ms the first time) or follows a default-device or sample-rate change, so the
    /// next start() does not have to. Call only with microphone access granted. Never opens the microphone; about
    /// 0.5 ms when nothing changed (plus the wait for a stop() that is still finishing, 15 ms at most).
    func prepareForNextStart() {
        if !isRecording { _ = try? configuredUnit() }
    }

    // MARK: - Configuration

    /// The unit, pointed at the current default input device. Reads the device and its rate every time, so a changed
    /// default device (or a device switching sample rate) is followed lazily without any listener running while idle.
    private func configuredUnit() throws -> AudioUnit {
        stopQueue.sync {}  // an earlier stop() may still be stopping the unit
        guard let device = Self.defaultInputDevice(), let rate = Self.sampleRate(of: device), rate > 0 else {
            throw AudioRecorderError.noInputDevice
        }
        let unit = try io.unit ?? makeUnit()
        if let configured, configured.device == device, configured.rate == rate { return unit }
        configured = nil
        AudioUnitUninitialize(unit)  // a no-op the first time

        var device32 = device
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                       &device32, UInt32(MemoryLayout<AudioDeviceID>.size)))
        // Mono Float32 at the device rate, fed from device channel 0.
        var client = monoFloat(rate: rate)
        try check(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1,
                                       &client, UInt32(MemoryLayout<AudioStreamBasicDescription>.size)))
        var firstChannel: Int32 = 0
        AudioUnitSetProperty(unit, kAudioOutputUnitProperty_ChannelMap, kAudioUnitScope_Output, 1, &firstChannel, 4)
        try check(AudioUnitInitialize(unit))

        try check(io.useConverter(from: client))
        configured = (device, rate)
        return unit
    }

    /// Creates the AUHAL unit with input on bus 1, output off on bus 0 and the capture callback installed.
    private func makeUnit() throws -> AudioUnit {
        var description = AudioComponentDescription(
            componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        var created: AudioUnit?
        try check(AudioComponentInstanceNew(AudioComponentFindNext(nil, &description)!, &created))  // every Mac has AUHAL
        let instance = created!
        var on: UInt32 = 1, off: UInt32 = 0
        var frames = IOContext.scratchFrames
        var callback = AURenderCallbackStruct(inputProc: captureCallback, inputProcRefCon: Unmanaged.passUnretained(io).toOpaque())
        do {
            try check(AudioUnitSetProperty(instance, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &on, 4))
            try check(AudioUnitSetProperty(instance, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &off, 4))
            try check(AudioUnitSetProperty(instance, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &frames, 4))
            try check(AudioUnitSetProperty(instance, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0,
                                           &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)))
        } catch {
            AudioComponentInstanceDispose(instance)
            throw error
        }
        io.unit = instance
        return instance
    }

    private func check(_ status: OSStatus) throws {
        if status != noErr { throw AudioRecorderError.unsupportedInputFormat(status) }
    }

    // MARK: - Device queries (a few microseconds each)

    private static func defaultInputDevice() -> AudioDeviceID? {
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device)
        return status == noErr && device != kAudioObjectUnknown ? device : nil
    }

    private static func sampleRate(of device: AudioDeviceID) -> Double? {
        var rate = Float64(0)
        var size = UInt32(MemoryLayout<Float64>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        return AudioObjectGetPropertyData(device, &address, 0, nil, &size, &rate) == noErr ? rate : nil
    }
}

private let targetSampleRate: Double = 16_000

private func monoFloat(rate: Double) -> AudioStreamBasicDescription {
    AudioStreamBasicDescription(
        mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved,
        mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0)
}
/// Hard cap on one recording: `AudioRecorder.maxDuration` of 16 kHz mono Float32, about 38 MB. Samples past it are dropped.
private let maxSamples = Int(targetSampleRate) * Int(AudioRecorder.maxDuration.components.seconds)

/// Capture state shared by the main actor and the audio thread. Lock-free: `capturing` is the gate that hands the sample
/// buffer from the main actor (begin, end) to the audio thread (capture) and back.
private final class IOContext: @unchecked Sendable {
    /// Largest slice the unit is allowed to deliver. The device buffer range tops out at 4096 frames.
    static let scratchFrames: UInt32 = 4096

    var unit: AudioUnit?
    let level = AudioLevel()
    private var converter: AudioConverterRef?
    /// Output samples per input frame (16 kHz / device rate); above 1 for devices slower than 16 kHz, e.g. 8 kHz headsets.
    private var ratio = 1.0
    /// One-pole low-pass coefficients at ~300 Hz and ~2 kHz for the device rate, and their running states. Their
    /// differences split each slice into the low, mid and high bands of `level`.
    private var coefficients = SIMD2<Float>.zero
    private var filtered = SIMD2<Float>.zero
    /// Device-rate mono samples of the current slice. Allocated once.
    private let scratch = UnsafeMutablePointer<Float>.allocate(capacity: Int(scratchFrames))
    /// Pending input slice for the converter's input callback.
    private var pendingFrames: UInt32 = 0
    /// 16 kHz samples of the current recording; allocated by begin() (untouched pages cost nothing), freed by end().
    private var samples: UnsafeMutablePointer<Float>?
    private var count = 0
    /// Gate: while true the audio thread may write `samples` and `count`.
    private let capturing = Atomic<Bool>(false)
    /// True while `capture` is between checking the gate and its last write, so end() can wait for it.
    private let inCapture = Atomic<Bool>(false)

    /// Replaces the sample-rate converter for a new device rate; none is needed when the device already runs at 16 kHz.
    func useConverter(from format: AudioStreamBasicDescription) -> OSStatus {
        if let converter { AudioConverterDispose(converter); self.converter = nil }
        ratio = targetSampleRate / format.mSampleRate
        coefficients.x = Float(1 - exp(-2 * Double.pi * 300 / format.mSampleRate))
        coefficients.y = Float(1 - exp(-2 * Double.pi * 2_000 / format.mSampleRate))
        guard format.mSampleRate != targetSampleRate else { return noErr }
        var from = format
        var to = monoFloat(rate: targetSampleRate)
        return AudioConverterNew(&from, &to, &converter)
    }

    func begin() {
        if let converter { AudioConverterReset(converter) }
        samples = .allocate(capacity: maxSamples)
        count = 0
        capturing.store(true, ordering: .sequentiallyConsistent)
    }

    /// Closes the gate, waits for a callback that is still inside it (at most one slice, microseconds), then copies the
    /// recording out and frees the buffer. From here on the audio thread does nothing until the next begin().
    func end() -> [Float] {
        capturing.store(false, ordering: .sequentiallyConsistent)
        while inCapture.load(ordering: .sequentiallyConsistent) { sched_yield() }
        level.store(.zero)
        filtered = .zero
        guard let samples else { return [] }
        defer { samples.deallocate(); self.samples = nil }
        return Array(UnsafeBufferPointer(start: samples, count: count))
    }

    /// Blocks until the device has stopped, and so until no callback is running. Called on the stop queue.
    func stopUnit() {
        if let unit { AudioOutputUnitStop(unit) }
    }

    /// Audio thread: renders one slice, publishes its loudness, converts it to 16 kHz and appends it. No allocation, no
    /// lock, no logging.
    func capture(_ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>, _ timestamp: UnsafePointer<AudioTimeStamp>,
                 _ bus: UInt32, _ frames: UInt32) -> OSStatus {
        inCapture.store(true, ordering: .sequentiallyConsistent)
        defer { inCapture.store(false, ordering: .releasing) }
        guard capturing.load(ordering: .sequentiallyConsistent), let unit, let samples,
              frames <= Self.scratchFrames, count < maxSamples else { return noErr }
        var list = AudioBufferList(
            mNumberBuffers: 1,
            mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: frames * 4, mData: scratch))
        let status = AudioUnitRender(unit, flags, timestamp, bus, frames, &list)
        guard status == noErr else { return status }
        publishLevels(frames)

        guard let converter else {
            let room = min(Int(frames), maxSamples - count)
            (samples + count).update(from: scratch, count: room)
            count += room
            return noErr
        }
        pendingFrames = frames
        var produced = UInt32(min(Int((Double(frames) * ratio).rounded(.up)) + 1, maxSamples - count))
        var output = AudioBufferList(
            mNumberBuffers: 1,
            mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: produced * 4, mData: samples + count))
        // Returns `noMoreInput` once the slice is consumed; the samples produced so far are still valid.
        let converted = AudioConverterFillComplexBuffer(
            converter, supplySlice, Unmanaged.passUnretained(self).toOpaque(), &produced, &output, nil)
        guard converted == noErr || converted == noMoreInput else { return converted }
        count += Int(produced)
        return noErr
    }

    /// Run both low-pass filters together. Only the fused multiply-add depends on the previous sample.
    private func publishLevels(_ frames: UInt32) {
        var power = SIMD4<Float>.zero
        let decay = 1 - coefficients
        for i in 0..<Int(frames) {
            let x = scratch[i]
            filtered = (x * coefficients).addingProduct(decay, filtered)
            let bands = SIMD4(x, filtered.x, filtered.y - filtered.x, x - filtered.y)
            power.addProduct(bands, bands)
        }
        level.store((power / Float(max(frames, 1))).squareRoot())
    }

    /// Converter input callback: hands over the current slice once, then reports that none is left.
    func supply(_ packets: UnsafeMutablePointer<UInt32>, _ data: UnsafeMutablePointer<AudioBufferList>) -> OSStatus {
        if pendingFrames == 0 {
            packets.pointee = 0
            return noMoreInput
        }
        data.pointee.mNumberBuffers = 1
        data.pointee.mBuffers = AudioBuffer(mNumberChannels: 1, mDataByteSize: pendingFrames * 4, mData: scratch)
        packets.pointee = pendingFrames
        pendingFrames = 0
        return noErr
    }
}

/// Any non-zero status that is not an AudioConverter error code.
private let noMoreInput: OSStatus = 1

private nonisolated let captureCallback: AURenderCallback = { refCon, flags, timestamp, bus, frames, _ in
    Unmanaged<IOContext>.fromOpaque(refCon).takeUnretainedValue().capture(flags, timestamp, bus, frames)
}

private nonisolated let supplySlice: AudioConverterComplexInputDataProc = { _, packets, data, _, userData in
    Unmanaged<IOContext>.fromOpaque(userData!).takeUnretainedValue().supply(packets, data)
}
