import CryptoKit
import Foundation

/// Repackages a video file as HLS with fMP4 segments, which the Cast media player plays:
/// the video is copied untouched (H.264 or HEVC), the chosen sound track becomes stereo AAC,
/// and text subtitles become WebVTT. Uses the Homebrew `ffmpeg`. Results are cached, so the
/// same file plays straight away next time.
public final class HLSPackager {
    public struct StreamInfo {
        public let index: Int          // ffmpeg's index among streams of its kind
        public let codec: String
        public let language: String?
        public let title: String?
        public let profile: String?
    }

    public struct Probe {
        public let duration: Double
        public let video: StreamInfo?
        public let audio: [StreamInfo]
        public let subtitles: [StreamInfo]
        public let width: Int?
        public let height: Int?
    }

    public struct Output {
        public let folder: URL
        public let container: Container
        public let playlist: String     // file name inside `folder`: the .m3u8 or the .mp4
        public let subtitles: String?   // file name inside `folder`
    }

    public static let cacheRoot = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("LocalCast/videos", isDirectory: true)

    private let log: (String) -> Void
    public let ffmpeg: String
    public let ffprobe: String

    public init(log: @escaping (String) -> Void) throws {
        self.log = log
        guard let ffmpeg = Self.find("ffmpeg"), let ffprobe = Self.find("ffprobe") else {
            throw CastError.refused("Playing video files needs ffmpeg. Install it with: brew install ffmpeg")
        }
        self.ffmpeg = ffmpeg
        self.ffprobe = ffprobe
    }

