import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// Hardware H.264 encoding through VideoToolbox, tuned for live mirroring: no B-frames (Cast
/// frames must arrive in decode order), real-time rate control, and Annex B output with the
/// SPS and PPS in front of every key frame, which is what Cast receivers decode.
public final class H264Encoder: @unchecked Sendable {
    public struct Output {
        public let annexB: Data
        public let isKeyFrame: Bool
        /// The `captureTime` passed to `encode`.
        public let captureTime: UInt64
    }

    public let width: Int
    public let height: Int
    /// Whether Apple's low-latency rate control is on (macOS 11.3 or later on supported chips).
    public private(set) var lowLatency = false

    private var session: VTCompressionSession?
    private let onOutput: (Output) -> Void
    private let log: (String) -> Void

    /// - Parameter pixelFormat: the format of the buffers you will pass in. Others still work,
    ///   but cost a conversion.
    /// - Parameter maxQP: the worst quantiser a frame may use (lower is sharper, 18–30 is sensible).
    ///   Keeps text crisp on a still screen, where rate control would otherwise settle on blur.
    /// - Parameter highProfile: Constrained High instead of Constrained Baseline: CABAC and 8×8
    ///   transforms, which keep small text sharper at the same bitrate.
    public init(width: Int, height: Int, fps: Int, bitrate: Int, pixelFormat: OSType = kCVPixelFormatType_32BGRA,
                maxQP: Int? = nil, highProfile: Bool = false,
                log: @escaping (String) -> Void, onOutput: @escaping (Output) -> Void) throws {
        self.width = width
        self.height = height
        self.onOutput = onOutput
        self.log = log

        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: pixelFormat,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [String: Any](),
        ]
        var created: VTCompressionSession?
        var status = VTCompressionSessionCreate(
            allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_H264,
            encoderSpecification: [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true] as CFDictionary,
            imageBufferAttributes: attributes as CFDictionary, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &created)
        if status == noErr {
            lowLatency = true
        } else {
            log("Low-latency encoder unavailable (\(status)); using the standard real-time encoder")
            status = VTCompressionSessionCreate(
                allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_H264,
                encoderSpecification: nil, imageBufferAttributes: attributes as CFDictionary,
                compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &created)
        }
        guard status == noErr, let session = created else {
            throw CastError.refused("Couldn't start the H.264 encoder (error \(status)).")
        }
        self.session = session

