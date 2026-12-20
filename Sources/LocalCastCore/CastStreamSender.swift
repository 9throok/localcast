import Foundation
import Network

/// The one UDP socket a session uses. Every stream must share it: the receiver locks onto the
/// address of the first packet it sees and ignores packets from anywhere else.
public final class CastUdpTransport: @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "localcast.udp", qos: .userInteractive)
    private let log: (String) -> Void
    private var rtcpHandlers: [(Data) -> Void] = []
    private var stopped = false
    private var receiveErrorLogged = false

    public init(host: NWEndpoint.Host, port: UInt16, log: @escaping (String) -> Void) {
        let parameters = NWParameters.udp
        parameters.serviceClass = .interactiveVideo
        (parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options)?.version = .v4
        connection = NWConnection(host: host, port: NWEndpoint.Port(rawValue: port)!, using: parameters)
        self.log = log
    }

    /// Adds a handler for the receiver's RTCP packets. Call before `start`.
    public func onRtcp(_ handler: @escaping (Data) -> Void) {
        queue.sync { rtcpHandlers.append(handler) }
    }

    public func start(timeout: TimeInterval = 5) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            var settled = false
            connection.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    guard !settled else { return }
                    settled = true
                    continuation.resume()
                    self.receiveNext()
                case .failed(let error), .waiting(let error):
                    guard !settled else {
                        self.log("Media connection problem: \(error)")
                        return
                    }
                    settled = true
                    continuation.resume(throwing: CastError.unreachable(CastChannel.explain(error)))
                default:
                    break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) {
                guard !settled else { return }
                settled = true
                continuation.resume(throwing: CastError.timeout("the media connection to open"))
            }
        }
    }

    public func send(_ packet: Data) {
        connection.send(content: packet, completion: .idempotent)
    }

    /// Sends several packets with one system call where possible.
    public func batch(_ body: () -> Void) {
        connection.batch(body)
    }

    public func stop() {
        queue.sync {
            stopped = true
            connection.cancel()
        }
    }

    private func receiveNext() {
        connection.receiveMessage { [weak self] data, _, _, error in
            guard let self, !self.stopped else { return }
            if let data, Rtcp.isRtcp(data) {
                for handler in self.rtcpHandlers { handler(data) }
            }
            if let error {
                if !self.receiveErrorLogged {
                    self.receiveErrorLogged = true
                    self.log("Reading the TV's feedback failed: \(error)")
                }
                self.queue.asyncAfter(deadline: .now() + 0.2) { self.receiveNext() }
            } else {
                self.receiveNext()
            }
        }
    }
}

/// Sends one stream (audio or video) and keeps it healthy: a Sender Report every 500 ms,
/// resends of packets the TV reports missing, key frames when it loses the picture, and a cap
/// on unacknowledged frames so a struggling network doesn't build up delay.
public final class CastStreamSender: @unchecked Sendable {
    private struct SentFrame {
        let frame: CastFrame
        var sendTimes: [UInt64]
    }

    /// How the last 2 seconds went, for adapting quality.
    public struct Health {
        public let packetsSent: Int
        public let packetsResent: Int
        public let framesSkipped: Int
        public let framesInFlight: Int
        public let roundTripMs: Double?
    }

    private struct Counters {
        var packets = 0
        var frames = 0
        var keyFrames = 0
        var bytes = 0
        var resent = 0
        var keyRequests = 0
        var skipped = 0
    }

    public let label: String
    public let ssrc: UInt32
    /// Called every 2 seconds on the sender's queue.
    public var onHealth: ((Health) -> Void)?
    public let rtpTimebase: UInt64
    private let isVideo: Bool
    private let receiverSSRC: UInt32?
    private let crypto: FrameCrypto
    private var packetizer: RtpPacketizer
    private let clock: MediaClock
    private let transport: CastUdpTransport
    private let queue: DispatchQueue
    private let log: (String) -> Void
    private let maxFramesInFlight: Int

