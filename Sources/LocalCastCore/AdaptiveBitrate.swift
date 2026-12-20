import Foundation

/// Lowers the video bitrate when the network struggles and raises it again when things are
/// calm. Losses (resent packets), skipped frames or a backlog of unacknowledged frames drop
/// it by a quarter; three calm reports in a row (6 s) raise it by a tenth, up to the maximum.
/// Until the TV has sent any feedback, it changes nothing.
public struct AdaptiveBitrate {
    public let maximum: Int
    public let minimum: Int
    public private(set) var current: Int
    private var calmReports = 0

    public init(maximum: Int, minimum: Int = 800_000) {
        self.maximum = maximum
        self.minimum = min(minimum, maximum)
        current = maximum
    }

    /// Returns the new bitrate and why, when it should change.
    public mutating func update(with health: CastStreamSender.Health, fps: Int) -> (bitrate: Int, reason: String)? {
        // No feedback at all means the stream isn't reaching the TV; the bitrate isn't the problem.
        guard health.roundTripMs != nil else { return nil }
        let lossy = health.packetsSent > 20 && Double(health.packetsResent) / Double(health.packetsSent) > 0.03
        let behind = health.framesSkipped > 0 || health.framesInFlight > max(4, fps / 2)
        if lossy || behind {
            calmReports = 0
            let lower = max(minimum, current * 3 / 4)
            guard lower < current else { return nil }
            current = lower
            return (current, lossy ? "packets are being lost" : "the TV is falling behind")
        }
        calmReports += 1
        guard calmReports >= 3, current < maximum else { return nil }
        calmReports = 0
        current = min(maximum, current * 11 / 10)
        return (current, "the network is keeping up")
    }
}
