import Foundation

/// One encoded, encrypted frame, ready to split into packets.
public struct CastFrame {
    public let frameId: Int
    /// The frame this one is decoded from: itself for a key frame, else the previous frame.
    public let referencedFrameId: Int
    public let isKeyFrame: Bool
    public let rtpTimestamp: UInt32
    public let payload: Data

    public init(frameId: Int, referencedFrameId: Int, isKeyFrame: Bool, rtpTimestamp: UInt32, payload: Data) {
        self.frameId = frameId
        self.referencedFrameId = referencedFrameId
        self.isKeyFrame = isKeyFrame
        self.rtpTimestamp = rtpTimestamp
        self.payload = payload
    }

    public var packetCount: Int {
        max(1, (payload.count + RtpPacketizer.maxPayloadSize - 1) / RtpPacketizer.maxPayloadSize)
    }
}

/// Builds Cast RTP packets: a standard 12-byte RTP header, then a 7-byte Cast header
/// (key-frame flag, frame ID, packet ID, last packet ID, referenced frame ID), then a slice of
/// the encrypted frame. Mirrors openscreen cast/streaming/impl/rtp_packetizer.cc.
public struct RtpPacketizer {
    /// Ethernet MTU minus IPv4 and UDP headers.
    public static let maxPacketSize = 1500 - 20 - 8
    public static let baseHeaderSize = 19
    /// Openscreen reserves room for the 4-byte adaptive-latency extension in every packet.
    public static let maxPayloadSize = maxPacketSize - baseHeaderSize - 4

    public let payloadType: UInt8
    public let ssrc: UInt32
    public private(set) var sequenceNumber: UInt16

    public init(payloadType: UInt8, ssrc: UInt32, firstSequenceNumber: UInt16 = .random(in: 0...UInt16.max)) {
        self.payloadType = payloadType
        self.ssrc = ssrc
        self.sequenceNumber = firstSequenceNumber
    }

    /// Packet `packetId` of `frame`. Every call, including a resend, takes a new sequence number.
    public mutating func packet(_ frame: CastFrame, packetId: Int) -> Data {
        let count = frame.packetCount
        precondition(packetId >= 0 && packetId < count, "packet \(packetId) is outside the frame")
        let isLast = packetId == count - 1
        let start = packetId * Self.maxPayloadSize
        let end = isLast ? frame.payload.count : start + Self.maxPayloadSize

        var packet = Data(capacity: Self.baseHeaderSize + end - start)
        packet.append(0x80)                                     // V=2, no padding, extensions or CSRCs
        packet.append((isLast ? 0x80 : 0) | (payloadType & 0x7f)) // marker bit on the frame's last packet
        packet.appendBE16(sequenceNumber)
        sequenceNumber &+= 1
        packet.appendBE32(frame.rtpTimestamp)
        packet.appendBE32(ssrc)
        packet.append((frame.isKeyFrame ? 0x80 : 0) | 0x40)      // K, then R: referenced frame ID follows
        packet.append(UInt8(truncatingIfNeeded: frame.frameId))
        packet.appendBE16(UInt16(packetId))
        packet.appendBE16(UInt16(count - 1))
        packet.append(UInt8(truncatingIfNeeded: frame.referencedFrameId))
        let base = frame.payload.startIndex
        packet.append(frame.payload[(base + start)..<(base + end)])
        return packet
    }
}

/// The RTCP the sender writes (Sender Reports) and the parts of the receiver's RTCP it acts on.
public enum Rtcp {
    public static func isRtcp(_ packet: Data) -> Bool {
        packet.count >= 8 && (200...207).contains(packet[packet.startIndex + 1])
    }

    /// Ties an RTP timestamp to wall-clock time. The receiver won't play anything until it has one.
    public static func senderReport(ssrc: UInt32, ntp: UInt64, rtpTimestamp: UInt32,
                                    packetCount: UInt32, octetCount: UInt32) -> Data {
        var packet = Data(capacity: 28)
        packet.append(0x80)  // V=2, no report blocks
        packet.append(200)   // SR
        packet.appendBE16(6) // length: 24 bytes of body = 6 words
        packet.appendBE32(ssrc)
        packet.appendBE64(ntp)
        packet.appendBE32(rtpTimestamp)
        packet.appendBE32(packetCount)
        packet.appendBE32(octetCount)
        return packet
    }

