import Foundation

/// Extracts public page metadata without loading scripts, cookies, or any media.
enum MusicYouTubePage {
    enum Kind: Sendable { case video, playlist }

    struct Result: Sendable {
        let id: String
        let title: String
        let creator: String?
        let duration: Double?
        let trackCount: Int?
    }

    struct SearchResults: Sendable {
        let items: [Result]
        let hasMore: Bool
    }

    private struct Unavailable: Error {}

    private static let maximumBytes = 3 * 1_024 * 1_024
    private static let resultLimit = 20
    private static let searchKind = CodingUserInfoKey(rawValue: "MaxMusic.catalogue.searchKind")!
    private static let resultsMarker = "ytInitialData"
    private static let watchMarker = "ytInitialPlayerResponse"
    private static let transport = PublicPageSession()

    static func search(_ query: String, kind: Kind) async throws -> [Result] {
        let result = try await searchPage(query, kind: kind)
        guard !result.hasMore else { throw Unavailable() }
        return result.items
    }

    static func searchPage(_ query: String, kind: Kind) async throws -> SearchResults {
        var components = URLComponents(string: "https://www.youtube.com/results")!
        components.queryItems = [URLQueryItem(name: "search_query", value: query),
                                 URLQueryItem(name: "sp", value: kind == .video ? "EgIQAQ==" : "EgIQAw==")]
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = components.url else { throw Unavailable() }
        return try decodeSearch(await fetch(url, marker: resultsMarker), kind: kind)
    }

    static func video(_ id: String) async throws -> Result {
        guard validID(id, minimum: 11, maximum: 11),
              let url = URL(string: "https://www.youtube.com/watch?v=" + id) else { throw Unavailable() }
        return try decodeVideo(await fetch(url, marker: watchMarker), id: id)
    }

    static func searchResults(_ data: Data, kind: Kind) throws -> [Result] {
        let result = try searchPageResults(data, kind: kind)
        guard !result.hasMore else { throw Unavailable() }
        return result.items
    }

    static func searchPageResults(_ data: Data, kind: Kind) throws -> SearchResults {
        try decodeSearch(ScriptReader.payload(from: data, marker: resultsMarker), kind: kind)
    }

    private static func decodeSearch(_ payload: Data, kind: Kind) throws -> SearchResults {
        let decoder = JSONDecoder()
        decoder.userInfo[searchKind] = kind
        return try decoder.decode(SearchPage.self, from: payload).results
    }

    static func videoResult(_ data: Data, id: String) throws -> Result {
        try decodeVideo(ScriptReader.payload(from: data, marker: watchMarker), id: id)
    }

    private static func decodeVideo(_ payload: Data, id: String) throws -> Result {
        let page = try JSONDecoder().decode(WatchPage.self, from: payload)
        guard page.playabilityStatus.status == "OK", let details = page.videoDetails,
              details.videoId == id, details.isPrivate == false, details.isLive != true,
              details.isUpcoming != true, let name = label(details.title, limit: 300) else {
            throw Unavailable()
        }
        let duration = details.lengthSeconds.flatMap(Double.init).flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        return .init(id: id, title: name, creator: label(details.author, limit: 150), duration: duration, trackCount: nil)
    }

