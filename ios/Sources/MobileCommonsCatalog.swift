import Foundation

enum MobileCommonsCatalog {
    struct Track: Identifiable, Equatable, Sendable {
        let id: UUID
        let title: String
        let creator: String?
        let url: URL
        let licenseLabel: String
        let pageURL: URL
        let licenseURL: URL?

        var attribution: String {
            [creator, licenseLabel, "Wikimedia Commons"].compactMap { $0 }.joined(separator: " · ")
        }

        var downloadAttribution: String {
            [attribution, pageURL.absoluteString, licenseURL?.absoluteString]
                .compactMap { $0 }
                .joined(separator: " · ")
        }
    }

    enum Failure: LocalizedError {
        case unavailable
        case limited
        case unsupported

        var errorDescription: String? {
            switch self {
            case .unavailable: String(localized: "Wikimedia Commons is temporarily unavailable.")
            case .limited: String(localized: "Wikimedia Commons is limiting searches. Try again in a moment.")
            case .unsupported: String(localized: "This Wikimedia Commons track is no longer available in a supported format or under a supported license.")
            }
        }
    }

    private struct Response: Decodable {
        struct Query: Decodable { let pages: [Page]? }
        struct APIError: Decodable { let code: String }

        let query: Query?
        let error: APIError?
    }

    private struct Page: Decodable {
        let pageid: UInt64?
        let ns: Int?
        let index: Int?
        let title: String?
        let imageinfo: [FileInfo]?
    }

    private struct FileInfo: Decodable {
        struct Field: Decodable {
            let value: String
        }

        let url: String?
        let size: Int64?
        let mime: String?
        let extmetadata: [String: Field]?
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    private static let endpoint = URL(string: "https://commons.wikimedia.org/w/api.php")!
    private static let maxResults = 20
    private static let maxResponseBytes = 256 * 1_024
    private static let maxFileKiB = 128 * 1_024

    // UUIDv8 with a 10-byte provider namespace and the MediaWiki page ID in the final six bytes.
    private static let idPrefix: [UInt8] = [0x4d, 0x4d, 0x43, 0x57, 0x4b, 0x57, 0x8b, 0x31, 0xba, 0x4e]

    static func contains(_ id: UUID) -> Bool {
        pageID(for: id) != nil
    }