        func set(_ key: CFString, _ value: Any) {
            let result = VTSessionSetProperty(session, key: key, value: value as CFTypeRef)
            if result != noErr { log("The encoder ignored \(key) (\(result))") }
        }
        set(kVTCompressionPropertyKey_RealTime, true)
        // Low-latency mode supports the constrained profiles only.
        if highProfile {
            set(kVTCompressionPropertyKey_ProfileLevel,
                lowLatency ? kVTProfileLevel_H264_ConstrainedHigh_AutoLevel : kVTProfileLevel_H264_High_AutoLevel)
        } else {
            set(kVTCompressionPropertyKey_ProfileLevel,
                lowLatency ? kVTProfileLevel_H264_ConstrainedBaseline_AutoLevel : kVTProfileLevel_H264_Main_AutoLevel)
        }
        if let maxQP { set(kVTCompressionPropertyKey_MaxAllowedFrameQP, NSNumber(value: maxQP)) }
        set(kVTCompressionPropertyKey_AllowFrameReordering, false)
        set(kVTCompressionPropertyKey_AverageBitRate, NSNumber(value: bitrate))
        set(kVTCompressionPropertyKey_ExpectedFrameRate, NSNumber(value: fps))
        // A key frame every 10 s. The TV asks for one whenever it loses the picture.
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, NSNumber(value: fps * 10))
        set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, NSNumber(value: 10))
        // Tag the stream as HD video colour (BT.709) so the TV doesn't guess.
        set(kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2)
        set(kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2)
        set(kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        VTCompressionSessionPrepareToEncodeFrames(session)
    }

    deinit { invalidate() }

    /// Changes the target bitrate while encoding.
    public func setBitrate(_ bitrate: Int) {
        guard let session else { return }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bitrate))
    }

    /// A BGRA buffer of the encoder's size, from the encoder's own pool.
    public func makePixelBuffer() -> CVPixelBuffer? {
        guard let session, let pool = VTCompressionSessionGetPixelBufferPool(session) else { return nil }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
        return buffer
    }

    /// Encodes asynchronously; `onOutput` is called on an encoder thread.
    public func encode(_ pixelBuffer: CVPixelBuffer, captureTime: UInt64, forceKeyFrame: Bool) {
        guard let session else { return }
        let properties = forceKeyFrame ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let status = VTCompressionSessionEncodeFrame(
            session, imageBuffer: pixelBuffer,
            presentationTimeStamp: CMTime(value: CMTimeValue(captureTime), timescale: 1_000_000_000),
            duration: .invalid, frameProperties: properties, infoFlagsOut: nil
        ) { [weak self] status, _, sample in
            guard let self else { return }
            guard status == noErr, let sample else {
                if status != noErr { self.log("The encoder failed on a frame (\(status))") }
                return
            }
            guard let encoded = Self.annexB(from: sample) else {
                self.log("Couldn't read an encoded frame")
                return
            }
            self.onOutput(Output(annexB: encoded.data, isKeyFrame: encoded.isKeyFrame, captureTime: captureTime))
        }
        if status != noErr { log("Couldn't hand a frame to the encoder (\(status))") }
    }

    public func invalidate() {
        guard let session else { return }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        VTCompressionSessionInvalidate(session)
        self.session = nil
    }

    // MARK: AVCC → Annex B

    static let startCode: [UInt8] = [0, 0, 0, 1]

    static func annexB(from sample: CMSampleBuffer) -> (data: Data, isKeyFrame: Bool)? {
        guard let block = CMSampleBufferGetDataBuffer(sample) else { return nil }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        let isKeyFrame = !((attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false)

        var lengthSize: Int32 = 4
        var parameterSets: [Data] = []
        if let format = CMSampleBufferGetFormatDescription(sample) {
            var count = 0
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                format, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
                parameterSetCountOut: &count, nalUnitHeaderLengthOut: &lengthSize)
            if isKeyFrame {
                for index in 0..<count {
                    var pointer: UnsafePointer<UInt8>?
                    var size = 0
                    if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                        format, parameterSetIndex: index, parameterSetPointerOut: &pointer,
                        parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr,
                       let pointer {
                        parameterSets.append(Data(bytes: pointer, count: size))
                    }
                }
            }
        }

        let total = CMBlockBufferGetDataLength(block)
        var avcc = Data(count: total)
        let copied = avcc.withUnsafeMutableBytes { buffer in
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: total, destination: buffer.baseAddress!)
        }
        guard copied == kCMBlockBufferNoErr, let body = annexB(fromAVCC: avcc, lengthSize: Int(lengthSize)) else {
            return nil
        }
        var output = Data(capacity: body.count + 64)
        for set in parameterSets {
            output.append(contentsOf: startCode)
            output.append(set)
        }
        output.append(body)
        return (output, isKeyFrame)
    }

    /// Replaces each NAL unit's length prefix with a start code.
    static func annexB(fromAVCC avcc: Data, lengthSize: Int) -> Data? {
        let bytes = [UInt8](avcc)
        var offset = 0
        var output = Data(capacity: bytes.count + 16)
        while offset < bytes.count {
            guard bytes.count - offset >= lengthSize else { return nil }
            var length = 0
            for i in 0..<lengthSize { length = length << 8 | Int(bytes[offset + i]) }
            offset += lengthSize
            guard length <= bytes.count - offset else { return nil }
            output.append(contentsOf: startCode)
            output.append(contentsOf: bytes[offset..<(offset + length)])
            offset += length
        }
        return output
    }
}
