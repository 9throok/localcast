import Foundation

/// Plays a video the TV fetches itself, through Cast's standard media player app (the
/// "Default Media Receiver"). The TV decodes the file at its own quality; nothing is captured
/// or re-encoded on the Mac.
public final class MediaSession {
    public static let defaultMediaReceiver = "CC1AD845"
    public static let namespace = "urn:x-cast:com.google.cast.media"

    public struct TextTrack {
        public let id: Int
        public let url: URL
        public let name: String
        public let language: String

        public init(id: Int, url: URL, name: String, language: String) {
            self.id = id
            self.url = url
            self.name = name
            self.language = language
        }
    }

    public struct Status: CustomStringConvertible {
        public let playerState: String
        public let idleReason: String?
        public let currentTime: Double
        public let duration: Double?
        public let mediaSessionId: Int?

        init?(_ json: [String: Any]?) {
            guard let entry = (json?["status"] as? [[String: Any]])?.first else { return nil }
            playerState = entry["playerState"] as? String ?? "UNKNOWN"
            idleReason = entry["idleReason"] as? String
            currentTime = (entry["currentTime"] as? NSNumber)?.doubleValue ?? 0
            duration = ((entry["media"] as? [String: Any])?["duration"] as? NSNumber)?.doubleValue
            mediaSessionId = entry["mediaSessionId"] as? Int
        }

        public var description: String {
            var text = playerState.capitalized + " at " + Self.clock(currentTime)
            if let duration, duration > 0 { text += " of " + Self.clock(duration) }
            if let idleReason { text += " (\(idleReason.lowercased()))" }
            return text
        }

        public static func clock(_ seconds: Double) -> String {
            let s = Int(max(0, seconds))
            return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
                             : String(format: "%d:%02d", s / 60, s % 60)
        }
    }

    public let channel: CastChannel
    private let log: (String) -> Void
    public private(set) var sessionId: String?
    public private(set) var transportId: String?
    public private(set) var mediaSessionId: Int?

    public init(channel: CastChannel, log: @escaping (String) -> Void) {
        self.channel = channel
        self.log = log
    }

    /// Opens the media player app on the TV.
    public func launch() async throws {
        let receiver = CastChannel.platformReceiver
        channel.connect(to: receiver)
        let requestId = channel.nextRequestId()
        log("Opening the media player on the TV…")
        let reply = try await channel.request(
            namespace: CastNamespace.receiver, to: receiver,
            ["type": "LAUNCH", "appId": Self.defaultMediaReceiver, "requestId": requestId],
            timeout: 25, waitingFor: "the TV to open its media player"
        ) { $0.namespace == CastNamespace.receiver && ($0.json?["requestId"] as? Int) == requestId }
        guard reply.jsonType == "RECEIVER_STATUS" else {
            let reason = reply.json?["reason"] as? String ?? reply.jsonType ?? "unknown"
            throw CastError.refused("The TV wouldn't open its media player (\(reason)).")
        }
        var app = MirrorHandshake.application(Self.defaultMediaReceiver, in: reply.json)
        if app == nil {
            let later = try await channel.waitFor("the media player to finish starting", timeout: 20) {
                $0.jsonType == "RECEIVER_STATUS" && MirrorHandshake.application(Self.defaultMediaReceiver, in: $0.json) != nil
            }
            app = MirrorHandshake.application(Self.defaultMediaReceiver, in: later.json)
        }
        guard let app, let transport = app["transportId"] as? String, let session = app["sessionId"] as? String else {
            throw CastError.malformed("the TV's status doesn't show the media player's session")
        }
        transportId = transport
        sessionId = session
        channel.connect(to: transport)
        log("Media player is up: \(app["displayName"] as? String ?? Self.defaultMediaReceiver)")
    }

