import Foundation

/// A download task writes directly to a temporary file. Only a complete, validated
/// audio file is handed to the library actor.
enum MobileAudioDownload {
    fileprivate static let maximumFileBytes: Int64 = 128 * 1_024 * 1_024
    static let extensions: Set<String> = ["aac", "aif", "aiff", "caf", "flac", "m4a", "m4b", "mp3", "mp4", "ogg", "oga", "opus", "wav"]
    private static let mimeExtensions: [String: String] = [
        "audio/aac": "aac",
        "audio/aiff": "aiff",
        "audio/x-aiff": "aiff",
        "audio/x-caf": "caf",
        "audio/flac": "flac",
        "audio/x-flac": "flac",
        "audio/mp4": "m4a",
        "audio/x-m4a": "m4a",
        "video/mp4": "mp4",
        "audio/mpeg": "mp3",
        "audio/mp3": "mp3",
        "audio/ogg": "ogg",
        "application/ogg": "ogg",
        "audio/opus": "opus",
        "audio/wav": "wav",
        "audio/x-wav": "wav",
        "audio/wave": "wav",
        "audio/vnd.wave": "wav",
    ]

    struct Transfer: Sendable {
        let file: URL
        let fileExtension: String
        let filename: String?
    }

    static func accepts(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", url.user() == nil, url.password() == nil,
              url.port == nil || url.port == 443, let host = url.host()?.lowercased(), !host.isEmpty else { return false }
        let blocked = ["youtu.be", "youtube.com", "youtube-nocookie.com", "googlevideo.com"]
        return !blocked.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    enum Source: Sendable {
        case direct
        #if MAXMUSIC_PRIVATE_SOURCES
        case youtube
        #endif

        func accepts(_ url: URL) -> Bool {
            switch self {
            case .direct: MobileAudioDownload.accepts(url)
            #if MAXMUSIC_PRIVATE_SOURCES
            case .youtube: MobileYouTubeStream.transportURL(url)
            #endif
            }
        }

        var requiresWholeRange: Bool {
            #if MAXMUSIC_PRIVATE_SOURCES
            self == .youtube
            #else
            false
            #endif
        }
    }

    static func fetch(_ url: URL, source: Source = .direct, userAgent: String? = nil,
                      progress: @escaping @Sendable (Double?) -> Void) async throws -> Transfer {
        guard source.accepts(url) else { throw MobileLibraryError.invalidDownload }
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 240
        let observer = MobileTransferObserver(source: source, progress: progress)
        let session = URLSession(configuration: config, delegate: observer, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        if let userAgent { request.setValue(userAgent, forHTTPHeaderField: "User-Agent") }
        // Request the whole object as a byte range. The CDN's ordinary GET can
        // pace playback at media bitrate even when the file is being saved to disk.
        if source.requiresWholeRange { request.setValue("bytes=0-", forHTTPHeaderField: "Range") }
        let task = session.downloadTask(with: request)
        progress(nil)
        let (file, response) = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                observer.start(task, continuation: continuation)
            }
        } onCancel: { observer.cancel() }
        do {
            try Task.checkCancellation()
            let values = try file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink == false, let size = values.fileSize, size > 0 else {
                throw MobileLibraryError.invalidDownload
            }
            guard size <= maximumFileBytes else { throw MobileLibraryError.downloadTooLarge }
            guard let http = response as? HTTPURLResponse, isComplete(http, source: source, size: size),
                  let finalURL = http.url, source.accepts(finalURL) else { throw MobileLibraryError.invalidDownload }
            let suggested = response.suggestedFilename
                .map { URL(fileURLWithPath: $0).lastPathComponent }
            let ext = try fileExtension(response: response, originalURL: url, finalURL: finalURL,
                                        suggestedFilename: suggested, source: source)
            let title = [suggested, finalURL.lastPathComponent, url.lastPathComponent]
                .compactMap { $0 }
                .map { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent }
                .first { !$0.isEmpty && $0 != "Unknown" }
            return Transfer(file: file, fileExtension: ext, filename: title)
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
    }

    static func isComplete(_ response: HTTPURLResponse, source: Source, size: Int) -> Bool {
        guard size > 0 else { return false }
        if response.statusCode == 200 { return true }
        guard source.requiresWholeRange, response.statusCode == 206,
              let range = response.value(forHTTPHeaderField: "Content-Range"),
              range.lowercased().hasPrefix("bytes ") else { return false }
        let fields = range.lowercased().split(separator: "/", omittingEmptySubsequences: false)
        return fields.count == 2 && fields[0] == "bytes 0-\(size - 1)" && fields[1] == "\(size)"
    }

    private static func fileExtension(response: URLResponse, originalURL: URL, finalURL: URL,
                                      suggestedFilename: String?, source: Source) throws -> String {
        if let mime = response.mimeType?.lowercased(),
           mime != "application/octet-stream", mime != "binary/octet-stream" {
            guard let ext = mimeExtensions[mime] else { throw MobileLibraryError.invalidDownload }
            return ext
        }
        if source.requiresWholeRange { return "m4a" }
        let suggested = suggestedFilename.map { URL(fileURLWithPath: $0).pathExtension } ?? ""
        guard let ext = [finalURL.pathExtension, suggested, originalURL.pathExtension]
            .map({ $0.lowercased() }).first(where: extensions.contains) else {
            throw MobileLibraryError.invalidDownload
        }
        return ext
    }
}

private final class MobileTransferObserver: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let source: MobileAudioDownload.Source
    private let progress: @Sendable (Double?) -> Void
    private let lock = NSLock()
    private var continuation: CheckedContinuation<(URL, URLResponse), Error>?
    private var task: URLSessionDownloadTask?
    private var cancelled = false
    // Foundation uses a serial delegate queue. These fields are callback-only.
    private var limitHit = false
    private var lastProgress = 0.0
    private var staged: Result<URL, Error>?

