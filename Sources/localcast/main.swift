import AppKit
import CoreVideo
import Foundation
import LocalCastCore
import Network

setvbuf(stdout, nil, _IOLBF, 0)
// Capturing a single window needs a connection to the window server, which AppKit opens.
// No Dock icon or menu bar appears.
NSApplication.shared.setActivationPolicy(.prohibited)

let startedAt = Date()
func log(_ text: String) {
    print(String(format: "[%6.2fs] ", Date().timeIntervalSince(startedAt)) + text)
}

let usage = """
LocalCast: cast this Mac to a Chromecast-compatible TV on your network. Nothing leaves your network.

Usage:
  localcast discover [--seconds N]
  localcast status [--host IP | --name TEXT]
  localcast windows
  localcast mirror [--host IP | --name TEXT] [--display N | --window TEXT] [--no-cursor] [--duration N]
                   [--width W --height H] [--fps N] [--bitrate MBPS] [--delay MS]
                   [--high-profile] [--max-qp N]
                   [--no-audio] [--mute-mac] [--audio-bitrate KBPS] [--audio-source tap|screen] [--verbose]
  localcast extend [--size WxH] [--position SIDE] [--hidpi] [same options as mirror, without --display and --window]
  localcast test-pattern [same options as mirror, without --display and --no-cursor]
  localcast play FILE [--host IP | --name TEXT] [--start TIME] [--audio-lang LANG]
                 [--subtitles [LANG]] [--video copy|h264|hevc] [--duration N] [--verbose]
  localcast handshake [--host IP | --name TEXT] [--keep] [--verbose]
  localcast pattern-file --out FILE [--duration N] [--width W --height H] [--fps N] [--bitrate MBPS]
  localcast audio-check [--duration N] [--mute-mac] [--audio-source tap|screen] [--window TEXT]

discover      Lists the TVs on the network.
status        Shows what the TV is doing (idle, or which app is open).
windows       Lists the windows that can be cast on their own.
mirror        Shows this Mac's screen, or one window, on the TV until Ctrl-C (or --duration N).
extend        Makes the TV a second screen: drag windows onto it. They move back when it stops.
play          Plays a video file at its full quality: the TV fetches and decodes it itself.
test-pattern  Streams moving colour bars with a clock to the TV (60 s by default).
handshake     Opens the TV's mirroring receiver and agrees stream settings, then closes it.
pattern-file  Encodes the test pattern to an H.264 file, to check the encoder without a TV.
audio-check   Captures the Mac's sound for a few seconds and prints its level, without a TV.

  --host      The TV's IP address. Without it, LocalCast looks for TVs on the network.
  --name      Pick the found TV whose name or model contains this text.
  --device-id Pick the TV with this Cast ID (from discover), as soon as it is found.
  --control-stdin
              Take commands on standard input, one per line: pause, play, toggle, seek SECONDS
              (relative), quit. For apps that run LocalCast.
  --display   Which display to mirror, from 1 (default: the main display).
  --window    Cast one window instead, with only its app's sound: the first window whose app
              name or title contains TEXT (largest first), or a window id from `windows`.
  --no-cursor Hide the mouse pointer on the TV.
  --size      The second screen's size in points for extend (default 1280x720).
  --position  Where the second screen sits next to your main screen: left, right (default),
              above or below. Windows go to the TV across that edge.
  --hidpi     Make the second screen Retina-style (twice the pixels each way): sharper, but
              the TV still only shows what fits its own resolution.
  --width, --height
              Picture size. Default: the largest picture of the source's shape that fits
              1920x1080. (Set the TV box's own HDMI output to 1080p, or it shrinks the picture.)
  --fps       Frames per second (default 30).
  --bitrate   Video bitrate in Mbps (default 8).
  --delay     How far behind live the TV plays, in ms (default 200). Higher survives weaker Wi-Fi.
  --latency   instant (100 ms), balanced (200 ms, default) or smooth (400 ms): the same, by name.
  --high-profile
              Encode with H.264 Constrained High instead of Constrained Baseline.
  --max-qp    The worst quantiser a frame may use (18-30; lower is sharper), so a still screen
              doesn't settle on a blurry picture. Neither of these two made a visible difference
              on the Jio box at 1080p; they are there to try on other TVs.
  --fixed-bitrate
              Keep the video bitrate at --bitrate; normally it drops when Wi-Fi struggles and
              climbs back when it recovers.
  --hide-notifications
              Keep notification banners off the TV (mirror and extend).
  --no-audio  Send the picture only.
  --mute-mac  Mute the Mac's speakers while casting, so sound plays only on the TV.
  --audio-bitrate
              Opus bitrate in kbps (default 128).
  --audio-source
              tap (default): a Core Audio tap of everything the Mac plays (or, with --window, of
              that app). screen: ScreenCaptureKit's sound, which can miss some apps.
  --start     For play: where to start, as seconds, MM:SS or H:MM:SS.
  --audio-lang
              For play: the sound track whose language starts with LANG (such as eng or hin).
  --subtitles For play: show text subtitles, in LANG if given (default: the first track).
  --video     For play: copy (default) keeps the video untouched; h264 or hevc re-encode it on
              the Mac's hardware encoder, for files the TV can't decode as they are. Re-encoding
              is slower: the Mac encodes the whole film before it starts.
  --verbose   Print every control message exchanged with the TV.

Starting a cast replaces whatever app is open on the TV.
"""

struct Options {
    var command = ""
    var host: String?
    var name: String?
    var seconds: Double = 3
    var duration: Double?
    var width: Int?
    var height: Int?
    var fps = 30
    var bitrateMbps: Double = 8
    var delayMs = 200
    var display = 1
    var window: String?
    var extendWidth = 1280
    var extendHeight = 720
    var hiDPI = false
    var position = VirtualDisplay.Position.right
    var showsCursor = true
    var audio = true
    var muteMac = false
    var audioBitrateKbps = 128
    var audioSource = "tap"
    var keep = false
    var verbose = false
    var out: String?
    var file: String?
    var start: Double = 0
    var audioLanguage: String?
    var subtitles = false
    var subtitleLanguage: String?
    var video: String?
    var container = "mp4"
    var deviceId: String?
    var controlStdin = false
    var adaptive = true
    var maxQP: Int?
    var highProfile = false
    var hideNotifications = false
}

/// "90", "1:30" or "1:01:30" in seconds.
func parseTime(_ text: String) -> Double? {
    let parts = text.split(separator: ":").map { Double($0) }
    guard !parts.isEmpty, parts.count <= 3, parts.allSatisfy({ $0 != nil && $0! >= 0 }) else { return nil }
    return parts.reduce(0) { $0 * 60 + $1! }
}

