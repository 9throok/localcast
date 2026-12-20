import Foundation
import Testing
@testable import LocalCastCore

private func hex(_ text: String) -> Data {
    var data = Data()
    var index = text.startIndex
    while index < text.endIndex {
        let next = text.index(index, offsetBy: 2)
        data.append(UInt8(text[index..<next], radix: 16)!)
        index = next
    }
    return data
}

@Suite struct FrameCryptoTests {
    @Test func matchesTheNISTCounterModeVector() {
        // NIST SP 800-38A, F.5.1 CTR-AES128.Encrypt, first two blocks.
        let output = FrameCrypto.aesCTR(key: hex("2b7e151628aed2a6abf7158809cf4f3c"),
                                        counter: hex("f0f1f2f3f4f5f6f7f8f9fafbfcfdfeff"),
                                        data: hex("6bc1bee22e409f96e93d7e117393172aae2d8a571e03ac9c9eb76fac45af8e51"))
        #expect(output == hex("874d6191b620e3261bef6864990db6ce9806f66b7970fdff8617187bb9fffdff"))
    }

    @Test func putsTheFrameIdBigEndianInBytes8To11() {
        let crypto = FrameCrypto(key: Data(count: 16), ivMask: hex("000102030405060708090a0b0c0d0e0f"))
        // 0x01020304 XOR the mask's bytes 8–11 (08 09 0a 0b) = 09 0b 09 0f.
        #expect(crypto.nonce(frameId: 0x0102_0304) == hex("00010203040506070" + "90b090f0c0d0e0f"))
        #expect(crypto.nonce(frameId: 0) == crypto.ivMask)
    }

    @Test func decryptsBackToTheOriginal() {
        let crypto = FrameCrypto(key: MirrorOffer.randomBytes(16), ivMask: MirrorOffer.randomBytes(16))
        let plain = Data((0..<5000).map { UInt8($0 & 0xff) })
        let sealed = crypto.crypt(plain, frameId: 7)
        #expect(sealed != plain)
        #expect(crypto.crypt(sealed, frameId: 7) == plain)
        #expect(crypto.crypt(sealed, frameId: 8) != plain)
    }
}

@Suite struct RtpPacketizerTests {
    @Test func splitsAFrameAndWritesTheHeaders() {
        var packetizer = RtpPacketizer(payloadType: 96, ssrc: 0x0A0B_0C0D, firstSequenceNumber: 0xFFFF)
        let payload = Data((0..<3000).map { UInt8($0 % 251) })
        let frame = CastFrame(frameId: 258, referencedFrameId: 258, isKeyFrame: true, rtpTimestamp: 0x1122_3344, payload: payload)
        #expect(frame.packetCount == 3)

        let packets = (0..<3).map { packetizer.packet(frame, packetId: $0) }
        let first = [UInt8](packets[0])
        #expect(Array(first[0..<12]) == [0x80, 96, 0xFF, 0xFF, 0x11, 0x22, 0x33, 0x44, 0x0A, 0x0B, 0x0C, 0x0D])
        #expect(Array(first[12..<19]) == [0xC0, 0x02, 0x00, 0x00, 0x00, 0x02, 0x02]) // K+R, frame 258→2, packet 0 of 0…2, ref 2
        #expect(packets[0].count == RtpPacketizer.maxPacketSize - 4)

        let last = [UInt8](packets[2])
        #expect(last[1] == 0x80 | 96)            // marker bit on the last packet only
        #expect(last.be16(2) == 0x0001)           // sequence number wrapped
        #expect(last.be16(14) == 2)
        #expect(packets.map { $0.count - RtpPacketizer.baseHeaderSize }.reduce(0, +) == payload.count)
        #expect(Data(packets.map { $0.dropFirst(RtpPacketizer.baseHeaderSize) }.joined()) == payload)
    }

    @Test func marksDeltaFramesWithTheirReference() {
        var packetizer = RtpPacketizer(payloadType: 96, ssrc: 1, firstSequenceNumber: 0)
        let frame = CastFrame(frameId: 5, referencedFrameId: 4, isKeyFrame: false, rtpTimestamp: 0, payload: Data([1, 2, 3]))
        let packet = [UInt8](packetizer.packet(frame, packetId: 0))
        #expect(packet[12] == 0x40)
        #expect(packet[18] == 4)
        #expect(packet[1] == 0x80 | 96)
    }
}

