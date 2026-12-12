import AVFoundation
import SwiftUI

enum MusicSongSortField: String, CaseIterable {
    case title = "Titre"
    case duration = "Durée"
    case artist = "Artiste"
    case album = "Album"
    case genre = "Genre"
    case favorite = "Favoris"

    var needsTags: Bool { self == .album || self == .genre }

    var title: String {
        switch self {
        case .title: String(localized: "Title")
        case .duration: String(localized: "Duration")
        case .artist: String(localized: "Artist")
        case .album: "Album"
        case .genre: "Genre"
        case .favorite: String(localized: "Favorites")
        }
    }
}

struct MusicSongsList<Rows: View>: View {
    let tracks: [MusicTrack]
    let favoriteIDs: Set<String>
    @ObservedObject var offline: MusicOfflineDownloads
    let query: String
    let onlyFavorites: Bool
    let field: MusicSongSortField
    let descending: Bool
    @Binding var visibleCount: Int?
    @ViewBuilder var rows: ([MusicTrack], [String: String]) -> Rows
    @State private var loadedMetadata: LoadedMetadata?

    var body: some View {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidates = onlyFavorites ? tracks.filter { favoriteIDs.contains($0.id) } : tracks
        let request = metadataRequest(for: candidates, query: term)
        let tags = loadedMetadata?.request == request ? loadedMetadata?.tags : nil
        let isLoading = request != nil && tags == nil
        let visible = isLoading && field.needsTags ? [] : orderedTracks(candidates, query: term, tags: tags ?? [:])

        Group {
            if visible.isEmpty {
                if isLoading {
                    ProgressView(String(localized: "Loading metadata…")).controlSize(.small)
                } else if term.isEmpty {
                    ContentUnavailableView(tracks.isEmpty ? String(localized: "No Songs") : String(localized: "No Favorites"),
                                           systemImage: tracks.isEmpty ? "music.note" : "star")
                } else {
                    ContentUnavailableView.search(text: term)
                }
            } else {
                rows(visible, detailLabels(for: visible, tags: tags ?? [:]))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: isLoading ? nil : Optional(visible.count), initial: true) { _, count in
            visibleCount = count
        }
        .task(id: request) {
            guard let request else { loadedMetadata = nil; return }
            guard request != loadedMetadata?.request else { return }
            await loadMetadata(request)
        }
    }

    private struct MetadataRequest: Equatable {
        let ids: [String]
        let completedPlaylistID: UUID?
    }

    private struct LoadedMetadata {
        let request: MetadataRequest
        let tags: [String: MusicSongTags]
    }

    private func metadataRequest(for tracks: [MusicTrack], query: String) -> MetadataRequest? {
        guard !tracks.isEmpty, field.needsTags || !query.isEmpty else { return nil }
        let completion = offline.progress?.phase == .completed ? offline.progress?.playlistID : nil
        return MetadataRequest(ids: tracks.map(\.id), completedPlaylistID: completion)
    }

    private func orderedTracks(_ tracks: [MusicTrack], query: String,
                               tags: [String: MusicSongTags]) -> [MusicTrack] {
        let matches = query.isEmpty ? tracks : tracks.filter { track in
            track.title.localizedStandardContains(query)
                || track.artist?.localizedStandardContains(query) == true
                || tags[track.id]?.album.localizedStandardContains(query) == true
                || tags[track.id]?.genre.localizedStandardContains(query) == true
        }
        return matches.sorted { lhs, rhs in
            let result: ComparisonResult
            switch field {
            case .title:
                result = lhs.title.localizedStandardCompare(rhs.title)
            case .artist:
                result = (lhs.artist ?? "").localizedStandardCompare(rhs.artist ?? "")
            case .duration:
                result = ComparableComparator<Double>().compare(lhs.duration ?? -1, rhs.duration ?? -1)
            case .album:
                result = (tags[lhs.id]?.album ?? "").localizedStandardCompare(tags[rhs.id]?.album ?? "")
            case .genre:
                result = (tags[lhs.id]?.genre ?? "").localizedStandardCompare(tags[rhs.id]?.genre ?? "")
            case .favorite:
                result = ComparableComparator<Int>().compare(favoriteIDs.contains(lhs.id) ? 1 : 0,
                                                              favoriteIDs.contains(rhs.id) ? 1 : 0)
            }
            if result == .orderedSame {
                return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
            }
            return result == (descending ? .orderedDescending : .orderedAscending)
        }
    }

    private func detailLabels(for tracks: [MusicTrack], tags: [String: MusicSongTags]) -> [String: String] {
        guard field.needsTags else { return [:] }
        var labels: [String: String] = [:]
        for track in tracks {
            guard let tags = tags[track.id] else { continue }
            let value = field == .album ? tags.album : tags.genre
            guard !value.isEmpty else { continue }
            labels[track.id] = if let artist = track.artist, !artist.isEmpty {
                "\(artist) · \(value)"
            } else {
                value
            }
        }
        return labels
    }

    @MainActor private func loadMetadata(_ request: MetadataRequest) async {
        var tags: [String: MusicSongTags] = [:]
        for id in request.ids {
            guard !Task.isCancelled else { return }
            if let file = offline.file(for: id) {
                let values = await MusicSongTags.read(file)
                if !values.album.isEmpty || !values.genre.isEmpty { tags[id] = values }
            }
        }
        guard !Task.isCancelled else { return }
        loadedMetadata = LoadedMetadata(request: request, tags: tags)
    }
}

private struct MusicSongTags: Sendable {
    let album: String
    let genre: String

    private static let genreIdentifiers: Set<AVMetadataIdentifier> = [
        .quickTimeUserDataGenre, .quickTimeMetadataGenre, .iTunesMetadataUserGenre, .id3MetadataContentType
    ]

    static func read(_ file: URL) async -> Self {
        let options = MusicTools.isMPEG4(file) ? [AVURLAssetOverrideMIMETypeKey: "audio/mp4"] : nil
        let asset = AVURLAsset(url: file, options: options)
        let metadata = (try? await asset.load(.metadata)) ?? []
        let album = metadata.first { $0.commonKey == .commonKeyAlbumName }
        let genre = metadata.first { $0.identifier.map(genreIdentifiers.contains) == true }
        return await Self(album: text(album), genre: text(genre))
    }

    private static func text(_ item: AVMetadataItem?) async -> String {
        guard let item, let value = try? await item.load(.stringValue) else { return "" }
        return String(value.trimmingCharacters(in: .whitespacesAndNewlines).prefix(300))
    }
}