    static func find(_ tool: String) -> String? {
        let paths = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
            + ["/opt/homebrew/bin", "/usr/local/bin"]
        return paths.map { "\($0)/\(tool)" }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    // MARK: Probing

    public func probe(_ file: URL) throws -> Probe {
        let output = try run(ffprobe, ["-v", "error", "-show_entries",
                                       "format=duration:stream=index,codec_type,codec_name,profile,width,height:stream_tags=language,title",
                                       "-of", "json", file.path])
        guard let json = try JSONSerialization.jsonObject(with: output) as? [String: Any] else {
            throw CastError.malformed("ffprobe's output")
        }
        let streams = json["streams"] as? [[String: Any]] ?? []
        func infos(_ type: String) -> [StreamInfo] {
            streams.filter { $0["codec_type"] as? String == type }.enumerated().map { position, stream in
                let tags = stream["tags"] as? [String: Any]
                return StreamInfo(index: position, codec: stream["codec_name"] as? String ?? "?",
                                  language: tags?["language"] as? String, title: tags?["title"] as? String,
                                  profile: stream["profile"] as? String)
            }
        }
        let videoStream = streams.first { $0["codec_type"] as? String == "video" }
        let duration = Double((json["format"] as? [String: Any])?["duration"] as? String ?? "") ?? 0
        return Probe(duration: duration, video: infos("video").first, audio: infos("audio"), subtitles: infos("subtitle"),
                     width: videoStream?["width"] as? Int, height: videoStream?["height"] as? Int)
    }

    // MARK: Packaging

    /// What to do with the video.
    public enum VideoMode: String {
        /// Copy it untouched (H.264 or HEVC as the file has it).
        case copy
        /// Re-encode to H.264 High on the Mac's hardware encoder.
        case h264
        /// Re-encode to 8-bit HEVC (Main) on the Mac's hardware encoder.
        case hevc
    }

    /// How to package it for the TV.
    public enum Container: String {
        /// One MP4 file (moov first, for streaming), played straight from the web server.
        case mp4
        /// HLS with fMP4 segments.
        case hls
    }

    /// The cache folder for this file and choice of tracks.
    public func cacheFolder(for file: URL, audioIndex: Int?, video: VideoMode, container: Container = .mp4) -> URL {
        let attributes = try? FileManager.default.attributesOfItem(atPath: file.path)
        let size = (attributes?[.size] as? NSNumber)?.intValue ?? 0
        let modified = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let key = "\(file.path)|\(size)|\(modified)|a\(audioIndex ?? -1)|\(video.rawValue)|\(container.rawValue)|v3"
        let hash = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined().prefix(16)
        return Self.cacheRoot.appendingPathComponent(String(hash), isDirectory: true)
    }

    /// Repackages `file` (or reuses the cache). `progress` gets 0…1 as ffmpeg works.
    public func package(_ file: URL, probe: Probe, audioIndex: Int?, subtitleIndex: Int?, video: VideoMode,
                        container: Container = .mp4, progress: @escaping (Double) -> Void) throws -> Output {
        let folder = cacheFolder(for: file, audioIndex: audioIndex, video: video, container: container)
        let playlist = container == .mp4 ? "video.mp4" : "index.m3u8"
        let done = folder.appendingPathComponent(".complete")
        var subtitles: String?

        if !FileManager.default.fileExists(atPath: done.path) {
            try? FileManager.default.removeItem(at: folder)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            Self.trimCache(keeping: folder)

            var args = ["-hide_banner", "-loglevel", "error", "-nostdin", "-progress", "pipe:1", "-i", file.path,
                        "-map", "0:v:0"]
            if let audioIndex { args += ["-map", "0:a:\(audioIndex)"] }
            switch video {
            case .copy:
                args += ["-c:v", "copy"]
                if probe.video?.codec == "hevc" { args += ["-tag:v", "hvc1"] }
            case .h264:
                args += ["-c:v", "h264_videotoolbox", "-b:v", "10M", "-profile:v", "high", "-pix_fmt", "nv12"]
            case .hevc:
                args += ["-c:v", "hevc_videotoolbox", "-b:v", "8M", "-profile:v", "main", "-pix_fmt", "nv12",
                         "-tag:v", "hvc1"]
            }
            if audioIndex != nil { args += ["-c:a", "aac", "-ac", "2", "-b:a", "192k"] }
            switch container {
            case .mp4:
                // Index first, so the TV can start playing and seek before reading the whole file.
                args += ["-movflags", "+faststart", "-f", "mp4", folder.appendingPathComponent(playlist).path]
            case .hls:
                args += ["-f", "hls", "-hls_time", "6", "-hls_playlist_type", "vod", "-hls_segment_type", "fmp4",
                         "-hls_fmp4_init_filename", "init.mp4",
                         "-hls_segment_filename", folder.appendingPathComponent("seg%05d.m4s").path,
                         "-hls_flags", "independent_segments", folder.appendingPathComponent(playlist).path]
            }
            try runWithProgress(ffmpeg, args, duration: probe.duration, progress: progress)
            FileManager.default.createFile(atPath: done.path, contents: Data())
        }

        if let subtitleIndex {
            let vtt = folder.appendingPathComponent("subtitles-\(subtitleIndex).vtt")
            if !FileManager.default.fileExists(atPath: vtt.path) {
                do {
                    _ = try run(ffmpeg, ["-hide_banner", "-loglevel", "error", "-nostdin", "-i", file.path,
                                         "-map", "0:s:\(subtitleIndex)", "-c:s", "webvtt", vtt.path])
                } catch {
                    log("Couldn't convert the subtitles (picture subtitles can't be converted): \(error.localizedDescription)")
                }
            }
            if FileManager.default.fileExists(atPath: vtt.path) { subtitles = vtt.lastPathComponent }
        }
        return Output(folder: folder, container: container, playlist: playlist, subtitles: subtitles)
    }

    /// Keeps the cache to the newest few videos.
    static func trimCache(keeping current: URL, maxVideos: Int = 5) {
        guard let folders = try? FileManager.default.contentsOfDirectory(
            at: cacheRoot, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        let others = folders.filter { $0.standardizedFileURL != current.standardizedFileURL }
            .sorted {
                let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return a > b
            }
        for old in others.dropFirst(maxVideos - 1) { try? FileManager.default.removeItem(at: old) }
    }

    // MARK: Running tools

    private func run(_ tool: String, _ args: [String]) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = args
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        let errors = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw CastError.refused("\(URL(fileURLWithPath: tool).lastPathComponent) failed: "
                                    + String(decoding: errors, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return data
    }

    private func runWithProgress(_ tool: String, _ args: [String], duration: Double,
                                 progress: @escaping (Double) -> Void) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = args
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        out.fileHandleForReading.readabilityHandler = { handle in
            let text = String(decoding: handle.availableData, as: UTF8.self)
            for line in text.split(separator: "\n") where line.hasPrefix("out_time_us=") {
                if let micros = Double(line.dropFirst("out_time_us=".count)), duration > 0 {
                    progress(min(1, micros / 1e6 / duration))
                }
            }
        }
        try process.run()
        let errors = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        out.fileHandleForReading.readabilityHandler = nil
        guard process.terminationStatus == 0 else {
            throw CastError.refused("ffmpeg couldn't convert this file: "
                                    + String(decoding: errors, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        progress(1)
    }
}
