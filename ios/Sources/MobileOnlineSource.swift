import Foundation

enum MobileOnlineSource: Equatable {
    case search(String)
    case audio(URL)
    #if MAXMUSIC_PRIVATE_SOURCES
    case youtubeVideo(String)
    case youtubePlaylist(String)
    #endif

    private static let audioExtensions: Set<String> = ["aac", "aif", "aiff", "caf", "flac", "m3u8", "m4a", "mp3", "wav"]

    init(_ input: String) throws {
        let term = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty, term.utf8.count <= 2_048,
              term.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw MobileOnlineError.invalidInput
        }
        let prefix = term.split(separator: "/", maxSplits: 1).first?.lowercased()
        let bareYouTube = prefix.map(Self.youtubeHosts.contains) == true
        if term.contains("://") || term.hasPrefix("//") || bareYouTube {
            let input = bareYouTube ? "https://" + term : term
            guard let components = URLComponents(string: input),
                  components.scheme?.lowercased() == "https",
                  components.user == nil, components.password == nil, components.port == nil,
                  let host = components.host?.lowercased(), let url = components.url else {
                throw MobileOnlineError.unsupportedLink
            }
            if Self.youtubeHosts.contains(host) {
                #if MAXMUSIC_PRIVATE_SOURCES
                guard let link = Self.youtubeLink(components, host: host) else {
                    throw MobileOnlineError.unsupportedYouTubeLink
                }
                self = link
                #else
                throw MobileOnlineError.unsupportedLink
                #endif
            } else {
                guard Self.audioExtensions.contains(url.pathExtension.lowercased()), MobileAudioDownload.accepts(url) else {
                    throw MobileOnlineError.unsupportedLink
                }
                self = .audio(url)
            }
            return
        }
        guard term.utf8.count <= 200 else { throw MobileOnlineError.invalidInput }
        self = .search(term)
    }

    private static let youtubeHosts: Set<String> = [
        "youtube.com", "www.youtube.com", "m.youtube.com", "music.youtube.com",
        "youtu.be", "youtube-nocookie.com", "www.youtube-nocookie.com"
    ]

    #if MAXMUSIC_PRIVATE_SOURCES
    private static func youtubeLink(_ url: URLComponents, host: String) -> Self? {
        let segments = url.path.split(separator: "/")
        let queries = url.queryItems ?? []
        let video: String?
        switch (host, segments.first) {
        case ("youtu.be", _) where segments.count == 1: video = String(segments[0])
        case ("youtu.be", _): return nil
        case (_, "watch") where segments.count == 1: video = queries.first { $0.name == "v" }?.value
        case (_, "shorts"), (_, "live"), (_, "embed"):
            guard segments.count == 2 else { return nil }
            video = String(segments[1])
        case (_, "playlist") where segments.count == 1:
            guard let id = queries.first(where: { $0.name == "list" })?.value,
                  MobileYouTubeCatalog.isValidID(id, kind: .playlist) else { return nil }
            return .youtubePlaylist(id)
        default: return nil
        }
        guard let video, MobileYouTubeCatalog.isValidID(video, kind: .video) else { return nil }
        return .youtubeVideo(video)
    }
    #endif
}

enum MobileOnlineError: LocalizedError {
    case invalidInput, unsupportedLink
    #if MAXMUSIC_PRIVATE_SOURCES
    case unsupportedYouTubeLink
    #endif

    var errorDescription: String? {
        switch self {
        case .invalidInput:
            String(localized: "Enter a track title, artist, or valid link.")
        case .unsupportedLink:
            #if MAXMUSIC_PRIVATE_SOURCES
            String(localized: "Enter a track title, a YouTube link, or an audio file’s HTTPS URL.")
            #else
            String(localized: "Enter a track title, artist, or the HTTPS URL of an audio file you can play.")
            #endif
        #if MAXMUSIC_PRIVATE_SOURCES
        case .unsupportedYouTubeLink:
            String(localized: "Paste the link to a YouTube video or playlist.")
        #endif
        }
    }
}
