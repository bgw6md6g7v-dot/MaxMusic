import Foundation

struct MobileAudiusTrack: Identifiable, Equatable, Sendable {
    let id: UUID
    let title: String
    let creator: String?
    let url: URL
    let downloadURL: URL?

    var attribution: String {
        creator.map { $0 + " · Audius" } ?? "Audius"
    }
}

struct MobileAudiusPlaylist: Identifiable, Sendable {
    let id: String
    let title: String
    let attribution: String
}

enum MobileAudiusCatalog {
    enum Failure: LocalizedError {
        case invalidQuery
        case unavailable
        case rateLimited
        case unavailableTrack
        case unavailablePlaylist
        case playlistTooLarge

        var errorDescription: String? {
            switch self {
            case .invalidQuery: String(localized: "Enter a track title or artist name.")
            case .unavailable: String(localized: "The Audius catalog is temporarily unavailable.")
            case .rateLimited: String(localized: "Audius is limiting searches. Try again in a moment.")
            case .unavailableTrack: String(localized: "This track is no longer playable on Audius.")
            case .unavailablePlaylist: String(localized: "This playlist is no longer public on Audius.")
            case .playlistTooLarge: String(localized: "This Audius playlist has too many tracks to display here.")
            }
        }
    }

    private struct ResultPage<Value: Decodable>: Decodable {
        let data: Value
    }

    private struct PlaylistDetails: Decodable {
        let playlist: Playlist
        let tracks: [Track]

        private enum CodingKeys: String, CodingKey { case tracks }

        init(from decoder: Decoder) throws {
            playlist = try Playlist(from: decoder)
            let content = try decoder.container(keyedBy: CodingKeys.self)
            tracks = try content.decode([Track].self, forKey: .tracks)
        }
    }

    private struct Artist: Decodable {
        let name: String?
    }

    private struct Playlist: Decodable {
        let id: String
        let playlistName: String?
        let user: Artist?
        let isPrivate: Bool?
        let isDelete: Bool?
        let isStreamGated: Bool?
        let isAlbum: Bool?

        var publicPlaylist: MobileAudiusPlaylist? {
            guard isPrivate == false, isDelete == false, isStreamGated == false, isAlbum != true,
                  MobileAudiusCatalog.validKey(id),
                  let title = MobileAudiusCatalog.label(playlistName) else { return nil }
            let attribution = MobileAudiusCatalog.label(user?.name).map { $0 + " · Audius" } ?? "Audius"
            return MobileAudiusPlaylist(id: id, title: title, attribution: attribution)
        }
    }

    private struct Track: Decodable {
        let id: String
        let title: String
        let user: Artist?
        let isAvailable: Bool?
        let isStreamable: Bool?
        let isStreamGated: Bool?
        let isUnlisted: Bool?
        let isDelete: Bool?
        let isScheduledRelease: Bool?
        let isDownloadable: Bool?
        let isDownloadGated: Bool?
        let origFilename: String?

        var publicTrack: MobileAudiusTrack? {
            guard isAvailable == true, isStreamable == true, isStreamGated == false,
                  isUnlisted == false, isDelete == false, isScheduledRelease != true,
                  let identifier = MobileAudiusCatalog.identifier(for: id),
                  let title = MobileAudiusCatalog.label(title) else { return nil }
            let endpoint = MobileAudiusCatalog.tracksBase.appending(path: id)
            let ext = origFilename.map { ($0 as NSString).pathExtension.lowercased() }
            let canDownload = isDownloadable == true && isDownloadGated == false
                && ext.map(MobileAudiusCatalog.downloadFormats.contains) == true
            return MobileAudiusTrack(id: identifier, title: title, creator: MobileAudiusCatalog.label(user?.name),
                                     url: endpoint.appending(path: "stream"),
                                     downloadURL: canDownload ? endpoint.appending(path: "download") : nil)
        }
    }

    private static let base = URL(string: "https://api.audius.co/v1")!
    private static let tracksBase = base.appending(path: "tracks")
    private static let playlistsBase = base.appending(path: "playlists")
    private static let namespace: [UInt8] = [65, 85, 68, 49] // AUD1
    private static let downloadFormats: Set<String> = ["aac", "aif", "aiff", "caf", "flac", "m4a", "m4b", "mp3", "mp4", "wav"]
    private static let resultLimit = 20
    private static let maximumResponseBytes = 512 * 1_024
    private static let maximumPlaylistResponseBytes = 4 * 1_024 * 1_024

    static func contains(_ id: UUID) -> Bool {
        trackKey(for: id) != nil
    }

