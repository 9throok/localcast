import Foundation

extension Data {
    mutating func appendBE16(_ value: UInt16) {
        append(UInt8(value >> 8))
        append(UInt8(value & 0xff))
    }

    mutating func appendBE32(_ value: UInt32) {
        for shift in stride(from: 24, through: 0, by: -8) { append(UInt8(value >> UInt32(shift) & 0xff)) }
    }

    mutating func appendBE64(_ value: UInt64) {
        for shift in stride(from: 56, through: 0, by: -8) { append(UInt8(value >> UInt64(shift) & 0xff)) }
    }

    var hex: String { map { String(format: "%02x", $0) }.joined() }
}

extension Array where Element == UInt8 {
    func be16(_ offset: Int) -> UInt16 {
        UInt16(self[offset]) << 8 | UInt16(self[offset + 1])
    }

    func be32(_ offset: Int) -> UInt32 {
        UInt32(self[offset]) << 24 | UInt32(self[offset + 1]) << 16 | UInt32(self[offset + 2]) << 8 | UInt32(self[offset + 3])
    }
}

/// Cast puts only the low 8 bits of a frame ID on the wire. These recover the full ID.
public enum FrameIds {
    /// The largest ID that is `<= limit` and ends in `low`.
    public static func expand(_ low: UInt8, atMost limit: Int) -> Int {
        let candidate = (limit & ~0xff) | Int(low)
        return candidate > limit ? candidate - 256 : candidate
    }

    /// The smallest ID that is `> floor` and ends in `low`.
    public static func expand(_ low: UInt8, after floor: Int) -> Int {
        let candidate = (floor & ~0xff) | Int(low)
        return candidate <= floor ? candidate + 256 : candidate
    }
}

/// One clock for everything a stream timestamps: the monotonic clock (which never jumps),
/// pinned to wall-clock time at creation for the NTP times in Sender Reports.
public struct MediaClock {
    public let start: UInt64
    private let wallAtStart: UInt64 // nanoseconds since 1970

    public init() {
        start = MediaClock.now()
        wallAtStart = clock_gettime_nsec_np(CLOCK_REALTIME)
    }

    /// Monotonic nanoseconds.
    public static func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

    /// 64-bit NTP time (seconds since 1900 in the top half, fraction in the bottom).
    public func ntp(at time: UInt64) -> UInt64 {
        let unixNanos = wallAtStart &+ (time &- start)
        let seconds = unixNanos / 1_000_000_000 + 2_208_988_800
        let fraction = ((unixNanos % 1_000_000_000) << 32) / 1_000_000_000
        return seconds << 32 | fraction
    }

    /// Ticks of a `rate`-Hz clock since `start`.
    public func ticks(at time: UInt64, rate: UInt64) -> UInt64 {
        (time &- start) * rate / 1_000_000_000
    }
}
