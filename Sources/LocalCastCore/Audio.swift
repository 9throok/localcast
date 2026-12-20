import AudioToolbox
import CoreAudio
import CoreMedia
import Foundation

/// Encodes 48 kHz stereo audio to Opus with Apple's built-in encoder, one packet per
/// `frameSize` samples. Each packet becomes one Cast audio frame.
public final class OpusEncoder {
    public static let sampleRate = 48_000
    public static let channels = 2

    /// Samples per channel in each packet (480 = 10 ms, what Chrome sends).
    public let frameSize: Int
    private var converter: AudioConverterRef?
    private var output = [UInt8](repeating: 0, count: 4_000)

    public init(bitrate: Int, frameSize: Int = 480) throws {
        self.frameSize = frameSize
        var input = Self.pcmFormat
        var opus = AudioStreamBasicDescription(
            mSampleRate: Double(Self.sampleRate), mFormatID: kAudioFormatOpus, mFormatFlags: 0, mBytesPerPacket: 0,
            mFramesPerPacket: UInt32(frameSize), mBytesPerFrame: 0, mChannelsPerFrame: UInt32(Self.channels),
            mBitsPerChannel: 0, mReserved: 0)
        var created: AudioConverterRef?
        let status = AudioConverterNew(&input, &opus, &created)
        guard status == noErr, let created else {
            throw CastError.refused("Couldn't start the Opus encoder (error \(status)).")
        }
        converter = created
        var rate = UInt32(bitrate)
        let rateStatus = AudioConverterSetProperty(created, kAudioConverterEncodeBitRate, UInt32(MemoryLayout<UInt32>.size), &rate)
        if rateStatus != noErr {
            throw CastError.refused("The Opus encoder refused a bitrate of \(bitrate) (error \(rateStatus)).")
        }
    }

    deinit {
        if let converter { AudioConverterDispose(converter) }
    }

    /// Interleaved stereo Float32 at 48 kHz.
    public static var pcmFormat: AudioStreamBasicDescription {
        AudioStreamBasicDescription(
            mSampleRate: Double(sampleRate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: 8, mFramesPerPacket: 1,
            mBytesPerFrame: 8, mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 32, mReserved: 0)
    }

    private final class Input {
        let samples: UnsafeMutableBufferPointer<Float>
        let frames: UInt32
        var used = false
        init(samples: UnsafeMutableBufferPointer<Float>, frames: UInt32) {
            self.samples = samples
            self.frames = frames
        }
    }

    private static let outOfInput: OSStatus = 0x6F75_7421 // 'out!': nothing more for this call

    /// Encodes exactly `frameSize` interleaved stereo samples. Returns nil while the encoder
    /// is still filling its look-ahead and has no packet to give.
    public func encode(_ interleaved: [Float]) throws -> Data? {
        precondition(interleaved.count == frameSize * Self.channels, "Opus frames must be \(frameSize) samples")
        guard let converter else { return nil }
        // Keep within full scale: players can briefly exceed it (VLC peaked at +3 dBFS).
        var samples = interleaved.map { min(1, max(-1, $0)) }
        return try samples.withUnsafeMutableBufferPointer { buffer -> Data? in
            let input = Input(samples: buffer, frames: UInt32(frameSize))
            let context = Unmanaged.passRetained(input)
            defer { context.release() }

            return try output.withUnsafeMutableBytes { out -> Data? in
                var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                    mNumberChannels: UInt32(Self.channels), mDataByteSize: UInt32(out.count), mData: out.baseAddress))
                var packets: UInt32 = 1
                var description = AudioStreamPacketDescription()
                let status = AudioConverterFillComplexBuffer(converter, { _, count, data, _, userData in
                    let input = Unmanaged<Input>.fromOpaque(userData!).takeUnretainedValue()
                    guard !input.used else {
                        count.pointee = 0
                        return OpusEncoder.outOfInput
                    }
                    input.used = true
                    data.pointee.mNumberBuffers = 1
                    data.pointee.mBuffers.mNumberChannels = UInt32(OpusEncoder.channels)
                    data.pointee.mBuffers.mData = UnsafeMutableRawPointer(input.samples.baseAddress)
                    data.pointee.mBuffers.mDataByteSize = input.frames * 8
                    count.pointee = input.frames
                    return noErr
                }, context.toOpaque(), &packets, &list, &description)
                guard status == noErr || status == Self.outOfInput else {
                    throw CastError.refused("Opus encoding failed (error \(status)).")
                }
                guard packets > 0, list.mBuffers.mDataByteSize > 0 else { return nil }
                return Data(bytes: out.baseAddress!, count: Int(list.mBuffers.mDataByteSize))
            }
        }
    }
}

