import Foundation

enum MusicSearchScope: String, CaseIterable {
    case tracks = "Titres"
    case playlists = "Playlists"

    var title: String {
        switch self {
        case .tracks: String(localized: "Tracks")
        case .playlists: "Playlists"
        }
    }
}

struct MusicYouTubePlaylist: Identifiable {
    let id: String
    let title: String
    let author: String?
    let trackCount: Int?
}

struct MusicYouTubePlaylistPreview: Identifiable, Codable {
    let id: String
    let title: String
    let tracks: [MusicTrack]
    let isTruncated: Bool
}

struct MusicYouTubePlaylistCache {
    let file: URL
    private static let maximumBytes = 512 * 1_024
    private static let lifetime: TimeInterval = 5 * 60

    func load(_ id: String) -> MusicYouTubePlaylistPreview? {
        // Construct a fresh URL so Foundation does not reuse cached resource values after replacement.
        let current = URL(fileURLWithPath: file.path)
        guard let meta = try? current.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]),
              meta.isRegularFile == true, meta.isSymbolicLink != true, let date = meta.contentModificationDate,
              (0..<Self.lifetime).contains(Date().timeIntervalSince(date)),
              let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        guard let bytes = try? handle.read(upToCount: Self.maximumBytes + 1), bytes.count <= Self.maximumBytes,
              let preview = try? JSONDecoder().decode(MusicYouTubePlaylistPreview.self, from: bytes),
              preview.id == id, (1...MusicYouTubeSearch.trackLimit).contains(preview.tracks.count),
              preview.tracks.allSatisfy({ MusicTrack.canonicalURL(for: $0.id) != nil }) else { return nil }
        return preview
    }

    func save(_ preview: MusicYouTubePlaylistPreview) {
        guard let data = try? JSONEncoder().encode(preview), data.count <= Self.maximumBytes else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }
}

enum MusicYouTubeSearch {
    static let resultLimit = 20
    static let trackLimit = MusicPlaylistTransfer.maximumTracks

    private struct Entry: Decodable {
        let id: String
        let title: String
        let url: String?
        let ie_key: String?
        let channel: String?
        let uploader: String?
        let duration: Double?
        let live_status: String?
        let availability: String?
        let playlist_count: Int?
        let playlist_title: String?
    }

    static func searchURL(for query: String) -> String {
        var url = URLComponents()
        url.scheme = "https"
        url.host = "www.youtube.com"
        url.path = "/results"
        // ytsearch uses the Videos filter. The search-URL extractor accepts Playlists.
        url.queryItems = [URLQueryItem(name: "search_query", value: query),
                          URLQueryItem(name: "sp", value: "EgIQAw==")]
        url.percentEncodedQuery = url.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return url.string ?? ""
    }

    static func playlistID(from input: String) -> String? {
        guard let link = URLComponents(string: input),
              let host = link.host?.lowercased(),
              ["youtube.com", "www.youtube.com", "m.youtube.com", "music.youtube.com", "youtu.be"].contains(host),
              ["http", "https"].contains(link.scheme?.lowercased() ?? ""),
              link.user == nil, link.password == nil, link.port == nil,
              link.path == "/playlist" || link.path == "/watch" ||
                host == "youtu.be" && link.path.split(separator: "/").count == 1
        else { return nil }

        let ids = (link.queryItems ?? []).filter { $0.name == "list" }
        guard ids.count == 1, let id = ids[0].value, playlistURL(for: id) != nil else { return nil }
        return id
    }

    static func playlistURL(for id: String) -> String? {
        guard (8...128).contains(id.utf8.count),
              id.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) ||
                                  (48...57).contains($0) || $0 == 45 || $0 == 95 })
        else { return nil }
        return "https://www.youtube.com/playlist?list=\(id)"
    }

    static func summaries(from data: Data) -> [MusicYouTubePlaylist] {
        let decoder = JSONDecoder()
        var ids: Set<String> = []
        return data.split(separator: 10, maxSplits: resultLimit).prefix(resultLimit).compactMap { line in
            guard let entry = try? decoder.decode(Entry.self, from: line),
                  entry.ie_key == "YoutubeTab", let link = entry.url,
                  playlistID(from: link) == entry.id, let title = title(entry.title), ids.insert(entry.id).inserted
            else { return nil }
            return MusicYouTubePlaylist(id: entry.id, title: title, author: author(entry),
                                        trackCount: entry.playlist_count.flatMap { $0 > 0 ? $0 : nil })
        }
    }

    static func tracks(from data: Data) -> [MusicTrack] {
        let decoder = JSONDecoder()
        var ids: Set<String> = []
        return data.split(separator: 10, maxSplits: resultLimit).prefix(resultLimit).compactMap { line in
            guard let entry = try? decoder.decode(Entry.self, from: line),
                  let track = track(entry), ids.insert(track.id).inserted else { return nil }
            return track
        }
    }

    static func preview(from data: Data, id: String, fallbackTitle: String) -> MusicYouTubePlaylistPreview? {
        guard playlistURL(for: id) != nil else { return nil }
        let decoder = JSONDecoder()
        let rows = data.split(separator: 10, maxSplits: trackLimit + 1).prefix(trackLimit + 1)
        var ids: Set<String> = []
        var tracks: [MusicTrack] = []
        var name: String?
        var truncated = rows.count > trackLimit
        for line in rows {
            guard let entry = try? decoder.decode(Entry.self, from: line) else { continue }
            if name == nil { name = entry.playlist_title.flatMap(title) }
            if let count = entry.playlist_count, count > trackLimit { truncated = true }
            guard tracks.count < trackLimit, let track = track(entry), ids.insert(track.id).inserted else { continue }
            tracks.append(track)
        }
        guard !tracks.isEmpty else { return nil }
        return MusicYouTubePlaylistPreview(id: id, title: name ?? fallbackTitle, tracks: tracks, isTruncated: truncated)
    }

    private static func title(_ text: String) -> String? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : String(value.prefix(300))
    }

    private static func author(_ entry: Entry) -> String? {
        (entry.channel ?? entry.uploader).map { String($0.prefix(150)) }
    }

    private static func track(_ entry: Entry) -> MusicTrack? {
        guard MusicTrack.canonicalURL(for: entry.id) != nil,
              entry.ie_key == nil || entry.ie_key == "Youtube",
              entry.live_status != "is_live", entry.live_status != "is_upcoming",
              !["private", "premium_only", "subscriber_only", "needs_auth"].contains(entry.availability ?? ""),
              let name = title(entry.title),
              !["[private video]", "[deleted video]"].contains(name.lowercased()) else { return nil }
        return MusicTrack(id: entry.id, title: name, artist: author(entry), duration: entry.duration)
    }
}