    public struct ReportBlock: Equatable {
        public let fractionLost: UInt8
        public let cumulativeLost: UInt32
        /// Middle 32 bits of the NTP time of the last Sender Report the receiver saw.
        public let lastSenderReport: UInt32
        /// In units of 1/65536 s.
        public let delaySinceLastSenderReport: UInt32
    }

    public struct Nack: Equatable {
        /// Low 8 bits of the frame ID.
        public let frame: UInt8
        /// A packet within the frame, or `allPacketsLost`.
        public let packetId: UInt16
        public static let allPacketsLost: UInt16 = 0xffff
    }

    public struct Feedback: Equatable {
        /// Low 8 bits of the newest frame ID the receiver has every frame up to.
        public let checkpoint: UInt8
        public let playoutDelayMs: UInt16
        public let nacks: [Nack]
    }

    public struct Report: Equatable {
        public var reportBlock: ReportBlock?
        public var feedback: Feedback?
        public var pictureLoss = false
    }

    /// Parses a compound RTCP packet from the receiver, keeping what concerns `senderSSRC`.
    /// Returns nil when the packet is malformed.
    public static func parse(_ packet: Data, senderSSRC: UInt32, receiverSSRC: UInt32?) -> Report? {
        let bytes = [UInt8](packet)
        var offset = 0
        var report = Report()
        while bytes.count - offset >= 4 {
            guard bytes[offset] >> 6 == 2 else { return nil }
            let countOrSubtype = bytes[offset] & 0x1f
            let type = bytes[offset + 1]
            let size = (Int(bytes.be16(offset + 2)) + 1) * 4
            guard offset + size <= bytes.count else { return nil }
            let body = Array(bytes[(offset + 4)..<(offset + size)])
            offset += size

            switch type {
            case 201: // Receiver Report: receiver SSRC, then at most one report block
                guard countOrSubtype >= 1, body.count >= 28, body.be32(4) == senderSSRC else { continue }
                report.reportBlock = ReportBlock(fractionLost: body[8],
                                                 cumulativeLost: body.be32(8) & 0x00ff_ffff,
                                                 lastSenderReport: body.be32(20),
                                                 delaySinceLastSenderReport: body.be32(24))
            case 206: // Payload-specific: picture loss (1) or Cast feedback (15)
                guard body.count >= 8, body.be32(4) == senderSSRC,
                      receiverSSRC == nil || body.be32(0) == receiverSSRC else { continue }
                if countOrSubtype == 1 {
                    report.pictureLoss = true
                } else if countOrSubtype == 15 {
                    guard let feedback = parseFeedback(body) else { return nil }
                    report.feedback = feedback
                }
            default:
                continue // SDES, Cast receiver event logs, extended reports
            }
        }
        return report
    }

    private static func parseFeedback(_ body: [UInt8]) -> Feedback? {
        guard body.count >= 16, body.be32(8) == 0x4341_5354 else { return nil } // "CAST"
        let lossFieldCount = Int(body[13])
        guard body.count >= 16 + lossFieldCount * 4 else { return nil }
        var nacks: [Nack] = []
        for i in 0..<lossFieldCount {
            let at = 16 + i * 4
            let frame = body[at]
            var packetId = body.be16(at + 1)
            var bits = body[at + 3]
            nacks.append(Nack(frame: frame, packetId: packetId))
            if packetId != Nack.allPacketsLost {
                // Each set bit marks one of the following eight packets as missing too.
                while bits != 0 {
                    packetId &+= 1
                    if bits & 1 == 1 { nacks.append(Nack(frame: frame, packetId: packetId)) }
                    bits >>= 1
                }
            }
        }
        return Feedback(checkpoint: body[12], playoutDelayMs: body.be16(14), nacks: nacks)
    }
}