    init(source: MobileAudioDownload.Source, progress: @escaping @Sendable (Double?) -> Void) {
        self.source = source
        self.progress = progress
    }

    func start(_ task: URLSessionDownloadTask, continuation: CheckedContinuation<(URL, URLResponse), Error>) {
        let activate = lock.withLock {
            guard !cancelled else { return false }
            self.continuation = continuation
            self.task = task
            return true
        }
        if activate { task.resume() }
        else { continuation.resume(throwing: CancellationError()) }
    }

    func cancel() {
        let task = lock.withLock {
            cancelled = true
            return self.task
        }
        task?.cancel()
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        let limit = MobileAudioDownload.maximumFileBytes
        if totalBytesWritten > limit || totalBytesExpectedToWrite > limit {
            limitHit = true
            downloadTask.cancel()
            return
        }
        guard totalBytesExpectedToWrite > 0 else { return }
        let fraction = min(0.99, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
        if fraction >= lastProgress + 0.05 {
            lastProgress = fraction
            progress(fraction)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard request.url.map(source.accepts) == true else { completionHandler(nil); return }
        var redirected = request
        if source.requiresWholeRange { redirected.setValue("bytes=0-", forHTTPHeaderField: "Range") }
        completionHandler(redirected)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let files = FileManager.default
        let destination = files.temporaryDirectory.appending(path: "MaxMusic-download-" + UUID().uuidString)
        staged = Result {
            try files.moveItem(at: location, to: destination)
            return destination
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError failure: Error?) {
        let (continuation, cancelled) = lock.withLock {
            let completion = self.continuation
            self.continuation = nil
            self.task = nil
            return (completion, self.cancelled)
        }
        let file = staged
        staged = nil
        do {
            if cancelled { throw CancellationError() }
            if limitHit { throw MobileLibraryError.downloadTooLarge }
            if let failure { throw failure }
            guard let file, let response = task.response else { throw MobileLibraryError.invalidDownload }
            continuation?.resume(returning: (try file.get(), response))
        } catch {
            if case .success(let url) = file { try? FileManager.default.removeItem(at: url) }
            continuation?.resume(throwing: error)
        }
    }
}