func parseOptions() -> Options {
    var args = Array(CommandLine.arguments.dropFirst())
    var options = Options()
    guard let command = args.first, !command.hasPrefix("-") else {
        print(usage)
        exit(args.contains("--help") || args.contains("-h") ? 0 : 2)
    }
    options.command = command
    args.removeFirst()
    func value(_ flag: String) -> String {
        guard !args.isEmpty else {
            print("\(flag) needs a value.\n\n\(usage)")
            exit(2)
        }
        return args.removeFirst()
    }
    func number(_ flag: String) -> Double {
        let text = value(flag)
        guard let n = Double(text), n > 0 else {
            print("\(flag) needs a positive number, not \"\(text)\".")
            exit(2)
        }
        return n
    }
    while !args.isEmpty {
        let flag = args.removeFirst()
        switch flag {
        case "--host": options.host = value(flag)
        case "--name": options.name = value(flag)
        case "--device-id": options.deviceId = value(flag)
        case "--control-stdin": options.controlStdin = true
        case "--seconds": options.seconds = number(flag)
        case "--duration": options.duration = number(flag)
        case "--width": options.width = Int(number(flag))
        case "--height": options.height = Int(number(flag))
        case "--fps": options.fps = Int(number(flag))
        case "--max-qp": options.maxQP = Int(number(flag))
        case "--high-profile": options.highProfile = true
        case "--bitrate": options.bitrateMbps = number(flag)
        case "--delay": options.delayMs = Int(number(flag))
        case "--display": options.display = Int(number(flag))
        case "--window": options.window = value(flag)
        case "--size":
            let text = value(flag)
            let parts = text.lowercased().split(separator: "x").compactMap { Int($0) }
            guard parts.count == 2, parts[0] >= 640, parts[1] >= 360 else {
                print("--size needs WIDTHxHEIGHT, at least 640x360 (for example 1280x720).")
                exit(2)
            }
            options.extendWidth = parts[0]
            options.extendHeight = parts[1]
        case "--hidpi": options.hiDPI = true
        case "--position":
            let text = value(flag)
            guard let position = VirtualDisplay.Position(rawValue: text.lowercased()) else {
                print("--position is left, right, above or below.")
                exit(2)
            }
            options.position = position
        case "--no-cursor": options.showsCursor = false
        case "--no-audio": options.audio = false
        case "--mute-mac": options.muteMac = true
        case "--audio-bitrate": options.audioBitrateKbps = Int(number(flag))
        case "--audio-source":
            options.audioSource = value(flag)
            guard ["tap", "screen"].contains(options.audioSource) else {
                print("--audio-source is tap or screen.")
                exit(2)
            }
        case "--out": options.out = value(flag)
        case "--keep": options.keep = true
        case "--start":
            let text = value(flag)
            guard let seconds = parseTime(text) else {
                print("--start needs seconds, MM:SS or H:MM:SS, not \"\(text)\".")
                exit(2)
            }
            options.start = seconds
        case "--audio-lang": options.audioLanguage = value(flag).lowercased()
        case "--subtitles":
            options.subtitles = true
            if let next = args.first, !next.hasPrefix("-") { options.subtitleLanguage = args.removeFirst().lowercased() }
        case "--latency":
            let text = value(flag).lowercased()
            guard let delay = ["instant": 100, "balanced": 200, "smooth": 400][text] else {
                print("--latency is instant, balanced or smooth.")
                exit(2)
            }
            options.delayMs = delay
        case "--fixed-bitrate": options.adaptive = false
        case "--hide-notifications": options.hideNotifications = true
        case "--transcode": options.video = "h264"
        case "--container":
            options.container = value(flag).lowercased()
            guard HLSPackager.Container(rawValue: options.container) != nil else {
                print("--container is mp4 or hls.")
                exit(2)
            }
        case "--video":
            let text = value(flag).lowercased()
            guard HLSPackager.VideoMode(rawValue: text) != nil else {
                print("--video is copy, h264 or hevc.")
                exit(2)
            }
            options.video = text
        case "--verbose", "-v": options.verbose = true
        case "--help", "-h": print(usage); exit(0)
        default:
            if options.command == "play", options.file == nil, !flag.hasPrefix("-") {
                options.file = flag
                continue
            }
            print("Unknown option \(flag).\n\n\(usage)")
            exit(2)
        }
    }
    if (options.width == nil) != (options.height == nil) {
        print("Give --width and --height together.")
        exit(2)
    }
    return options
}

/// The TV to talk to: the --host address, or the first TV found (filtered by --name).
func chooseEndpoint(_ options: Options) async -> NWEndpoint? {
    if let host = options.host {
        log("Connecting to \(host):8009…")
        return .hostPort(host: NWEndpoint.Host(host), port: 8009)
    }
    log("Looking for TVs…")
    if let id = options.deviceId {
        let devices = await CastDiscovery.browse(for: 8, until: { $0.id == id }, log: log)
        guard let device = devices.first(where: { $0.id == id }) else {
            log("The TV with ID \(id) didn't answer. Check it is on and on the same Wi-Fi.")
            return nil
        }
        log("Connecting to \(device)…")
        return device.endpoint
    }
    let devices = await CastDiscovery.browse(for: options.seconds, log: log)
    let matching = options.name.map { text in
        devices.filter { $0.name.localizedCaseInsensitiveContains(text) || $0.model.localizedCaseInsensitiveContains(text) }
    } ?? devices
    guard let device = matching.first else {
        log(devices.isEmpty
            ? "No TVs found. Check the TV is on and on the same Wi-Fi, or use --host with its IP address."
            : "None of the TVs found matches \"\(options.name ?? "")\": \(devices.map(\.description))")
        return nil
    }
    if matching.count > 1 { log("Found \(matching.count) TVs; using the first. Pick another with --name.") }
    log("Connecting to \(device)…")
    return device.endpoint
}

/// Reads single key presses from the terminal (no Enter needed) on a background thread, and
/// puts the terminal back as it was when stopped.
final class KeyReader: @unchecked Sendable {
    enum Key { case space, left, right, up, down, quit, other }
    private var original = termios()
    private var active = false

