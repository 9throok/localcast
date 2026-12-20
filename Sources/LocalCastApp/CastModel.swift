import AppKit
import Foundation
import LocalCastCore
import SwiftUI

/// The app's state, and the `localcast` command that does the casting. The command lives
/// next to the app's own executable and is driven through standard input; its output is
/// shown in the menu.
@MainActor
final class CastModel: ObservableObject {
    enum Mode: String, CaseIterable, Identifiable {
        case mirror = "Mirror"
        case window = "Window"
        case extend = "2nd screen"
        case file = "Video file"
        var id: String { rawValue }
    }

    struct Device: Identifiable, Hashable {
        let id: String
        let name: String
        let model: String
    }

    struct WindowChoice: Identifiable, Hashable {
        let id: UInt32
        let title: String
    }

    static let manualDevice = "manual"

    // Choices, remembered between launches.
    @AppStorage("deviceID") var deviceID = ""
    @AppStorage("manualIP") var manualIP = ""
    @AppStorage("mode") var modeName = Mode.mirror.rawValue
    @AppStorage("sound") var sound = true
    @AppStorage("muteMac") var muteMac = true
    @AppStorage("hideNotifications") var hideNotifications = false
    @AppStorage("latency") var latency = "balanced"
    @AppStorage("bitrate") var bitrate = 8.0
    @AppStorage("extendSize") var extendSize = "1280x720"
    @AppStorage("extendPosition") var extendPosition = "right"
    @AppStorage("audioLanguage") var audioLanguage = "eng"
    @AppStorage("subtitles") var subtitles = false

    @Published var devices: [Device] = []
    @Published var searching = false
    @Published var windows: [WindowChoice] = []
    @Published var windowID: UInt32 = 0
    @Published var file: URL?
    @Published var startTime = ""

    enum Phase { case idle, starting, casting, stopping }

    struct LiveStats: Equatable {
        var fps = ""
        var mbps = ""
        var rtt = ""
    }

    struct Playback: Equatable {
        var state = ""
        var current: Double = 0
        var duration: Double?
    }

    @Published private(set) var phase = Phase.idle
    @Published private(set) var castingMode: Mode?
    @Published private(set) var startedAt: Date?
    @Published private(set) var paused = false
    @Published private(set) var status = "Ready"
    @Published private(set) var problem: String?
    @Published private(set) var live: LiveStats?
    @Published private(set) var playback: Playback?
    @Published private(set) var soundLevel: String?
    @Published private(set) var log: [String] = []

    var isCasting: Bool { phase != .idle }

    /// The chosen TV's name, for the header.
    var tvName: String {
        if deviceID == Self.manualDevice { return manualIP.isEmpty ? "TV by IP address" : manualIP }
        return devices.first { $0.id == deviceID }?.name ?? (searching ? "Looking for TVs…" : "No TV found")
    }

    private var process: Process?
    private var input: FileHandle?
    private var partialLine = ""

    /// Everything the casting command prints also goes to ~/Library/Logs/LocalCast.log.
    private let logFile: FileHandle? = {
        let url = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs/LocalCast.log")
        if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
        let handle = try? FileHandle(forWritingTo: url)
        _ = try? handle?.seekToEnd()
        return handle
    }()

    private func writeLog(_ line: String) {
        let stamp = Date().formatted(.dateTime.hour().minute().second())
        try? logFile?.write(contentsOf: Data("[\(stamp)] \(line)\n".utf8))
    }

    var mode: Mode {
        get { Mode(rawValue: modeName) ?? .mirror }
        set { modeName = newValue.rawValue }
    }

    /// Puts the model into a sample state, for `--snapshot` pictures of the menu.
    func showSample(_ sample: String) {
        devices = [Device(id: "jio", name: "JioSTB", model: "JMSD200A")]
        deviceID = "jio"
        problem = nil
        switch sample {
        case "live":
            mode = .extend
            phase = .casting
            castingMode = .extend
            startedAt = Date().addingTimeInterval(-134)
            live = LiveStats(fps: "24 fps", mbps: "2.4 Mbps", rtt: "6.2 ms")
            soundLevel = "-12 dBFS"
        case "file":
            mode = .file
            file = URL(fileURLWithPath: "/Users/me/Movies/Holiday.mp4")
            phase = .casting
            castingMode = .file
            startedAt = Date().addingTimeInterval(-61)
            playback = Playback(state: "PLAYING", current: 1869, duration: 5911)
        case "problem":
            mode = .mirror
            problem = "The TV didn't answer. Check it is switched on and on the same Wi-Fi."
        default:
            mode = .mirror
        }
    }

