import Foundation
@testable import SwiftyNotes
import Testing

struct PreviewRemoteImageLoaderTests {
    @Test("persistDownloadedImage writes into a cache directory whose path contains spaces")
    func persistDownloadedImageWritesIntoACacheDirectoryWhosePathContainsSpaces() throws {
        // The user-facing symptom that motivated the fix was that
        // remote images embedded in markdown previews re-downloaded on
        // every render for macOS users whose home directory contains a
        // space (e.g. "/Users/First Last/Library/Caches/..."). The
        // root cause: `URL.path()` on Swift 6 returns a
        // percent-encoded string, but `FileManager.fileExists(atPath:)`
        // (used by the cache-overwrite branch) expects the decoded
        // native path — so the existence check always returned false
        // even when the file was already in cache. Pin the
        // `percentEncoded: false` form by exercising the helper
        // through a spaced cache dir end to end.
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let spacedCacheDir = temp.appendingPathComponent("Image Cache With Spaces", isDirectory: true)
        try FileManager.default.createDirectory(at: spacedCacheDir, withIntermediateDirectories: true)

        // Stand-in for the temp file URLSession hands back from a
        // download — `persistDownloadedImage` copies it into the
        // permanent cache dir.
        let stagedSource = temp.appendingPathComponent("incoming.png", isDirectory: false)
        let payload = Data([0xDE, 0xAD, 0xBE, 0xEF])
        try payload.write(to: stagedSource)

        let loader = PreviewRemoteImageLoader(cacheDirectory: spacedCacheDir)
        let remoteURL = URL(string: "https://example.com/with%20spaces/photo.png")!

        let cached = loader.persistDownloadedImage(from: stagedSource, remoteURL: remoteURL, response: nil)
        #expect(cached != nil)
        if let cached {
            // The cache landed under the spaced directory and is reachable
            // via the decoded-path FileManager API.
            #expect(cached.deletingLastPathComponent().standardizedFileURL == spacedCacheDir.standardizedFileURL)
            #expect(FileManager.default.fileExists(atPath: cached.path(percentEncoded: false)))
            #expect(try Data(contentsOf: cached) == payload)
        }

        // Second persist call with a fresh staged file must overwrite
        // the existing cache entry (the cache-overwrite branch is the
        // one that touches `fileExists` + `removeItem` against the
        // already-spaced destination URL). Without the
        // percentEncoded:false fix the existence check returned false,
        // the removeItem step ran on a non-existent decoded path, and
        // copyItem then threw "file already exists" because the
        // copyItem path is decoded and DOES see the file.
        let restagedSource = temp.appendingPathComponent("incoming-2.png", isDirectory: false)
        let secondPayload = Data([0x01, 0x02])
        try secondPayload.write(to: restagedSource)

        let recached = loader.persistDownloadedImage(from: restagedSource, remoteURL: remoteURL, response: nil)
        #expect(recached != nil)
        if let recached {
            #expect(try Data(contentsOf: recached) == secondPayload)
        }
    }

    // MARK: - Limits (#133)