    /// Nil when standard input isn't a terminal (for example when run from a script).
    init?(onKey: @escaping (Key) -> Void) {
        guard isatty(STDIN_FILENO) == 1, tcgetattr(STDIN_FILENO, &original) == 0 else { return nil }
        var raw = original
        raw.c_lflag &= ~tcflag_t(ICANON | ECHO)
        tcsetattr(STDIN_FILENO, TCSANOW, &raw)
        active = true
        Thread.detachNewThread {
            var escape: [UInt8] = []
            while true {
                var byte: UInt8 = 0
                guard read(STDIN_FILENO, &byte, 1) == 1 else { return }
                if !escape.isEmpty || byte == 27 {
                    escape.append(byte)
                    guard escape.count == 3 else { continue }
                    let key: Key = [65: .up, 66: .down, 67: .right, 68: .left][escape[2]] ?? .other
                    escape.removeAll()
                    onKey(key)
                    continue
                }
                switch byte {
                case 32: onKey(.space)
                case UInt8(ascii: "q"), UInt8(ascii: "Q"): onKey(.quit)
                default: onKey(.other)
                }
            }
        }
    }

    func restore() {
        guard active else { return }
        active = false
        tcsetattr(STDIN_FILENO, TCSANOW, &original)
    }
}

/// Reads commands, one per line, from standard input (for an app driving LocalCast).
func readCommands(_ handle: @escaping (String, [String]) -> Void) {
    Thread.detachNewThread {
        while let line = readLine() {
            let words = line.split(separator: " ").map(String.init)
            guard let command = words.first?.lowercased() else { continue }
            handle(command, Array(words.dropFirst()))
        }
    }
}

/// A string shared between threads; `swap` stores a new value and returns the old one.
final class StateBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = ""
    func swap(_ new: String) -> String {
        lock.lock()
        defer { lock.unlock() }
        let old = value
        value = new
        return old
    }
}

/// Resolves once, with the first reason given: time up, Ctrl-C, or the TV ending the session.
final class StopSignal: @unchecked Sendable {
    struct Reason {
        let text: String
        /// The TV already closed the receiver, so there's nothing to stop.
        let byTV: Bool
    }

    private let lock = NSLock()
    private var reason: Reason?
    private var continuation: CheckedContinuation<Reason, Never>?

    func fire(_ text: String, byTV: Bool = false) {
        lock.lock()
        guard reason == nil else { lock.unlock(); return }
        let fired = Reason(text: text, byTV: byTV)
        reason = fired
        let waiting = continuation
        continuation = nil
        lock.unlock()
        waiting?.resume(returning: fired)
    }

    func wait() async -> Reason {
        await withCheckedContinuation { continuation in
            lock.lock()
            if let reason {
                lock.unlock()
                continuation.resume(returning: reason)
            } else {
                self.continuation = continuation
                lock.unlock()
            }
        }
    }
}

// MARK: - Commands

func discover(_ options: Options) async -> Int32 {
    log("Looking for TVs for \(Int(options.seconds)) s…")
    let devices = await CastDiscovery.browse(for: options.seconds, log: log)
    if devices.isEmpty {
        log("No TVs found. Check the TV is on and on the same Wi-Fi, or use --host with its IP address.")
        return 1
    }
    for device in devices { log("Found \(device)  id=\(device.id)") }
    return 0
}

func status(_ options: Options) async -> Int32 {
    guard let endpoint = await chooseEndpoint(options) else { return 1 }
    let channel = CastChannel(endpoint: endpoint, verbose: options.verbose, log: log)
    do {
        try await channel.open()
        channel.connect(to: CastChannel.platformReceiver)
        let requestId = channel.nextRequestId()
        let reply = try await channel.request(
            namespace: CastNamespace.receiver, to: CastChannel.platformReceiver,
            ["type": "GET_STATUS", "requestId": requestId], timeout: 8, waitingFor: "the TV's status"
        ) { $0.namespace == CastNamespace.receiver && ($0.json?["requestId"] as? Int) == requestId }
        log(MirrorHandshake.describeStatus(reply.json))
        await channel.close()
        return 0
    } catch {
        log("Couldn't read the TV's status: \(error.localizedDescription)")
        await channel.close()
        return 1
    }
}

func handshake(_ options: Options) async -> Int32 {
    guard let endpoint = await chooseEndpoint(options) else { return 1 }
    let channel = CastChannel(endpoint: endpoint, verbose: options.verbose, log: log)
    var offer = MirrorOffer()
    offer.width = options.width ?? 1920
    offer.height = options.height ?? 1080
    offer.frameRate = options.fps

    do {
        try await channel.open()
        log("Connected over TLS to \(channel.remoteAddress ?? "the TV")")

        let session = MirrorHandshake(channel: channel, log: log)
        let info = try await session.start(offer: offer)
        let answer = info.answer
        let screen = answer.displayWidth.map { "\($0)×\(answer.displayHeight ?? 0)" } ?? "not reported"
        let accepted = answer.sendIndexes.map {
            $0 == offer.audio.index ? "audio (Opus)" : $0 == offer.video.index ? "video (H.264)" : "stream \($0)"
        }

        print("")
        log("Handshake succeeded.")
        log("  Receiver:          \(info.appName), session \(info.sessionId)")
        log("  Streams accepted:  \(accepted.isEmpty ? "none" : accepted.joined(separator: ", "))")
        log("  Send media to:     UDP port \(answer.udpPort), receiver SSRCs \(answer.receiverSSRCs)")
        log("  TV screen reports: \(screen)\(answer.displayFrameRate.map { " at \($0) fps" } ?? "")")
        log("  We offered:        \(offer.width)×\(offer.height) at \(offer.frameRate) fps")
        print("")

        if options.keep {
            log("Leaving the mirroring receiver open on the TV (--keep).")
        } else {
            log("Closing the mirroring receiver on the TV…")
            await session.stop(sessionId: info.sessionId)
        }
        await channel.close()
        log("Done.")
        return 0
    } catch {
        log("Handshake failed: \(error.localizedDescription)")
        await channel.close()
        return 1
    }
}

/// What a source gets once the TV has agreed to the streams.
struct Cast {
    let video: VideoPipeline
    let encoder: H264Encoder
    /// Nil when sound is off or the TV turned it down.
    let audio: AudioPipeline?
    let width: Int
    let height: Int
    let fps: Int
    let stop: StopSignal
}

