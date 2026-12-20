import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit

/// Captures one display with ScreenCaptureKit, scaled on the GPU to the size the TV gets,
/// as NV12 (the encoder's native input), and optionally the Mac's sound as 48 kHz stereo.
/// ScreenCaptureKit only delivers a frame when something on screen changes.
public final class ScreenSource: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    public struct Display: CustomStringConvertible {
        public let id: CGDirectDisplayID
        /// Size in points.
        public let width: Int
        public let height: Int
        public let isMain: Bool
        let screen: SCDisplay

        public var aspect: Double { Double(width) / Double(height) }
        public var description: String { "\(isMain ? "main display" : "display \(id)") (\(width)×\(height) points)" }
    }

    /// One app window that can be cast on its own.
    public struct Window: CustomStringConvertible {
        public let id: CGWindowID
        public let appName: String
        public let processID: pid_t
        public let title: String
        /// Size in points.
        public let width: Int
        public let height: Int
        let window: SCWindow

        public var aspect: Double { Double(width) / Double(height) }
        public var description: String {
            "\(appName)\(title.isEmpty ? "" : " – \(title)") (\(width)×\(height), id \(id))"
        }
    }

    /// What to capture: a whole display, or one window (with only its app's sound).
    public enum Target: CustomStringConvertible {
        case display(Display)
        case window(Window)

        public var aspect: Double {
            switch self {
            case .display(let display): return display.aspect
            case .window(let window): return window.aspect
            }
        }

        public var description: String {
            switch self {
            case .display(let display): return "the \(display)"
            case .window(let window): return "the window \(window)"
            }
        }
    }

    /// Normal app windows on screen, largest first. Menu-bar items, the Dock and tiny
    /// helper windows are left out.
    public static func windows() async throws -> [Window] {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        let ownPID = ProcessInfo.processInfo.processIdentifier
        return content.windows
            .filter { window in
                window.windowLayer == 0 && window.frame.width >= 200 && window.frame.height >= 150
                    && window.owningApplication != nil && window.owningApplication?.processID != ownPID
            }
            .map { window in
                Window(id: window.windowID, appName: window.owningApplication?.applicationName ?? "?",
                       processID: window.owningApplication?.processID ?? 0,
                       title: window.title ?? "", width: Int(window.frame.width), height: Int(window.frame.height),
                       window: window)
            }
            .sorted { $0.width * $0.height > $1.width * $1.height }
    }

    /// Whether this process (or the terminal that started it) may record the screen.
    public static var hasPermission: Bool { CGPreflightScreenCaptureAccess() }

    /// Asks macOS to show the Screen Recording prompt. Returns the current state.
    @discardableResult
    public static func requestPermission() -> Bool { CGRequestScreenCaptureAccess() }

    /// The connected displays, main display first.
    public static func displays() async throws -> [Display] {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let main = CGMainDisplayID()
        return content.displays
            .map { Display(id: $0.displayID, width: $0.width, height: $0.height, isMain: $0.displayID == main, screen: $0) }
            .sorted { $0.isMain && !$1.isMain }
    }

    private var filter: SCContentFilter
    private let configuration: SCStreamConfiguration
    private let target: Target
    private let hiddenApps: [String]
    private let queue = DispatchQueue(label: "localcast.screen-capture", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "localcast.audio-capture", qos: .userInteractive)
    private let onFrame: (CVPixelBuffer, UInt64) -> Void
    private let onAudio: (([Float], UInt64) -> Void)?
    private let onStop: (Error) -> Void
    private let log: (String) -> Void
    private var stream: SCStream?
    private var audioFormatLogged = false

    /// - Parameters:
    ///   - onFrame: each new picture, with its capture time in `MediaClock` nanoseconds.
    ///   - onAudio: when given, the Mac's sound as interleaved 48 kHz stereo, with the capture
    ///     time of the first sample. LocalCast's own sound is left out.
    public convenience init(display: Display, width: Int, height: Int, fps: Int, showsCursor: Bool,
                            onFrame: @escaping (CVPixelBuffer, UInt64) -> Void,
                            onAudio: (([Float], UInt64) -> Void)? = nil,
                            onStop: @escaping (Error) -> Void, log: @escaping (String) -> Void = { _ in }) {
        self.init(target: .display(display), width: width, height: height, fps: fps, showsCursor: showsCursor,
                  onFrame: onFrame, onAudio: onAudio, onStop: onStop, log: log)
    }

    /// A window keeps its shape on the TV (with black bars as needed) and is followed if it
    /// moves or is covered; if it is resized, the picture is rescaled to fit.
    /// Notification banners and alerts belong to this app.
    public static let notificationCenter = "com.apple.notificationcenterui"

    /// - Parameter hiddenApps: bundle IDs of apps whose windows never reach the TV (for a display).
    public init(target: Target, width: Int, height: Int, fps: Int, showsCursor: Bool, hiddenApps: [String] = [],
                onFrame: @escaping (CVPixelBuffer, UInt64) -> Void, onAudio: (([Float], UInt64) -> Void)? = nil,
                onStop: @escaping (Error) -> Void, log: @escaping (String) -> Void = { _ in }) {
        self.target = target
        self.hiddenApps = hiddenApps
        switch target {
        case .display(let display):
            filter = SCContentFilter(display: display.screen, excludingApplications: [], exceptingWindows: [])
        case .window(let window):
            filter = SCContentFilter(desktopIndependentWindow: window.window)
        }
        let configuration = SCStreamConfiguration()
        configuration.width = width
        configuration.height = height
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        configuration.colorSpaceName = CGColorSpace.itur_709
        configuration.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        configuration.scalesToFit = true
        configuration.preservesAspectRatio = true
        configuration.showsCursor = showsCursor
        configuration.queueDepth = 6
        configuration.capturesAudio = onAudio != nil
        configuration.sampleRate = OpusEncoder.sampleRate
        configuration.channelCount = OpusEncoder.channels
        configuration.excludesCurrentProcessAudio = true
        self.configuration = configuration
        self.onFrame = onFrame
        self.onAudio = onAudio
        self.onStop = onStop
        self.log = log
    }

    public func start() async throws {
        if case .display(let display) = target, !hiddenApps.isEmpty {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            let hidden = content.applications.filter { hiddenApps.contains($0.bundleIdentifier) }
            filter = SCContentFilter(display: display.screen, excludingApplications: hidden, exceptingWindows: [])
        }
        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        if onAudio != nil { try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue) }
        try await stream.startCapture()
        self.stream = stream
    }

    public func stop() async {
        guard let stream else { return }
        self.stream = nil
        try? await stream.stopCapture()
    }

    public func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard sampleBuffer.isValid else { return }
        if type == .audio {
            handleAudio(sampleBuffer)
            return
        }
        guard type == .screen,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let rawStatus = attachments.first?[.status] as? Int,
              SCFrameStatus(rawValue: rawStatus) == .complete,
              let buffer = CMSampleBufferGetImageBuffer(sampleBuffer)
        else { return } // idle, blank or suspended frames carry no new picture
        onFrame(buffer, AudioCapture.captureTime(of: sampleBuffer) ?? MediaClock.now())
    }

    private func handleAudio(_ sampleBuffer: CMSampleBuffer) {
        guard let onAudio, let audio = AudioCapture.interleavedStereo(from: sampleBuffer) else {
            if !audioFormatLogged {
                audioFormatLogged = true
                log("The captured sound is in a format LocalCast can't read yet; sending none.")
            }
            return
        }
        guard Int(audio.sampleRate) == OpusEncoder.sampleRate else {
            if !audioFormatLogged {
                audioFormatLogged = true
                log("The captured sound is at \(Int(audio.sampleRate)) Hz, not 48 kHz; sending none.")
            }
            return
        }
        onAudio(audio.samples, AudioCapture.captureTime(of: sampleBuffer) ?? MediaClock.now())
    }

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        onStop(error)
    }
}