    static func search(_ query: String) async throws -> [MobileAudiusTrack] {
        let result: ResultPage<[Track]> = try await request(searchURL(query, under: tracksBase))
        return publicTracks(result.data.prefix(resultLimit))
    }

    static func searchPlaylists(_ query: String) async throws -> [MobileAudiusPlaylist] {
        let result: ResultPage<[Playlist]> = try await request(searchURL(query, under: playlistsBase))
        var seen = Set<String>()
        return result.data.prefix(resultLimit).compactMap { playlist in
            guard let item = playlist.publicPlaylist, seen.insert(item.id).inserted else { return nil }
            return item
        }
    }

    static func playlistTracks(_ id: String) async throws -> [MobileAudiusTrack] {
        guard validKey(id) else { throw Failure.unavailablePlaylist }
        // Audius includes track metadata in the playlist response and does not paginate it.
        let result: ResultPage<[PlaylistDetails]> = try await request(
            playlistsBase.appending(path: id), maximumBytes: maximumPlaylistResponseBytes,
            missing: .unavailablePlaylist, oversized: .playlistTooLarge
        )
        guard let playlist = result.data.first(where: { $0.playlist.publicPlaylist?.id == id }) else {
            throw Failure.unavailablePlaylist
        }
        return publicTracks(playlist.tracks[...])
    }

    private static func searchURL(_ query: String, under base: URL) throws -> URL {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, query.utf8.count <= 200,
              query.rangeOfCharacter(from: .controlCharacters) == nil else { throw Failure.invalidQuery }
        var endpoint = URLComponents(url: base.appending(path: "search"), resolvingAgainstBaseURL: false)!
        endpoint.queryItems = [.init(name: "query", value: query), .init(name: "limit", value: String(resultLimit))]
        guard let url = endpoint.url else { throw Failure.invalidQuery }
        return url
    }

    private static func publicTracks(_ tracks: ArraySlice<Track>) -> [MobileAudiusTrack] {
        var seen = Set<UUID>()
        return tracks.compactMap { track in
            guard let item = track.publicTrack, seen.insert(item.id).inserted else { return nil }
            return item
        }
    }

    static func track(_ id: UUID) async throws -> MobileAudiusTrack {
        guard let key = trackKey(for: id) else { throw Failure.unavailableTrack }
        let result: ResultPage<Track> = try await request(tracksBase.appending(path: key))
        guard let item = result.data.publicTrack, item.id == id else { throw Failure.unavailableTrack }
        return item
    }

    private static func identifier(for key: String) -> UUID? {
        guard validKey(key) else { return nil }
        let key = Array(key.utf8)
        let bytes = namespace + key + Array(repeating: UInt8(0), count: 12 - key.count)
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    private static func trackKey(for id: UUID) -> String? {
        let bytes = withUnsafeBytes(of: id.uuid) { Array($0) }
        guard bytes.starts(with: namespace) else { return nil }
        let payload = bytes.dropFirst(namespace.count)
        let key = payload.prefix(while: isHashByte)
        guard !key.isEmpty, payload.dropFirst(key.count).allSatisfy({ $0 == 0 }) else { return nil }
        return String(decoding: key, as: UTF8.self)
    }

    private static func isHashByte(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
    }

    private static func validKey(_ value: String) -> Bool {
        (1...12).contains(value.utf8.count) && value.utf8.allSatisfy(isHashByte)
    }

    private static func label(_ value: String?) -> String? {
        guard let value else { return nil }
        let components = value.components(separatedBy: CharacterSet.whitespacesAndNewlines.union(.controlCharacters))
        let text = components.filter { !$0.isEmpty }.joined(separator: " ")
        return text.isEmpty ? nil : String(text.prefix(160))
    }

    private static func request<Value: Decodable>(_ url: URL, maximumBytes: Int = maximumResponseBytes,
                                                   missing: Failure = .unavailableTrack,
                                                   oversized: Failure = .unavailable) async throws -> Value {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForResource = 20
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url, timeoutInterval: 12)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("MaxMusic", forHTTPHeaderField: "User-Agent")
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse,
              http.url?.scheme == "https", http.url?.host == "api.audius.co" else { throw Failure.unavailable }
        if http.statusCode == 429 { throw Failure.rateLimited }
        if http.statusCode == 404 { throw missing }
        guard http.statusCode == 200 else { throw Failure.unavailable }
        guard http.expectedContentLength <= maximumBytes else { throw oversized }
        var data = Data()
        if http.expectedContentLength > 0 { data.reserveCapacity(Int(http.expectedContentLength)) }
        for try await byte in bytes {
            guard data.count < maximumBytes else { throw oversized }
            data.append(byte)
        }
        try Task.checkCancellation()
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(Value.self, from: data)
    }
}