@Suite struct RtcpTests {
    @Test func buildsASenderReport() {
        let report = [UInt8](Rtcp.senderReport(ssrc: 7, ntp: 0x0102_0304_0506_0708, rtpTimestamp: 9,
                                               packetCount: 10, octetCount: 11))
        #expect(report.count == 28)
        #expect(Array(report[0..<4]) == [0x80, 200, 0, 6])
        #expect(report.be32(4) == 7)
        #expect(Array(report[8..<16]) == [1, 2, 3, 4, 5, 6, 7, 8])
        #expect(report.be32(16) == 9 && report.be32(20) == 10 && report.be32(24) == 11)
    }

    @Test func readsTheReceiversCompoundReport() throws {
        let sender: UInt32 = 0x1111_1111
        let receiver: UInt32 = 0x2222_2222
        var packet = Data()
        // Receiver Report with one block about our stream.
        packet.append(contentsOf: [0x81, 201]); packet.appendBE16(7)
        packet.appendBE32(receiver); packet.appendBE32(sender)
        packet.appendBE32(0x0500_0003)   // 5/256 lost, 3 in total
        packet.appendBE32(1000); packet.appendBE32(0)
        packet.appendBE32(0xAABB_CCDD); packet.appendBE32(0x0000_8000)
        // Extended report (ignored).
        packet.append(contentsOf: [0x80, 207]); packet.appendBE16(4)
        packet.appendBE32(receiver); packet.append(contentsOf: [4, 0, 0, 2]); packet.appendBE64(0)
        // Cast feedback: checkpoint 9, two loss fields, 200 ms delay.
        packet.append(contentsOf: [0x8F, 206]); packet.appendBE16(6)
        packet.appendBE32(receiver); packet.appendBE32(sender); packet.appendBE32(0x4341_5354)
        packet.append(contentsOf: [9, 2]); packet.appendBE16(200)
        packet.append(10); packet.appendBE16(3); packet.append(0b0000_0101) // packets 3, 4 and 6 of frame 10
        packet.append(11); packet.appendBE16(0xFFFF); packet.append(0)      // all of frame 11
        // Picture loss.
        packet.append(contentsOf: [0x81, 206]); packet.appendBE16(2)
        packet.appendBE32(receiver); packet.appendBE32(sender)

        let report = try #require(Rtcp.parse(packet, senderSSRC: sender, receiverSSRC: receiver))
        #expect(report.reportBlock == Rtcp.ReportBlock(fractionLost: 5, cumulativeLost: 3,
                                                        lastSenderReport: 0xAABB_CCDD, delaySinceLastSenderReport: 0x8000))
        #expect(report.feedback?.checkpoint == 9)
        #expect(report.feedback?.playoutDelayMs == 200)
        #expect(report.feedback?.nacks == [
            .init(frame: 10, packetId: 3), .init(frame: 10, packetId: 4), .init(frame: 10, packetId: 6),
            .init(frame: 11, packetId: 0xFFFF),
        ])
        #expect(report.pictureLoss)
    }

    @Test func ignoresFeedbackAboutOtherStreams() throws {
        var packet = Data()
        packet.append(contentsOf: [0x81, 206]); packet.appendBE16(2)
        packet.appendBE32(1); packet.appendBE32(999)
        let report = try #require(Rtcp.parse(packet, senderSSRC: 5, receiverSSRC: 1))
        #expect(!report.pictureLoss)
    }

    @Test func rejectsATruncatedPacket() {
        var packet = Data([0x80, 201]); packet.appendBE16(7); packet.appendBE32(1)
        #expect(Rtcp.parse(packet, senderSSRC: 1, receiverSSRC: nil) == nil)
    }
}

@Suite struct TimingAndIdTests {
    @Test func expandsTruncatedFrameIds() {
        #expect(FrameIds.expand(255, atMost: 0) == -1)   // the receiver's checkpoint before frame 0
        #expect(FrameIds.expand(3, atMost: 260) == 259)
        #expect(FrameIds.expand(5, atMost: 260) == 5)
        #expect(FrameIds.expand(0, after: -1) == 0)
        #expect(FrameIds.expand(2, after: 255) == 258)
        #expect(FrameIds.expand(10, after: 9) == 10)
    }