    // MARK: Finding things

    func findTVs() async {
        searching = true
        let found = await CastDiscovery.browse(for: 3)
        devices = found.map { Device(id: $0.id, name: $0.name, model: $0.model) }
        if deviceID.isEmpty || (deviceID != Self.manualDevice && !devices.contains { $0.id == deviceID }) {
            deviceID = devices.first?.id ?? Self.manualDevice
        }
        searching = false
    }

    func findWindows() async {
        guard ScreenSource.hasPermission else {
            ScreenSource.requestPermission()
            problem = "Allow LocalCast under Privacy & Security › Screen & System Audio Recording, then reopen it."
            return
        }
        let found = (try? await ScreenSource.windows()) ?? []
        windows = found.map { WindowChoice(id: $0.id, title: "\($0.appName)\($0.title.isEmpty ? "" : " – \($0.title)")") }
        if !windows.contains(where: { $0.id == windowID }) { windowID = windows.first?.id ?? 0 }
    }

    func chooseFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.movie, .video, .audiovisualContent]
        panel.allowsOtherFileTypes = true
        panel.canChooseDirectories = false
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK { file = panel.url }
    }

    // MARK: Casting

    var canStart: Bool {
        guard phase == .idle else { return false }
        if deviceID == Self.manualDevice && manualIP.trimmingCharacters(in: .whitespaces).isEmpty { return false }
        if deviceID.isEmpty { return false }
        switch mode {
        case .window: return windowID != 0
        case .file: return file != nil
        default: return true
        }
    }

    func start() {
        guard canStart else { return }
        let folder = Bundle.main.executableURL!.deletingLastPathComponent()
        // Inside the app it is localcast-cli; when run from .build, the plain localcast next to it.
        let tool = [folder.appendingPathComponent("localcast-cli"), folder.appendingPathComponent("localcast")]
            .first { FileManager.default.isExecutableFile(atPath: $0.path) && $0.lastPathComponent != Bundle.main.executableURL!.lastPathComponent }
            ?? folder.appendingPathComponent("localcast-cli")
        guard FileManager.default.isExecutableFile(atPath: tool.path) else {
            problem = "The localcast command is missing from the app."
            return
        }
        let process = Process()
        process.executableURL = tool
        process.arguments = arguments()
        let output = Pipe()
        let inputPipe = Pipe()
        process.standardOutput = output
        process.standardError = output
        process.standardInput = inputPipe
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let text = String(decoding: handle.availableData, as: UTF8.self)
            Task { @MainActor in self?.receive(text) }
        }
        process.terminationHandler = { [weak self] _ in
            Task { @MainActor in self?.finished() }
        }
        log.removeAll()
        live = nil
        playback = nil
        soundLevel = nil
        problem = nil
        paused = false
        status = "Connecting to \(tvName)…"
        do {
            try process.run()
        } catch {
            problem = "Couldn't start: \(error.localizedDescription)"
            return
        }
        self.process = process
        writeLog("== Starting: localcast \(process.arguments?.joined(separator: " ") ?? "")")
        input = inputPipe.fileHandleForWriting
        phase = .starting
        startedAt = nil
        castingMode = mode
    }

    func stop() {
        guard let process, process.isRunning else { return }
        phase = .stopping
        status = "Stopping…"
        send("quit")
        // If it doesn't stop by itself, interrupt it as Ctrl-C would.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            if process.isRunning { process.interrupt() }
        }
    }

    /// Stops casting and waits (briefly) for the TV to be told, before the app quits.
    func stopAndWait() {
        guard let process, process.isRunning else { return }
        send("quit")
        let deadline = Date().addingTimeInterval(4)
        while process.isRunning && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
        if process.isRunning { process.interrupt() }
    }

    func togglePause() {
        send("toggle")
        paused.toggle()
    }

    func seek(_ seconds: Int) { send("seek \(seconds)") }

    private func send(_ command: String) {
        writeLog("== Command: \(command)")
        try? input?.write(contentsOf: Data((command + "\n").utf8))
    }

    private func arguments() -> [String] {
        var args: [String]
        switch mode {
        case .mirror: args = ["mirror"]
        case .window: args = ["mirror", "--window", String(windowID)]
        case .extend: args = ["extend", "--size", extendSize, "--position", extendPosition]
        case .file:
            args = ["play", file?.path ?? "", "--audio-lang", audioLanguage]
            if let seconds = parseStart(startTime), seconds > 0 { args += ["--start", String(Int(seconds))] }
            if subtitles { args.append("--subtitles") }
        }
        if deviceID == Self.manualDevice {
            args += ["--host", manualIP.trimmingCharacters(in: .whitespaces)]
        } else {
            args += ["--device-id", deviceID]
        }
        args.append("--control-stdin")
        if mode != .file {
            args += sound ? (muteMac ? ["--mute-mac"] : []) : ["--no-audio"]
            args += ["--latency", latency, "--bitrate", String(format: "%.0f", bitrate)]
            if hideNotifications && mode != .window { args.append("--hide-notifications") }
        }
        return args
    }

    private func parseStart(_ text: String) -> Double? {
        let parts = text.split(separator: ":").map { Double($0) }
        guard !parts.isEmpty, parts.allSatisfy({ $0 != nil }) else { return nil }
        return parts.reduce(0) { $0 * 60 + $1! }
    }

    private func receive(_ text: String) {
        partialLine += text
        var lines = partialLine.components(separatedBy: "\n")
        partialLine = lines.removeLast()
        for raw in lines where !raw.isEmpty {
            // Drop the "[  12.34s] " time stamp.
            let line = raw.hasPrefix("[") ? String(raw.drop(while: { $0 != "]" }).dropFirst(2)) : raw
            log.append(line)
            writeLog(line)
            interpret(line)
        }
        if log.count > 300 { log.removeFirst(log.count - 300) }
    }

    /// Turns the command's output into what the menu shows.
    private func interpret(_ line: String) {
        if line.hasPrefix("video:") {
            let fields = line.dropFirst(6).split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            var stats = LiveStats()
            for field in fields {
                if field.hasSuffix("fps") { stats.fps = field }
                else if field.hasSuffix("Mbps") { stats.mbps = field }
                else if field.hasPrefix("rtt ") { stats.rtt = String(field.dropFirst(4)) }
            }
            live = stats
            return
        }
        if line.hasPrefix("audio:") { return }
        if line.hasPrefix("sound level:") {
            soundLevel = line.contains("silent") ? "silent" : line.components(separatedBy: "peak ").last?
                .components(separatedBy: " (").first
            return
        }
        if line.hasPrefix("TV: ") { playback = Self.parsePlayback(line) ?? playback }

        // Casting has properly begun.
        if phase == .starting && (line.hasPrefix("Casting") || line.contains("is now a second screen")
                                   || line.hasPrefix("TV: Playing")) {
            phase = .casting
            startedAt = Date()
        }
        let failures = ["failed", "Couldn't", "couldn't", "hasn't allowed", "refused", "didn't answer", "No TVs", "wouldn't"]
        if failures.contains(where: line.contains) { problem = line }
        if !line.hasPrefix("ANSWER") && !line.hasPrefix("TV capabilities") && !line.hasPrefix("Sent ") {
            status = line
        }
    }

    /// "TV: Playing at 30:09 of 1:38:31"
    static func parsePlayback(_ line: String) -> Playback? {
        let text = line.dropFirst(4)
        guard let atRange = text.range(of: " at ") else { return nil }
        let state = String(text[..<atRange.lowerBound])
        let rest = text[atRange.upperBound...].components(separatedBy: " of ")
        func seconds(_ clock: String) -> Double? {
            let parts = clock.trimmingCharacters(in: .whitespaces).components(separatedBy: " ")[0]
                .split(separator: ":").compactMap { Double($0) }
            return parts.isEmpty ? nil : parts.reduce(0) { $0 * 60 + $1 }
        }
        guard let current = rest.first.flatMap(seconds) else { return nil }
        return Playback(state: state, current: current, duration: rest.count > 1 ? seconds(rest[1]) : nil)
    }

    private func finished() {
        if !partialLine.isEmpty { receive("\n") }
        let code = process?.terminationStatus ?? -1
        writeLog("== Stopped (exit \(code))")
        if code == 0 { status = "Ready" } else if problem == nil { problem = status }
        phase = .idle
        castingMode = nil
        startedAt = nil
        process = nil
        input = nil
        live = nil
        playback = nil
        soundLevel = nil
    }
}
