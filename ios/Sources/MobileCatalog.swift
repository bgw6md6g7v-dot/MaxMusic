import Foundation

struct MobileCatalogTrack: Identifiable, Decodable, Equatable, Sendable {
    let id: UUID
    let title: String
    let creator: String?
    let url: URL
    let license: String
    let licenseVersion: String?
    let filetype: String?
    let source: String
    let category: String?
    let landingURL: URL?
    let licenseURL: URL?

    private enum CodingKeys: String, CodingKey {
        case id, title, creator, url, license, filetype, source, category
        case licenseVersion = "license_version"
        case landingURL = "foreign_landing_url"
        case licenseURL = "license_url"
    }

    private static let editableLicenses: Set<String> = ["pdm", "cc0", "by", "by-sa", "by-nc", "by-nc-sa"]
    private static let audioFormats: Set<String> = ["mp3", "mp32", "m4a", "aac", "wav", "flac", "caf", "aiff"]

    var isPlayable: Bool {
        let format = filetype?.lowercased()
        return Self.editableLicenses.contains(license)
            && (Self.audioFormats.contains(url.pathExtension.lowercased()) || format.map(Self.audioFormats.contains) == true)
            && url.scheme?.lowercased() == "https"
            && url.host != nil && url.user == nil && url.password == nil && url.port == nil
            && category == "music"
    }

    var licenseLabel: String {
        switch license {
        case "pdm": String(localized: "Public domain")
        case "cc0": "CC0"
        default: "CC " + license.uppercased() + (licenseVersion.map { " " + $0 } ?? "")
        }
    }

    var attribution: String {
        [creator?.trimmingCharacters(in: .whitespacesAndNewlines), licenseLabel, source]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }

    var sourcePage: URL? { Self.publicPage(landingURL) }
    var licensePage: URL? { Self.publicPage(licenseURL) }

    var downloadAttribution: String {
        [attribution, sourcePage?.absoluteString, licensePage?.absoluteString]
            .compactMap { $0 }
            .joined(separator: " · ")
    }

    private static func publicPage(_ value: URL?) -> URL? {
        guard let value, value.scheme == "https", value.host != nil,
              value.user == nil, value.password == nil, value.port == nil else { return nil }
        return value
    }
}

enum MobileCatalog {
    private struct SearchResult: Decodable {
        let results: [MobileCatalogTrack]
    }

    enum Failure: LocalizedError {
        case unavailable
        case limited
        case unsupported

        var errorDescription: String? {
            switch self {
            case .unavailable: String(localized: "The catalog is temporarily unavailable.")
            case .limited: String(localized: "The catalog is limiting searches. Try again in a moment.")
            case .unsupported: String(localized: "This track is no longer available in a compatible format.")
            }
        }
    }

    private static let base = URL(string: "https://api.openverse.org/v1/audio/")!

    static func search(_ query: String) async throws -> [MobileCatalogTrack] {
        var url = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        url.queryItems = [
            .init(name: "q", value: query),
            .init(name: "category", value: "music"),
            .init(name: "license", value: "pdm,cc0,by,by-sa,by-nc,by-nc-sa"),
            .init(name: "page_size", value: "20")
        ]
        let page: SearchResult = try await request(url.url!)
        var seen = Set<UUID>()
        return page.results.filter { $0.isPlayable && seen.insert($0.id).inserted }
    }

    static func track(_ id: UUID) async throws -> MobileCatalogTrack {
        let item: MobileCatalogTrack = try await request(base.appendingPathComponent(id.uuidString.lowercased(), isDirectory: true))
        guard item.id == id, item.isPlayable else { throw Failure.unsupported }
        return item
    }

    private static func request<T: Decodable>(_ url: URL) async throws -> T {
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1"
        request.setValue("MaxMusic/" + version, forHTTPHeaderField: "User-Agent")
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForResource = 15
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse,
              http.url?.scheme == "https", http.url?.host == "api.openverse.org" else { throw Failure.unavailable }
        if http.statusCode == 429 { throw Failure.limited }
        let limit = 2_097_152
        guard http.statusCode == 200, http.expectedContentLength <= limit else { throw Failure.unavailable }
        var data = Data()
        if http.expectedContentLength > 0 { data.reserveCapacity(Int(http.expectedContentLength)) }
        for try await byte in bytes {
            guard data.count < limit else { throw Failure.unavailable }
            data.append(byte)
        }
        return try JSONDecoder().decode(T.self, from: data)
    }
}