    @Test func ntpTimeMatchesTheWallClock() {
        let clock = MediaClock()
        let ntp = clock.ntp(at: MediaClock.now())
        let unixSeconds = Double(ntp >> 32) - 2_208_988_800 + Double(ntp & 0xffff_ffff) / 4_294_967_296
        #expect(abs(unixSeconds - Date().timeIntervalSince1970) < 0.05)
    }

    @Test func countsRtpTicks() {
        let clock = MediaClock()
        #expect(clock.ticks(at: clock.start + 1_000_000_000, rate: 90_000) == 90_000)
        #expect(clock.ticks(at: clock.start + 500_000_000, rate: 48_000) == 24_000)
    }

    @Test func fitsThePictureInFullHD() {
        #expect(MirrorAnswer.fit(aspect: 16.0 / 9.0, width: 1920, height: 1080) == (1920, 1080))
        #expect(MirrorAnswer.fit(aspect: 1512.0 / 982.0, width: 1920, height: 1080) == (1662, 1080))
        #expect(MirrorAnswer.fit(aspect: 21.0 / 9.0, width: 1920, height: 1080) == (1920, 822))
    }

    @Test func videoOnlyOfferHasOneStream() throws {
        var offer = MirrorOffer()
        offer.includeAudio = false
        let body = try #require(offer.message(seqNum: 1)["offer"] as? [String: Any])
        let streams = try #require(body["supportedStreams"] as? [[String: Any]])
        #expect(streams.count == 1 && streams[0]["type"] as? String == "video_source")
    }
}

@Suite struct AnnexBTests {
    @Test func replacesLengthPrefixesWithStartCodes() {
        let avcc = Data([0, 0, 0, 2, 0x65, 0xAA, 0, 0, 0, 1, 0x41])
        #expect(H264Encoder.annexB(fromAVCC: avcc, lengthSize: 4) == Data([0, 0, 0, 1, 0x65, 0xAA, 0, 0, 0, 1, 0x41]))
    }

    @Test func rejectsALengthThatRunsPastTheEnd() {
        #expect(H264Encoder.annexB(fromAVCC: Data([0, 0, 0, 9, 1]), lengthSize: 4) == nil)
    }
}

@Suite struct AdaptiveBitrateTests {
    private func health(sent: Int = 200, resent: Int = 0, skipped: Int = 0, inFlight: Int = 1) -> CastStreamSender.Health {
        .init(packetsSent: sent, packetsResent: resent, framesSkipped: skipped, framesInFlight: inFlight, roundTripMs: 6)
    }

    @Test func dropsOnLossThenClimbsBackWhenCalm() {
        var controller = AdaptiveBitrate(maximum: 4_000_000)
        #expect(controller.update(with: health(), fps: 30) == nil)           // already at the maximum
        let down = controller.update(with: health(resent: 20), fps: 30)
        #expect(down?.bitrate == 3_000_000)
        #expect(controller.update(with: health(), fps: 30) == nil)           // one calm report isn't enough
        #expect(controller.update(with: health(), fps: 30) == nil)
        let up = controller.update(with: health(), fps: 30)
        #expect(up?.bitrate == 3_300_000)
    }

    @Test func dropsWhenTheTVFallsBehindButNotBelowTheMinimum() {
        var controller = AdaptiveBitrate(maximum: 1_000_000)
        #expect(controller.update(with: health(inFlight: 20), fps: 30)?.bitrate == 800_000)
        #expect(controller.update(with: health(skipped: 3), fps: 30) == nil)  // already at the floor
    }

    @Test func leavesTheBitrateAloneWhenTheTVIsSilent() {
        var controller = AdaptiveBitrate(maximum: 4_000_000)
        let silent = CastStreamSender.Health(packetsSent: 200, packetsResent: 0, framesSkipped: 0, framesInFlight: 29,
                                             roundTripMs: nil)
        #expect(controller.update(with: silent, fps: 30) == nil)
    }

    @Test func ignoresLossOnATrickleOfPackets() {
        var controller = AdaptiveBitrate(maximum: 4_000_000)
        #expect(controller.update(with: health(sent: 10, resent: 2), fps: 30) == nil)
    }
}
