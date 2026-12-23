import Adwaita
import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

typealias PreviewRemoteImageLoadCompletion = @MainActor @Sendable (URL?) -> Void
typealias PreviewRemoteImageLoadHandler = (URL, @escaping PreviewRemoteImageLoadCompletion) -> Void

final class PreviewRemoteImageLoader: @unchecked Sendable {
    static let shared = PreviewRemoteImageLoader()

    /// Pictures in notes are far smaller. A bigger download is given up.
    static let defaultMaximumDownloadSize: Int64 = 32 << 20

    private let session: URLSession
    private let downloads: DownloadDelegate
    private let fileManager: FileManager
    private let cacheDirectory: URL
    private let lock = NSLock()
    private var cachedFiles: [URL: URL] = [:]
    private var inFlight: [URL: [PreviewRemoteImageLoadCompletion]] = [:]

    init(
        maximumDownloadSize: Int64 = PreviewRemoteImageLoader.defaultMaximumDownloadSize,
        fileManager: FileManager = .default,
        cacheDirectory: URL = FileManager.default.temporaryDirectory
            .appendingPathComponent(AppIdentity.identifier, isDirectory: true)
            .appendingPathComponent("preview-image-cache", isDirectory: true),
    ) {
        let configuration = URLSessionConfiguration.default
        // A server that never ends its answer must not hold on to a download.
        configuration.timeoutIntervalForResource = 120
        downloads = DownloadDelegate(maximumSize: maximumDownloadSize)
        session = URLSession(configuration: configuration, delegate: downloads, delegateQueue: nil)
        self.fileManager = fileManager
        self.cacheDirectory = cacheDirectory
    }

    deinit {
        // The session keeps its delegate until then.
        session.finishTasksAndInvalidate()
    }

    func loadImage(_ remoteURL: URL, completion: @escaping PreviewRemoteImageLoadCompletion) {
        lock.lock()
        if let cachedFile = cachedFiles[remoteURL],
           // `percentEncoded: false` because FileManager expects a
           // decoded native path. Without this the cache check fails
           // for any user whose cache lives under a path with spaces
           // (e.g. macOS users with "/Users/First Last/" home dirs) —
           // same regression class as issue #24.
           fileManager.fileExists(atPath: cachedFile.path(percentEncoded: false))
        {
            lock.unlock()
            dispatch(cachedFile, completion: completion)
            return
        }

        if inFlight[remoteURL] != nil {
            inFlight[remoteURL, default: []].append(completion)
            lock.unlock()
            return
        }

        inFlight[remoteURL] = [completion]
        lock.unlock()
        startDownload(for: remoteURL)
    }
}

// `internal` (not `private`) so tests can drive `persistDownloadedImage`
// directly with a temp file URL and a spaced cache directory. The
// regression we want to guard against (`path(percentEncoded: false)`
// dropping) lives inside that helper, and reaching it through the
// public `loadImage` path would require a live URLSession download.
extension PreviewRemoteImageLoader {
    func startDownload(for remoteURL: URL) {
        startDownload(remoteURL) { [weak self] localURL in
            guard let self else { return }
            lock.lock()
            let completions = inFlight.removeValue(forKey: remoteURL) ?? []
            if let localURL {
                cachedFiles[remoteURL] = localURL
            }
            lock.unlock()

            for completion in completions {
                dispatch(localURL, completion: completion)
            }
        }
    }

    /// Calls `completion` on a thread of the session.
    func startDownload(_ remoteURL: URL, completion: @escaping @Sendable (URL?) -> Void) {
        downloads.start(session.downloadTask(with: remoteURL)) { [weak self] temporaryURL, response in
            completion(self?.persistDownloadedImage(from: temporaryURL, remoteURL: remoteURL, response: response))
        }
    }

    func persistDownloadedImage(from temporaryURL: URL?, remoteURL: URL, response: URLResponse?) -> URL? {
        guard let temporaryURL else { return nil }
        // The page of an error is no image, and must not be kept as one.
        if let status = (response as? HTTPURLResponse)?.statusCode, !(200 ..< 300).contains(status) { return nil }

        do {
            try fileManager.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
            let destinationURL = cacheDirectory.appendingPathComponent(cacheFilename(for: remoteURL, response: response), isDirectory: false)
            // See cache-lookup comment above — FileManager wants the
            // decoded path, not the URL-encoded form `URL.path()` ships.
            if fileManager.fileExists(atPath: destinationURL.path(percentEncoded: false)) {
                try fileManager.removeItem(at: destinationURL)
            }
            try fileManager.copyItem(at: temporaryURL, to: destinationURL)
            return destinationURL
        } catch {
            return nil
        }
    }

    func cacheFilename(for remoteURL: URL, response: URLResponse?) -> String {
        let hash = stableHash(of: remoteURL.absoluteString)
        let ext = preferredExtension(for: remoteURL, response: response)
        return ext.isEmpty ? hash : "\(hash).\(ext)"
    }

    func preferredExtension(for remoteURL: URL, response: URLResponse?) -> String {
        if let suggestedFilename = response?.suggestedFilename?.trimmingCharacters(in: .whitespacesAndNewlines),
           !suggestedFilename.isEmpty
        {
            let ext = URL(fileURLWithPath: suggestedFilename).pathExtension.lowercased()
            if !ext.isEmpty {
                return ext
            }
        }

        let pathExtension = remoteURL.pathExtension.lowercased()
        if !pathExtension.isEmpty {
            return pathExtension
        }

        switch response?.mimeType?.lowercased() {
        case "image/png":
            return "png"
        case "image/jpeg":
            return "jpg"
        case "image/gif":
            return "gif"
        case "image/webp":
            return "webp"
        case "image/svg+xml":
            return "svg"
        default:
            return ""
        }
    }

    func stableHash(of string: String) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in string.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return String(hash, radix: 16)
    }

    func dispatch(_ localURL: URL?, completion: @escaping PreviewRemoteImageLoadCompletion) {
        MainContext.idle {
            completion(localURL)
        }
    }
}

/// Watches the size of each download, which a completion handler could only
/// see once all of it is on disk.
private final class DownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    typealias Completion = @Sendable (URL?, URLResponse?) -> Void

    private let maximumSize: Int64
    private let lock = NSLock()
    private var completions: [Int: Completion] = [:]

    init(maximumSize: Int64) {
        self.maximumSize = maximumSize
    }

    func start(_ task: URLSessionDownloadTask, completion: @escaping Completion) {
        lock.withLock { completions[task.taskIdentifier] = completion }
        task.resume()
    }

    private func finish(_ task: URLSessionTask, with location: URL?) {
        let completion = lock.withLock { completions.removeValue(forKey: task.taskIdentifier) }
        completion?(location, task.response)
    }

    func urlSession(
        _: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData _: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64,
    ) {
        // The expected size is negative when the server does not tell.
        guard max(totalBytesWritten, totalBytesExpectedToWrite) > maximumSize else { return }
        downloadTask.cancel()
        finish(downloadTask, with: nil)
    }

    func urlSession(_: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let size = (try? FileManager.default.attributesOfItem(atPath: location.path(percentEncoded: false)))?[.size] as? NSNumber
        // The file goes away when this returns; the completion copies it.
        finish(downloadTask, with: (size?.int64Value ?? 0) <= maximumSize ? location : nil)
    }

    func urlSession(_: URLSession, task: URLSessionTask, didCompleteWithError _: (any Error)?) {
        finish(task, with: nil)
    }
}
