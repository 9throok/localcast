import Foundation

public enum CastNamespace {
    public static let connection = "urn:x-cast:com.google.cast.tp.connection"
    public static let heartbeat = "urn:x-cast:com.google.cast.tp.heartbeat"
    public static let receiver = "urn:x-cast:com.google.cast.receiver"
    public static let webrtc = "urn:x-cast:com.google.cast.webrtc"

    /// "urn:x-cast:com.google.cast.receiver" → "receiver", for logs.
    public static func shortName(_ namespace: String) -> String {
        namespace.split(separator: ".").last.map(String.init) ?? namespace
    }
}

public enum CastAppID {
    /// The receiver Chrome launches for "Cast screen": audio and video mirroring.
    public static let mirroring = "0F5096E8"
    /// The audio-only mirroring receiver.
    public static let audioMirroring = "85CDB22F"
}

public enum CastError: LocalizedError, CustomStringConvertible {
    case malformed(String)
    case unreachable(String)
    case timeout(String)
    case closed(String)
    case refused(String)

    public var description: String {
        switch self {
        case .malformed(let detail): return "The TV sent something unexpected: \(detail)"
        case .unreachable(let detail): return detail
        case .timeout(let what): return "Timed out waiting for \(what)."
        case .closed(let detail): return detail
        case .refused(let detail): return detail
        }
    }

    public var errorDescription: String? { description }
}