    /// A PNG header is all it takes to know the size; the pixels never come.
    private static func pngHeader(width: UInt32, height: UInt32) -> Data {
        func bigEndian(_ value: UInt32) -> [UInt8] { (0 ..< 4).map { UInt8(truncatingIfNeeded: value >> (24 - $0 * 8)) } }
        var chunk = Array("IHDR".utf8) + bigEndian(width) + bigEndian(height) + [8, 6, 0, 0, 0]
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in chunk {
            crc ^= UInt32(byte)
            for _ in 0 ..< 8 { crc = crc & 1 == 1 ? crc >> 1 ^ 0xEDB8_8320 : crc >> 1 }
        }
        chunk += bigEndian(~crc)
        return Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] + bigEndian(13) + chunk)
    }

    @Test("Pictures that would take gigabytes once decoded are not loaded") @MainActor
    func hugeDimensionsAreRefused() throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        func file(_ name: String, _ data: Data) throws -> URL {
            let url = temp.appendingPathComponent(name, isDirectory: false)
            try data.write(to: url)
            return url
        }
        #expect(PreviewImagePaintableLoader.hasReasonableDimensions(try file("photo.png", Self.pngHeader(width: 8000, height: 6000))))
        #expect(!PreviewImagePaintableLoader.hasReasonableDimensions(try file("bomb.png", Self.pngHeader(width: 30000, height: 30000))))
        #expect(!PreviewImagePaintableLoader.hasReasonableDimensions(try file("bomb.svg", Data(#"<svg width="90000" height="90000"/>"#.utf8))))
        #expect(PreviewImagePaintableLoader.hasReasonableDimensions(try file("icon.svg", Data(#"<svg width="90" height="20"/>"#.utf8))))
    }

    @Test("The pixel size is read from the header of every common format", arguments: [
        ("GIF", [0x47, 0x49, 0x46, 0x38, 0x39, 0x61, 0x2C, 0x01, 0xC8, 0x00]),
        // An application segment comes before the frame header.
        ("JPEG", [0xFF, 0xD8, 0xFF, 0xE0, 0, 4, 1, 2, 0xFF, 0xC2, 0, 11, 8, 0, 200, 1, 44, 3]),
        ("WebP", Array("RIFF\0\0\0\0WEBPVP8X\0\0\0\0\0\0\0\0".utf8) + [43, 1, 0, 199, 0, 0]),
        ("WebP lossless", Array("RIFF\0\0\0\0WEBPVP8L\0\0\0\0".utf8) + [0x2F, 0x2B, 0xC1, 0x31, 0x00]),
        ("WebP lossy", Array("RIFF\0\0\0\0WEBPVP8 \0\0\0\0\0\0\0\0\0\0".utf8) + [44, 1, 200, 0]),
        ("BMP", Array("BM".utf8) + [UInt8](repeating: 0, count: 16) + [44, 1, 0, 0, 0x38, 0xFF, 0xFF, 0xFF]),
        ("AVIF", Array("\0\0\0\u{10}ftypavif....ispe\0\0\0\0".utf8) + [0, 0, 1, 44, 0, 0, 0, 200]),
    ] as [(String, [UInt8])])
    func headerSizes(format: String, bytes: [UInt8]) throws {
        let size = try #require(ImageHeader.pixelSize(in: Data(bytes)))
        #expect(size == (300, 200))
        for count in 0 ..< bytes.count {
            _ = ImageHeader.pixelSize(in: Data(bytes.prefix(count)))
        }
    }

    #if os(Linux)
    @Test("A download over the limit is given up, a smaller one arrives", arguments: [true, false])
    func downloadSizeIsLimited(declaresLength: Bool) throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        let loader = PreviewRemoteImageLoader(maximumDownloadSize: 100_000, cacheDirectory: temp)

        let small = try OneShotServer(size: 50_000, declaresLength: declaresLength)
        #expect(try Data(contentsOf: #require(load(small.url, with: loader))).count == 50_000)
        let big = try OneShotServer(size: 200_000_000, declaresLength: declaresLength)
        let started = ContinuousClock.now
        #expect(load(big.url, with: loader) == nil)
        #expect(ContinuousClock.now - started < .seconds(5))
        #expect(big.sentBytes < 100_000_000)
    }

    private func load(_ url: URL, with loader: PreviewRemoteImageLoader) -> URL? {
        let result = LoadResult()
        loader.startDownload(url) { result.finish($0) }
        #expect(result.wait())
        return result.url
    }

    private final class LoadResult: @unchecked Sendable {
        private let done = DispatchSemaphore(value: 0)
        private(set) var url: URL?

        func finish(_ url: URL?) {
            self.url = url
            done.signal()
        }

        func wait() -> Bool { done.wait(timeout: .now() + 10) == .success }
    }

    @Test("The page of a server error is not kept as the image (#134)", arguments: ["503 Service Unavailable", "404 Not Found"])
    func serverErrorIsNoImage(status: String) throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let loader = PreviewRemoteImageLoader(cacheDirectory: temp)
        let failing = try OneShotServer(size: 50_000, declaresLength: true, status: status)
        #expect(load(failing.url, with: loader) == nil)
        #expect(!FileManager.default.fileExists(atPath: temp.path(percentEncoded: false)))
    }

    /// Answers one request with `size` bytes, as long as anybody reads them.
    private final class OneShotServer: @unchecked Sendable {
        let url: URL
        private let lock = NSLock()
        private var sent = 0
        var sentBytes: Int { lock.withLock { sent } }

        init(size: Int, declaresLength: Bool, status: String = "200 OK") throws {
            let listener = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
            var address = sockaddr_in()
            address.sin_family = sa_family_t(AF_INET)
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let bound = withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Glibc.bind(listener, $0, length) == 0 && listen(listener, 1) == 0 && getsockname(listener, $0, &length) == 0
                }
            }
            try #require(bound)
            url = URL(string: "http://127.0.0.1:\(UInt16(bigEndian: address.sin_port))/picture.png")!
            Thread.detachNewThread { [self] in
                let connection = accept(listener, nil, nil)
                close(listener)
                defer { close(connection) }
                var request = [UInt8](repeating: 0, count: 4096)
                _ = recv(connection, &request, request.count, 0)
                let header = "HTTP/1.1 \(status)\r\nContent-Type: image/png\r\nConnection: close\r\n"
                    + (declaresLength ? "Content-Length: \(size)\r\n" : "") + "\r\n"
                _ = Array(header.utf8).withUnsafeBytes { send(connection, $0.baseAddress, $0.count, Int32(MSG_NOSIGNAL)) }
                let chunk = [UInt8](repeating: 0, count: 50_000)
                while sentBytes < size {
                    let written = chunk.withUnsafeBytes { send(connection, $0.baseAddress, $0.count, Int32(MSG_NOSIGNAL)) }
                    guard written > 0 else { return }
                    lock.withLock { sent += written }
                }
            }
        }
    }
    #endif
}
