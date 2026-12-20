import Foundation
import Testing
@testable import LocalCastCore

@Suite struct CastMessageTests {
    @Test func roundTripsAStringMessage() throws {
        let message = CastMessage(sourceId: "sender-0", destinationId: "receiver-0",
                                  namespace: CastNamespace.receiver, payloadUTF8: #"{"type":"GET_STATUS","requestId":1}"#)
        let decoded = try CastMessage(serialized: message.serialized())
        #expect(decoded == message)
        #expect(decoded.jsonType == "GET_STATUS")
    }

    @Test func roundTripsABinaryMessage() throws {
        let message = CastMessage(sourceId: "a", destinationId: "b", namespace: "urn:x-cast:test",
                                  payloadBinary: Data([0, 1, 2, 255]))
        #expect(try CastMessage(serialized: message.serialized()) == message)
    }

    @Test func encodesTheExactProtobufBytes() {
        // Hand-checked against cast_channel.proto: field tags 0x08, 0x12, 0x1a, 0x22, 0x28, 0x32.
        let message = CastMessage(sourceId: "s", destinationId: "d", namespace: "n", payloadUTF8: "{}")
        let expected: [UInt8] = [0x08, 0x00, 0x12, 0x01, 0x73, 0x1a, 0x01, 0x64, 0x22, 0x01, 0x6e,
                                 0x28, 0x00, 0x32, 0x02, 0x7b, 0x7d]
        #expect([UInt8](message.serialized()) == expected)
    }

    @Test func handlesPayloadsNeedingMultiByteLengths() throws {
        let payload = String(repeating: "x", count: 300)
        let message = CastMessage(sourceId: "s", destinationId: "d", namespace: "n", payloadUTF8: payload)
        #expect(try CastMessage(serialized: message.serialized()).payloadUTF8 == payload)
    }

    @Test func skipsUnknownFields() throws {
        var writer = ProtoWriter()
        writer.string(field: 2, "s")
        writer.string(field: 3, "d")
        writer.varint(field: 9, 12345) // not in the schema
        writer.string(field: 4, "n")
        writer.varint(field: 5, 0)
        writer.string(field: 6, "{}")
        let decoded = try CastMessage(serialized: writer.data)
        #expect(decoded.namespace == "n")
    }

    @Test func rejectsTruncatedMessages() {
        let bytes = CastMessage(sourceId: "s", destinationId: "d", namespace: "n", payloadUTF8: "{}").serialized()
        #expect(throws: CastError.self) { try CastMessage(serialized: bytes.dropLast(1)) }
    }

    @Test func extractsFramesAndKeepsPartialOnes() throws {
        let first = CastMessage(sourceId: "s", destinationId: "d", namespace: "n", payloadUTF8: "1")
        let second = CastMessage(sourceId: "s", destinationId: "d", namespace: "n", payloadUTF8: "2")
        let stream = CastFraming.frame(first) + CastFraming.frame(second)

        var buffer = stream.prefix(stream.count - 3)
        var buffered = Data(buffer)
        #expect(try CastFraming.extractFrames(from: &buffered) == [first])
        buffer = stream.suffix(3)
        buffered.append(buffer)
        #expect(try CastFraming.extractFrames(from: &buffered) == [second])
        #expect(buffered.isEmpty)
    }

    @Test func refusesOversizedFrames() {
        var buffer = Data([0x00, 0x10, 0x00, 0x01, 0x00])
        #expect(throws: CastError.self) { try CastFraming.extractFrames(from: &buffer) }
    }
}

@Suite struct MirrorOfferTests {
    @Test func offerHasTheFieldsReceiversRequire() throws {
        var offer = MirrorOffer()
        offer.width = 1280
        offer.height = 720
        let message = offer.message(seqNum: 42)
        let body = try #require(message["offer"] as? [String: Any])
        let streams = try #require(body["supportedStreams"] as? [[String: Any]])
        #expect(body["castMode"] as? String == "mirroring")
        #expect(streams.count == 2)
        for stream in streams {
            #expect((stream["aesKey"] as? String)?.count == 32)
            #expect((stream["aesIvMask"] as? String)?.count == 32)
            #expect(stream["rtpProfile"] as? String == "cast")
        }
        let video = try #require(streams.first { $0["type"] as? String == "video_source" })
        #expect(video["maxFrameRate"] as? String == "30000/1000")
        #expect((video["resolutions"] as? [[String: Int]])?.first == ["width": 1280, "height": 720])
        #expect(JSONSerialization.isValidJSONObject(message))
    }

    @Test func eachOfferHasFreshKeys() {
        #expect(MirrorOffer().video.aesKey != MirrorOffer().video.aesKey)
    }

    @Test func parsesTheAnswerTheJioBoxSent() throws {
        // The answer a JMSD200A sent in a real session.
        let text = #"{"answer":{"display":{"dimensions":{"frameRate":"60","height":480,"width":720},"scaling":"sender"},"sendIndexes":[0,1],"ssrcs":[28240,51912],"udpPort":38387},"result":"ok","seqNum":48023,"type":"ANSWER"}"#
        let json = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        let answer = try MirrorAnswer(message: json)
        #expect(answer.udpPort == 38387)
        #expect(answer.sendIndexes == [0, 1])
        #expect(answer.receiverSSRCs == [28240, 51912])
        #expect(answer.displayWidth == 720 && answer.displayHeight == 480)
        #expect(answer.displayFrameRate == "60")
    }

    @Test func reportsARefusedOffer() throws {
        let json: [String: Any] = ["type": "ANSWER", "result": "error", "error": ["code": 1, "description": "no"]]
        #expect(throws: CastError.self) { try MirrorAnswer(message: json) }
    }
}