/// Connects, launches mirroring, starts the encoders and senders, then runs the source until
/// time is up, Ctrl-C, or the TV ends the session. `startSource` returns how to stop it.
func runCast(_ options: Options, aspect: Double, pixelFormat: OSType, defaultDuration: Double?,
             startSource: (Cast) async throws -> () async -> Void) async -> Int32 {
    guard let endpoint = await chooseEndpoint(options) else { return 1 }
    let channel = CastChannel(endpoint: endpoint, verbose: options.verbose, log: log)
    let stop = StopSignal()
    let bitrate = Int(options.bitrateMbps * 1_000_000)

    var offer = MirrorOffer()
    offer.includeAudio = options.audio
    offer.audioBitrate = options.audioBitrateKbps * 1000
    offer.width = max(options.width ?? 1920, 1920)
    offer.height = max(options.height ?? 1080, 1080)
    offer.frameRate = options.fps
    offer.videoBitrate = bitrate
    offer.targetDelayMs = options.delayMs

    var transport: CastUdpTransport?
    var senders: [CastStreamSender] = []
    var encoder: H264Encoder?
    var videoPipeline: VideoPipeline?
    var stopSource: (() async -> Void)?
    var session: MirrorHandshake?
    var sessionId: String?
    var levelTimer: DispatchSourceTimer?
    var audioPipelineForTearDown: AudioPipeline?

    func tearDown(stopReceiver: Bool) async {
        levelTimer?.cancel()
        await stopSource?()
        audioPipelineForTearDown?.stop()
        videoPipeline?.stop()
        encoder?.invalidate()
        for sender in senders {
            log("Sent \(sender.summary())")
            sender.stop()
        }
        transport?.stop()
        if MacSpeakers.restoreAfterCast() { log("Mac speakers unmuted") }
        if stopReceiver, let session, let sessionId {
            log("Closing the mirroring receiver on the TV…")
            await session.stop(sessionId: sessionId)
        }
        await channel.close()
    }

    do {
        try await channel.open()
        log("Connected over TLS to \(channel.remoteAddress ?? "the TV")")
        let handshake = MirrorHandshake(channel: channel, log: log)
        session = handshake
        let info = try await handshake.start(offer: offer)
        sessionId = info.sessionId
        let answer = info.answer

        guard let host = channel.remoteHost else { throw CastError.unreachable("Couldn't tell the TV's IP address.") }
        func receiverSSRC(for index: Int) -> UInt32?? {
            guard let position = answer.sendIndexes.firstIndex(of: index) else { return nil }
            return .some(position < answer.receiverSSRCs.count ? answer.receiverSSRCs[position] : nil)
        }
        guard let videoSSRC = receiverSSRC(for: offer.video.index) else {
            throw CastError.refused("The TV didn't accept the video stream.")
        }
        let audioSSRC = options.audio ? receiverSSRC(for: offer.audio.index) : nil
        if options.audio && audioSSRC == nil { log("The TV turned down the sound; sending the picture only.") }

        let size: (width: Int, height: Int)
        if let width = options.width, let height = options.height {
            size = (width, height)
        } else {
            size = MirrorAnswer.fit(aspect: aspect, width: 1920, height: 1080)
        }
        if let w = answer.displayWidth, let h = answer.displayHeight {
            log("The TV reports a \(w)×\(h) screen; sending \(size.width)×\(size.height)")
        }

        channel.setObservers(onMessage: { message in
            if message.namespace == CastNamespace.connection, message.jsonType == "CLOSE",
               message.sourceId == info.transportId {
                stop.fire("Mirroring was closed on the TV.", byTV: true)
            } else if message.namespace == CastNamespace.receiver, message.jsonType == "RECEIVER_STATUS",
                      MirrorHandshake.application(CastAppID.mirroring, in: message.json) == nil {
                stop.fire("Mirroring was closed on the TV.", byTV: true)
            }
        }, onClose: { error in
            stop.fire("Lost the connection to the TV: \(error.localizedDescription)", byTV: true)
        })

        // One socket and one clock for both streams, so the TV can line up sound and picture.
        let udp = CastUdpTransport(host: host, port: UInt16(answer.udpPort), log: log)
        transport = udp
        let clock = MediaClock()
        let videoSender = CastStreamSender(label: "video", transport: udp, stream: offer.video,
                                           payloadType: UInt8(offer.videoPayloadType), receiverSSRC: videoSSRC,
                                           rtpTimebase: 90_000, isVideo: true, clock: clock,
                                           maxFramesInFlight: options.fps, log: log)
        senders.append(videoSender)
        var audioPipeline: AudioPipeline?
        if let audioSSRC {
            let audioSender = CastStreamSender(label: "audio", transport: udp, stream: offer.audio,
                                               payloadType: UInt8(offer.audioPayloadType), receiverSSRC: audioSSRC,
                                               rtpTimebase: UInt64(OpusEncoder.sampleRate), isVideo: false, clock: clock,
                                               maxFramesInFlight: 100, log: log)
            senders.append(audioSender)
            let pipeline = AudioPipeline(encoder: try OpusEncoder(bitrate: offer.audioBitrate), sender: audioSender, log: log)
            pipeline.start()
            audioPipeline = pipeline
            audioPipelineForTearDown = pipeline
        }
        try await udp.start()
        for sender in senders { sender.start() }

        let videoEncoder = try H264Encoder(width: size.width, height: size.height, fps: options.fps, bitrate: bitrate,
                                           pixelFormat: pixelFormat, maxQP: options.maxQP,
                                           highProfile: options.highProfile, log: log) { output in
            videoSender.send(encodedFrame: output.annexB, isKeyFrame: output.isKeyFrame, captureTime: output.captureTime)
        }
        encoder = videoEncoder
        if options.adaptive {
            var controller = AdaptiveBitrate(maximum: bitrate)
            let fps = options.fps
            videoSender.onHealth = { health in
                guard let change = controller.update(with: health, fps: fps) else { return }
                videoEncoder.setBitrate(change.bitrate)
                log(String(format: "quality: video bitrate now %.1f Mbps (%@)", Double(change.bitrate) / 1e6,
                           change.reason as NSString))
            }
        }
        let pipeline = VideoPipeline(encoder: videoEncoder, sender: videoSender)
        videoPipeline = pipeline
        pipeline.start()
        log(String(format: "Streaming %d×%d at up to %d fps, %.1f Mbps, delay %d ms, to %@:%d, low-latency encoder: %@",
                   size.width, size.height, options.fps, options.bitrateMbps, options.delayMs,
                   "\(host)" as NSString, answer.udpPort, videoEncoder.lowLatency ? "yes" : "no"))
        if audioPipeline != nil {
            log("Sound: Opus, \(options.audioBitrateKbps) kbps, 10 ms frames")

        }

        stopSource = try await startSource(Cast(video: pipeline, encoder: videoEncoder, audio: audioPipeline,
                                                width: size.width, height: size.height, fps: options.fps, stop: stop))

        if let audioPipeline {
            // Every 10 s, say how loud the captured sound was, so silence is easy to spot.
            let timer = DispatchSource.makeTimerSource(queue: .global())
            timer.schedule(deadline: .now() + 10, repeating: 10)
            timer.setEventHandler {
                let peak = audioPipeline.takePeak()
                if peak <= 0.0001 {
                    log("sound level: silent (is anything playing? If so, check that the app you ran this "
                        + "from may record system audio, under Privacy & Security › Screen & System Audio Recording)")
                } else {
                    log(String(format: "sound level: peak %.0f dBFS%@", 20 * log10(Double(peak)),
                               (peak > Limiter.ceiling ? " (turned down to stay below full scale)" : "") as NSString))
                }
            }
            timer.resume()
            levelTimer = timer
        }

        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
        interrupt.setEventHandler { stop.fire("Stopped (Ctrl-C).") }
        interrupt.resume()
        let terminate = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
        terminate.setEventHandler { stop.fire("Stopped (asked to quit).") }
        terminate.resume()
        if options.controlStdin {
            readCommands { command, _ in if command == "quit" { stop.fire("Stopped.") } }
        }
        if let duration = options.duration ?? defaultDuration {
            log("Casting for \(Int(duration)) s. Press Ctrl-C to stop sooner.")
            DispatchQueue.global().asyncAfter(deadline: .now() + duration) { stop.fire("Finished after \(Int(duration)) s.") }
        } else {
            log("Casting. Press Ctrl-C to stop.")
        }

        let reason = await stop.wait()
        log(reason.text)
        interrupt.cancel()
        terminate.cancel()
        await tearDown(stopReceiver: !reason.byTV)
        log("Done.")
        return 0
    } catch {
        log("Casting failed: \(error.localizedDescription)")
        await tearDown(stopReceiver: true)
        return 1
    }
}