    private var history: [Int: SentFrame] = [:]
    private var nextFrameId = 0
    private var checkpoint = -1
    private var keyFrameWanted: Bool
    private var lastKeyFrame: (id: Int, time: UInt64)?
    private var roundTrip: UInt64?
    private var lastFeedback: UInt64?
    private var reportTimer: DispatchSourceTimer?
    private var ticks = 0
    private var stopped = false
    private var packetCount: UInt32 = 0
    private var octetCount: UInt32 = 0
    private var interval = Counters()
    private var total = Counters()
    private var startedAt: UInt64 = 0
    /// LOCALCAST_DEBUG=1 logs every piece of feedback from the TV (the first 400).
    private let debug = ProcessInfo.processInfo.environment["LOCALCAST_DEBUG"] == "1"
    private var debugLines = 0

    /// - Parameters:
    ///   - stream: the SSRC, AES key and IV mask we offered for this stream.
    ///   - receiverSSRC: the TV's SSRC for this stream, from its answer.
    ///   - rtpTimebase: 90 000 for video, the sample rate for audio.
    ///   - maxFramesInFlight: frames sent but not yet acknowledged before new ones are skipped.
    public init(label: String, transport: CastUdpTransport, stream: MirrorOffer.Stream, payloadType: UInt8,
                receiverSSRC: UInt32?, rtpTimebase: UInt64, isVideo: Bool, clock: MediaClock,
                maxFramesInFlight: Int, log: @escaping (String) -> Void) {
        self.label = label
        ssrc = stream.ssrc
        self.rtpTimebase = rtpTimebase
        self.isVideo = isVideo
        self.receiverSSRC = receiverSSRC
        crypto = FrameCrypto(key: stream.aesKey, ivMask: stream.aesIVMask)
        packetizer = RtpPacketizer(payloadType: payloadType, ssrc: stream.ssrc)
        self.clock = clock
        self.transport = transport
        self.maxFramesInFlight = maxFramesInFlight
        self.log = log
        keyFrameWanted = isVideo // the first video frame must be a key frame
        queue = DispatchQueue(label: "localcast.\(label)-sender", qos: .userInteractive)
        transport.onRtcp { [weak self] data in
            guard let self else { return }
            self.queue.async { self.handleRtcp(data) }
        }
    }