/// Cuts a stream of captured audio into fixed-size frames and works out when each frame's
/// first sample was captured. Times run on from the first buffer by sample count, and start
/// again from a buffer's own time after a gap or if the two drift more than 40 ms apart.
public struct AudioChunker {
    public let frameSize: Int
    public let channels: Int
    public let sampleRate: Int
    private var pending: [Float] = []
    private var anchorTime: UInt64 = 0
    private var framesSinceAnchor: UInt64 = 0
    public private(set) var resyncs = 0
    public private(set) var overlaps = 0

    public init(frameSize: Int, channels: Int = 2, sampleRate: Int = 48_000) {
        self.frameSize = frameSize
        self.channels = channels
        self.sampleRate = sampleRate
    }

    /// The capture time of the sample after the last one received.
    private var expectedTime: UInt64 {
        anchorTime &+ (framesSinceAnchor + UInt64(pending.count / channels)) * 1_000_000_000 / UInt64(sampleRate)
    }

    /// When the next sample is due, or nil before the first sample.
    public var nextSampleTime: UInt64? { anchorTime == 0 && pending.isEmpty ? nil : expectedTime }

    /// Adds interleaved samples whose first sample was captured at `time` (ns), and returns
    /// every complete frame with the capture time of its first sample. Times only move
    /// forward: samples that overlap ones already taken (by more than 40 ms) are dropped.
    public mutating func append(_ interleaved: [Float], capturedAt time: UInt64) -> [(samples: [Float], time: UInt64)] {
        var samples = interleaved
        if anchorTime == 0 && pending.isEmpty {
            anchorTime = time
        } else {
            let drift = Int64(bitPattern: time &- expectedTime)
            if drift > 40_000_000 {
                // A gap (capture paused) or drift: drop the partial frame and start again here.
                pending.removeAll(keepingCapacity: true)
                anchorTime = time
                framesSinceAnchor = 0
                resyncs += 1
            } else if drift < -40_000_000 {
                // These samples start before the ones already taken: keep only what's new.
                let overlap = Int(UInt64(-drift) * UInt64(sampleRate) / 1_000_000_000) * channels
                guard overlap < samples.count else { return [] }
                samples.removeFirst(overlap)
                overlaps += 1
            }
        }
        pending.append(contentsOf: samples)

        var frames: [(samples: [Float], time: UInt64)] = []
        let samplesPerFrame = frameSize * channels
        var offset = 0
        while pending.count - offset >= samplesPerFrame {
            let time = anchorTime &+ framesSinceAnchor * 1_000_000_000 / UInt64(sampleRate)
            frames.append((Array(pending[offset..<(offset + samplesPerFrame)]), time))
            offset += samplesPerFrame
            framesSinceAnchor += UInt64(frameSize)
        }
        if offset > 0 { pending.removeFirst(offset) }
        return frames
    }
}

/// Keeps loud sound below full scale without the harsh distortion of clipping. Apps can
/// deliver sound well above full scale (VLC's 5.1 downmix peaked at +15 dBFS). The gain drops
/// at once when a frame would go over, ramped across the frame so it doesn't click, and
/// recovers over about half a second.
public struct Limiter {
    public static let ceiling: Float = 0.95
    public private(set) var gain: Float = 1
    private let releasePerFrame: Float

    /// - Parameter frameDuration: seconds of sound per `process` call.
    public init(frameDuration: Double = 0.01, releaseTime: Double = 0.5) {
        releasePerFrame = Float(1 - exp(-frameDuration / releaseTime))
    }

