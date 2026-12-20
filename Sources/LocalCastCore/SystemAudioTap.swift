import AVFoundation
import CoreAudio
import Foundation

/// Captures the sound the Mac is playing with a Core Audio process tap (macOS 14.2+): all
/// apps' output mixed to stereo, or only some apps' output. Unlike ScreenCaptureKit's audio,
/// it reliably includes every app that plays sound, and it can silence the Mac's speakers
/// for exactly as long as it runs, without changing the Mac's mute setting (so nothing is
/// left muted if LocalCast crashes).
public final class SystemAudioTap: @unchecked Sendable {
    public enum Scope {
        /// Everything the Mac plays, except LocalCast itself.
        case system
        /// Only these processes (for example the app whose window is being cast).
        case processes([pid_t])
    }

    private let scope: Scope
    private let muteMac: Bool
    private let onAudio: ([Float], UInt64) -> Void
    private let log: (String) -> Void
    private let queue = DispatchQueue(label: "localcast.audio-tap", qos: .userInteractive)

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var format = AudioStreamBasicDescription()
    private var resampler: AVAudioConverter?
    private var resamplerInput: AVAudioFormat?
    private let lock = NSLock()
    private var buffersDelivered = 0

    /// - Parameter muteMac: silence the Mac's speakers while tapping; the TV still gets the sound.
    public init(scope: Scope, muteMac: Bool, onAudio: @escaping ([Float], UInt64) -> Void,
                log: @escaping (String) -> Void) {
        self.scope = scope
        self.muteMac = muteMac
        self.onAudio = onAudio
        self.log = log
    }

    deinit { stop() }

    /// How many audio buffers have arrived since `start`.
    public var deliveredBuffers: Int {
        lock.lock()
        defer { lock.unlock() }
        return buffersDelivered
    }

