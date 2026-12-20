import Foundation
import Network

/// A tiny web server for the TV: serves the files in one folder (GET and HEAD, with byte
/// ranges) to devices on the local network. It answers with permissive CORS headers, which
/// the Cast media player needs to fetch HLS playlists and segments.
public final class HTTPFileServer: @unchecked Sendable {
    public let root: URL
    private let listener: NWListener
    private let queue = DispatchQueue(label: "localcast.http", qos: .userInitiated, attributes: .concurrent)
    private let log: (String) -> Void
    private let lock = NSLock()
    private var requests = 0
    private var bytesServed = 0
    public var verbose = false

    public init(root: URL, port: UInt16 = 0, log: @escaping (String) -> Void) throws {
        self.root = root.standardizedFileURL
        self.log = log
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        listener = try NWListener(using: parameters, on: port == 0 ? .any : NWEndpoint.Port(rawValue: port)!)
    }

    /// Starts listening; returns the port.
    public func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt16, Error>) in
            var settled = false
            listener.stateUpdateHandler = { [weak self] state in
                guard let self, !settled else { return }
                switch state {
                case .ready:
                    settled = true
                    continuation.resume(returning: self.listener.port?.rawValue ?? 0)
                case .failed(let error), .waiting(let error):
                    settled = true
                    continuation.resume(throwing: CastError.refused("Couldn't start the web server for the TV: \(error)"))
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in self?.serve(connection) }
            listener.start(queue: queue)
        }
    }

    public func stop() { listener.cancel() }

    /// How many requests and bytes have been served so far.
    public var traffic: (requests: Int, bytes: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (requests, bytesServed)
    }

    // MARK: Serving

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        readRequest(on: connection, buffer: Data())
    }

    private func readRequest(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: buffer[..<end.lowerBound], as: UTF8.self)
                let rest = Data(buffer[end.upperBound...])
                self.respond(to: head, on: connection) { keepAlive in
                    if keepAlive { self.readRequest(on: connection, buffer: rest) } else { connection.cancel() }
                }
            } else if error != nil || isComplete || buffer.count > 65_536 {
                connection.cancel()
            } else {
                self.readRequest(on: connection, buffer: buffer)
            }
        }
    }

    private func respond(to head: String, on connection: NWConnection, then: @escaping (Bool) -> Void) {
        let lines = head.components(separatedBy: "\r\n")
        let parts = lines.first?.split(separator: " ") ?? []
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let keepAlive = headers["connection"]?.lowercased() != "close"
        guard parts.count >= 2 else {
            send(status: "400 Bad Request", headers: [:], body: nil, on: connection, then: { then(false) })
            return
        }
        let method = String(parts[0])
        let rawPath = String(parts[1]).components(separatedBy: "?")[0]
        if verbose { log("http: \(method) \(rawPath)\(headers["range"].map { " (\($0))" } ?? "")") }

        if method == "OPTIONS" {
            send(status: "204 No Content", headers: [:], body: nil, on: connection, then: { then(keepAlive) })
            return
        }
        guard method == "GET" || method == "HEAD" else {
            send(status: "405 Method Not Allowed", headers: [:], body: nil, on: connection, then: { then(false) })
            return
        }
        guard let file = resolve(rawPath), let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
              (attributes[.type] as? FileAttributeType) == .typeRegular,
              let size = (attributes[.size] as? NSNumber)?.intValue
        else {
            send(status: "404 Not Found", headers: [:], body: nil, on: connection, then: { then(keepAlive) })
            return
        }

        var range = 0..<size
        var status = "200 OK"
        var extra = ["Content-Type": Self.contentType(for: file), "Accept-Ranges": "bytes"]
        if let rangeHeader = headers["range"], let requested = Self.parseRange(rangeHeader, size: size) {
            guard !requested.isEmpty else {
                send(status: "416 Range Not Satisfiable", headers: ["Content-Range": "bytes */\(size)"], body: nil,
                     on: connection, then: { then(keepAlive) })
                return
            }
            range = requested
            status = "206 Partial Content"
            extra["Content-Range"] = "bytes \(range.lowerBound)-\(range.upperBound - 1)/\(size)"
        }
        // Playlists change while ffmpeg works; segments never do.
        extra["Cache-Control"] = file.pathExtension == "m3u8" ? "no-cache" : "max-age=3600"
        extra["Content-Length"] = String(range.count)

        if method == "HEAD" {
            send(status: status, headers: extra, body: nil, on: connection, then: { then(keepAlive) })
            return
        }
        guard let handle = try? FileHandle(forReadingFrom: file) else {
            send(status: "500 Internal Server Error", headers: [:], body: nil, on: connection, then: { then(false) })
            return
        }
        send(status: status, headers: extra, body: nil, on: connection) {
            self.stream(handle, range: range, on: connection) { ok in
                try? handle.close()
                then(ok && keepAlive)
            }
        }
        lock.lock()
        requests += 1
        lock.unlock()
    }

    /// Sends the file a megabyte at a time, waiting for each piece to go before reading the next.
    private func stream(_ handle: FileHandle, range: Range<Int>, on connection: NWConnection, then: @escaping (Bool) -> Void) {
        guard !range.isEmpty else { then(true); return }
        let chunk = min(1 << 20, range.count)
        do {
            try handle.seek(toOffset: UInt64(range.lowerBound))
            guard let data = try handle.read(upToCount: chunk), !data.isEmpty else { then(false); return }
            connection.send(content: data, completion: .contentProcessed { [weak self] error in
                guard let self, error == nil else { then(false); return }
                self.lock.lock()
                self.bytesServed += data.count
                self.lock.unlock()
                self.stream(handle, range: (range.lowerBound + data.count)..<range.upperBound, on: connection, then: then)
            })
        } catch {
            then(false)
        }
    }

    private func send(status: String, headers: [String: String], body: Data?, on connection: NWConnection,
                      then: @escaping () -> Void) {
        var head = "HTTP/1.1 \(status)\r\n"
        var all = headers
        all["Access-Control-Allow-Origin"] = "*"
        all["Access-Control-Allow-Headers"] = "*"
        all["Access-Control-Allow-Methods"] = "GET, HEAD, OPTIONS"
        all["Access-Control-Expose-Headers"] = "Content-Length, Content-Range, Accept-Ranges"
        if all["Content-Length"] == nil { all["Content-Length"] = String(body?.count ?? 0) }
        for (name, value) in all { head += "\(name): \(value)\r\n" }
        head += "\r\n"
        var data = Data(head.utf8)
        if let body { data.append(body) }
        connection.send(content: data, completion: .contentProcessed { _ in then() })
    }

    /// The file a request path names, if it is inside `root`.
    func resolve(_ rawPath: String) -> URL? {
        guard let path = rawPath.removingPercentEncoding, path.hasPrefix("/") else { return nil }
        let file = root.appendingPathComponent(String(path.dropFirst())).standardizedFileURL
        guard file.path.hasPrefix(root.path + "/") else { return nil } // no escaping the folder with ".."
        return file
    }

    static func contentType(for file: URL) -> String {
        switch file.pathExtension.lowercased() {
        case "m3u8": return "application/vnd.apple.mpegurl"
        case "mp4", "m4s": return "video/mp4"
        case "m4a": return "audio/mp4"
        case "ts": return "video/mp2t"
        case "vtt": return "text/vtt"
        case "mkv": return "video/x-matroska"
        case "webm": return "video/webm"
        default: return "application/octet-stream"
        }
    }

    /// "bytes=start-end", "bytes=start-" or "bytes=-suffix"; an empty range if unsatisfiable,
    /// nil if the header isn't one of these.
    static func parseRange(_ header: String, size: Int) -> Range<Int>? {
        guard header.hasPrefix("bytes="), !header.contains(",") else { return nil }
        let spec = header.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
        guard spec.count == 2 else { return nil }
        let startText = spec[0].trimmingCharacters(in: .whitespaces)
        let endText = spec[1].trimmingCharacters(in: .whitespaces)
        if startText.isEmpty {
            guard let suffix = Int(endText), suffix > 0 else { return nil }
            return max(0, size - suffix)..<size
        }
        guard let start = Int(startText) else { return nil }
        let end = endText.isEmpty ? size - 1 : min(Int(endText) ?? -1, size - 1)
        guard start < size, end >= start else { return 0..<0 }
        return start..<(end + 1)
    }
}