    static func search(_ query: String) async throws -> [Track] {
        let cleaned = String(query.unicodeScalars.prefix(160))
            .replacingOccurrences(of: #"[^\p{L}\p{M}\p{N}\s’']"#, with: " ", options: .regularExpression)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        guard !cleaned.isEmpty else { return [] }

        let pages = try await request([
            .init(name: "generator", value: "search"),
            .init(name: "gsrnamespace", value: "6"),
            .init(name: "gsrlimit", value: String(maxResults)),
            .init(name: "gsrsearch", value: #"\#(cleaned) deepcat:"Audio files of music" filemime:"audio/mpeg" filesize:<\#(maxFileKiB)"#)
        ])
        return pages.sorted { ($0.index ?? .max) < ($1.index ?? .max) }.compactMap(makeTrack)
    }

    static func track(_ id: UUID) async throws -> Track {
        guard let pageID = pageID(for: id) else { throw Failure.unsupported }
        let pages = try await request([.init(name: "pageids", value: String(pageID))])
        guard let page = pages.first(where: { $0.pageid == pageID }),
              let track = makeTrack(page) else { throw Failure.unsupported }
        return track
    }

    private static func pageID(for id: UUID) -> UInt64? {
        withUnsafeBytes(of: id.uuid) { bytes in
            guard bytes.count == 16, bytes.starts(with: idPrefix) else { return nil }
            let value = bytes.suffix(6).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            return value > 0 ? value : nil
        }
    }

    private static func identifier(for pageID: UInt64) -> UUID {
        let bytes = idPrefix + stride(from: 40, to: -1, by: -8).map { UInt8(truncatingIfNeeded: pageID >> $0) }
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    private static func makeTrack(_ page: Page) -> Track? {
        guard page.ns == 6, let pageID = page.pageid, pageID > 0, pageID < (1 << 48),
              let file = page.imageinfo?.first, let size = file.size, size > 0,
              size <= Int64(maxFileKiB) * 1_024, file.mime == "audio/mpeg",
              let rawURL = file.url, let audioURL = originalAudioURL(rawURL),
              let metadata = file.extmetadata, metadata["Restrictions"]?.value.isEmpty != false,
              let (license, licenseURL) = acceptedLicense(metadata),
              let pageURL = URL(string: "https://commons.wikimedia.org/?curid=\(pageID)") else { return nil }

        let creator = plainText(metadata["Attribution"]?.value, limit: 360)
            ?? plainText(metadata["Artist"]?.value, limit: 360)
        if (licenseURL?.path.hasPrefix("/licenses/") == true || metadata["AttributionRequired"]?.value == "true"),
           creator == nil { return nil }

        let filename = String(page.title?.dropFirst("File:".count) ?? "")
        let fallback = (filename as NSString).deletingPathExtension.replacingOccurrences(of: "_", with: " ")
        guard let title = plainText(metadata["ObjectName"]?.value, limit: 180)
                ?? plainText(fallback, limit: 180) else { return nil }

        return Track(id: identifier(for: pageID), title: title, creator: creator, url: audioURL,
                     licenseLabel: license, pageURL: pageURL, licenseURL: licenseURL)
    }

    private static func originalAudioURL(_ raw: String) -> URL? {
        guard var url = URLComponents(string: raw), url.scheme == "https", url.host == "upload.wikimedia.org",
              url.port == nil, url.user == nil, url.password == nil, url.fragment == nil,
              url.path.hasPrefix("/wikipedia/commons/"),
              url.path.components(separatedBy: "/").count == 6,
              (url.path as NSString).pathExtension.lowercased() == "mp3" else { return nil }
        url.query = nil
        return url.url
    }

    private static func acceptedLicense(_ metadata: [String: FileInfo.Field]) -> (String, URL?)? {
        let code = metadata["License"]?.value.lowercased() ?? ""
        if code == "pd" || code == "pdm" { return (String(localized: "Public domain"), nil) }
        if code == "cc0" { return ("CC0", URL(string: "https://creativecommons.org/publicdomain/zero/1.0/")) }

        let shareAlike = code.hasPrefix("cc-by-sa-")
        let prefix = shareAlike ? "cc-by-sa-" : "cc-by-"
        let version = String(code.dropFirst(prefix.count))
        guard code.hasPrefix(prefix), ["1.0", "2.0", "2.5", "3.0", "4.0"].contains(version),
              let external = metadata["LicenseUrl"]?.value,
              let provided = URLComponents(string: external),
              ["http", "https"].contains(provided.scheme ?? ""),
              provided.host == "creativecommons.org", provided.user == nil,
              provided.password == nil, provided.port == nil else { return nil }
        let family = shareAlike ? "by-sa" : "by"
        let licensePath = "/licenses/\(family)/\(version)"
        // Commons may link a localized deed. License ports are excluded because they differ.
        let suffix = provided.path.dropFirst(licensePath.count)
        guard provided.path.hasPrefix(licensePath),
              suffix.isEmpty || suffix == "/" || suffix.hasPrefix("/deed.") else { return nil }
        return ("CC \(family.uppercased()) \(version)", URL(string: "https://creativecommons.org\(licensePath)/"))
    }

    private static let numericEntity = try! NSRegularExpression(pattern: #"&#(x[0-9a-f]{1,6}|[0-9]{1,7});"#, options: .caseInsensitive)

    private static func plainText(_ value: String?, limit: Int) -> String? {
        guard let value else { return nil }
        var text = String(value.unicodeScalars.prefix(4_096))
            .replacingOccurrences(of: #"<(?:br\b[^>]*|/(?:p|div|li))>"#, with: " ", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"<[^>]*>"#, with: "", options: .regularExpression)
        let entityMatches = numericEntity.matches(in: text, range: NSRange(text.startIndex..., in: text))
        for match in entityMatches.reversed() {
            guard let whole = Range(match.range, in: text), let digits = Range(match.range(at: 1), in: text) else { continue }
            let number = text[digits]
            let hex = number.first?.lowercased() == "x"
            if let value = UInt32(hex ? number.dropFirst() : number, radix: hex ? 16 : 10),
               let scalar = Unicode.Scalar(value) {
                text.replaceSubrange(whole, with: String(scalar))
            }
        }
        for (escaped, decoded) in [
            ("&quot;", "\""), ("&apos;", "'"), ("&lt;", "<"), ("&gt;", ">"), ("&nbsp;", " "), ("&amp;", "&")
        ] {
            text = text.replacingOccurrences(of: escaped, with: decoded)
        }
        text = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !text.isEmpty else { return nil }
        return String(text.prefix(limit))
    }

    private static func request(_ parameters: [URLQueryItem]) async throws -> [Page] {
        var url = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)!
        url.queryItems = parameters + [
            .init(name: "action", value: "query"),
            .init(name: "format", value: "json"),
            .init(name: "formatversion", value: "2"),
            .init(name: "prop", value: "imageinfo"),
            .init(name: "iiprop", value: "url|size|mime|extmetadata"),
            .init(name: "iiextmetadatafilter", value: "ObjectName|Artist|License|LicenseUrl|Attribution|AttributionRequired|Restrictions"),
            .init(name: "iilocalonly", value: "1")
        ]
        guard let requestURL = url.url else { throw Failure.unavailable }
        var request = URLRequest(url: requestURL, timeoutInterval: 12)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1"
        request.setValue("MaxMusic/\(version) (native Wikimedia Commons catalog)", forHTTPHeaderField: "User-Agent")

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForResource = 16
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request, delegate: NoRedirects())
        guard let http = response as? HTTPURLResponse, http.url == requestURL else { throw Failure.unavailable }
        if http.statusCode == 429 || http.statusCode == 503 { throw Failure.limited }
        guard http.statusCode == 200, http.expectedContentLength <= maxResponseBytes,
              http.mimeType == "application/json" else { throw Failure.unavailable }

        var data = Data()
        if http.expectedContentLength > 0 { data.reserveCapacity(Int(http.expectedContentLength)) }
        for try await byte in bytes {
            guard data.count < maxResponseBytes else { throw Failure.unavailable }
            data.append(byte)
        }
        try Task.checkCancellation()
        guard let result = try? JSONDecoder().decode(Response.self, from: data) else { throw Failure.unavailable }
        if let error = result.error {
            if ["maxlag", "ratelimited", "search-backend-error"].contains(error.code) { throw Failure.limited }
            throw Failure.unavailable
        }
        return Array((result.query?.pages ?? []).prefix(maxResults))
    }
}