    private static func fetch(_ url: URL, marker: String) async throws -> Data {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("en-US,en;q=0.5", forHTTPHeaderField: "Accept-Language")
        // A desktop page provides the same metadata structure on both platforms.
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/141.0.0.0 Safari/537.36",
                         forHTTPHeaderField: "User-Agent")
        return try await transport.receive(request, marker: marker)
    }

    private actor PublicPageSession {
        private var session: URLSession?
        private var activeTasks = 0
        private var idleTimeout: Task<Void, Never>?

        func receive(_ request: URLRequest, marker: String) async throws -> Data {
            try Task.checkCancellation()
            idleTimeout?.cancel()
            idleTimeout = nil
            let session = currentSession()
            activeTasks += 1
            defer {
                activeTasks -= 1
                if activeTasks == 0 {
                    idleTimeout = Task { [weak self] in
                        do { try await Task.sleep(for: .seconds(8)) }
                        catch { return }
                        await self?.closeIdleSession()
                    }
                }
            }
            return try await PublicPageRequest(marker: marker).receive(request, using: session)
        }

        private func currentSession() -> URLSession {
            if let session { return session }
            let config = URLSessionConfiguration.ephemeral
            config.urlCache = nil
            config.httpCookieStorage = nil
            config.urlCredentialStorage = nil
            config.timeoutIntervalForRequest = 3
            config.timeoutIntervalForResource = 4
            let created = URLSession(configuration: config)
            session = created
            return created
        }

        private func closeIdleSession() {
            guard activeTasks == 0, !Task.isCancelled else { return }
            session?.finishTasksAndInvalidate()
            session = nil
            idleTimeout = nil
        }
    }

    private final class PublicPageRequest: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        // URLSession delivers parser callbacks serially; cancellation also accesses the task.
        private let lock = NSLock()
        private var task: URLSessionDataTask?
        private var completion: CheckedContinuation<Data, any Error>?
        private var cancelled = false
        private var reader: ScriptReader
        private var invalidResponse = false

        init(marker: String) { reader = ScriptReader(marker: marker) }

        func receive(_ request: URLRequest, using session: URLSession) async throws -> Data {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let task = session.dataTask(with: request)
                    task.delegate = self
                    let ready = lock.withLock {
                        guard !cancelled else { return false }
                        self.task = task
                        completion = continuation
                        return true
                    }
                    if ready {
                        task.resume()
                    } else {
                        task.cancel()
                        continuation.resume(throwing: CancellationError())
                    }
                }
            } onCancel: {
                let task = self.lock.withLock {
                    self.cancelled = true
                    return self.task
                }
                task?.cancel()
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            let url = request.url
            let origin = task.originalRequest?.url
            let samePage = url?.scheme == "https" && url?.host == "www.youtube.com" && url?.path == origin?.path
                && url?.port == nil && url?.user == nil && url?.password == nil
            completionHandler(samePage ? request : nil)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
            let http = response as? HTTPURLResponse
            let valid = http?.statusCode == 200 && http?.mimeType == "text/html"
                && http?.url?.host == "www.youtube.com" && http?.url?.path == dataTask.originalRequest?.url?.path
                && response.expectedContentLength <= Int64(maximumBytes)
            invalidResponse = !valid
            completionHandler(valid ? .allow : .cancel)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            do { try reader.append(data) }
            catch {
                invalidResponse = true
                dataTask.cancel()
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
            let (completion, cancelled) = lock.withLock {
                let current = completion
                completion = nil
                self.task = nil
                return (current, self.cancelled)
            }
            guard let completion else { return }
            if cancelled { completion.resume(throwing: CancellationError()) }
            else if invalidResponse { completion.resume(throwing: Unavailable()) }
            else if let error { completion.resume(throwing: error) }
            else { completion.resume(with: Swift.Result { try reader.payload() }) }
        }
    }

    struct ScriptReader {
        private static let closingTag = Data("</script>".utf8)
        private let assignments: [Data]
        private let boundaryLength: Int
        private var tail = Data()
        private var script = Data()
        private var foundAssignment = false
        private var end: Int?
        private var received = 0

        init(marker: String) {
            assignments = [Data("var \(marker) = ".utf8), Data("window[\"\(marker)\"] = ".utf8)]
            boundaryLength = max(assignments[0].count, assignments[1].count) - 1
        }

        static func payload(from html: Data, marker: String) throws -> Data {
            guard html.count <= maximumBytes else { throw Unavailable() }
            var reader = Self(marker: marker)
            var start = html.startIndex
            while start < html.endIndex {
                let end = min(start + 64 * 1024, html.endIndex)
                try reader.append(html[start..<end])
                start = end
            }
            return try reader.payload()
        }

        mutating func append(_ chunk: Data) throws {
            guard chunk.count <= maximumBytes - received else { throw Unavailable() }
            received += chunk.count
            // Still count bytes after the script, so a response above the cap cannot succeed.
            guard end == nil else { return }
            let start: Int
            if foundAssignment {
                start = max(0, script.count - Self.closingTag.count + 1)
                script.append(chunk)
            } else {
                let marker: Range<Int>?
                if tail.isEmpty {
                    marker = assignment(in: chunk)
                } else {
                    let boundary = tail + chunk.prefix(boundaryLength)
                    marker = assignment(in: boundary).map {
                        let offset = chunk.startIndex - tail.count
                        return ($0.lowerBound + offset)..<($0.upperBound + offset)
                    } ?? assignment(in: chunk)
                }
                guard let marker else {
                    tail = chunk.count >= boundaryLength ? Data(chunk.suffix(boundaryLength))
                        : Data((tail + chunk).suffix(boundaryLength))
                    return
                }
                script.append(chunk[marker.upperBound...])
                tail = Data()
                foundAssignment = true
                start = 0
            }
            end = script.range(of: Self.closingTag, in: start..<script.endIndex)?.lowerBound
        }

        func payload() throws -> Data {
            guard let end, let payload = jsonObject(in: script[..<end]) else { throw Unavailable() }
            return payload
        }

        private func assignment(in bytes: Data) -> Range<Int>? {
            assignments.compactMap { bytes.range(of: $0) }.min { $0.lowerBound < $1.lowerBound }
        }
    }

    private static func jsonObject(in script: Data) -> Data? {
        // The script may run additional JavaScript after the JSON assignment.
        guard let start = script.firstIndex(where: { ![9, 10, 13, 32].contains($0) }),
              script[start] == 123 else { return nil }
        return script.withUnsafeBytes { bytes in
            var depth = 0
            var quoted = false
            var escaped = false
            for index in (start - script.startIndex)..<bytes.count {
                let byte = bytes[index]
                if quoted {
                    if escaped { escaped = false }
                    else if byte == 92 { escaped = true }
                    else if byte == 34 { quoted = false }
                } else if byte == 123 {
                    depth += 1
                } else if byte == 125 {
                    depth -= 1
                    if depth == 0 { return script[start...(script.startIndex + index)] }
                } else if byte == 34 {
                    quoted = true
                }
            }
            return nil
        }
    }

    private static func label(_ value: String?, limit: Int) -> String? {
        guard let text = value?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty,
              !["[private video]", "[deleted video]"].contains(text.lowercased()) else { return nil }
        return String(text.prefix(limit))
    }

    private static func validID(_ value: String, minimum: Int, maximum: Int) -> Bool {
        (minimum...maximum).contains(value.utf8.count) && value.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }
    }

    private static func duration(_ value: String?) -> Double? {
        guard let parts = value?.split(separator: ":", omittingEmptySubsequences: false), (2...3).contains(parts.count)
        else { return nil }
        var seconds = 0
        for (index, part) in parts.enumerated() {
            guard let component = Int(part), (0...(index == 0 ? 9_999 : 59)).contains(component) else { return nil }
            seconds = seconds * 60 + component
        }
        return seconds > 0 ? Double(seconds) : nil
    }

    private static func count(_ value: String?) -> Int? {
        guard let part = value?.split(separator: " ").first,
              part.utf8.allSatisfy({ (48...57).contains($0) || $0 == 44 }),
              let count = Int(part.replacingOccurrences(of: ",", with: "")), count > 0 else { return nil }
        return count
    }

    private struct Text: Decodable {
        struct Run: Decodable { let text: String }
        let simpleText: String?
        let runs: [Run]?
        let content: String?
        var value: String? { simpleText ?? content ?? runs?.map(\.text).joined() }
    }

    private struct SearchPage: Decodable {
        private enum Key: String, CodingKey {
            case contents, twoColumnSearchResultsRenderer, primaryContents, sectionListRenderer
            case itemSectionRenderer, continuationItemRenderer, continuationItemViewModel
        }

        let results: SearchResults

        init(from decoder: Decoder) throws {
            guard let kind = decoder.userInfo[searchKind] as? Kind else { throw Unavailable() }
            let list = try decoder.container(keyedBy: Key.self)
                .nestedContainer(keyedBy: Key.self, forKey: .contents)
                .nestedContainer(keyedBy: Key.self, forKey: .twoColumnSearchResultsRenderer)
                .nestedContainer(keyedBy: Key.self, forKey: .primaryContents)
                .nestedContainer(keyedBy: Key.self, forKey: .sectionListRenderer)
            var sections = try list.nestedUnkeyedContainer(forKey: .contents)
            var items: [Result] = []
            var seen = Set<String>()
            var hasContinuation = false
            while !sections.isAtEnd {
                let section = try sections.nestedContainer(keyedBy: Key.self)
                let renderer = try section.decodeIfPresent(Presence.self, forKey: .continuationItemRenderer)
                let viewModel = try section.decodeIfPresent(Presence.self, forKey: .continuationItemViewModel)
                if renderer != nil || viewModel != nil { hasContinuation = true }
                guard section.contains(.itemSectionRenderer), try !section.decodeNil(forKey: .itemSectionRenderer) else {
                    continue
                }
                var rows = try section.nestedContainer(keyedBy: Key.self, forKey: .itemSectionRenderer)
                    .nestedUnkeyedContainer(forKey: .contents)
                while !rows.isAtEnd {
                    let row = try rows.decode(Row.self)
                    guard items.count < resultLimit else { continue }
                    let item = kind == .video ? row.videoRenderer?.result
                        : (row.playlistRenderer?.result ?? row.lockupViewModel?.playlist)
                    if let item, seen.insert(item.id).inserted { items.append(item) }
                }
            }
            // Validate every row before returning so malformed metadata still uses the fallback.
            guard !items.isEmpty else { throw Unavailable() }
            results = .init(items: items, hasMore: items.count < resultLimit && hasContinuation)
        }
    }

    private struct Presence: Decodable {}

    private struct Row: Decodable {
        let videoRenderer: Video?
        let playlistRenderer: Playlist?
        let lockupViewModel: Lockup?
    }

    private struct Video: Decodable {
        struct Badge: Decodable {
            struct Metadata: Decodable { let style: String? }
            let metadataBadgeRenderer: Metadata?
        }
        struct Overlay: Decodable {
            struct TimeStatus: Decodable { let style: String? }
            let thumbnailOverlayTimeStatusRenderer: TimeStatus?
        }

        let videoId: String
        let title: Text
        let ownerText: Text?
        let shortBylineText: Text?
        let lengthText: Text?
        let badges: [Badge]?
        let thumbnailOverlays: [Overlay]?

        var result: Result? {
            guard validID(videoId, minimum: 11, maximum: 11),
                  let name = label(title.value, limit: 300),
                  let length = duration(lengthText?.value),
                  badges?.contains(where: { $0.metadataBadgeRenderer?.style == "BADGE_STYLE_TYPE_LIVE_NOW"
                      || $0.metadataBadgeRenderer?.style == "BADGE_STYLE_TYPE_PREMIUM"
                      || $0.metadataBadgeRenderer?.style == "BADGE_STYLE_TYPE_MEMBERS_ONLY" }) != true,
                  thumbnailOverlays?.contains(where: {
                      let style = $0.thumbnailOverlayTimeStatusRenderer?.style
                      return style == "LIVE" || style == "UPCOMING"
                  }) != true else { return nil }
            return .init(id: videoId, title: name, creator: label((ownerText ?? shortBylineText)?.value, limit: 150),
                         duration: length, trackCount: nil)
        }
    }

    private struct Playlist: Decodable {
        let playlistId: String
        let title: Text
        let shortBylineText: Text?
        let videoCount: String?

        var result: Result? {
            guard validID(playlistId, minimum: 8, maximum: 128),
                  let name = label(title.value, limit: 300) else { return nil }
            return .init(id: playlistId, title: name, creator: label(shortBylineText?.value, limit: 150),
                         duration: nil, trackCount: count(videoCount))
        }
    }

    private struct Lockup: Decodable {
        struct Metadata: Decodable {
            struct Model: Decodable {
                struct Content: Decodable {
                    struct View: Decodable {
                        struct Row: Decodable {
                            struct Part: Decodable { let text: Text? }
                            let metadataParts: [Part]?
                        }
                        let metadataRows: [Row]
                    }
                    let contentMetadataViewModel: View?
                }
                let title: Text
                let metadata: Content?
            }
            let lockupMetadataViewModel: Model
        }
        struct Image: Decodable {
            struct Collection: Decodable {
                struct Primary: Decodable {
                    struct Thumbnail: Decodable {
                        struct Overlay: Decodable {
                            struct View: Decodable {
                                struct Badge: Decodable {
                                    struct View: Decodable { let text: String? }
                                    let thumbnailBadgeViewModel: View?
                                }
                                let thumbnailBadges: [Badge]?
                            }
                            let thumbnailOverlayBadgeViewModel: View?
                        }
                        let overlays: [Overlay]?
                    }
                    let thumbnailViewModel: Thumbnail?
                }
                let primaryThumbnail: Primary?
            }
            let collectionThumbnailViewModel: Collection?
        }

        let contentId: String
        let contentType: String
        let metadata: Metadata
        let contentImage: Image?

        var playlist: Result? {
            guard contentType == "LOCKUP_CONTENT_TYPE_PLAYLIST", validID(contentId, minimum: 8, maximum: 128),
                  let name = label(metadata.lockupMetadataViewModel.title.value, limit: 300) else { return nil }
            let rows = metadata.lockupMetadataViewModel.metadata?.contentMetadataViewModel?.metadataRows
            let author = rows?.first?.metadataParts?.first?.text?.value
            let badges = contentImage?.collectionThumbnailViewModel?.primaryThumbnail?.thumbnailViewModel?.overlays
            let numberOfTracks = badges?.compactMap { overlay in
                overlay.thumbnailOverlayBadgeViewModel?.thumbnailBadges?.compactMap {
                    count($0.thumbnailBadgeViewModel?.text)
                }.first
            }.first
            return .init(id: contentId, title: name, creator: label(author, limit: 150),
                         duration: nil, trackCount: numberOfTracks)
        }

    }

    private struct WatchPage: Decodable {
        struct Status: Decodable { let status: String }
        struct Details: Decodable {
            let videoId: String
            let title: String
            let author: String?
            let lengthSeconds: String?
            let isPrivate: Bool?
            let isLive: Bool?
            let isUpcoming: Bool?
        }
        let playabilityStatus: Status
        let videoDetails: Details?
    }
}
