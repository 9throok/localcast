import AudioToolbox
import CoreMedia
import Foundation
import Testing
@testable import LocalCastCore

/// Decodes Opus packets with Apple's decoder, to check what the encoder makes.
private final class OpusDecoder {
    private var converter: AudioConverterRef?

    init() throws {
        var opus = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatOpus, mFormatFlags: 0,
                                               mBytesPerPacket: 0, mFramesPerPacket: 480, mBytesPerFrame: 0,
                                               mChannelsPerFrame: 2, mBitsPerChannel: 0, mReserved: 0)
        var pcm = OpusEncoder.pcmFormat
        let status = AudioConverterNew(&opus, &pcm, &converter)
        guard status == noErr else { throw CastError.refused("decoder \(status)") }
    }

    deinit { if let converter { AudioConverterDispose(converter) } }

    private final class Packet {
        let bytes: UnsafeMutableRawPointer
        let size: Int
        let description = UnsafeMutablePointer<AudioStreamPacketDescription>.allocate(capacity: 1)
        var used = false
        init(_ data: Data) {
            size = data.count
            bytes = UnsafeMutableRawPointer.allocate(byteCount: max(1, size), alignment: 16)
            data.copyBytes(to: bytes.assumingMemoryBound(to: UInt8.self), count: size)
            description.pointee = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0,
                                                               mDataByteSize: UInt32(size))
        }
        deinit {
            bytes.deallocate()
            description.deallocate()
        }
    }

    func decode(_ packet: Data) -> [Float] {
        let input = Packet(packet)
        let context = Unmanaged.passRetained(input)
        defer { context.release() }
        var out = [Float](repeating: 0, count: 960 * 2)
        var frames = UInt32(960)
        out.withUnsafeMutableBytes { buffer in
            var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                mNumberChannels: 2, mDataByteSize: UInt32(buffer.count), mData: buffer.baseAddress))
            _ = AudioConverterFillComplexBuffer(converter!, { _, count, data, descriptions, userData in
                let packet = Unmanaged<Packet>.fromOpaque(userData!).takeUnretainedValue()
                guard !packet.used else {
                    count.pointee = 0
                    return 0x6F75_7421
                }
                packet.used = true
                count.pointee = 1
                data.pointee.mNumberBuffers = 1
                data.pointee.mBuffers.mNumberChannels = 2
                data.pointee.mBuffers.mDataByteSize = UInt32(packet.size)
                data.pointee.mBuffers.mData = packet.bytes
                descriptions?.pointee = packet.description
                return noErr
            }, context.toOpaque(), &frames, &list, nil)
        }
        return Array(out.prefix(Int(frames) * 2))
    }
}

@Suite struct OpusEncoderTests {
    @Test func encodesTenMillisecondPacketsThatDecodeBackToTheTone() throws {
        let encoder = try OpusEncoder(bitrate: 128_000)
        #expect(encoder.frameSize == 480)
        let decoder = try OpusDecoder()

        var packets: [Data] = []
        var decoded: [Float] = []
        for chunk in 0..<100 { // one second of the test tone (beep for the first 100 ms)
            let samples = TestTone.samples(from: UInt64(chunk * 480), count: 480)
            if let packet = try encoder.encode(samples) {
                packets.append(packet)
                decoded += decoder.decode(packet)
            }
        }
        #expect(packets.count >= 95) // the encoder may hold back a packet or two at the start
        #expect(packets.allSatisfy { $0.count > 0 && $0.count < 1_500 })

        // The beep (first 100 ms) comes back loud; the rest comes back quiet.
        let left = stride(from: 0, to: decoded.count, by: 2).map { decoded[$0] }
        let beep = left[960..<3_840].map { abs($0) }.max() ?? 0
        let quiet = left[12_000..<40_000].map { abs($0) }.max() ?? 1
        #expect(beep > 0.2)
        #expect(quiet < 0.02)

        // And at the right pitch: 1 kHz crosses zero about 2 000 times a second, 200 in 100 ms.
        let window = Array(left[480..<4_320]) // 80 ms inside the beep
        let crossings = zip(window, window.dropFirst()).filter { ($0 < 0) != ($1 < 0) }.count
        #expect(abs(crossings - 160) <= 6)
    }
}