    public func start() throws {
        let description: CATapDescription
        switch scope {
        case .system:
            let own = Self.processObject(for: getpid()).map { [$0] } ?? []
            description = CATapDescription(stereoGlobalTapButExcludeProcesses: own)
        case .processes(let pids):
            let objects = pids.compactMap(Self.processObject(for:))
            guard !objects.isEmpty else {
                throw CastError.refused("That app isn't playing any sound yet, so there's nothing to tap.")
            }
            description = CATapDescription(stereoMixdownOfProcesses: objects)
        }
        description.uuid = UUID()
        description.name = "LocalCast"
        description.isPrivate = true
        description.muteBehavior = muteMac ? .mutedWhenTapped : .unmuted

        var tap = AudioObjectID(kAudioObjectUnknown)
        var status = AudioHardwareCreateProcessTap(description, &tap)
        guard status == noErr, tap != kAudioObjectUnknown else {
            throw CastError.refused("Couldn't create the system audio tap (error \(status)).")
        }
        tapID = tap

        guard let outputUID = Self.defaultOutputUID() else {
            stop()
            throw CastError.refused("Couldn't find the Mac's sound output.")
        }
        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "LocalCast tap",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true,
                                               kAudioSubTapUIDKey: description.uuid.uuidString]],
        ]
        var device = AudioObjectID(kAudioObjectUnknown)
        status = AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &device)
        guard status == noErr, device != kAudioObjectUnknown else {
            stop()
            throw CastError.refused("Couldn't create the audio device for the tap (error \(status)).")
        }
        aggregateID = device

        var formatSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var formatAddress = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat,
                                                       mScope: kAudioObjectPropertyScopeGlobal,
                                                       mElement: kAudioObjectPropertyElementMain)
        status = AudioObjectGetPropertyData(tap, &formatAddress, 0, nil, &formatSize, &format)
        guard status == noErr, format.mFormatID == kAudioFormatLinearPCM,
              format.mFormatFlags & kAudioFormatFlagIsFloat != 0, format.mBitsPerChannel == 32 else {
            stop()
            throw CastError.refused("The tap's sound format isn't supported (error \(status)).")
        }
        if Int(format.mSampleRate) != OpusEncoder.sampleRate {
            let input = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: format.mSampleRate,
                                      channels: 2, interleaved: true)!
            resamplerInput = input
            resampler = AVAudioConverter(from: input, to: AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: Double(OpusEncoder.sampleRate), channels: 2, interleaved: true)!)
            log("The Mac plays sound at \(Int(format.mSampleRate)) Hz; converting to 48 kHz")
        }

        var procID: AudioDeviceIOProcID?
        status = AudioDeviceCreateIOProcIDWithBlock(&procID, device, queue) { [weak self] _, input, inputTime, _, _ in
            self?.handle(input, at: inputTime.pointee)
        }
        guard status == noErr, let procID else {
            stop()
            throw CastError.refused("Couldn't attach to the tap (error \(status)).")
        }
        ioProcID = procID
        status = AudioDeviceStart(device, procID)
        guard status == noErr else {
            stop()
            throw CastError.refused("Couldn't start the tap (error \(status)).")
        }
    }

    public func stop() {
        if aggregateID != kAudioObjectUnknown, let ioProcID {
            AudioDeviceStop(aggregateID, ioProcID)
            AudioDeviceDestroyIOProcID(aggregateID, ioProcID)
        }
        ioProcID = nil
        if aggregateID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
    }

    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    private func handle(_ list: UnsafePointer<AudioBufferList>, at time: AudioTimeStamp) {
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
        guard let first = buffers.first, let data = first.mData else { return }
        let nonInterleaved = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        let channels = nonInterleaved ? 1 : Int(max(1, format.mChannelsPerFrame))
        let frames = Int(first.mDataByteSize) / (4 * channels)
        guard frames > 0 else { return }

        var stereo = [Float](repeating: 0, count: frames * 2)
        if nonInterleaved {
            let left = data.assumingMemoryBound(to: Float.self)
            let right = (buffers.count > 1 ? buffers[1].mData : data)!.assumingMemoryBound(to: Float.self)
            for i in 0..<frames {
                stereo[2 * i] = left[i]
                stereo[2 * i + 1] = right[i]
            }
        } else {
            let source = data.assumingMemoryBound(to: Float.self)
            for i in 0..<frames {
                stereo[2 * i] = source[i * channels]
                stereo[2 * i + 1] = source[i * channels + (channels > 1 ? 1 : 0)]
            }
        }

        let captureTime = time.mFlags.contains(.hostTimeValid)
            ? time.mHostTime * UInt64(Self.timebase.numer) / UInt64(Self.timebase.denom)
            : MediaClock.now()
        lock.lock()
        buffersDelivered += 1
        lock.unlock()

        if let resampler, let resamplerInput {
            guard let converted = resample(stereo, frames: frames, with: resampler, from: resamplerInput) else { return }
            onAudio(converted, captureTime)
        } else {
            onAudio(stereo, captureTime)
        }
    }

    private func resample(_ stereo: [Float], frames: Int, with converter: AVAudioConverter,
                          from inputFormat: AVAudioFormat) -> [Float]? {
        guard let input = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(frames)) else { return nil }
        input.frameLength = AVAudioFrameCount(frames)
        stereo.withUnsafeBufferPointer { source in
            input.floatChannelData![0].update(from: source.baseAddress!, count: frames * 2)
        }
        let ratio = converter.outputFormat.sampleRate / inputFormat.sampleRate
        guard let output = AVAudioPCMBuffer(pcmFormat: converter.outputFormat,
                                            frameCapacity: AVAudioFrameCount(Double(frames) * ratio + 64)) else { return nil }
        var consumed = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if consumed {
                status.pointee = .noDataNow
                return nil
            }
            consumed = true
            status.pointee = .haveData
            return input
        }
        guard error == nil else { return nil }
        return Array(UnsafeBufferPointer(start: output.floatChannelData![0], count: Int(output.frameLength) * 2))
    }

    // MARK: Core Audio lookups

    static func processObject(for pid: pid_t) -> AudioObjectID? {
        var pid = pid
        var object = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                                UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object)
        return status == noErr && object != kAudioObjectUnknown ? object : nil
    }

    static func defaultOutputUID() -> String? {
        var device = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr
        else { return nil }
        var uid: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        address.mSelector = kAudioDevicePropertyDeviceUID
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &uid) == noErr, let uid else { return nil }
        return uid.takeRetainedValue() as String
    }
}