/// Mutes the Mac's output device (used when sound comes from ScreenCaptureKit, which can't
/// mute by itself). The next LocalCast run undoes it if this one crashes.
func muteSpeakersForCast() {
    switch MacSpeakers.muteForCast() {
    case .muted: log("Mac speakers muted; sound plays only on the TV")
    case .alreadyMuted: log("Mac speakers were already muted")
    case .notMutable: log("This output device can't be muted")
    case .failed: log("Couldn't mute the Mac's speakers")
    }
}

/// Starts the Core Audio tap for `target` (the whole Mac, or a window's app). Returns nil, after
/// saying why, if it can't start, so the caller can fall back to ScreenCaptureKit's sound.
func startAudioTap(for target: ScreenSource.Target?, muteMac: Bool,
                   onAudio: @escaping ([Float], UInt64) -> Void) async -> SystemAudioTap? {
    let scope: SystemAudioTap.Scope
    if case .window(let window)? = target {
        scope = .processes([window.processID])
    } else {
        scope = .system
    }
    let tap = SystemAudioTap(scope: scope, muteMac: muteMac, onAudio: onAudio, log: log)
    do {
        try tap.start()
    } catch {
        log("\(error.localizedDescription) Using ScreenCaptureKit's sound instead.")
        return nil
    }
    // The tap delivers nothing while the Mac is quiet, so silence here isn't a failure; the
    // audio pipeline fills it in.
    log("Sound source: system audio tap\(muteMac ? "; Mac speakers silenced while casting" : "")")
    return tap
}

/// Whether screen recording is allowed. CGPreflightScreenCaptureAccess can say no to a helper
/// started by an app (LocalCast.app runs this command) even though the app is allowed, so a
/// "no" is checked by asking ScreenCaptureKit itself before giving up.
func checkScreenPermission() async -> Bool {
    if ScreenSource.hasPermission { return true }
    if let displays = try? await ScreenSource.displays(), !displays.isEmpty { return true }
    ScreenSource.requestPermission()
    log("macOS hasn't allowed screen recording yet. In System Settings › Privacy & Security › "
        + "Screen & System Audio Recording, turn on LocalCast (or the terminal you ran this from), "
        + "quit and reopen it, then try again.")
    return false
}

func chooseDisplay(_ options: Options) async -> ScreenSource.Display? {
    guard await checkScreenPermission() else { return nil }
    do {
        let displays = try await ScreenSource.displays()
        guard options.display <= displays.count else {
            log("There is no display \(options.display); this Mac has \(displays.count).")
            return nil
        }
        return displays[options.display - 1]
    } catch {
        log("Couldn't list the displays: \(error.localizedDescription)")
        return nil
    }
}

/// The window --window names: a window id, or the largest window whose app or title matches.
func chooseWindow(_ text: String) async -> ScreenSource.Window? {
    guard await checkScreenPermission() else { return nil }
    do {
        let windows = try await ScreenSource.windows()
        if let id = UInt32(text), let window = windows.first(where: { $0.id == id }) { return window }
        if let window = windows.first(where: {
            $0.appName.localizedCaseInsensitiveContains(text) || $0.title.localizedCaseInsensitiveContains(text)
        }) {
            return window
        }
        log("No window matches \"\(text)\". Run `localcast windows` to see them.")
        return nil
    } catch {
        log("Couldn't list the windows: \(error.localizedDescription)")
        return nil
    }
}

func listWindows(_ options: Options) async -> Int32 {
    guard await checkScreenPermission() else { return 1 }
    do {
        let windows = try await ScreenSource.windows()
        if windows.isEmpty { log("No windows to cast.") }
        for window in windows { print("  \(window)") }
        return 0
    } catch {
        log("Couldn't list the windows: \(error.localizedDescription)")
        return 1
    }
}

func mirror(_ options: Options) async -> Int32 {
    let target: ScreenSource.Target
    if let text = options.window {
        guard let window = await chooseWindow(text) else { return 1 }
        target = .window(window)
    } else {
        guard let display = await chooseDisplay(options) else { return 1 }
        target = .display(display)
    }
    log("Casting \(target)")
    return await runCast(options, aspect: target.aspect, pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                         defaultDuration: nil) { cast in
        var tap: SystemAudioTap?
        var screenAudio: (([Float], UInt64) -> Void)?
        if let audio = cast.audio {
            let submit: ([Float], UInt64) -> Void = { audio.submit($0, capturedAt: $1) }
            if options.audioSource == "tap" {
                tap = await startAudioTap(for: target, muteMac: options.muteMac, onAudio: submit)
            }
            if tap == nil {
                log("Sound source: ScreenCaptureKit")
                screenAudio = submit
                if options.muteMac { muteSpeakersForCast() }
            }
        }
        let source = ScreenSource(target: target, width: cast.width, height: cast.height, fps: cast.fps,
                                  showsCursor: options.showsCursor,
                                  hiddenApps: options.hideNotifications ? [ScreenSource.notificationCenter] : [],
                                  onFrame: { cast.video.submit($0, captureTime: $1) },
                                  onAudio: screenAudio,
                                  onStop: { cast.stop.fire("Capture stopped: \($0.localizedDescription)") },
                                  log: log)
        try await source.start()
        return {
            tap?.stop()
            await source.stop()
        }
    }
}