@Suite struct AudioChunkerTests {
    @Test func cutsFixedFramesAndCarriesTheRemainder() {
        var chunker = AudioChunker(frameSize: 480)
        let start: UInt64 = 1_000_000_000
        // 1 024 frames, as ScreenCaptureKit often delivers.
        let first = chunker.append([Float](repeating: 0.5, count: 2_048), capturedAt: start)
        #expect(first.count == 2)
        #expect(first[0].time == start)
        #expect(first[1].time == start + 10_000_000)
        #expect(first.allSatisfy { $0.samples.count == 960 })

        // The next buffer starts where the last ended; the leftover 64 frames lead the next frame.
        let second = chunker.append([Float](repeating: 0.25, count: 2_048), capturedAt: start + 21_333_333)
        #expect(second.count == 2)
        #expect(second[0].time == start + 20_000_000)
        #expect(second[0].samples.first == 0.5 && second[0].samples.last == 0.25)
        #expect(chunker.resyncs == 0)
    }

    @Test func startsAgainAfterAGap() {
        var chunker = AudioChunker(frameSize: 480)
        _ = chunker.append([Float](repeating: 0, count: 1_000), capturedAt: 5_000_000_000)
        let after = chunker.append([Float](repeating: 0, count: 960), capturedAt: 6_000_000_000)
        #expect(chunker.resyncs == 1)
        #expect(after.count == 1)
        #expect(after[0].time == 6_000_000_000)
    }

    @Test func dropsSamplesThatOverlapOnesAlreadyTaken() {
        var chunker = AudioChunker(frameSize: 480)
        // 100 ms of filler silence from t = 1 s.
        _ = chunker.append([Float](repeating: 0, count: 9_600), capturedAt: 1_000_000_000)
        // Real sound captured from t = 1.05 s overlaps the last 50 ms of it.
        let frames = chunker.append([Float](repeating: 0.5, count: 9_600), capturedAt: 1_050_000_000)
        #expect(chunker.overlaps == 1)
        #expect(chunker.resyncs == 0)
        #expect(frames.count == 5)                      // only the 50 ms that are new
        #expect(frames[0].time == 1_100_000_000)       // and time keeps going forward
        #expect(frames[0].samples.allSatisfy { $0 == 0.5 })
        #expect(chunker.nextSampleTime == 1_150_000_000)
    }

    @Test func ignoresSmallTimestampJitter() {
        var chunker = AudioChunker(frameSize: 480)
        _ = chunker.append([Float](repeating: 0, count: 960), capturedAt: 1_000_000_000)
        let next = chunker.append([Float](repeating: 0, count: 960), capturedAt: 1_000_000_000 + 10_000_000 + 3_000_000)
        #expect(chunker.resyncs == 0)
        #expect(next[0].time == 1_010_000_000)
    }
}

@Suite struct AudioTimingTests {
    @Test func hostClockTimesMatchTheMediaClock() {
        let pts = CMClockGetTime(CMClockGetHostTimeClock())
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: true, makeDataReadyCallback: nil, refcon: nil,
                             formatDescription: nil, sampleCount: 0, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                             sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sample)
        let captured = AudioCapture.captureTime(of: sample!)!
        let now = MediaClock.now()
        #expect(now >= captured && now - captured < 5_000_000)
    }

    @Test func toneBeepsForTheFirstTenthOfEachSecond() {
        let beep = TestTone.samples(from: 48_000, count: 4_800)
        let silent = TestTone.samples(from: 48_000 + 4_800, count: 4_800)
        #expect(beep.map(abs).max()! > 0.25)
        #expect(silent.allSatisfy { $0 == 0 })
    }
}

@Suite struct LimiterTests {
    @Test func leavesNormalSoundAlone() {
        var limiter = Limiter()
        let original = TestTone.samples(from: 0, count: 480)
        var samples = original
        limiter.process(&samples)
        #expect(samples == original)
        #expect(limiter.gain == 1)
    }

    @Test func bringsLoudSoundUnderFullScaleThenRecovers() {
        var limiter = Limiter()
        let loud = TestTone.samples(from: 0, count: 480).map { $0 * 18 } // peak 5.4 ≈ +15 dBFS
        var samples = loud
        limiter.process(&samples)
        #expect(samples.allSatisfy { abs($0) <= 1 })
        #expect(abs(limiter.gain - Limiter.ceiling / 5.4) < 0.01)
        // The second frame is already at the reduced gain, so nothing needs clipping.
        samples = loud
        limiter.process(&samples)
        #expect(samples.map(abs).max()! <= Limiter.ceiling + 0.001)

        // After a second of quiet, the gain is nearly back to normal.
        for _ in 0..<100 {
            var quiet = [Float](repeating: 0.01, count: 960)
            limiter.process(&quiet)
        }
        #expect(limiter.gain > 0.85)
    }
}