/// Feeds frames from any source to the encoder and sender, and keeps the stream alive when
/// the source goes quiet: it re-sends the last picture every `refreshInterval`, and at once
/// when the TV asks for a key frame.
public final class VideoPipeline: @unchecked Sendable {
    private let encoder: H264Encoder
    private let sender: CastStreamSender
    private let queue = DispatchQueue(label: "localcast.video-pipeline", qos: .userInteractive)
    private let refreshInterval: UInt64
    private var lastBuffer: CVPixelBuffer?
    private var lastEncode: UInt64 = 0
    private var timer: DispatchSourceTimer?

    public init(encoder: H264Encoder, sender: CastStreamSender, refreshInterval: TimeInterval = 1) {
        self.encoder = encoder
        self.sender = sender
        self.refreshInterval = UInt64(refreshInterval * 1e9)
    }

    public func start() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(100))
        timer.setEventHandler { [weak self] in self?.refresh() }
        timer.resume()
        queue.async { self.timer = timer }
    }

    public func stop() {
        queue.sync {
            timer?.cancel()
            timer = nil
            lastBuffer = nil
        }
    }

    /// Hands over a new picture captured at `captureTime` (default: now). Skipped, but
    /// remembered, if the TV is too far behind.
    public func submit(_ buffer: CVPixelBuffer, captureTime: UInt64? = nil) {
        queue.async {
            self.lastBuffer = buffer
            self.encode(buffer, captureTime: captureTime ?? MediaClock.now())
        }
    }

    private func refresh() {
        guard let lastBuffer else { return }
        let now = MediaClock.now()
        if sender.wantsKeyFrame || now &- lastEncode >= refreshInterval {
            encode(lastBuffer, captureTime: now)
        }
    }

    private func encode(_ buffer: CVPixelBuffer, captureTime: UInt64) {
        guard sender.canAcceptFrame() else { return }
        // Frame times must only go forward; a repeated frame may have been stamped "now"
        // just after the next captured frame was taken.
        let time = max(captureTime, lastEncode + 1_000_000)
        encoder.encode(buffer, captureTime: time, forceKeyFrame: sender.takeKeyFrameRequest())
        lastEncode = time
    }
}
