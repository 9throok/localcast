import Foundation
import Security

/// What we offer the TV: one Opus audio stream and one H.264 video stream, each encrypted
/// with its own AES key, in the "OFFER" format Chrome's screen mirroring uses.
public struct MirrorOffer {
    public struct Stream {
        public let index: Int
        public let ssrc: UInt32
        public let aesKey: Data
        public let aesIVMask: Data
    }

    public var width = 1920
    public var height = 1080
    public var frameRate = 30
    public var videoBitrate = 5_000_000
    public var audioBitrate = 128_000
    /// How far behind live the TV plays, giving time to resend lost packets.
    public var targetDelayMs = 200
    /// Offer the audio stream too. Leave it out to send video alone.
    public var includeAudio = true
    // Chrome sends 127 for audio and 96 for video; older Android TV receivers expect these.
    public var audioPayloadType = 127
    public var videoPayloadType = 96
    public let audio: Stream
    public let video: Stream

    public init() {
        let audioSSRC = UInt32.random(in: 1...500_000)
        audio = Stream(index: 0, ssrc: audioSSRC, aesKey: Self.randomBytes(16), aesIVMask: Self.randomBytes(16))
        video = Stream(index: 1, ssrc: audioSSRC + 1, aesKey: Self.randomBytes(16), aesIVMask: Self.randomBytes(16))
    }

    public func message(seqNum: Int) -> [String: Any] {
        let audioStream: [String: Any] = [
            "index": audio.index,
            "type": "audio_source",
            "codecName": "opus",
            "rtpProfile": "cast",
            "rtpPayloadType": audioPayloadType,
            "ssrc": audio.ssrc,
            "targetDelay": targetDelayMs,
            "aesKey": audio.aesKey.hex,
            "aesIvMask": audio.aesIVMask.hex,
            "timeBase": "1/48000",
            "channels": 2,
            "bitRate": audioBitrate,
            "receiverRtcpEventLog": true,
            "rtpExtensions": ["adaptive_playout_delay"],
        ]
        let videoStream: [String: Any] = [
            "index": video.index,
            "type": "video_source",
            "codecName": "h264",
            "rtpProfile": "cast",
            "rtpPayloadType": videoPayloadType,
            "ssrc": video.ssrc,
            "targetDelay": targetDelayMs,
            "aesKey": video.aesKey.hex,
            "aesIvMask": video.aesIVMask.hex,
            "timeBase": "1/90000",
            "maxFrameRate": "\(frameRate * 1000)/1000",
            "maxBitRate": videoBitrate,
            "resolutions": [["width": width, "height": height]],
            "receiverRtcpEventLog": true,
            "rtpExtensions": ["adaptive_playout_delay"],
        ]
        return [
            "type": "OFFER",
            "seqNum": seqNum,
            "offer": [
                "castMode": "mirroring",
                "receiverGetStatus": true,
                "supportedStreams": includeAudio ? [audioStream, videoStream] : [videoStream],
            ] as [String: Any],
        ]
    }

    static func randomBytes(_ count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        precondition(SecRandomCopyBytes(kSecRandomDefault, count, &bytes) == errSecSuccess)
        return Data(bytes)
    }
}

/// The TV's reply to our offer: where to send packets and which streams it accepted.
public struct MirrorAnswer {
    public let udpPort: Int
    public let sendIndexes: [Int]
    public let receiverSSRCs: [UInt32]
    public let displayWidth: Int?
    public let displayHeight: Int?
    public let displayFrameRate: String?
    public let raw: [String: Any]

    public init(message: [String: Any]) throws {
        guard (message["result"] as? String) == "ok", let answer = message["answer"] as? [String: Any] else {
            let reason = message["error"].map { "\($0)" } ?? "\(message)"
            throw CastError.refused("The TV turned down the stream offer: \(reason)")
        }
        guard let port = answer["udpPort"] as? Int else {
            throw CastError.malformed("the answer has no udpPort")
        }
        udpPort = port
        sendIndexes = answer["sendIndexes"] as? [Int] ?? []
        receiverSSRCs = (answer["ssrcs"] as? [Int] ?? []).map { UInt32(truncatingIfNeeded: $0) }
        let dimensions = (answer["display"] as? [String: Any])?["dimensions"] as? [String: Any]
        displayWidth = dimensions?["width"] as? Int
        displayHeight = dimensions?["height"] as? Int
        displayFrameRate = dimensions?["frameRate"].map { "\($0)" }
        raw = message
    }

    /// The largest even-sized picture of the given shape that fits in `width`×`height`,
    /// e.g. 1662×1080 for a 1512×982 Mac screen in 1920×1080.
    ///
    /// Mirroring fits the picture in 1920×1080 rather than in the screen the TV reports: the
    /// Jio box reports 720×480 whatever its HDMI output is, and a 1080p picture is far sharper
    /// on it once that output is 1080p.
    public static func fit(aspect: Double, width maxWidth: Int, height maxHeight: Int) -> (width: Int, height: Int) {
        var width = Double(maxWidth)
        var height = width / aspect
        if height > Double(maxHeight) {
            height = Double(maxHeight)
            width = height * aspect
        }
        func even(_ value: Double) -> Int { Int((value / 2).rounded()) * 2 }
        return (even(width), even(height))
    }
}

public struct MirrorSessionInfo {
    public let sessionId: String
    public let transportId: String
    public let appName: String
    public let answer: MirrorAnswer
    /// The CAPABILITIES_RESPONSE, when the TV sent one.
    public let capabilities: [String: Any]?
}

