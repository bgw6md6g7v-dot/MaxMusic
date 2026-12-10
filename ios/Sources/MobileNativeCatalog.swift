import Foundation

/// A playlist persists only a provider-scoped ID and a title. URLs are looked up again
/// before playing or downloading, so expired URLs and withdrawn permissions are respected.
struct MobileNativeTrack: Identifiable, Sendable {
    let id: UUID
    let title: String
    let attribution: String
    let playbackURL: URL
    let downloadURL: URL?
    var downloadAttribution: String? = nil
    var sourcePage: URL? = nil
    var licensePage: URL? = nil
}

enum MobileNativeCatalog {
    private enum Source: Int, CaseIterable, Sendable {
        case audius, openverse, commons

        func search(_ query: String) async throws -> [MobileNativeTrack] {
            switch self {
            case .audius:
                try await MobileAudiusCatalog.search(query).map(Self.audiusTrack)
            case .openverse:
                try await MobileCatalog.search(query).map(Self.openverseTrack)
            case .commons:
                try await MobileCommonsCatalog.search(query).map(Self.commonsTrack)
            }
        }

        static func audiusTrack(_ track: MobileAudiusTrack) -> MobileNativeTrack {
            MobileNativeTrack(id: track.id, title: track.title, attribution: track.attribution,
                              playbackURL: track.url, downloadURL: track.downloadURL)
        }

        static func openverseTrack(_ track: MobileCatalogTrack) -> MobileNativeTrack {
            MobileNativeTrack(id: track.id, title: track.title, attribution: track.attribution,
                              playbackURL: track.url, downloadURL: track.url,
                              downloadAttribution: track.downloadAttribution,
                              sourcePage: track.sourcePage, licensePage: track.licensePage)
        }

        static func commonsTrack(_ track: MobileCommonsCatalog.Track) -> MobileNativeTrack {
            MobileNativeTrack(id: track.id, title: track.title, attribution: track.attribution,
                              playbackURL: track.url, downloadURL: track.url, downloadAttribution: track.downloadAttribution,
                              sourcePage: track.pageURL, licensePage: track.licenseURL)
        }
    }

    struct SearchResults: Sendable {
        let tracks: [MobileNativeTrack]
        let unavailableSources: Int
    }

    static func search(_ query: String, onPartial: @MainActor @Sendable ([MobileNativeTrack]) -> Void) async throws -> SearchResults {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, query.utf8.count <= 200,
              query.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw MobileOnlineError.invalidInput
        }
        let pages = try await withThrowingTaskGroup(of: (Source, [MobileNativeTrack]?).self) { group in
            for source in Source.allCases {
                group.addTask { (source, try? await source.search(query)) }
            }
            var pages = [Source: [MobileNativeTrack]]()
            for try await (source, page) in group {
                try Task.checkCancellation()
                guard let page else { continue }
                pages[source] = page
                if !page.isEmpty {
                    await onPartial(interlace(Source.allCases.compactMap { pages[$0] }))
                }
            }
            return pages
        }
        try Task.checkCancellation()
        let successful = Source.allCases.compactMap { pages[$0] }
        guard !successful.isEmpty else { throw MobileCatalog.Failure.unavailable }
        return SearchResults(tracks: interlace(successful), unavailableSources: Source.allCases.count - successful.count)
    }

    static func track(_ id: UUID) async throws -> MobileNativeTrack {
        if MobileAudiusCatalog.contains(id) {
            return Source.audiusTrack(try await MobileAudiusCatalog.track(id))
        }
        if MobileCommonsCatalog.contains(id) {
            return Source.commonsTrack(try await MobileCommonsCatalog.track(id))
        }
        return Source.openverseTrack(try await MobileCatalog.track(id))
    }

    static func playlist(_ id: String) async throws -> [MobileNativeTrack] {
        try await MobileAudiusCatalog.playlistTracks(id).map(Source.audiusTrack)
    }

    private static func interlace(_ pages: [[MobileNativeTrack]]) -> [MobileNativeTrack] {
        let length = pages.map(\.count).max() ?? 0
        var seen = Set<UUID>()
        var results: [MobileNativeTrack] = []
        for index in 0..<length {
            for page in pages where page.indices.contains(index) {
                let item = page[index]
                if seen.insert(item.id).inserted {
                    results.append(item)
                    if results.count == 45 { return results }
                }
            }
        }
        return results
    }
}