func extend(_ options: Options) async -> Int32 {
    guard await checkScreenPermission() else { return 1 }
    let width = options.extendWidth
    let height = options.extendHeight
    log("Making the TV a \(width)×\(height)\(options.hiDPI ? " Retina-style" : "") second screen")
    return await runCast(options, aspect: Double(width) / Double(height),
                         pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, defaultDuration: nil) { cast in
        let screen = try await VirtualDisplay.make(width: width, height: height, hiDPI: options.hiDPI, onTerminate: {
            cast.stop.fire("macOS removed the TV screen.")
        }, log: log)
        await MainActor.run { screen.place(options.position) }
        guard let display = await screen.waitUntilOnline() else {
            screen.remove()
            throw CastError.refused("macOS didn't bring the TV screen online.")
        }
        log("The TV is now a second screen, \(screen.placement). Drag windows there to show them on the TV.")

        var tap: SystemAudioTap?
        var screenAudio: (([Float], UInt64) -> Void)?
        if let audio = cast.audio {
            let submit: ([Float], UInt64) -> Void = { audio.submit($0, capturedAt: $1) }
            if options.audioSource == "tap" {
                tap = await startAudioTap(for: nil, muteMac: options.muteMac, onAudio: submit)
            }
            if tap == nil {
                log("Sound source: ScreenCaptureKit")
                screenAudio = submit
                if options.muteMac { muteSpeakersForCast() }
            }
        }
        let source = ScreenSource(target: .display(display), width: cast.width, height: cast.height, fps: cast.fps,
                                  showsCursor: options.showsCursor,
                                  hiddenApps: options.hideNotifications ? [ScreenSource.notificationCenter] : [],
                                  onFrame: { cast.video.submit($0, captureTime: $1) },
                                  onAudio: screenAudio,
                                  onStop: { cast.stop.fire("Capture stopped: \($0.localizedDescription)") },
                                  log: log)
        do {
            try await source.start()
        } catch {
            tap?.stop()
            screen.remove()
            throw error
        }
        return {
            tap?.stop()
            await source.stop()
            screen.remove()
            log("Removed the TV screen; macOS moves its windows back")
        }
    }
}