    public mutating func process(_ samples: inout [Float]) {
        let peak = samples.reduce(Float(0)) { max($0, abs($1)) }
        var target = gain + (1 - gain) * releasePerFrame
        if peak * target > Self.ceiling { target = Self.ceiling / peak }
        let start = gain
        let count = samples.count
        if start == 1 && target == 1 { return }
        for i in 0..<count {
            // Ramp from the previous gain to the new one across the frame.
            let g = start + (target - start) * Float(i + 1) / Float(count)
            samples[i] = min(1, max(-1, samples[i] * g))
        }
        gain = target
    }
}

/// Feeds captured or generated audio through the chunker and Opus encoder to the sender.
public final class AudioPipeline: @unchecked Sendable {
    private let encoder: OpusEncoder
    private let sender: CastStreamSender
    private var chunker: AudioChunker
    private var limiter = Limiter()
    private let queue = DispatchQueue(label: "localcast.audio-pipeline", qos: .userInteractive)
    private let log: (String) -> Void
    private var peak: Float = 0
    private var encodeErrorLogged = false
    private var lastRealAudio: UInt64 = 0
    private var fillTimer: DispatchSourceTimer?

    public init(encoder: OpusEncoder, sender: CastStreamSender, log: @escaping (String) -> Void) {
        self.encoder = encoder
        self.sender = sender
        self.log = log
        chunker = AudioChunker(frameSize: encoder.frameSize)
    }

    /// Interleaved stereo Float32 at 48 kHz; `time` is when the first sample was captured.
    public func submit(_ interleaved: [Float], capturedAt time: UInt64) {
        queue.async { [self] in
            lastRealAudio = MediaClock.now()
            process(interleaved, capturedAt: time)
        }
    }

    /// Some sources (the system audio tap) send nothing while the Mac is quiet. The TV's player
    /// waits for sound it is expecting, so fill any silence longer than 100 ms with zeros,
    /// up to 20 ms ago, keeping the stream continuous.
    public func start() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(20))
        timer.setEventHandler { [weak self] in self?.fillSilence() }
        timer.resume()
        fillTimer = timer
    }

    public func stop() {
        queue.sync {
            fillTimer?.cancel()
            fillTimer = nil
        }
    }

    private func fillSilence() {
        let now = MediaClock.now()
        guard now &- lastRealAudio > 100_000_000 else { return }
        let fillUntil = now - 20_000_000
        let from = chunker.nextSampleTime ?? (fillUntil - 10_000_000)
        guard fillUntil > from else { return }
        let frames = Int((fillUntil - from) * UInt64(OpusEncoder.sampleRate) / 1_000_000_000)
        guard frames > 0 else { return }
        process([Float](repeating: 0, count: frames * 2), capturedAt: from)
    }

    private func process(_ interleaved: [Float], capturedAt time: UInt64) {
            for frame in chunker.append(interleaved, capturedAt: time) {
                for sample in frame.samples where abs(sample) > peak { peak = abs(sample) }
                var samples = frame.samples
                limiter.process(&samples)
                guard sender.canAcceptFrame() else { continue }
                do {
                    if let packet = try encoder.encode(samples) {
                        sender.send(encodedFrame: packet, isKeyFrame: true, captureTime: frame.time)
                    }
                } catch {
                    if !encodeErrorLogged {
                        encodeErrorLogged = true
                        log("\(error.localizedDescription)")
                    }
                }
            }
    }

    /// The loudest sample since the last call (0…1), then resets.
    public func takePeak() -> Float {
        queue.sync {
            defer { peak = 0 }
            return peak
        }
    }
}

/// Converting capture timestamps and audio buffers.
public enum AudioCapture {
    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    /// A sample buffer's presentation time as `MediaClock` nanoseconds. ScreenCaptureKit stamps
    /// buffers with the host clock, which counts the same ticks as `MediaClock.now()`.
    public static func captureTime(of sample: CMSampleBuffer) -> UInt64? {
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        guard pts.isValid else { return nil }
        let hostTicks = CMClockConvertHostTimeToSystemUnits(pts)
        return hostTicks * UInt64(timebase.numer) / UInt64(timebase.denom)
    }