    /// Asks the TV to play `url` from `startTime` seconds: an MP4 file, or an HLS playlist
    /// with fMP4 segments if `hls` is true.
    public func load(_ url: URL, hls: Bool, title: String, startTime: Double, textTracks: [TextTrack] = [],
                     activeTrack: Int? = nil) async throws -> Status {
        guard let transportId else { throw CastError.refused("The media player isn't open.") }
        var media: [String: Any] = [
            "contentId": url.absoluteString,
            "contentUrl": url.absoluteString,
            "contentType": hls ? "application/x-mpegurl" : "video/mp4",
            "streamType": "BUFFERED",
            "metadata": ["metadataType": 0, "title": title] as [String: Any],
        ]
        if hls {
            media["hlsSegmentFormat"] = "fmp4"
            media["hlsVideoSegmentFormat"] = "fmp4"
        }
        if !textTracks.isEmpty {
            media["tracks"] = textTracks.map { track -> [String: Any] in
                ["trackId": track.id, "type": "TEXT", "subtype": "SUBTITLES", "trackContentId": track.url.absoluteString,
                 "trackContentType": "text/vtt", "name": track.name, "language": track.language]
            }
            media["textTrackStyle"] = ["backgroundColor": "#00000000", "edgeType": "OUTLINE", "edgeColor": "#000000FF",
                                       "foregroundColor": "#FFFFFFFF", "fontScale": 1.0] as [String: Any]
        }
        var body: [String: Any] = ["type": "LOAD", "media": media, "autoplay": true, "currentTime": startTime]
        if let activeTrack { body["activeTrackIds"] = [activeTrack] }
        if let sessionId { body["sessionId"] = sessionId }
        let requestId = channel.nextRequestId()
        body["requestId"] = requestId
        let reply = try await channel.request(namespace: Self.namespace, to: transportId, body, timeout: 30,
                                              waitingFor: "the TV to load the video") {
            $0.namespace == Self.namespace && ($0.json?["requestId"] as? Int) == requestId
        }
        guard reply.jsonType == "MEDIA_STATUS", let status = Status(reply.json) else {
            let detail = reply.json?["detailedErrorCode"].map { " (error \($0))" } ?? ""
            throw CastError.refused("The TV couldn't load the video: \(reply.jsonType ?? "no answer")\(detail).")
        }
        mediaSessionId = status.mediaSessionId
        return status
    }

    /// Sends a media command (PLAY, PAUSE, SEEK, STOP) and returns the next status.
    @discardableResult
    public func command(_ type: String, extra: [String: Any] = [:]) async throws -> Status? {
        guard let transportId, let mediaSessionId else { return nil }
        var body = extra
        body["type"] = type
        body["mediaSessionId"] = mediaSessionId
        let requestId = channel.nextRequestId()
        body["requestId"] = requestId
        let reply = try await channel.request(namespace: Self.namespace, to: transportId, body, timeout: 10,
                                              waitingFor: "the TV to \(type.lowercased())") {
            $0.namespace == Self.namespace && ($0.json?["requestId"] as? Int) == requestId
        }
        return Status(reply.json)
    }

    /// Asks for the current status.
    public func status() async throws -> Status? {
        guard let transportId else { return nil }
        let requestId = channel.nextRequestId()
        let reply = try await channel.request(namespace: Self.namespace, to: transportId,
                                              ["type": "GET_STATUS", "requestId": requestId], timeout: 10,
                                              waitingFor: "the media player's status") {
            $0.namespace == Self.namespace && ($0.json?["requestId"] as? Int) == requestId
        }
        return Status(reply.json)
    }

    /// Parses an unsolicited MEDIA_STATUS message (the TV sends one whenever playback changes).
    public static func status(from message: CastMessage) -> Status? {
        guard message.namespace == namespace, message.jsonType == "MEDIA_STATUS" else { return nil }
        return Status(message.json)
    }

    /// Closes the media player on the TV.
    public func stop() async {
        guard let sessionId else { return }
        let requestId = channel.nextRequestId()
        _ = try? await channel.request(namespace: CastNamespace.receiver, to: CastChannel.platformReceiver,
                                       ["type": "STOP", "sessionId": sessionId, "requestId": requestId], timeout: 5,
                                       waitingFor: "the TV to close the media player") {
            $0.namespace == CastNamespace.receiver && ($0.json?["requestId"] as? Int) == requestId
        }
    }
}