/// Asks the TV to open its mirroring receiver and agrees stream settings with it.
/// No media flows yet; that is the next step.
public final class MirrorHandshake {
    public let channel: CastChannel
    private let log: (String) -> Void

    public init(channel: CastChannel, log: @escaping (String) -> Void) {
        self.channel = channel
        self.log = log
    }

    public func start(offer: MirrorOffer, appId: String = CastAppID.mirroring) async throws -> MirrorSessionInfo {
        let receiver = CastChannel.platformReceiver
        channel.connect(to: receiver)

        let statusReply = try await receiverRequest(["type": "GET_STATUS"], timeout: 8, waitingFor: "the TV's status")
        log(Self.describeStatus(statusReply.json))

        log("Starting mirroring on the TV…")
        let launchId = channel.nextRequestId()
        let launchReply = try await channel.request(
            namespace: CastNamespace.receiver, to: receiver,
            ["type": "LAUNCH", "appId": appId, "requestId": launchId],
            timeout: 25, waitingFor: "the TV to open its mirroring receiver"
        ) { $0.namespace == CastNamespace.receiver && ($0.json?["requestId"] as? Int) == launchId }

        guard let launchJSON = launchReply.json else { throw CastError.malformed("the launch reply isn't JSON") }
        if launchReply.jsonType != "RECEIVER_STATUS" {
            let reason = launchJSON["reason"] as? String ?? launchReply.jsonType ?? "unknown"
            throw CastError.refused("The TV wouldn't start mirroring (\(reason)). Close any app open on the TV, "
                                    + "or restart it, then try again. Full reply: \(launchReply.payloadUTF8 ?? "")")
        }

        var app = Self.application(appId, in: launchJSON)
        if app == nil {
            // Some receivers report status before the app has finished starting.
            let later = try await channel.waitFor("the mirroring receiver to finish starting", timeout: 20) {
                $0.jsonType == "RECEIVER_STATUS" && Self.application(appId, in: $0.json) != nil
            }
            app = Self.application(appId, in: later.json)
        }
        guard let app, let transportId = app["transportId"] as? String, let sessionId = app["sessionId"] as? String else {
            throw CastError.malformed("the TV's status doesn't show the mirroring receiver's session")
        }
        let appName = app["displayName"] as? String ?? appId
        let namespaces = (app["namespaces"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        log("Mirroring receiver is up: \(appName), session \(sessionId)")
        if !namespaces.isEmpty, !namespaces.contains(CastNamespace.webrtc) {
            log("Warning: the receiver doesn't list \(CastNamespace.webrtc); it lists \(namespaces)")
        }

        channel.connect(to: transportId)
        log("Negotiating stream…")
        let offerSeq = Int.random(in: 10_000...90_000)
        let answerReply = try await channel.request(
            namespace: CastNamespace.webrtc, to: transportId, offer.message(seqNum: offerSeq),
            timeout: 12, waitingFor: "the TV's answer to the stream offer"
        ) { $0.namespace == CastNamespace.webrtc && ($0.json?["seqNum"] as? Int) == offerSeq }
        guard let answerJSON = answerReply.json else { throw CastError.malformed("the answer isn't JSON") }
        log("ANSWER: \(answerReply.payloadUTF8 ?? "")")
        let answer = try MirrorAnswer(message: answerJSON)

        let capsSeq = offerSeq + 1
        let capabilities = try? await channel.request(
            namespace: CastNamespace.webrtc, to: transportId, ["type": "GET_CAPABILITIES", "seqNum": capsSeq],
            timeout: 5, waitingFor: "the TV's capabilities"
        ) { $0.namespace == CastNamespace.webrtc && ($0.json?["seqNum"] as? Int) == capsSeq }
        if let capabilities { log("TV capabilities: \(capabilities.payloadUTF8 ?? "")") }

        return MirrorSessionInfo(sessionId: sessionId, transportId: transportId, appName: appName,
                                 answer: answer, capabilities: capabilities?.json)
    }

    /// Closes the mirroring receiver on the TV.
    public func stop(sessionId: String) async {
        _ = try? await receiverRequest(["type": "STOP", "sessionId": sessionId], timeout: 5,
                                       waitingFor: "the TV to close the mirroring receiver")
    }

    private func receiverRequest(_ payload: [String: Any], timeout: TimeInterval,
                                 waitingFor what: String) async throws -> CastMessage {
        let requestId = channel.nextRequestId()
        var body = payload
        body["requestId"] = requestId
        return try await channel.request(namespace: CastNamespace.receiver, to: CastChannel.platformReceiver, body,
                                         timeout: timeout, waitingFor: what) {
            $0.namespace == CastNamespace.receiver && ($0.json?["requestId"] as? Int) == requestId
        }
    }

    public static func application(_ appId: String, in json: [String: Any]?) -> [String: Any]? {
        let apps = (json?["status"] as? [String: Any])?["applications"] as? [[String: Any]] ?? []
        return apps.first { ($0["appId"] as? String) == appId }
    }

    public static func describeStatus(_ json: [String: Any]?) -> String {
        let status = json?["status"] as? [String: Any]
        let apps = (status?["applications"] as? [[String: Any]] ?? []).compactMap { $0["displayName"] as? String }
        let volume = (status?["volume"] as? [String: Any])?["level"] as? Double
        var text = apps.isEmpty ? "TV is idle (no Cast app open)" : "TV is running: \(apps.joined(separator: ", "))"
        if let volume { text += String(format: ", volume %.0f%%", volume * 100) }
        return text
    }
}