    /// The samples of a 32-bit float PCM buffer as interleaved stereo (mono is duplicated,
    /// extra channels dropped). Nil if the buffer is in another format.
    public static func interleavedStereo(from sample: CMSampleBuffer) -> (samples: [Float], sampleRate: Double)? {
        guard let format = CMSampleBufferGetFormatDescription(sample),
              let description = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
              description.mFormatID == kAudioFormatLinearPCM,
              description.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              description.mBitsPerChannel == 32
        else { return nil }
        let frames = CMSampleBufferGetNumSamples(sample)
        guard frames > 0 else { return nil }

        var listSize = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sample, bufferListSizeNeededOut: &listSize, bufferListOut: nil, bufferListSize: 0,
            blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: nil)
        let raw = UnsafeMutableRawPointer.allocate(byteCount: listSize, alignment: 16)
        defer { raw.deallocate() }
        let list = raw.bindMemory(to: AudioBufferList.self, capacity: 1)
        var block: CMBlockBuffer?
        guard CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sample, bufferListSizeNeededOut: nil, bufferListOut: list, bufferListSize: listSize,
            blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment, blockBufferOut: &block) == noErr
        else { return nil }

        let buffers = UnsafeMutableAudioBufferListPointer(list)
        var out = [Float](repeating: 0, count: frames * 2)
        if description.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0 {
            guard let leftRaw = buffers.first?.mData else { return nil }
            let left = leftRaw.assumingMemoryBound(to: Float.self)
            let right = (buffers.count > 1 ? buffers[1].mData : leftRaw)!.assumingMemoryBound(to: Float.self)
            for i in 0..<frames {
                out[2 * i] = left[i]
                out[2 * i + 1] = right[i]
            }
        } else {
            guard let data = buffers.first?.mData else { return nil }
            let channels = Int(description.mChannelsPerFrame)
            let source = data.assumingMemoryBound(to: Float.self)
            for i in 0..<frames {
                out[2 * i] = source[i * channels]
                out[2 * i + 1] = source[i * channels + (channels > 1 ? 1 : 0)]
            }
        }
        return (out, description.mSampleRate)
    }
}

/// Mutes and unmutes the Mac's current output device (for "sound only on the TV").
public enum MacSpeakers {
    private static func defaultOutput() -> AudioDeviceID? {
        var device = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device)
        return status == noErr && device != 0 ? device : nil
    }

    private static var muteAddress = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute,
                                                                mScope: kAudioDevicePropertyScopeOutput,
                                                                mElement: kAudioObjectPropertyElementMain)

    /// Nil when the output device can't be muted (some HDMI and Bluetooth devices).
    public static func isMuted() -> Bool? {
        guard let device = defaultOutput() else { return nil }
        var value = UInt32(0)
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(device, &muteAddress, 0, nil, &size, &value) == noErr else { return nil }
        return value != 0
    }

    @discardableResult
    public static func setMuted(_ muted: Bool) -> Bool {
        guard let device = defaultOutput() else { return false }
        var value = UInt32(muted ? 1 : 0)
        return AudioObjectSetPropertyData(device, &muteAddress, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value) == noErr
    }

    /// Left behind while LocalCast has the speakers muted, so a crash can be undone next time.
    static let marker = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("LocalCast-muted-speakers")

    public enum MuteResult { case muted, alreadyMuted, notMutable, failed }

    /// Mutes the speakers for a cast, remembering on disk that LocalCast did it.
    public static func muteForCast() -> MuteResult {
        switch isMuted() {
        case .some(true): return .alreadyMuted
        case nil: return .notMutable
        case .some(false):
            FileManager.default.createFile(atPath: marker.path, contents: Data())
            guard setMuted(true) else {
                try? FileManager.default.removeItem(at: marker)
                return .failed
            }
            return .muted
        }
    }

    /// Unmutes the speakers if LocalCast muted them (now, or in a run that crashed).
    /// Returns true if it unmuted them.
    @discardableResult
    public static func restoreAfterCast() -> Bool {
        guard FileManager.default.fileExists(atPath: marker.path) else { return false }
        try? FileManager.default.removeItem(at: marker)
        return setMuted(false)
    }
}