    /// Sends the first Sender Report and starts the 500 ms report timer.
    public func start() {
        queue.async { [self] in
            startedAt = MediaClock.now()
            sendSenderReport()
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + .milliseconds(500), repeating: .milliseconds(500))
            timer.setEventHandler { [weak self] in self?.tick() }
            timer.resume()
            reportTimer = timer
        }
    }

    public func stop() {
        queue.sync {
            stopped = true
            reportTimer?.cancel()
            reportTimer = nil
        }
    }

    // MARK: Called by the capture side

    /// False while too many frames are unacknowledged; the caller should skip this frame.
    public func canAcceptFrame() -> Bool {
        queue.sync {
            let inFlight = nextFrameId - 1 - checkpoint
            // A key frame may go over the soft limit: it is what unblocks a stalled receiver.
            if inFlight < maxFramesInFlight || (keyFrameWanted && inFlight < 100) { return true }
            interval.skipped += 1
            total.skipped += 1
            return false
        }
    }

    /// Whether the TV is waiting for a key frame, without consuming the request.
    public var wantsKeyFrame: Bool { queue.sync { keyFrameWanted } }

    /// True once after the TV has asked for a key frame (and before the first video frame).
    public func takeKeyFrameRequest() -> Bool {
        queue.sync {
            defer { keyFrameWanted = false }
            return keyFrameWanted
        }
    }

    /// Encrypts, packetizes and sends one encoded frame. Audio frames are always key frames.
    public func send(encodedFrame data: Data, isKeyFrame: Bool, captureTime: UInt64) {
        queue.async { [self] in
            guard !stopped else { return }
            let id = nextFrameId
            nextFrameId += 1
            let now = MediaClock.now()
            if isKeyFrame { lastKeyFrame = (id, now) }
            let frame = CastFrame(frameId: id, referencedFrameId: isKeyFrame ? id : id - 1, isKeyFrame: isKeyFrame,
                                  rtpTimestamp: rtpTimestamp(at: captureTime), payload: crypto.crypt(data, frameId: id))
            if id == 0 { sendSenderReport() }

            var sendTimes: [UInt64] = []
            transport.batch {
                for packetId in 0..<frame.packetCount {
                    transport.send(packetizer.packet(frame, packetId: packetId))
                    sendTimes.append(now)
                }
            }
            history[id] = SentFrame(frame: frame, sendTimes: sendTimes)
            packetCount &+= UInt32(frame.packetCount)
            octetCount &+= UInt32(truncatingIfNeeded: data.count)
            interval.packets += frame.packetCount
            interval.frames += 1
            total.frames += 1
            interval.bytes += data.count
            total.bytes += data.count
            if isKeyFrame && isVideo {
                interval.keyFrames += 1
                total.keyFrames += 1
            }
        }
    }

    /// Totals for the whole session.
    public func summary() -> String {
        queue.sync {
            let seconds = max(0.001, Double(MediaClock.now() &- startedAt) / 1e9)
            var text = String(format: "%@: %d frames in %.0f s, average %.0f kbps, %d packets resent",
                              label as NSString, total.frames, seconds, Double(total.bytes) * 8 / seconds / 1000,
                              total.resent)
            if isVideo {
                text += ", \(total.keyFrames) key frames, \(total.keyRequests) key-frame requests, "
                    + "\(total.skipped) frames skipped"
            } else if total.skipped > 0 {
                text += ", \(total.skipped) frames dropped"
            }
            return text
        }
    }

    // MARK: Internals (all on `queue`)

    private func tick() {
        guard !stopped else { return }
        sendSenderReport()
        kickstart()
        ticks += 1
        if ticks % 4 == 0 { logStats() }
    }

    /// RTP time counts from zero at the start of the session, on the clock all streams share.
    /// Cast receivers use it as each frame's media timestamp, so a random starting value (as
    /// plain RTP suggests) puts audio and video at unrelated points in time and the TV's player
    /// stalls waiting for one of them. Chrome starts both at zero too.
    private func rtpTimestamp(at time: UInt64) -> UInt32 {
        UInt32(truncatingIfNeeded: clock.ticks(at: time, rate: rtpTimebase))
    }

    private func sendSenderReport() {
        let now = MediaClock.now()
        transport.send(Rtcp.senderReport(ssrc: ssrc, ntp: clock.ntp(at: now), rtpTimestamp: rtpTimestamp(at: now),
                                         packetCount: packetCount, octetCount: octetCount))
    }

    /// If the newest frame is still unacknowledged well after it went out, resend its last
    /// packet. When a frame's packets are all lost and no frame follows (a still screen), this
    /// is the only way the TV learns the frame exists and can ask for the rest.
    private func kickstart() {
        let latestId = nextFrameId - 1
        guard latestId > checkpoint, var latest = history[latestId] else { return }
        let now = MediaClock.now()
        let last = latest.sendTimes.count - 1
        guard now &- latest.sendTimes[last] > 400_000_000 + (roundTrip ?? 0) else { return }
        transport.send(packetizer.packet(latest.frame, packetId: last))
        latest.sendTimes[last] = now
        history[latestId] = latest
        interval.resent += 1
        total.resent += 1
    }

    private func handleRtcp(_ data: Data) {
        guard !stopped, let report = Rtcp.parse(data, senderSSRC: ssrc, receiverSSRC: receiverSSRC) else { return }
        let now = MediaClock.now()

        if let block = report.reportBlock, block.lastSenderReport != 0 {
            let nowMiddle = UInt32(truncatingIfNeeded: clock.ntp(at: now) >> 16)
            let units = nowMiddle &- block.lastSenderReport &- block.delaySinceLastSenderReport
            if units < 65_536 * 5 { roundTrip = UInt64(units) * 1_000_000_000 / 65_536 }
        }

        if let feedback = report.feedback {
            lastFeedback = now
            let reported = FrameIds.expand(feedback.checkpoint, atMost: nextFrameId - 1)
            if debug && debugLines < 400 {
                debugLines += 1
                log("[\(label)] feedback: checkpoint \(reported) (latest sent \(nextFrameId - 1)), delay "
                    + "\(feedback.playoutDelayMs) ms, nacks \(feedback.nacks.map { "\($0.frame)/\($0.packetId)" })")
            }
            if reported > checkpoint {
                for id in (checkpoint + 1)...reported { history[id] = nil }
                checkpoint = reported
            }
            // Don't resend a packet that went out less than a round trip ago: the NACK may
            // have crossed it in flight.
            let resendBefore = now &- (roundTrip ?? 0)
            for nack in feedback.nacks {
                let id = FrameIds.expand(nack.frame, after: reported)
                guard var sent = history[id] else { continue }
                let packetIds = nack.packetId == Rtcp.Nack.allPacketsLost
                    ? Array(0..<sent.sendTimes.count) : [Int(nack.packetId)]
                for packetId in packetIds where packetId < sent.sendTimes.count && sent.sendTimes[packetId] <= resendBefore {
                    transport.send(packetizer.packet(sent.frame, packetId: packetId))
                    sent.sendTimes[packetId] = now
                    interval.resent += 1
                    total.resent += 1
                }
                history[id] = sent
            }
        }

        if debug && debugLines < 400, report.feedback == nil, report.reportBlock != nil || report.pictureLoss {
            debugLines += 1
            log("[\(label)] report: \(report)")
        }

        if report.pictureLoss, isVideo {
            interval.keyRequests += 1
            total.keyRequests += 1
            // The TV repeats the request until a key frame arrives; one already on its way will do.
            if let key = lastKeyFrame, key.id > checkpoint, now &- key.time < 1_000_000_000 { return }
            keyFrameWanted = true
        }
    }

    private func logStats() {
        let rtt = roundTrip.map { String(format: "%.1f ms", Double($0) / 1e6) } ?? "unknown"
        let inFlight = nextFrameId - 1 - checkpoint
        var line: String
        if isVideo {
            line = String(format: "%@: %.0f fps, %.1f Mbps, rtt %@, in-flight %d, resent %d, key-req %d, skipped %d",
                          label as NSString, Double(interval.frames) / 2, Double(interval.bytes) * 8 / 2 / 1e6,
                          rtt as NSString, inFlight, interval.resent, interval.keyRequests, interval.skipped)
        } else {
            line = String(format: "%@: %.0f frames/s, %.0f kbps, rtt %@, in-flight %d, resent %d, dropped %d",
                          label as NSString, Double(interval.frames) / 2, Double(interval.bytes) * 8 / 2 / 1000,
                          rtt as NSString, inFlight, interval.resent, interval.skipped)
        }
        if let lastFeedback {
            let quiet = Double(MediaClock.now() &- lastFeedback) / 1e9
            if quiet > 2, interval.frames > 0 { line += String(format: " (no feedback from the TV for %.0f s)", quiet) }
        } else if total.frames > 0 {
            line += " (no feedback from the TV yet)"
        }
        log(line)
        onHealth?(Health(packetsSent: interval.packets, packetsResent: interval.resent, framesSkipped: interval.skipped,
                         framesInFlight: inFlight, roundTripMs: roundTrip.map { Double($0) / 1e6 }))
        interval = Counters()
    }
}