/// Diagnostic: creates the TV screen, says where macOS put it, and removes it. No TV needed.
func screenCheck(_ options: Options) async -> Int32 {
    let start = Date()
    do {
        let screen = try await VirtualDisplay.make(width: options.extendWidth, height: options.extendHeight,
                                                   hiDPI: options.hiDPI, log: log)
        await MainActor.run { screen.place(options.position) }
        let visible = await screen.waitUntilOnline(timeout: 6)
        if ProcessInfo.processInfo.environment["LOCALCAST_SC_AUDIO"] == "1" {
            // Does the system audio tap start while the second screen exists, and how fast?
            let tapStart = Date()
            let tap = SystemAudioTap(scope: .system, muteMac: false, onAudio: { _, _ in }, log: log)
            do {
                try tap.start()
                var firstBuffer: Double?
                while Date().timeIntervalSince(tapStart) < 6 {
                    if tap.deliveredBuffers > 0, firstBuffer == nil { firstBuffer = Date().timeIntervalSince(tapStart) }
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
                log(firstBuffer.map { String(format: "Tap: first sound buffer after %.2f s; %d buffers in 6 s", $0, tap.deliveredBuffers) }
                    ?? "Tap: no buffers in 6 s")
                tap.stop()
            } catch {
                log("Tap: \(error.localizedDescription)")
            }
        }
        log(String(format: "Online after %.1f s as display %u, %@; ScreenCaptureKit %@", Date().timeIntervalSince(start),
                   screen.displayID, screen.placement as NSString, (visible == nil ? "can't see it" : "sees it") as NSString))
        screen.remove()
        return visible == nil ? 1 : 0
    } catch {
        log(error.localizedDescription)
        return 1
    }
}

func testPattern(_ options: Options) async -> Int32 {
    await runCast(options, aspect: 16.0 / 9.0, pixelFormat: kCVPixelFormatType_32BGRA, defaultDuration: 60) { cast in
        let pattern = TestPattern(width: cast.width, height: cast.height)
        let caption = "\(cast.width)×\(cast.height) @ \(cast.fps) fps"
        let queue = DispatchQueue(label: "localcast.test-pattern", qos: .userInteractive)
        let firstTick = MediaClock.now()

        let video = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        var frame = 0
        video.schedule(deadline: .now(), repeating: .nanoseconds(1_000_000_000 / cast.fps), leeway: .milliseconds(1))
        video.setEventHandler {
            guard let buffer = cast.encoder.makePixelBuffer() else { return }
            let now = MediaClock.now()
            pattern.draw(into: buffer, frame: frame, elapsed: Double(now - firstTick) / 1e9, caption: caption)
            cast.video.submit(buffer, captureTime: now)
            frame += 1
        }
        video.resume()

        // The beep, generated 10 ms at a time on the same clock as the picture.
        let sound = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        if let audio = cast.audio {
            var nextSample: UInt64 = 0
            sound.schedule(deadline: .now(), repeating: .milliseconds(10), leeway: .milliseconds(1))
            sound.setEventHandler {
                let due = (MediaClock.now() - firstTick) * UInt64(OpusEncoder.sampleRate) / 1_000_000_000
                while nextSample + 480 <= due {
                    let time = firstTick + nextSample * 1_000_000_000 / UInt64(OpusEncoder.sampleRate)
                    audio.submit(TestTone.samples(from: nextSample, count: 480), capturedAt: time)
                    nextSample += 480
                }
            }
            sound.resume()
        }
        return {
            queue.sync {
                video.cancel()
                if cast.audio != nil { sound.cancel() }
            }
        }
    }
}

func audioCheck(_ options: Options) async -> Int32 {
    var target: ScreenSource.Target?
    if let text = options.window {
        guard let window = await chooseWindow(text) else { return 1 }
        target = .window(window)
    }
    let duration = options.duration ?? 5
    let lock = NSLock()
    var peak: Float = 0
    var buffers = 0
    var firstTime: UInt64?
    var samples = 0
    let onAudio: ([Float], UInt64) -> Void = { audio, time in
        lock.lock()
        buffers += 1
        samples += audio.count / 2
        if firstTime == nil { firstTime = time }
        for sample in audio where abs(sample) > peak { peak = abs(sample) }
        lock.unlock()
    }

    var tap: SystemAudioTap?
    var source: ScreenSource?
    if options.audioSource == "tap" {
        tap = await startAudioTap(for: target, muteMac: options.muteMac, onAudio: onAudio)
    }
    if tap == nil {
        log("Sound source: ScreenCaptureKit")
        guard await checkScreenPermission() else { return 1 }
        let captureTarget: ScreenSource.Target
        if let target {
            captureTarget = target
        } else {
            guard let display = await chooseDisplay(options) else { return 1 }
            captureTarget = .display(display)
        }
        if options.muteMac { muteSpeakersForCast() }
        let screen = ScreenSource(target: captureTarget, width: 320, height: 200, fps: 1, showsCursor: false,
                                  onFrame: { _, _ in }, onAudio: onAudio,
                                  onStop: { log("Capture stopped: \($0.localizedDescription)") }, log: log)
        do {
            try await screen.start()
        } catch {
            log("Couldn't start capturing: \(error.localizedDescription)")
            MacSpeakers.restoreAfterCast()
            return 1
        }
        source = screen
    }
    log("Capturing the Mac's sound for \(Int(duration)) s…")
    for second in 1...Int(duration) {
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        lock.lock()
        let level = peak
        peak = 0
        lock.unlock()
        log(String(format: "second %d: peak %@", second,
                   (level > 0.0001 ? String(format: "%.0f dBFS", 20 * log10(Double(level))) : "silent") as NSString))
    }
    tap?.stop()
    await source?.stop()
    if MacSpeakers.restoreAfterCast() { log("Mac speakers unmuted") }
    lock.lock()
    let lag = firstTime.map { Double(Int64(bitPattern: MediaClock.now() &- $0)) / 1e9 }
    lock.unlock()
    log(String(format: "%d buffers, %d samples (%.1f s of sound)%@", buffers, samples, Double(samples) / 48_000,
               (lag.map { String(format: "; first buffer stamped %.1f s ago", $0) } ?? "") as NSString))
    return 0
}

func play(_ options: Options) async -> Int32 {
    guard let path = options.file else {
        print("play needs a video file.\n\n\(usage)")
        return 2
    }
    let file = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
    guard FileManager.default.fileExists(atPath: file.path) else {
        log("No such file: \(file.path)")
        return 1
    }

    // 1. What's in the file, and which tracks to use.
    let packager: HLSPackager
    let probe: HLSPackager.Probe
    do {
        packager = try HLSPackager(log: log)
        probe = try packager.probe(file)
    } catch {
        log(error.localizedDescription)
        return 1
    }
    func describe(_ track: HLSPackager.StreamInfo) -> String {
        [track.language, track.codec, track.profile].compactMap { $0 }.joined(separator: " ")
    }
    guard let video = probe.video else {
        log("This file has no video.")
        return 1
    }
    log("\(file.lastPathComponent): \(MediaSession.Status.clock(probe.duration)), video \(describe(video))"
        + (probe.width.map { " \($0)×\(probe.height ?? 0)" } ?? ""))
    if !probe.audio.isEmpty { log("  Sound tracks: " + probe.audio.map(describe).joined(separator: "; ")) }
    if !probe.subtitles.isEmpty { log("  Subtitles: " + probe.subtitles.map(describe).joined(separator: "; ")) }

    let audio = options.audioLanguage.flatMap { lang in
        probe.audio.first { ($0.language ?? "").lowercased().hasPrefix(lang) }
    } ?? probe.audio.first
    if let lang = options.audioLanguage, audio?.language?.lowercased().hasPrefix(lang) != true {
        log("No sound track in \"\(lang)\"; using the first one.")
    }
    var subtitle: HLSPackager.StreamInfo?
    if options.subtitles {
        let textCodecs: Set<String> = ["subrip", "ass", "ssa", "webvtt", "mov_text", "text"]
        let text = probe.subtitles.filter { textCodecs.contains($0.codec) }
        subtitle = options.subtitleLanguage.flatMap { lang in
            text.first { ($0.language ?? "").lowercased().hasPrefix(lang) }
        } ?? text.first
        if subtitle == nil { log("No text subtitles in this file; playing without.") }
    }
    let container = HLSPackager.Container(rawValue: options.container) ?? .mp4
    var videoMode = options.video.flatMap(HLSPackager.VideoMode.init(rawValue:)) ?? .copy
    if videoMode == .copy && !["h264", "hevc"].contains(video.codec) {
        log("The TV can't decode \(video.codec) as it is; re-encoding to H.264 (slower).")
        videoMode = .h264
    }

    // 2. Repackage (or reuse the cache).
    let output: HLSPackager.Output
    do {
        let started = Date()
        var lastShown = -1
        let cached = FileManager.default.fileExists(
            atPath: packager.cacheFolder(for: file, audioIndex: audio?.index, video: videoMode, container: container)
                .appendingPathComponent(".complete").path)
        if !cached { log("Preparing the video for the TV (once per file)…") }
        output = try packager.package(file, probe: probe, audioIndex: audio?.index, subtitleIndex: subtitle?.index,
                                      video: videoMode, container: container) { fraction in
            let percent = Int(fraction * 100) / 10 * 10
            if percent > lastShown && percent < 100 {
                lastShown = percent
                log("  \(percent)%")
            }
        }
        log(cached ? "Using the copy prepared earlier." : String(format: "Prepared in %.0f s.", Date().timeIntervalSince(started)))
    } catch {
        log(error.localizedDescription)
        return 1
    }

    // 3. Open the TV's media player and hand it the playlist.
    guard let endpoint = await chooseEndpoint(options) else { return 1 }
    let channel = CastChannel(endpoint: endpoint, verbose: options.verbose, log: log)
    let session = MediaSession(channel: channel, log: log)
    var server: HTTPFileServer?
    let stop = StopSignal()
    let lastState = StateBox()
    func tearDown(closePlayer: Bool) async {
        if closePlayer {
            log("Closing the media player on the TV…")
            await session.stop()
        }
        server?.stop()
        await channel.close()
    }
    do {
        try await channel.open()
        guard let mac = channel.localIPv4 else {
            throw CastError.unreachable("Couldn't tell this Mac's IPv4 address on the TV's network.")
        }
        let web = try HTTPFileServer(root: output.folder, log: log)
        web.verbose = options.verbose
        server = web
        let port = try await web.start()
        guard let base = URL(string: "http://\(mac):\(port)/") else {
            throw CastError.unreachable("Couldn't make a web address for the TV from \(mac).")
        }
        try await session.launch()

        channel.setObservers(onMessage: { message in
            if let status = MediaSession.status(from: message) {
                // "Idle" without a reason just means the player is still loading.
                if status.playerState == "IDLE", let reason = status.idleReason {
                    stop.fire(reason == "FINISHED" ? "The video finished." : "Playback stopped: \(status)",
                              byTV: reason != "FINISHED")
                } else if options.verbose || lastState.swap(status.playerState) != status.playerState {
                    log("TV: \(status)")
                }
            } else if message.namespace == CastNamespace.connection, message.jsonType == "CLOSE",
                      message.sourceId == session.transportId {
                stop.fire("The media player was closed on the TV.", byTV: true)
            } else if message.namespace == CastNamespace.receiver, message.jsonType == "RECEIVER_STATUS",
                      MirrorHandshake.application(MediaSession.defaultMediaReceiver, in: message.json) == nil {
                stop.fire("The media player was closed on the TV.", byTV: true)
            }
        }, onClose: { error in
            stop.fire("Lost the connection to the TV: \(error.localizedDescription)", byTV: true)
        })

        let tracks = output.subtitles.map {
            [MediaSession.TextTrack(id: 1, url: base.appendingPathComponent($0), name: subtitle?.title ?? "Subtitles",
                                    language: subtitle?.language ?? "und")]
        } ?? []
        log("Asking the TV to play it from \(MediaSession.Status.clock(options.start))…")
        let first = try await session.load(base.appendingPathComponent(output.playlist), hls: output.container == .hls,
                                           title: file.deletingPathExtension().lastPathComponent,
                                           startTime: options.start, textTracks: tracks,
                                           activeTrack: tracks.isEmpty ? nil : 1)
        log("TV: \(first)")

        signal(SIGINT, SIG_IGN)
        let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
        interrupt.setEventHandler { stop.fire("Stopped (Ctrl-C).") }
        interrupt.resume()
        if let duration = options.duration {
            DispatchQueue.global().asyncAfter(deadline: .now() + duration) { stop.fire("Finished after \(Int(duration)) s.") }
        }

        // Keyboard: space pauses or resumes, arrows jump, q quits.
        let paused = StateBox()
        let keys = KeyReader { key in
            Task {
                switch key {
                case .quit:
                    stop.fire("Stopped (q).")
                case .space:
                    let pause = paused.swap("") != "paused"
                    if pause { _ = paused.swap("paused") }
                    if let status = try? await session.command(pause ? "PAUSE" : "PLAY") { log("TV: \(status)") }
                case .left, .right, .up, .down:
                    let step: Double = [.left: -10, .right: 10, .up: 60, .down: -60][key] ?? 0
                    guard let now = try? await session.status() else { return }
                    let target = max(0, now.currentTime + step)
                    if let status = try? await session.command("SEEK", extra: ["currentTime": target]) {
                        log("TV: \(status)")
                    }
                case .other:
                    break
                }
            }
        }
        if keys != nil { log("Keys: space pauses or resumes, ← → jump 10 s, ↑ ↓ jump 60 s, q quits.") }
        if options.controlStdin {
            readCommands { command, args in
                Task {
                    switch command {
                    case "quit": stop.fire("Stopped.")
                    case "pause", "play":
                        _ = paused.swap(command == "pause" ? "paused" : "")
                        if let status = try? await session.command(command.uppercased()) { log("TV: \(status)") }
                    case "toggle":
                        let pause = paused.swap("") != "paused"
                        if pause { _ = paused.swap("paused") }
                        if let status = try? await session.command(pause ? "PAUSE" : "PLAY") { log("TV: \(status)") }
                    case "seek":
                        guard let delta = args.first.flatMap(Double.init), let now = try? await session.status() else { return }
                        if let status = try? await session.command("SEEK", extra: ["currentTime": max(0, now.currentTime + delta)]) {
                            log("TV: \(status)")
                        }
                    default:
                        log("Unknown command: \(command)")
                    }
                }
            }
        }
        // Report progress every 10 s until something stops playback.
        let reporter = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                guard !Task.isCancelled else { break }
                if let status = try? await session.status() {
                    let traffic = web.traffic
                    log("TV: \(status); served \(traffic.requests) requests, \(traffic.bytes / 1_048_576) MB")
                }
            }
        }
        let reason = await stop.wait()
        keys?.restore()
        reporter.cancel()
        interrupt.cancel()
        log(reason.text)
        await tearDown(closePlayer: !reason.byTV)
        log("Done.")
        return 0
    } catch {
        log("Playing failed: \(error.localizedDescription)")
        await tearDown(closePlayer: true)
        return 1
    }
}

