import Foundation
import Testing
@testable import LocalCastCore

@Suite struct HTTPFileServerTests {
    @Test func parsesByteRanges() {
        #expect(HTTPFileServer.parseRange("bytes=0-99", size: 1000) == 0..<100)
        #expect(HTTPFileServer.parseRange("bytes=900-", size: 1000) == 900..<1000)
        #expect(HTTPFileServer.parseRange("bytes=-100", size: 1000) == 900..<1000)
        #expect(HTTPFileServer.parseRange("bytes=500-5000", size: 1000) == 500..<1000) // clipped to the file
        #expect(HTTPFileServer.parseRange("bytes=1000-", size: 1000)?.isEmpty == true) // past the end: 416
        #expect(HTTPFileServer.parseRange("bytes=0-1,5-9", size: 1000) == nil)          // multi-range: whole file
        #expect(HTTPFileServer.parseRange("items=0-1", size: 1000) == nil)
    }

    @Test func servesOnlyFilesInsideItsFolder() throws {
        let root = URL(fileURLWithPath: "/tmp/localcast-root")
        let server = try HTTPFileServer(root: root, log: { _ in })
        #expect(server.resolve("/index.m3u8")?.path == "/tmp/localcast-root/index.m3u8")
        #expect(server.resolve("/sub%20dir/a.vtt")?.path == "/tmp/localcast-root/sub dir/a.vtt")
        #expect(server.resolve("/../etc/passwd") == nil)
        #expect(server.resolve("/%2e%2e/secret") == nil)
        #expect(server.resolve("index.m3u8") == nil)
    }

    @Test func labelsTheFilesTheTVAsksFor() {
        #expect(HTTPFileServer.contentType(for: URL(fileURLWithPath: "/a/index.m3u8")) == "application/vnd.apple.mpegurl")
        #expect(HTTPFileServer.contentType(for: URL(fileURLWithPath: "/a/seg00001.m4s")) == "video/mp4")
        #expect(HTTPFileServer.contentType(for: URL(fileURLWithPath: "/a/s.vtt")) == "text/vtt")
    }
}