func patternFile(_ options: Options) async -> Int32 {
    guard let path = options.out else {
        print("pattern-file needs --out FILE.")
        return 2
    }
    let width = options.width ?? 1280
    let height = options.height ?? 720
    let frames = Int((options.duration ?? 4) * Double(options.fps))
    let lock = NSLock()
    var output = Data()
    var keyFrames = 0
    var written = 0
    do {
        let encoder = try H264Encoder(width: width, height: height, fps: options.fps,
                                      bitrate: Int(options.bitrateMbps * 1_000_000), log: log) { frame in
            lock.lock()
            output.append(frame.annexB)
            written += 1
            if frame.isKeyFrame { keyFrames += 1 }
            lock.unlock()
        }
        let pattern = TestPattern(width: width, height: height)
        let step = UInt64(1_000_000_000 / options.fps)
        let start = MediaClock.now()
        for index in 0..<frames {
            guard let buffer = encoder.makePixelBuffer() else { throw CastError.refused("No pixel buffer.") }
            pattern.draw(into: buffer, frame: index, elapsed: Double(index) / Double(options.fps),
                         caption: "\(width)×\(height) @ \(options.fps) fps")
            encoder.encode(buffer, captureTime: start + UInt64(index) * step, forceKeyFrame: index == frames / 2)
        }
        encoder.invalidate()
        try output.write(to: URL(fileURLWithPath: path))
        log("Wrote \(written) frames (\(keyFrames) key frames, \(output.count / 1024) KB) to \(path); "
            + "low-latency encoder: \(encoder.lowLatency ? "yes" : "no")")
        return 0
    } catch {
        log("pattern-file failed: \(error.localizedDescription)")
        return 1
    }
}

let options = parseOptions()
if MacSpeakers.restoreAfterCast() {
    log("Unmuted the Mac's speakers, which an earlier LocalCast run left muted.")
}
switch options.command {
case "discover": exit(await discover(options))
case "status": exit(await status(options))
case "windows": exit(await listWindows(options))
case "mirror": exit(await mirror(options))
case "extend": exit(await extend(options))
case "play": exit(await play(options))
case "screen-check": exit(await screenCheck(options))
case "test-pattern": exit(await testPattern(options))
case "handshake": exit(await handshake(options))
case "pattern-file": exit(await patternFile(options))
case "audio-check": exit(await audioCheck(options))
default:
    print("Unknown command \(options.command).\n\n\(usage)")
    exit(2)
}
