import AVFAudio
import Combine
import CoreAudio
import CoreGraphics
import Darwin
import Foundation
import MediaPlayer

struct MusicPlayerDisplay: Equatable {
    var showsArtist = false
    var showsTimes = false
}

struct MusicTrack: Codable, Hashable, Identifiable {
    let id: String
    var title: String
    let artist: String?
    let duration: Double?
    var artworkID: UUID? = nil

    fileprivate var sourceURL: String? { Self.canonicalURL(for: id) }
    var isLocal: Bool { Self.isLocalID(id) }

    static func isLocalID(_ id: String) -> Bool {
        id.hasPrefix("local-") && UUID(uuidString: String(id.dropFirst(6))) != nil
    }

    static func canonicalURL(for id: String) -> String? {
        guard id.utf8.count == 11, id.utf8.allSatisfy({ byte in
            (65...90).contains(byte) || (97...122).contains(byte)
            || (48...57).contains(byte) || byte == 45 || byte == 95
        }) else { return nil }
        return "https://www.youtube.com/watch?v=\(id)"
    }

    static func canonicalID(from url: String) -> String? { MusicTools.canonicalVideoID(url) }
}

struct MusicPlaylist: Codable, Equatable, Identifiable {
    let id: UUID
    var name: String
    var tracks: [MusicTrack]
    var artworkID: UUID? = nil
    var youtubePlaylistID: String? = nil
}

enum MusicRepeatMode: String, CaseIterable {
    case off, track, playlist
}

enum MusicPlayback: Equatable {
    case idle, preparing(MusicTrack), playing(MusicTrack), paused(MusicTrack)

    var track: MusicTrack? {
        switch self {
        case .idle: return nil
        case .preparing(let track), .playing(let track), .paused(let track): return track
        }
    }
}

struct MusicAudioOutput {
    let device: AudioDeviceID
    let transport: UInt32

    func requiresPause(afterSwitchTo replacement: Self?) -> Bool {
        let isBluetooth = transport == kAudioDeviceTransportTypeBluetooth
            || transport == kAudioDeviceTransportTypeBluetoothLE
        return isBluetooth && replacement?.device != device
    }

    fileprivate static func current() -> Self? {
        var address = MusicAudioOutputMonitor.defaultOutputAddress
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil,
                                        &size, &device) == noErr,
              device != kAudioObjectUnknown else { return nil }

        address.mSelector = kAudioDevicePropertyTransportType
        var transport: UInt32 = 0
        size = UInt32(MemoryLayout<UInt32>.size)
        _ = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &transport)
        return Self(device: device, transport: transport)
    }
}

private final class MusicAudioOutputMonitor {
    static var defaultOutputAddress: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    private var output: MusicAudioOutput?
    private var listener: AudioObjectPropertyListenerBlock?

    init(onLoss: @escaping @MainActor () -> Void) {
        output = MusicAudioOutput.current()
        var address = Self.defaultOutputAddress
        let callback: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            let previous = self.output
            self.output = MusicAudioOutput.current()
            if previous?.requiresPause(afterSwitchTo: self.output) == true {
                MainActor.assumeIsolated { onLoss() }
            }
        }
        let status = AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject),
                                                         &address, .main, callback)
        if status == noErr { listener = callback }
    }

    deinit {
        guard let listener else { return }
        var address = Self.defaultOutputAddress
        AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject),
                                               &address, .main, listener)
    }
}

struct MusicPlaybackPosition {
    let elapsed: Double
    let duration: Double?
    let canSeek: Bool

    static let unavailable = Self(elapsed: 0, duration: nil, canSeek: false)
}

struct MusicPlaybackQueue {
    private struct Entry {
        let track: MusicTrack
        var order: Int
    }

    private var entries: [Entry] = []
    private var index = -1
    private var nextOrder = 0
    private var firstOrder = 0

    var current: MusicTrack? { index >= 0 ? entries[index].track : nil }
    var hasPrevious: Bool { index > 0 }
    var count: Int { entries.count }
    var upcomingCount: Int { entries.count - index - 1 }
    var trackIDs: Set<String> { Set(entries.lazy.map(\.track.id)) }

    func upcomingTrack(at offset: Int) -> MusicTrack? {
        guard (0..<upcomingCount).contains(offset) else { return nil }
        return entries[index + 1 + offset].track
    }

    mutating func replace(with tracks: [MusicTrack], startAt start: Int, shuffled: Bool) {
        entries = tracks.enumerated().map { Entry(track: $0.element, order: $0.offset) }
        index = entries.indices.contains(start) ? start : -1
        firstOrder = 0
        nextOrder = entries.count
        if shuffled, index > 0 {
            entries.insert(entries.remove(at: index), at: 0)
            index = 0
        }
        setShuffled(shuffled)
    }

    mutating func setShuffled(_ shuffled: Bool) {
        let upcoming = (index + 1)..<entries.count
        guard upcoming.count > 1 else { return }
        if shuffled { entries[upcoming].shuffle() }
        else { entries[upcoming].sort { $0.order < $1.order } }
    }

    func hasNext(wrapping: Bool) -> Bool {
        index + 1 < entries.count || (wrapping && entries.count > 1)
    }

    mutating func advance(wrapping: Bool) {
        guard hasNext(wrapping: wrapping) else { return }
        index = (index + 1) % entries.count
    }

    mutating func goBack() {
        if hasPrevious { index -= 1 }
    }

    mutating func enqueue(_ track: MusicTrack, first: Bool) {
        if first {
            firstOrder -= 1
            entries.insert(Entry(track: track, order: firstOrder), at: index + 1)
        } else {
            entries.append(Entry(track: track, order: nextOrder))
            nextOrder += 1
        }
    }

    mutating func remove(at offsets: IndexSet) {
        let start = index + 1
        guard let last = offsets.last, last < entries.count - start else { return }
        for offset in offsets.reversed() { entries.remove(at: start + offset) }
    }

    mutating func move(from offsets: IndexSet, to destination: Int, shuffled: Bool) {
        let start = index + 1
        guard let last = offsets.last, last < entries.count - start,
              (0...entries.count - start).contains(destination) else { return }
        let selected = offsets.map { entries[start + $0] }
        let insertion = destination - offsets.count(in: 0..<destination)
        remove(at: offsets)
        entries.insert(contentsOf: selected, at: start + insertion)
        if !shuffled {
            for position in entries.indices { entries[position].order = position }
            firstOrder = 0
            nextOrder = entries.count
        }
    }

    mutating func clearUpcoming() {
        entries.removeSubrange((index + 1)...)
    }

    mutating func chooseUpcoming(at offset: Int) -> Bool {
        let start = index + 1
        guard (0..<entries.count - start).contains(offset) else { return false }
        if offset > 0 { entries.insert(entries.remove(at: start + offset), at: start) }
        advance(wrapping: false)
        return true
    }
}

@MainActor
final class MusicLibrary: ObservableObject {
    @Published private(set) var results: [MusicTrack] = []
    @Published private(set) var searchPlaylists: [MusicYouTubePlaylist] = []
    @Published private(set) var youtubePlaylist: MusicYouTubePlaylistPreview?
    @Published private(set) var playlists: [MusicPlaylist] = [] {
        didSet { cachedLibraryTracks = nil }
    }
    private var cachedLibraryTracks: [MusicTrack]?

    var libraryTracks: [MusicTrack] {
        if let cachedLibraryTracks { return cachedLibraryTracks }
        var known = Set<String>()
        let tracks = playlists.lazy.flatMap(\.tracks).filter { known.insert($0.id).inserted }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        cachedLibraryTracks = tracks
        return tracks
    }
    @Published private(set) var isSearching = false
    @Published private(set) var playback: MusicPlayback = .idle {
        didSet { updateAudioControls() }
    }
    private(set) var automaticPauseGeneration: UInt64 = 0
    @Published private(set) var canAdvance = false
    @Published private(set) var repeatMode: MusicRepeatMode
    @Published private(set) var shuffleEnabled: Bool
    @Published private(set) var autoplayEnabled: Bool
    @Published private(set) var playerDisplay: MusicPlayerDisplay
    @Published private(set) var volume: Double
    @Published private(set) var isMuted: Bool
    @Published private(set) var error: String?
    let playbackPositionChanged = PassthroughSubject<Void, Never>()
    var requestSharedPlayback: ((Bool, Bool) -> Bool)?
    var onSharedOutputInterrupted: (() -> Void)?
    var onSharedTrackEnded: (() -> Bool)?

    private struct SearchRequest {
        enum Kind {
            case video
            case tracks
            case playlists
            case playlist(MusicYouTubePlaylist)
        }

        let id = UUID()
        let target: String
        let kind: Kind
        let query: String?

        init(target: String, kind: Kind, query: String? = nil) {
            self.target = target
            self.kind = kind
            self.query = query
        }

        var extraction: [String] {
            switch kind {
            case .video: return ["--no-playlist"]
            case .tracks, .playlists: return ["--flat-playlist", "--playlist-end", String(MusicYouTubeSearch.resultLimit)]
            case .playlist: return ["--flat-playlist", "--playlist-end", String(MusicYouTubeSearch.trackLimit + 1)]
            }
        }

        var byteLimit: Int {
            if case .playlist = kind { return 1_500_000 }
            return 192_000
        }
    }

    private struct PlaybackRequest {
        let id = UUID()
        let track: MusicTrack
        let allowsDownload: Bool
    }

    private struct OfflinePlayback {
        let track: MusicTrack
        let file: URL
    }

    private struct SearchJob {
        let id: UUID
        var cancel: () -> Void
        let deadline: DispatchWorkItem
        var suspendingForPlayback = false
    }

    private struct NativeSearchResults: Sendable {
        let items: [MusicYouTubePage.Result]
        var hasMore = false
    }

    private struct PlaybackJob {
        enum Source {
            case preparing(Process, DispatchWorkItem)
            case native(NativeMusicPlayer)
            case external(Process)
        }

        let id: UUID
        let folder: URL?
        let source: Source

        var socketPath: String? { folder?.appendingPathComponent("player.sock").path }

        func discardFolder() {
            if let folder { MusicTools.discard(folder) }
        }

        var isPreparing: Bool {
            if case .preparing = source { return true }
            return false
        }

        func cancelDeadline() {
            if case .preparing(_, let deadline) = source { deadline.cancel() }
        }
    }

    private enum AudioOrigin {
        case offline, downloaded, recent
    }

    private static let maxPlaylistBytes = 2 * 1024 * 1024
    private static let maxQueueTracks = 10_000
    private static let repeatPreference = "music.repeatMode"
    private static let shufflePreference = "music.shuffleEnabled"
    private static let autoplayPreference = "music.autoplayEnabled"
    private static let volumePreference = "music.volume"
    private static let mutePreference = "music.isMuted"
    private static let showArtistPreference = "music.player.showArtist"
    private static let showTimesPreference = "music.player.showTimes"
    private let playlistFile: URL
    let offline: MusicOfflineDownloads
    private let recentAudio: MusicRecentAudio
    private let playlistPreviewCache: MusicYouTubePlaylistCache
    private(set) lazy var collection = MusicCollection(file: playlistFile.deletingLastPathComponent()
        .appendingPathComponent("Collection.json"))
    private var loadedArtwork = false
    private lazy var artworkStore = MusicArtworkStore(directory: playlistFile.deletingLastPathComponent()
        .appendingPathComponent("Pochettes", isDirectory: true))
    private var artworkRequests: [MusicArtworkTarget: UUID] = [:]
    private let preferences: UserDefaults
    private let managesSystemMedia: Bool
    private let sendPause: @Sendable (Bool, String) -> Bool
    private let playerCommands = DispatchQueue(label: "fr.rafael.MaxMusic.player", qos: .userInitiated)
    private var playlistsReadable = true
    private var wantedSearch: SearchRequest?
    private var searchJob: SearchJob?
    private var wantedPlayback: PlaybackRequest?
    private var playbackJob: PlaybackJob?
    private var progressive: MusicProgressiveAudio?
    var isProgressive: Bool { progressive?.started == true }
    var permitsProgressive: (() -> Bool)?
    private var activeSharedPlayback: UUID?
    private var sharedOutput: MusicAudioOutput?
    private var sharedGuestPlaying: Bool?
    @Published private var queue = MusicPlaybackQueue()
    private var autoplaySuspended = false
    private var pauseRequest: UUID?
    private var automaticPauseFailure: String?
    private var audioOutputHold = false
    private var audioOutputMonitor: MusicAudioOutputMonitor?
    private var mediaCommands: [(MPRemoteCommand, Any)] = []
    private var repeatRequest: UUID?
    private var seekRequest: UUID?
    private var pendingSeek: Double?
    private var volumeRequest: UUID?
    private var externalClock: ExternalClock?
    private var closed = false

    private struct ExternalClock {
        var elapsed: Double = 0
        var startedAt: Double? = ProcessInfo.processInfo.systemUptime
        var duration: Double?
        var looping: Bool

        func position(at now: Double) -> Double { elapsed + (startedAt.map { max(0, now - $0) } ?? 0) }
    }

    init(playlistFile: URL? = nil, preferences: UserDefaults = .standard, managesSystemMedia: Bool = true,
         sendPause: @escaping @Sendable (Bool, String) -> Bool = { paused, path in
             MusicTools.send(.pause(paused), socketPath: path)
         }) {
        self.sendPause = sendPause
        self.managesSystemMedia = managesSystemMedia
        let file = playlistFile ?? FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MaxMusic/Musique/Playlists.json")
        self.playlistFile = file
        self.offline = MusicOfflineDownloads(directory: file.deletingLastPathComponent()
            .appendingPathComponent("Hors ligne", isDirectory: true))
        let cacheRoot = playlistFile.map { $0.deletingLastPathComponent() }
            ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("MaxMusic", isDirectory: true)
        self.recentAudio = MusicRecentAudio(directory: cacheRoot.appendingPathComponent("MusicRecent", isDirectory: true))
        self.playlistPreviewCache = MusicYouTubePlaylistCache(file: cacheRoot.appendingPathComponent("LastYouTubePlaylist.json"))
        self.preferences = preferences
        self.repeatMode = preferences.string(forKey: Self.repeatPreference)
            .flatMap(MusicRepeatMode.init(rawValue:)) ?? .off
        self.shuffleEnabled = preferences.bool(forKey: Self.shufflePreference)
        self.autoplayEnabled = preferences.bool(forKey: Self.autoplayPreference)
        self.playerDisplay = MusicPlayerDisplay(showsArtist: preferences.bool(forKey: Self.showArtistPreference),
                                              showsTimes: preferences.bool(forKey: Self.showTimesPreference))
        let savedVolume = preferences.object(forKey: Self.volumePreference) as? Double ?? 1
        self.volume = savedVolume.isFinite ? min(1, max(0, savedVolume)) : 1
        self.isMuted = preferences.bool(forKey: Self.mutePreference)
        if managesSystemMedia {
            let recentAudio = recentAudio
            Task(priority: .utility) { recentAudio.prune() }
        }
        if FileManager.default.fileExists(atPath: self.playlistFile.path) {
            do {
                let file = try FileHandle(forReadingFrom: self.playlistFile)
                defer { try? file.close() }
                let data = try file.read(upToCount: Self.maxPlaylistBytes + 1) ?? Data()
                if data.count > Self.maxPlaylistBytes {
                    playlistsReadable = false
                    self.error = String(localized: "The playlists file exceeds 2 MiB. Its contents have been kept.")
                } else {
                    playlists = try JSONDecoder().decode([MusicPlaylist].self, from: data)
                }
            } catch {
                playlistsReadable = false
                self.error = String(localized: "The saved playlists cannot be read. Their file has been kept.")
            }
        }
    }

    func clearError() { error = nil }

    func releasePresentationCaches() {
        cachedLibraryTracks = nil
        guard loadedArtwork else { return }
        Task { [artworkStore] in await artworkStore.releaseCache() }
    }

    func clearSearchResults() {
        cancelSearch()
        if !results.isEmpty { results = [] }
        if !searchPlaylists.isEmpty { searchPlaylists = [] }
        if youtubePlaylist != nil { youtubePlaylist = nil }
    }

    func search(_ query: String, scope: MusicSearchScope = .tracks) {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        clearSearchResults()
        error = nil
        guard !text.isEmpty else { return }
        // Keep the isolated UI fixture local, even on Return or a scope change.
        if !managesSystemMedia && CommandLine.arguments.dropFirst().first == "--verify-search" { return }
        let bareLink = MusicTools.formsOfYouTubeHost.contains { text.lowercased().hasPrefix($0 + "/") }
        if text.contains("://") || bareLink {
            let link = bareLink ? "https://" + text : text
            let video = MusicTools.canonicalVideoURL(link)
            if let id = MusicYouTubeSearch.playlistID(from: link), video == nil || scope == .playlists {
                openYouTubePlaylist(MusicYouTubePlaylist(id: id, title: String(localized: "YouTube Playlist"), author: nil, trackCount: nil))
            } else if let video {
                startSearch(SearchRequest(target: video, kind: .video))
            } else {
                error = String(localized: "Paste a YouTube link to a public track or playlist.")
            }
        } else {
            guard text.count <= 160 else {
                error = String(localized: "Search is limited to 160 characters.")
                return
            }
            switch scope {
            case .tracks:
                startSearch(SearchRequest(target: "ytsearch\(MusicYouTubeSearch.resultLimit):\(text)", kind: .tracks, query: text))
            case .playlists:
                startSearch(SearchRequest(target: MusicYouTubeSearch.searchURL(for: text), kind: .playlists, query: text))
            }
        }
    }

    func openYouTubePlaylist(_ playlist: MusicYouTubePlaylist) {
        guard let url = MusicYouTubeSearch.playlistURL(for: playlist.id) else { return }
        if let cached = playlistPreviewCache.load(playlist.id) {
            cancelSearch()
            error = nil
            youtubePlaylist = cached
            return
        }
        youtubePlaylist = MusicYouTubePlaylistPreview(id: playlist.id, title: playlist.title, tracks: [], isTruncated: false)
        startSearch(SearchRequest(target: url, kind: .playlist(playlist)))
    }

    func closeYouTubePlaylist() {
        cancelSearch()
        error = nil
        youtubePlaylist = nil
    }

    func cancelSearch() {
        wantedSearch = nil
        if isSearching { isSearching = false }
        searchJob?.cancel()
    }

    private func startSearch(_ request: SearchRequest) {
        error = nil
        isSearching = true
        wantedSearch = request
        searchJob?.cancel()
        runPendingWork()
    }

    func play(_ track: MusicTrack) {
        autoplaySuspended = false
        queue.replace(with: [track], startAt: 0, shuffled: false)
        playCurrent()
    }

    func playPlaylist(id: UUID, startAt trackID: String? = nil) {
        guard let playlist = playlists.first(where: { $0.id == id }), !playlist.tracks.isEmpty else { return }
        playCollection(playlist.tracks, startAt: trackID)
    }

    func playCollection(_ tracks: [MusicTrack], startAt trackID: String? = nil) {
        guard !tracks.isEmpty else { return }
        let bounded = tracks.count <= Self.maxQueueTracks ? tracks : Array(tracks.prefix(Self.maxQueueTracks))
        let start = trackID.flatMap { id in bounded.firstIndex { $0.id == id } }
            ?? (shuffleEnabled ? bounded.indices.randomElement() ?? 0 : 0)
        autoplaySuspended = false
        queue.replace(with: bounded, startAt: start, shuffled: shuffleEnabled)
        playCurrent()
    }

    var upcomingCount: Int { queue.upcomingCount }
    func upcomingTrack(at offset: Int) -> MusicTrack? { queue.upcomingTrack(at: offset) }

    var canGoBack: Bool { queue.hasPrevious || position().canSeek }

    var canAutoplay: Bool {
        playback.track != nil && activeSharedPlayback == nil && sharedGuestPlaying == nil
            && (autoplayEnabled || firstAutoplayMatch(offline.file(for:)) != nil)
    }

    func setAutoplayEnabled(_ enabled: Bool) {
        guard autoplayEnabled != enabled else { return }
        autoplaySuspended = false
        autoplayEnabled = enabled
        preferences.set(enabled, forKey: Self.autoplayPreference)
    }

    func next() {
        guard canAdvance else { return }
        queue.advance(wrapping: repeatMode == .playlist)
        playCurrent()
    }

    func previous() {
        let position = position()
        if position.canSeek, position.elapsed >= 3 || !queue.hasPrevious {
            seek(to: 0)
        } else if queue.hasPrevious {
            queue.goBack()
            playCurrent()
        }
    }

    func toggleShuffle() {
        shuffleEnabled.toggle()
        preferences.set(shuffleEnabled, forKey: Self.shufflePreference)
        queue.setShuffled(shuffleEnabled)
    }

    func setPlayerDisplay(_ value: MusicPlayerDisplay) {
        guard playerDisplay != value else { return }
        playerDisplay = value
        preferences.set(value.showsArtist, forKey: Self.showArtistPreference)
        preferences.set(value.showsTimes, forKey: Self.showTimesPreference)
    }

    func playNext(_ track: MusicTrack) { enqueue(track, first: true) }

    func addToQueue(_ track: MusicTrack) { enqueue(track, first: false) }

    private func enqueue(_ track: MusicTrack, first: Bool) {
        guard track.sourceURL != nil || track.isLocal else { return }
        guard queue.count < Self.maxQueueTracks else {
            error = String(localized: "The queue is full. Remove a song to add another.")
            return
        }
        editQueue { $0.enqueue(track, first: first) }
    }

    func removeFromQueue(at offsets: IndexSet) {
        let oldCount = queue.upcomingCount
        editQueue {
            $0.remove(at: offsets)
            if oldCount > 0, $0.upcomingCount == 0 { autoplaySuspended = true }
        }
    }

    func moveQueue(from offsets: IndexSet, to destination: Int) {
        queue.move(from: offsets, to: destination, shuffled: shuffleEnabled)
    }

    func clearQueue() {
        autoplaySuspended = true
        editQueue { $0.clearUpcoming() }
    }

    func playQueuedTrack(at offset: Int) {
        if queue.chooseUpcoming(at: offset) { playCurrent() }
    }

    private func editQueue(_ edit: (inout MusicPlaybackQueue) -> Void) {
        let looped = loopsCurrentFile
        edit(&queue)
        updateCanAdvance()
        updateLooping(wasLooping: looped)
    }

    func setRepeatMode(_ mode: MusicRepeatMode) {
        guard repeatMode != mode else { return }
        let wasLooping = loopsCurrentFile
        repeatMode = mode
        preferences.set(mode.rawValue, forKey: Self.repeatPreference)
        updateCanAdvance()
        updateLooping(wasLooping: wasLooping)
    }

    private func updateLooping(wasLooping: Bool) {
        let looping = loopsCurrentFile
        guard wasLooping != looping, let job = playbackJob,
              !job.isPreparing, job.id == wantedPlayback?.id else { return }
        if case .native(let player) = job.source {
            player.setLooping(looping)
            return
        }
        guard let path = job.socketPath else { return }
        let ticket = UUID()
        repeatRequest = ticket
        let id = job.id
        playerCommands.async { [weak self] in
            let succeeded = MusicTools.send(.loop(looping), socketPath: path)
            Task { @MainActor [weak self] in
                guard let self, self.repeatRequest == ticket else { return }
                self.repeatRequest = nil
                guard self.playbackJob?.id == id, self.wantedPlayback?.id == id else { return }
                if succeeded {
                    self.setExternalPosition(self.position().elapsed, playing: self.externalClock?.startedAt != nil)
                    self.externalClock?.looping = looping
                } else { self.error = String(localized: "Could not change the repeat mode.") }
            }
        }
    }

    func togglePause(allowSafetyRelease: Bool = true) {
        if let sharedGuestPlaying {
            _ = requestSharedPlayback?(!sharedGuestPlaying, allowSafetyRelease)
            return
        }
        switch playback {
        case .playing:
            if requestSharedPlayback?(false, allowSafetyRelease) != true { setPlaybackPaused(true) }
        case .paused:
            if allowSafetyRelease { audioOutputHold = false }
            guard !audioOutputHold else { return }
            if requestSharedPlayback?(true, allowSafetyRelease) != true { setPlaybackPaused(false) }
        default: break
        }
    }

    func pauseForLostAudioOutput() {
        audioOutputHold = true
        if activeSharedPlayback != nil, let onSharedOutputInterrupted {
            setPlaybackPaused(true)
            onSharedOutputInterrupted()
            return
        }
        applyAutomaticPause(failure: String(localized: "Playback stopped because the Bluetooth output changed."))
    }

    func pauseFromSystem() {
        if requestSharedPlayback?(false, false) != true {
            applyAutomaticPause(failure: String(localized: "Playback stopped because the system could not pause it."))
        }
    }

    private func resumeFromSystem() {
        guard !audioOutputHold else { return }
        if requestSharedPlayback?(true, false) != true { setPlaybackPaused(false) }
    }

    func setSharedGuestPlayback(playing: Bool?) {
        guard sharedGuestPlaying != playing else { return }
        sharedGuestPlaying = playing
        updateAudioControls()
    }

    private func applyAutomaticPause(failure: String) {
        guard automaticPauseFailure == nil else { return }
        switch playback {
        case .preparing:
            automaticPauseGeneration &+= 1
            stop()
            error = failure
        case .playing:
            automaticPauseGeneration &+= 1
            automaticPauseFailure = failure
            setPlaybackPaused(true)
        default:
            break
        }
    }

    private func pauseCommandFailed(_ message: String) {
        if let automaticPauseFailure {
            stop()
            error = automaticPauseFailure
        } else {
            error = message
        }
    }

    private func setPlaybackPaused(_ paused: Bool) {
        guard let job = playbackJob, (!job.isPreparing || isProgressive),
              job.id == wantedPlayback?.id, pauseRequest == nil else { return }
        let track: MusicTrack
        switch (playback, paused) {
        case (.playing(let item), true), (.paused(let item), false): track = item
        default: return
        }
        if let progressive, job.isPreparing {
            if progressive.setPaused(paused) {
                automaticPauseFailure = nil
                playback = paused ? .paused(track) : .playing(track)
            } else {
                pauseCommandFailed("La reprise de la lecture n’a pas abouti.")
            }
            return
        }
        if case .native(let player) = job.source {
            if player.setPaused(paused) {
                automaticPauseFailure = nil
                playback = paused ? .paused(track) : .playing(track)
            } else {
                pauseCommandFailed(String(localized: "Could not resume playback."))
            }
            return
        }
        guard let path = job.socketPath else { return }
        let ticket = UUID()
        pauseRequest = ticket
        let id = job.id
        playerCommands.async { [weak self, sendPause] in
            let succeeded = sendPause(paused, path)
            Task { @MainActor [weak self] in
                guard let self, self.pauseRequest == ticket else { return }
                self.pauseRequest = nil
                guard self.wantedPlayback?.id == id else { return }
                if succeeded {
                    self.automaticPauseFailure = nil
                    self.setExternalPosition(self.position().elapsed, playing: !paused)
                    self.playback = paused ? .paused(track) : .playing(track)
                } else {
                    self.pauseCommandFailed(String(localized: "The playback command failed. Try again in a moment."))
                }
            }
        }
    }

    enum MediaAction {
        case play, pause, toggle, next, previous
    }

    func handleMediaAction(_ action: MediaAction) {
        switch action {
        case .play: resumeFromSystem()
        case .pause: pauseFromSystem()
        case .toggle: togglePause(allowSafetyRelease: false)
        case .next:
            guard sharedGuestPlaying == nil, !audioOutputHold, playback.track != nil else { return }
            next()
        case .previous:
            guard sharedGuestPlaying == nil, !audioOutputHold, playback.track != nil else { return }
            if queue.hasPrevious {
                queue.goBack()
                playCurrent()
            } else {
                previous()
            }
        }
    }

    private func updateAudioControls() {
        guard managesSystemMedia else { return }
        switch playback {
        case .preparing, .playing:
            if audioOutputMonitor == nil {
                audioOutputMonitor = MusicAudioOutputMonitor { [weak self] in self?.pauseForLostAudioOutput() }
            }
        default:
            if activeSharedPlayback == nil { audioOutputMonitor = nil }
        }
        if sharedGuestPlaying == nil {
            switch playback {
            case .idle:
                releaseMediaControls()
                return
            case .preparing where mediaCommands.isEmpty:
                return
            default: break
            }
        }

        if mediaCommands.isEmpty { registerMediaControls() }
        refreshMediaNavigation()
        let localPlaying: Bool
        if case .playing = playback { localPlaying = true }
        else { localPlaying = false }
        let playing = sharedGuestPlaying ?? localPlaying
        // Keep macOS's playback target through pauses without exposing listening history.
        var metadata: [String: Any] = [
            MPMediaItemPropertyTitle: "MaxMusic",
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
            MPNowPlayingInfoPropertyPlaybackRate: playing ? 1.0 : 0.0
        ]
        if #available(macOS 15, *) {
            metadata[MPNowPlayingInfoPropertyExcludeFromSuggestions] = true
        }
        let nowPlaying = MPNowPlayingInfoCenter.default()
        nowPlaying.nowPlayingInfo = metadata
        nowPlaying.playbackState = playing ? .playing : .paused
    }

    private func registerMediaControls() {
        let center = MPRemoteCommandCenter.shared()
        let actions: [(MPRemoteCommand, MediaAction)] = [
            (center.playCommand, .play), (center.pauseCommand, .pause),
            (center.togglePlayPauseCommand, .toggle), (center.nextTrackCommand, .next),
            (center.previousTrackCommand, .previous)
        ]
        mediaCommands = actions.map { command, action in
            let token = command.addTarget { [weak self] _ in
                Task { @MainActor [weak self] in self?.handleMediaAction(action) }
                return .success
            }
            command.isEnabled = true
            return (command, token)
        }
    }

    private func refreshMediaNavigation() {
        guard !mediaCommands.isEmpty else { return }
        let center = MPRemoteCommandCenter.shared()
        let localQueue = sharedGuestPlaying == nil && playback.track != nil
        center.nextTrackCommand.isEnabled = localQueue && canAdvance
        center.previousTrackCommand.isEnabled = localQueue && canGoBack
    }

    private func releaseMediaControls() {
        guard !mediaCommands.isEmpty else { return }
        for (command, token) in mediaCommands {
            command.isEnabled = false
            command.removeTarget(token)
        }
        mediaCommands.removeAll()
        let nowPlaying = MPNowPlayingInfoCenter.default()
        nowPlaying.playbackState = .stopped
        nowPlaying.nowPlayingInfo = nil
    }

    struct SharingSelection {
        let id: UUID
        let title: String
        let file: URL
        let fileExtension: String
        fileprivate let fileIdentity: SharingFileIdentity
        fileprivate let output: MusicAudioOutput?
        fileprivate let pauseGeneration: UInt64
    }

    func makeSharingSelection() -> SharingSelection? {
        guard let job = playbackJob, job.id == wantedPlayback?.id,
              case let .native(player) = job.source, let file = player.fileURL,
              let fileIdentity = SharingFileIdentity(file),
              MusicTools.isMPEG4(file),
              let track = playback.track else { return nil }
        // The extractor selects audio only. Its temporary file and older copies may have no media extension.
        return .init(id: job.id, title: track.title, file: file, fileExtension: "m4a",
                     fileIdentity: fileIdentity, output: MusicAudioOutput.current(),
                     pauseGeneration: automaticPauseGeneration)
    }

    fileprivate struct SharingFileIdentity: Equatable {
        let device: dev_t
        let inode: ino_t
        let bytes: off_t
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int

        init?(_ file: URL) {
            guard file.isFileURL else { return nil }
            var value = stat()
            let result = file.withUnsafeFileSystemRepresentation { path in
                path.map { lstat($0, &value) } ?? -1
            }
            guard result == 0, value.st_mode & S_IFMT == S_IFREG,
                  (1...128 * 1_024 * 1_024).contains(value.st_size) else { return nil }
            device = value.st_dev
            inode = value.st_ino
            bytes = value.st_size
            modifiedSeconds = value.st_mtimespec.tv_sec
            modifiedNanoseconds = value.st_mtimespec.tv_nsec
        }
    }

    func monitorSharedGuestOutput(onLoss: @escaping @MainActor () -> Void) -> () -> Void {
        var monitor: MusicAudioOutputMonitor? = MusicAudioOutputMonitor(onLoss: onLoss)
        return { withExtendedLifetime(monitor) { monitor = nil } }
    }

    func prepareSharedPlayback(_ selection: SharingSelection) -> Bool {
        guard sharedOutputIsSafe(selection), let (player, _) = sharedPlayer(for: selection),
              SharingFileIdentity(selection.file) == selection.fileIdentity else { return false }
        player.setLooping(false)
        player.retainsTrackAtEnd = true
        activeSharedPlayback = selection.id
        sharedOutput = MusicAudioOutput.current()
        updateAudioControls()
        playbackPositionChanged.send()
        return true
    }

    func isPlayingSharedSelection(_ selection: SharingSelection) -> Bool {
        if case .playing = playback,
           sharedOutput?.requiresPause(afterSwitchTo: MusicAudioOutput.current()) != true {
            return sharedPlayer(for: selection) != nil
        }
        return false
    }

    func suspendForGuestPlayback() {
        guard let job = playbackJob else { return }
        if case .native = job.source {
            if case .playing = playback { setPlaybackPaused(true) }
            return
        }
        // mpv and its loader can complete asynchronously. Cancel this job
        // before the network player can start, without discarding the queue.
        activeSharedPlayback = nil
        sharedOutput = nil
        wantedPlayback = nil
        resetPlaybackControls()
        playback = .idle
        stopPlaybackJob()
        runPendingWork()
    }

    func playShared(_ selection: SharingSelection, position: TimeInterval, delay: TimeInterval) -> Bool {
        guard activeSharedPlayback == selection.id else { return false }
        if sharedOutput?.requiresPause(afterSwitchTo: MusicAudioOutput.current()) == true {
            pauseForLostAudioOutput()
            return false
        }
        guard let (player, track) = sharedPlayer(for: selection),
              player.startShared(at: position, after: delay) else { return false }
        playback = .playing(track)
        playbackPositionChanged.send()
        return true
    }

    func pauseShared(_ selection: SharingSelection, position: TimeInterval?) -> Bool {
        guard activeSharedPlayback == selection.id,
              let (player, track) = sharedPlayer(for: selection), player.setPaused(true) else { return false }
        if let position, let duration = player.position.duration {
            player.seek(to: min(position, max(0, duration - 0.02)))
            playbackPositionChanged.send()
        }
        playback = .paused(track)
        return true
    }

    func allowResumingSharedAudio(_ selection: SharingSelection) {
        guard activeSharedPlayback == selection.id else { return }
        sharedOutput = MusicAudioOutput.current()
    }

    func finishSharedPlayback(_ selection: SharingSelection) {
        guard activeSharedPlayback == selection.id else { return }
        activeSharedPlayback = nil
        sharedOutput = nil
        if let (player, _) = sharedPlayer(for: selection) {
            player.retainsTrackAtEnd = false
            player.setLooping(loopsCurrentFile)
        }
        updateAudioControls()
        playbackPositionChanged.send()
    }

    private func sharedPlayer(for selection: SharingSelection) -> (NativeMusicPlayer, MusicTrack)? {
        guard let job = playbackJob, job.id == selection.id, job.id == wantedPlayback?.id,
              case let .native(player) = job.source, player.fileURL == selection.file,
              let track = playback.track else { return nil }
        return (player, track)
    }

    private func sharedOutputIsSafe(_ selection: SharingSelection) -> Bool {
        selection.pauseGeneration == automaticPauseGeneration
            && selection.output?.requiresPause(afterSwitchTo: MusicAudioOutput.current()) != true
    }

    func pauseForAudioPreview() async -> Bool {
        if sharedGuestPlaying != nil { return false }
        if case .playing = playback, pauseRequest == nil { togglePause() }
        for _ in 0..<20 {
            switch playback {
            case .idle, .paused: return true
            case .preparing: return false
            case .playing:
                guard pauseRequest != nil else { return false }
                do { try await Task.sleep(for: .milliseconds(25)) }
                catch { return false }
            }
        }
        return false
    }

    func position() -> MusicPlaybackPosition {
        guard let job = playbackJob, job.id == wantedPlayback?.id else {
            return .unavailable
        }
        switch job.source {
        case .native(let player):
            let position = player.position
            return .init(elapsed: position.elapsed, duration: position.duration, canSeek: activeSharedPlayback == nil)
        case .external:
            let duration = externalClock?.duration
            let absolute = externalClock?.position(at: ProcessInfo.processInfo.systemUptime) ?? 0
            let elapsed = duration.map {
                externalClock?.looping == true ? absolute.truncatingRemainder(dividingBy: $0) : min(absolute, $0)
            } ?? absolute
            return .init(elapsed: elapsed, duration: duration, canSeek: duration != nil)
        case .preparing:
            guard let progressive, progressive.started else { return .unavailable }
            return .init(elapsed: progressive.elapsed, duration: playback.track?.duration, canSeek: false)
        }
    }

    func seek(to seconds: Double) {
        guard activeSharedPlayback == nil, seconds.isFinite, let job = playbackJob, job.id == wantedPlayback?.id,
              let duration = position().duration else { return }
        let target = min(max(0, duration - 0.01), max(0, seconds))
        switch job.source {
        case .native(let player):
            player.seek(to: target)
            playbackPositionChanged.send()
        case .external:
            pendingSeek = target
            sendPendingSeek()
        case .preparing: return
        }
    }

    private func sendPendingSeek() {
        guard seekRequest == nil, let target = pendingSeek, let job = playbackJob,
              case .external = job.source, job.id == wantedPlayback?.id,
              let path = job.socketPath else { return }
        pendingSeek = nil
        let ticket = UUID()
        seekRequest = ticket
        let id = job.id
        playerCommands.async { [weak self] in
            let succeeded = MusicTools.send(.seek(target), socketPath: path)
            Task { @MainActor [weak self] in
                guard let self, self.seekRequest == ticket else { return }
                self.seekRequest = nil
                guard self.playbackJob?.id == id, self.wantedPlayback?.id == id else { return }
                if succeeded {
                    self.setExternalPosition(target, playing: self.externalClock?.startedAt != nil)
                    self.playbackPositionChanged.send()
                } else if self.pendingSeek == nil {
                    self.error = String(localized: "Could not move to that position in the track.")
                }
                self.sendPendingSeek()
            }
        }
    }

    private func setExternalPosition(_ elapsed: Double, playing: Bool) {
        externalClock?.elapsed = elapsed
        externalClock?.startedAt = playing ? ProcessInfo.processInfo.systemUptime : nil
    }

    private var outputVolume: Double { isMuted ? 0 : volume }

    func setVolume(_ value: Double) {
        guard value.isFinite else { return }
        let adjusted = min(1, max(0, value))
        guard volume != adjusted || (isMuted && adjusted > 0) else { return }
        volume = adjusted
        preferences.set(adjusted, forKey: Self.volumePreference)
        if isMuted, adjusted > 0 {
            isMuted = false
            preferences.set(false, forKey: Self.mutePreference)
        }
        applyVolume()
    }

    func toggleMute() {
        isMuted.toggle()
        preferences.set(isMuted, forKey: Self.mutePreference)
        applyVolume()
    }

    private func applyVolume() {
        guard let job = playbackJob, job.id == wantedPlayback?.id else { return }
        let target = outputVolume
        if let progressive { progressive.setVolume(target); return }
        if case .native(let player) = job.source {
            player.setVolume(target)
            return
        }
        guard case .external = job.source, volumeRequest == nil, let path = job.socketPath else { return }
        let ticket = UUID()
        volumeRequest = ticket
        let id = job.id
        playerCommands.async { [weak self] in
            let succeeded = MusicTools.send(.volume(target), socketPath: path)
            Task { @MainActor [weak self] in
                guard let self, self.volumeRequest == ticket else { return }
                self.volumeRequest = nil
                guard self.playbackJob?.id == id, self.wantedPlayback?.id == id else { return }
                if target != self.outputVolume { self.applyVolume() }
                else if !succeeded { self.error = String(localized: "Could not adjust the volume.") }
            }
        }
    }

    func stop() {
        activeSharedPlayback = nil
        sharedOutput = nil
        wantedPlayback = nil
        resetPlaybackControls()
        queue = MusicPlaybackQueue()
        updateCanAdvance()
        playback = .idle
        stopPlaybackJob()
        runPendingWork()
    }

    func shutdown() {
        closed = true
        offline.cancel()
        cancelSearch()
        stop()
        searchJob?.deadline.cancel()
        playbackJob?.cancelDeadline()
        playbackJob?.discardFolder()
    }

    func downloadPlaylist(id: UUID) {
        guard let playlist = playlists.first(where: { $0.id == id }) else { return }
        offline.enqueue(playlist)
        runPendingWork()
    }

    func cancelOfflineDownload() { offline.cancel() }

    func audioEdit(for trackID: String) async throws -> MusicSavedAudioEdit {
        try await offline.audioEdit(for: trackID)
    }

    func saveAudioEdit(_ cuts: [MusicAudioCut], for trackID: String) async throws {
        try await offline.saveAudioEdit(cuts, for: trackID)
    }

    func restoreOriginalAudio(for trackID: String) throws {
        try offline.restoreOriginalAudio(for: trackID)
    }

    func playlists(containing trackID: String) -> [MusicPlaylist] {
        playlists.filter { playlist in playlist.tracks.contains { $0.id == trackID } }
    }


    func removeOfflineFilesPlaylist(id: UUID) {
        guard let playlist = playlists.first(where: { $0.id == id }) else { return }
        if let active = playback.track, playlist.tracks.contains(where: { $0.id == active.id }),
           offline.file(for: active.id) != nil {
            self.error = String(localized: "Stop the track before removing its offline copy.")
            return
        }
        do {
            try offline.removeDownloadedTracks(playlist.tracks)
        } catch {
            self.error = error.localizedDescription
        }
    }

    func importLocalAudio(from urls: [URL]) async -> UUID? {
        guard !urls.isEmpty, !closed else { return nil }
        let playlistID = UUID()
        var records = [MusicTrack]()
        var committed = false
        defer {
            if !committed { offline.removeUnfiledImports(records) }
            runPendingWork()
        }
        var failures = 0
        for url in urls.prefix(MusicPlaylistTransfer.maximumTracks) {
            guard !closed, !Task.isCancelled else { return nil }
            do { records.append(try await offline.importAudio(from: url)) }
            catch { failures += 1 }
        }
        guard !closed, !Task.isCancelled else { return nil }
        guard !records.isEmpty else {
            error = String(localized: "No playable audio was imported. Check the format and available offline storage.")
            return nil
        }
        let currentNames = Set(playlists.map(\.name))
        var name = String(localized: "Imported Audio")
        var suffix = 2
        while currentNames.contains(name) {
            name = String(localized: "Imported Audio (\(suffix))")
            suffix += 1
        }
        committed = save(playlists + [.init(id: playlistID, name: name, tracks: records)])
        guard committed else { return nil }
        if failures > 0 { error = String(localized: "Audio files not imported: \(failures).") }
        return playlistID
    }

    @discardableResult
    func createPlaylist(named value: String) -> UUID? {
        guard let name = playlistName(value) else { return nil }
        let playlist = MusicPlaylist(id: UUID(), name: name, tracks: [])
        return save(playlists + [playlist]) ? playlist.id : nil
    }

    @discardableResult
    func importYouTubePlaylist(_ preview: MusicYouTubePlaylistPreview) -> UUID? {
        guard MusicYouTubeSearch.playlistURL(for: preview.id) != nil else { return nil }
        if let existing = playlists.first(where: { $0.youtubePlaylistID == preview.id }) {
            error = nil
            return existing.id
        }
        let name = String(preview.title.prefix(80)).trimmingCharacters(in: .whitespacesAndNewlines)
        return importPlaylist(name: name, tracks: preview.tracks, youtubePlaylistID: preview.id)
    }

    @discardableResult
    func importPlaylist(name: String, tracks: [MusicTrack], youtubePlaylistID: String? = nil) -> UUID? {
        guard !tracks.isEmpty, tracks.count <= MusicPlaylistTransfer.maximumTracks,
              tracks.allSatisfy({ $0.sourceURL != nil }) else {
            error = String(localized: "The imported playlist must contain 1 to 1,000 valid YouTube tracks.")
            return nil
        }
        let preference: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        let names = Set(playlists.lazy.map { $0.name.folding(options: preference, locale: nil) })
        let base = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var unique = base
        var number = 2
        while names.contains(unique.folding(options: preference, locale: nil)) {
            let suffix = " (\(number))"
            unique = String(base.prefix(80 - suffix.count)) + suffix
            number += 1
        }
        guard let unique = playlistName(unique) else { return nil }
        var known = Set<String>()
        let imported = tracks.compactMap { track -> MusicTrack? in
            guard known.insert(track.id).inserted else { return nil }
            var track = track
            track.artworkID = nil
            return track
        }
        let playlist = MusicPlaylist(id: UUID(), name: unique, tracks: imported, youtubePlaylistID: youtubePlaylistID)
        return save(playlists + [playlist]) ? playlist.id : nil
    }

    @discardableResult
    func renamePlaylist(id: UUID, to value: String) -> Bool {
        guard let index = playlists.firstIndex(where: { $0.id == id }),
              let name = playlistName(value, ignoring: id) else { return false }
        guard playlists[index].name != name else { return true }
        var updated = playlists
        updated[index].name = name
        return save(updated)
    }

    @discardableResult
    func renameTrack(id trackID: String, in playlistID: UUID, to value: String) -> Bool {
        guard let location = artworkLocation(for: .track(playlistID: playlistID, trackID: trackID)),
              let track = location.track else { return false }
        let title = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, title.count <= 300 else {
            error = String(localized: "Choose a title between 1 and 300 characters.")
            return false
        }
        guard playlists[location.playlist].tracks[track].title != title else { return true }
        var updated = playlists
        updated[location.playlist].tracks[track].title = title
        return save(updated)
    }

    func add(_ track: MusicTrack, to id: UUID) {
        guard track.sourceURL != nil || track.isLocal, let index = playlists.firstIndex(where: { $0.id == id }),
              !playlists[index].tracks.contains(where: { $0.id == track.id }) else { return }
        var updated = playlists
        var entry = track
        entry.artworkID = nil
        updated[index].tracks.append(entry)
        save(updated)
    }

    func remove(trackID: String, from id: UUID) {
        let target = MusicArtworkTarget.track(playlistID: id, trackID: trackID)
        guard let location = artworkLocation(for: target), let track = location.track else { return }
        let cover = playlists[location.playlist].tracks[track].artworkID
        var updated = playlists
        updated[location.playlist].tracks.remove(at: track)
        guard save(updated) else { return }
        artworkRequests.removeValue(forKey: target)
        if let cover { retireArtwork([cover]) }
    }

    func deletePlaylist(id: UUID) {
        guard let index = playlists.firstIndex(where: { $0.id == id }) else { return }
        var updated = playlists
        let removed = updated.remove(at: index)
        guard save(updated) else { return }
        collection.removePin(id)
        artworkRequests.removeValue(forKey: .playlist(id))
        for track in removed.tracks {
            artworkRequests.removeValue(forKey: .track(playlistID: id, trackID: track.id))
        }
        var covers = Set(removed.tracks.compactMap(\.artworkID))
        if let cover = removed.artworkID { covers.insert(cover) }
        retireArtwork(covers)
    }

    func artworkImage(for id: UUID?) async -> CGImage? {
        await artworkImage(for: id, minimumSidePixels: 128)
    }

    func artworkImage(for id: UUID?, minimumSidePixels: Int) async -> CGImage? {
        guard let id else { return nil }
        loadedArtwork = true
        return await artworkStore.image(for: id, minimumSidePixels: minimumSidePixels)
    }

    @discardableResult
    func setArtwork(from source: URL, for target: MusicArtworkTarget) async -> Bool {
        guard artworkLocation(for: target) != nil, !closed else { return false }
        let request = UUID()
        artworkRequests[target] = request
        defer {
            if artworkRequests[target] == request { artworkRequests.removeValue(forKey: target) }
        }
        do {
            let cover = try await artworkStore.store(source: source, for: target)
            guard !Task.isCancelled, !closed, artworkRequests[target] == request,
                  updateArtwork(for: target, to: cover) else {
                await artworkStore.remove([cover])
                return false
            }
            return true
        } catch is CancellationError {
            return false
        } catch {
            if artworkRequests[target] == request, !Task.isCancelled, !closed {
                self.error = (error as? MusicArtworkError)?.errorDescription
                    ?? String(localized: "Could not save the artwork.")
            }
            return false
        }
    }

    @discardableResult
    func removeArtwork(for target: MusicArtworkTarget) -> Bool {
        artworkRequests.removeValue(forKey: target)
        return updateArtwork(for: target, to: nil)
    }

    private func artworkLocation(for target: MusicArtworkTarget) -> (playlist: Int, track: Int?)? {
        switch target {
        case .playlist(let id):
            guard let playlist = playlists.firstIndex(where: { $0.id == id }) else { return nil }
            return (playlist, nil)
        case .track(let playlistID, let trackID):
            guard let playlist = playlists.firstIndex(where: { $0.id == playlistID }),
                  let track = playlists[playlist].tracks.firstIndex(where: { $0.id == trackID }) else { return nil }
            return (playlist, track)
        }
    }

    private func updateArtwork(for target: MusicArtworkTarget, to cover: UUID?) -> Bool {
        guard let location = artworkLocation(for: target) else { return false }
        var updated = playlists
        let previous: UUID?
        if let track = location.track {
            previous = updated[location.playlist].tracks[track].artworkID
            updated[location.playlist].tracks[track].artworkID = cover
        } else {
            previous = updated[location.playlist].artworkID
            updated[location.playlist].artworkID = cover
        }
        guard previous != cover else { return true }
        guard save(updated) else { return false }
        if let previous { retireArtwork([previous]) }
        return true
    }

    private func retireArtwork(_ covers: Set<UUID>) {
        guard !covers.isEmpty else { return }
        var unreferenced = covers
        for playlist in playlists {
            if let cover = playlist.artworkID { unreferenced.remove(cover) }
            for track in playlist.tracks {
                if let cover = track.artworkID { unreferenced.remove(cover) }
            }
            if unreferenced.isEmpty { return }
        }
        let store = artworkStore
        Task { await store.remove(unreferenced) }
    }

    private func playlistName(_ value: String, ignoring id: UUID? = nil) -> String? {
        let name = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 80 else {
            error = String(localized: "Choose a playlist name between 1 and 80 characters.")
            return nil
        }
        guard !playlists.contains(where: {
            $0.id != id && $0.name.compare(name, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
        }) else {
            error = String(localized: "A playlist already has that name.")
            return nil
        }
        return name
    }

    @discardableResult
    private func save(_ value: [MusicPlaylist]) -> Bool {
        guard playlistsReadable else {
            error = String(localized: "Saving is paused to preserve the playlists file.")
            return false
        }
        do {
            let data = try JSONEncoder().encode(value)
            guard data.count <= Self.maxPlaylistBytes else {
                error = String(localized: "Playlists cannot exceed 2 MiB.")
                return false
            }
            try FileManager.default.createDirectory(at: playlistFile.deletingLastPathComponent(),
                withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try data.write(to: playlistFile, options: .atomic)
            playlists = value
            return true
        } catch {
            self.error = String(localized: "Could not save the playlists.")
            return false
        }
    }

    private var loopsCurrentFile: Bool {
        repeatMode == .track || (repeatMode == .playlist && queue.count == 1)
    }

    private func updateCanAdvance() {
        let available = queue.hasNext(wrapping: repeatMode == .playlist)
        if canAdvance != available { canAdvance = available }
        refreshMediaNavigation()
    }

    private func resetPlaybackControls() {
        pauseRequest = nil
        automaticPauseFailure = nil
        audioOutputHold = false
        repeatRequest = nil
        seekRequest = nil
        pendingSeek = nil
        volumeRequest = nil
        externalClock = nil
    }

    private func playCurrent(offlineAudio: OfflinePlayback? = nil) {
        guard let track = queue.current else { return }
        activeSharedPlayback = nil
        sharedOutput = nil
        error = nil
        resetPlaybackControls()
        updateCanAdvance()
        wantedPlayback = PlaybackRequest(track: track, allowsDownload: offlineAudio == nil)
        playback = .preparing(track)
        stopPlaybackJob()
        runPendingWork(offlineAudio: offlineAudio)
    }

    private func stopPlaybackJob() {
        guard let job = playbackJob else { return }
        switch job.source {
        case .preparing(let process, let deadline):
            deadline.cancel()
            progressive?.stop()
            progressive = nil
            process.stopMusicChild()
        case .external(let process):
            process.stopMusicChild()
        case .native(let player):
            playbackJob = nil
            player.stop()
            job.discardFolder()
        }
    }

    private func runPendingWork(offlineAudio: OfflinePlayback? = nil) {
        guard !closed else { return }
        if offline.isTransferring {
            if wantedPlayback != nil || wantedSearch != nil { offline.suspendTransfer() }
            return
        }
        if let request = wantedPlayback, playbackJob?.id != request.id {
            guard playbackJob == nil else { return }
            if let searchJob {
                if !searchJob.suspendingForPlayback {
                    self.searchJob?.suspendingForPlayback = true
                    searchJob.deadline.cancel()
                    searchJob.cancel()
                }
            } else {
                let localAudio = offlineAudio.flatMap { $0.track.id == request.track.id ? $0.file : nil }
                beginDownload(request, localAudio: localAudio)
            }
            return
        }
        if let request = wantedSearch, searchJob == nil, playbackJob?.isPreparing != true {
            beginSearch(request)
        }
        if playbackJob == nil, searchJob == nil {
            offline.resumeIfPossible(transfer: MusicTools.downloadOffline) { [weak self] in
                self?.runPendingWork()
            }
        }
    }

    private func beginSearch(_ request: SearchRequest) {
        let deadline = DispatchWorkItem { [weak self] in
            guard let self, self.searchJob?.id == request.id, self.wantedSearch?.id == request.id else { return }
            self.cancelSearch()
            self.error = String(localized: "The search timed out. Check your connection and try again.")
        }
        let task = Task { [weak self] in
            let items = await Self.nativeResults(request)
            guard let self, let job = self.searchJob, job.id == request.id else { return }
            if Task.isCancelled || self.wantedSearch?.id != request.id || job.suspendingForPlayback {
                self.endSearch()
            } else if let items, !items.hasMore {
                self.endSearch { self.publishNativeResults(items, kind: request.kind) }
            } else {
                if let items { self.publishNativeResults(items, kind: request.kind) }
                self.beginExtractorSearch(request)
            }
        }
        searchJob = SearchJob(id: request.id, cancel: { task.cancel() }, deadline: deadline)
        DispatchQueue.main.asyncAfter(deadline: .now() + 35, execute: deadline)
    }

    private nonisolated static func nativeResults(_ request: SearchRequest) async -> NativeSearchResults? {
        switch request.kind {
        case .video:
            guard let id = MusicTools.canonicalVideoID(request.target),
                  let item = try? await MusicYouTubePage.video(id) else { return nil }
            return .init(items: [item])
        case .tracks, .playlists:
            guard let query = request.query else { return nil }
            let kind: MusicYouTubePage.Kind = if case .playlists = request.kind { .playlist } else { .video }
            guard let page = try? await MusicYouTubePage.searchPage(query, kind: kind) else { return nil }
            return .init(items: page.items, hasMore: page.hasMore)
        case .playlist:
            return nil
        }
    }

    private func publishNativeResults(_ response: NativeSearchResults, kind: SearchRequest.Kind) {
        func track(_ item: MusicYouTubePage.Result) -> MusicTrack {
            MusicTrack(id: item.id, title: item.title, artist: item.creator, duration: item.duration)
        }
        switch kind {
        case .video, .tracks:
            results = response.items.map(track)
        case .playlists:
            searchPlaylists = response.items.map {
                MusicYouTubePlaylist(id: $0.id, title: $0.title, author: $0.creator, trackCount: $0.trackCount)
            }
        case .playlist:
            break
        }
    }

    private func beginExtractorSearch(_ request: SearchRequest) {
        do {
            let arguments = MusicTools.ytOptions + request.extraction + [
                "--skip-download", "--print",
                "%(.{id,title,url,ie_key,channel,uploader,duration,live_status,availability,playlist_count,playlist_title})j",
                "--", request.target
            ]
            let process = try MusicTools.startExtractor(arguments, maxBytes: request.byteLimit) { [weak self] output in
                self?.searchFinished(request, output)
            }
            searchJob?.cancel = { process.stopMusicChild() }
        } catch {
            endSearch { self.error = error.localizedDescription }
        }
    }

    private func searchFinished(_ request: SearchRequest, _ output: MusicTools.ExtractorOutput) {
        guard searchJob?.id == request.id else { return }
        endSearch { publishExtractorResults(request, output) }
    }

    private func endSearch(_ publish: () -> Void = {}) {
        guard let job = searchJob else { return }
        job.deadline.cancel()
        searchJob = nil
        if !job.suspendingForPlayback, wantedSearch?.id == job.id {
            wantedSearch = nil
            isSearching = false
            publish()
        }
        runPendingWork()
    }

    private func publishExtractorResults(_ request: SearchRequest, _ output: MusicTools.ExtractorOutput) {
        guard output.ok else {
            if case .playlist = request.kind {
                error = String(localized: "YouTube did not return the tracks in this playlist.")
            } else {
                error = String(localized: "YouTube search failed. Try again in a moment.")
            }
            return
        }
        switch request.kind {
        case .video, .tracks: results = MusicYouTubeSearch.tracks(from: output.data)
        case .playlists: searchPlaylists = MusicYouTubeSearch.summaries(from: output.data)
        case .playlist(let playlist):
            if let preview = MusicYouTubeSearch.preview(from: output.data, id: playlist.id, fallbackTitle: playlist.title) {
                youtubePlaylist = preview
                playlistPreviewCache.save(preview)
            } else {
                error = String(localized: "This playlist contains no accessible tracks.")
            }
        }
    }

    private func beginDownload(_ request: PlaybackRequest, localAudio: URL? = nil) {
        if let localAudio = localAudio ?? offline.playbackFile(for: request.track.id) {
            if request.track.isLocal || MusicTools.isMPEG4(localAudio) {
                startNativePlayer(request, folder: nil, file: localAudio)
            } else {
                startExternalPlayer(request, folder: nil, file: localAudio)
            }
            return
        }
        guard request.allowsDownload else {
            failPlayback(String(localized: "Could not find the offline copy of the next track."))
            return
        }
        guard let url = request.track.sourceURL else {
            failPlayback(request.track.isLocal ? String(localized: "Could not find this audio file.") :
                         String(localized: "This track does not have a valid public YouTube link."))
            return
        }
        var folder: URL?
        do {
            let location = try MusicTools.privateFolder()
            folder = location
            let file = location.appendingPathComponent("audio")
            if recentAudio.restore(request.track.id, to: file) {
                startNativePlayer(request, folder: location, file: file, origin: .recent)
                return
            }
            try downloadOnline(request, url: url, folder: location, file: file, preferDirect: true,
                               expiresAt: .now() + 150)
        } catch {
            if let folder { MusicTools.discard(folder) }
            failPlayback(error.localizedDescription)
        }
    }

    private func downloadOnline(_ request: PlaybackRequest, url: String, folder: URL, file: URL,
                                preferDirect: Bool, expiresAt: DispatchTime) throws {
        let deadline = DispatchWorkItem { [weak self] in
            guard let self, self.playbackJob?.id == request.id, self.wantedPlayback?.id == request.id else { return }
            self.failPlayback(String(localized: "Audio loading timed out."))
        }
        let process = try MusicTools.downloadAudio(url: url, to: file, maxBytes: MusicRecentAudio.maxBytes,
            forPlayback: true, preferDirect: preferDirect, progress: { [weak self] bytes in
                self?.receivedAudio(request, file: file, bytes: bytes)
            }) { [weak self] output in
                guard let self else { MusicTools.discard(folder); return }
                self.downloadFinished(request, url: url, folder: folder, file: file, output: output,
                                      preferDirect: preferDirect, expiresAt: expiresAt)
            }
        playbackJob = PlaybackJob(id: request.id, folder: folder,
                                  source: .preparing(process, deadline))
        DispatchQueue.main.asyncAfter(deadline: expiresAt, execute: deadline)
    }

    private func receivedAudio(_ request: PlaybackRequest, file: URL, bytes: Int) {
        guard !closed, playbackJob?.id == request.id, wantedPlayback?.id == request.id,
              playbackJob?.isPreparing == true, progressive != nil || permitsProgressive?() != false else { return }
        if progressive == nil { progressive = MusicProgressiveAudio(file: file) }
        guard let progressive else { return }
        let wasStarted = progressive.started
        progressive.received(bytes, volume: outputVolume)
        if !wasStarted && progressive.started {
            playback = .playing(request.track)
            collection.recordPlayed(request.track)
        }
    }

    private func downloadFinished(_ request: PlaybackRequest, url: String, folder: URL, file: URL,
                                  output: MusicTools.ExtractorOutput, preferDirect: Bool, expiresAt: DispatchTime) {
        guard playbackJob?.id == request.id else { MusicTools.discard(folder); return }
        playbackJob?.cancelDeadline()
        playbackJob = nil
        guard !closed, wantedPlayback?.id == request.id else {
            MusicTools.discard(folder)
            runPendingWork()
            return
        }
        let downloaded = output.ok && output.bytes > 0
        let isAAC = downloaded && MusicTools.isMPEG4(file)
        if preferDirect && !isAAC && !output.limitExceeded && !isProgressive {
            progressive = nil
            MusicTools.discard(file)
            do {
                try downloadOnline(request, url: url, folder: folder, file: file, preferDirect: false,
                                   expiresAt: expiresAt)
            }
            catch {
                MusicTools.discard(folder)
                failPlayback(error.localizedDescription)
            }
            return
        }
        guard downloaded, isAAC || !isProgressive else {
            progressive?.stop()
            progressive = nil
            MusicTools.discard(folder)
            failPlayback(output.limitExceeded ? String(localized: "The audio exceeds the 64 MiB limit.") :
                         String(localized: "The public audio for this track is unavailable or exceeds the size limit."))
            return
        }
        if isAAC {
            startNativePlayer(request, folder: folder, file: file, origin: .downloaded)
        } else {
            progressive = nil
            startExternalPlayer(request, folder: folder, file: file)
        }
    }

    private func startNativePlayer(
        _ request: PlaybackRequest, folder: URL?, file: URL, origin: AudioOrigin = .offline
    ) {
        let continuing = isProgressive
        let paused = progressive?.paused == true
        let position = progressive?.elapsed ?? 0
        // Release the partial decoder before binding the final sample table.
        progressive?.stop()
        progressive = nil
        if let player = try? NativeMusicPlayer(file: file, completion: { [weak self] ok in
            guard let self, self.playbackJob?.id == request.id,
                  self.wantedPlayback?.id == request.id else { return }
            if !ok {
                if origin != .offline { self.recentAudio.remove(request.track.id) }
                if case .paused = self.playback {
                    self.failPlayback("La lecture de ce titre a été interrompue.")
                    return
                }
                self.playbackJob = nil
                self.startExternalPlayer(request, folder: folder, file: file)
            } else {
                if self.activeSharedPlayback == request.id, let onSharedTrackEnded = self.onSharedTrackEnded {
                    self.playback = .paused(request.track)
                    self.playbackPositionChanged.send()
                    if self.sharedOutput?.requiresPause(afterSwitchTo: MusicAudioOutput.current()) == true {
                        self.pauseForLostAudioOutput()
                    }
                    if onSharedTrackEnded(), self.canAdvance { self.next() }
                } else {
                    self.finishTrack(folder: folder, success: true)
                }
            }
        }) {
            player.setLooping(loopsCurrentFile)
            player.setVolume(outputVolume)
            if continuing && position > 0 {
                player.seek(to: min(position, max(0, (player.position.duration ?? 0) - 0.01)))
            }
            if paused ? player.setPaused(true) : player.start() {
                playbackJob = PlaybackJob(id: request.id, folder: folder, source: .native(player))
                playback = paused ? .paused(request.track) : .playing(request.track)
                if origin == .downloaded { recentAudio.retain(file, for: request.track.id) }
                if !continuing { collection.recordPlayed(request.track) }
                else { playbackPositionChanged.send() }
                runPendingWork()
                return
            }
        }
        if continuing {
            if let folder { MusicTools.discard(folder) }
            failPlayback("La lecture progressive n’a pas pu continuer.")
            return
        }
        if origin == .recent {
            recentAudio.remove(request.track.id)
            if let folder { MusicTools.discard(folder) }
            beginDownload(request)
        } else {
            startExternalPlayer(request, folder: folder, file: file)
        }
    }

    private func startExternalPlayer(
        _ request: PlaybackRequest, folder: URL?, file: URL, retryAtEOF: Bool = true
    ) {
        let location: URL
        do {
            location = try folder ?? MusicTools.privateFolder()
        } catch {
            failPlayback(error.localizedDescription)
            return
        }
        do {
            let process = try MusicTools.startPlayer(file: file, folder: location, looping: loopsCurrentFile,
                                                    volume: outputVolume) { [weak self] status in
                guard let self else { MusicTools.discard(location); return }
                self.playerFinished(request, folder: location, file: file, status: status, retryAtEOF: retryAtEOF)
            }
            playbackJob = PlaybackJob(id: request.id, folder: location, source: .external(process))
            let duration = request.track.duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
            externalClock = ExternalClock(duration: duration, looping: loopsCurrentFile)
            inspectExternalTrack(request, folder: location)
            playback = .playing(request.track)
            runPendingWork()
        } catch {
            MusicTools.discard(location)
            failPlayback(error.localizedDescription)
        }
    }

    private func inspectExternalTrack(
        _ request: PlaybackRequest, folder: URL, retries: Int = 3,
        delay: DispatchTimeInterval = .milliseconds(350)
    ) {
        let path = folder.appendingPathComponent("player.sock").path
        playerCommands.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard FileManager.default.fileExists(atPath: folder.path) else { return }
            let duration = MusicTools.duration(socketPath: path)
            let opened = duration != nil || (retries == 0 && MusicTools.hasOpenedAudio(socketPath: path))
            Task { @MainActor [weak self] in
                guard let self, self.playbackJob?.id == request.id,
                      self.wantedPlayback?.id == request.id else { return }
                if let duration {
                    if self.externalClock?.duration == nil { self.objectWillChange.send() }
                    self.externalClock?.duration = duration
                    self.refreshMediaNavigation()
                } else if retries > 0 {
                    self.inspectExternalTrack(request, folder: folder, retries: retries - 1,
                                              delay: .milliseconds(200))
                }
                if opened { self.collection.recordPlayed(request.track) }
            }
        }
    }

    private func playerFinished(
        _ request: PlaybackRequest, folder: URL, file: URL, status: Int32, retryAtEOF: Bool
    ) {
        guard playbackJob?.id == request.id else { MusicTools.discard(folder); return }
        playbackJob = nil
        let pendingAutomaticPause = automaticPauseFailure != nil
        resetPlaybackControls()
        guard !closed, wantedPlayback?.id == request.id else {
            MusicTools.discard(folder)
            runPendingWork()
            return
        }
        if pendingAutomaticPause || playback == .paused(request.track) {
            MusicTools.discard(folder)
            stop()
            return
        }
        if status == 0 { collection.recordPlayed(request.track) }
        if status == 0, loopsCurrentFile, retryAtEOF {
            // A mode change at EOF can race mpv; the verified audio is still here.
            startExternalPlayer(request, folder: folder, file: file, retryAtEOF: false)
            return
        }
        finishTrack(folder: folder, success: status == 0 && !loopsCurrentFile)
    }

    private func finishTrack(folder: URL?, success: Bool) {
        playbackJob = nil
        if let folder { MusicTools.discard(folder) }
        guard success else {
            failPlayback(String(localized: "Could not play this audio file."))
            return
        }
        if activeSharedPlayback != nil { stop() }
        else if case .paused = playback { stop() }
        else if canAdvance { next() }
        else if autoplayEnabled, !autoplaySuspended, repeatMode == .off, sharedGuestPlaying == nil,
                let nextAudio = nextAutoplayTrack() {
            queue.enqueue(nextAudio.track, first: false)
            queue.advance(wrapping: false)
            playCurrent(offlineAudio: nextAudio)
        }
        else { stop() }
    }

    private func nextAutoplayTrack() -> OfflinePlayback? {
        firstAutoplayMatch(offline.playbackFile(for:))
    }

    private func firstAutoplayMatch(_ resolve: (String) -> URL?) -> OfflinePlayback? {
        guard queue.count < Self.maxQueueTracks else { return nil }
        var excluded = queue.trackIDs
        for track in playlists.lazy.flatMap(\.tracks) where excluded.insert(track.id).inserted {
            if let file = resolve(track.id) { return OfflinePlayback(track: track, file: file) }
        }
        return nil
    }

    private func failPlayback(_ message: String) {
        error = message
        stop()
    }
}

@MainActor
final class NativeMusicPlayer: NSObject, AVAudioPlayerDelegate {
    private let player: AVAudioPlayer
    private var completion: ((Bool) -> Void)?
    private var looping = false
    private var paused = false
    var retainsTrackAtEnd = false

    init(file: URL, completePrefix: Int? = nil, completion: @escaping (Bool) -> Void) throws {
        let candidate: AVAudioPlayer
        if let n = completePrefix {
            // A partial next media box can make the file decoder reject an otherwise valid fragment.
            guard (1...262144).contains(n) else { throw CocoaError(.fileReadUnknown) }
            let input = try FileHandle(forReadingFrom: file)
            defer { try? input.close() }
            guard let data = try input.read(upToCount: n), data.count == n else { throw CocoaError(.fileReadUnknown) }
            candidate = try AVAudioPlayer(data: data)
        } else {
            candidate = try AVAudioPlayer(contentsOf: file)
        }
        guard candidate.duration.isFinite, candidate.duration > 0 else {
            throw CocoaError(.fileReadUnknown)
        }
        player = candidate
        self.completion = completion
        super.init()
        player.delegate = self
    }

    func start() -> Bool { player.play() }

    var fileURL: URL? { player.url }

    func startShared(at position: TimeInterval, after delay: TimeInterval) -> Bool {
        guard position.isFinite, position >= 0, (0.015...3).contains(delay) else { return false }
        player.pause()
        player.currentTime = min(position, max(0, player.duration - 0.02))
        guard player.play(atTime: player.deviceCurrentTime + delay) else { return false }
        paused = false
        return true
    }

    func setLooping(_ looping: Bool) { self.looping = looping }

    var position: MusicPlaybackPosition {
        .init(elapsed: player.currentTime, duration: player.duration, canSeek: true)
    }

    func seek(to seconds: Double) { player.currentTime = seconds }

    func setVolume(_ value: Double) { player.volume = Float(value) }

    func setPaused(_ paused: Bool) -> Bool {
        if paused {
            self.paused = true
            player.pause()
            return true
        }
        guard player.play() else { return false }
        self.paused = false
        return true
    }

    func stop() {
        completion = nil
        player.delegate = nil
        player.stop()
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in self?.ended(flag) }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        Task { @MainActor [weak self] in self?.ended(false) }
    }

    private func ended(_ success: Bool) {
        guard let callback = completion else { return }
        if success && retainsTrackAtEnd {
            paused = true
            player.currentTime = 0
            callback(true)
            return
        }
        if success && looping {
            // AVAudioPlayer only applies numberOfLoops reliably at start.
            player.currentTime = 0
            if paused || player.play() { return }
        }
        stop()
        callback(success && !looping)
    }
}

struct MusicRecentAudio {
    static let maxBytes = 64 * 1024 * 1024
    static let cacheByteLimit = 32 * 1024 * 1024
    private static let maximumEntries = 6
    private static let maximumAge: TimeInterval = 24 * 60 * 60
    let directory: URL

    func restore(_ trackID: String, to file: URL) -> Bool {
        guard let entry = entry(for: trackID), isPrivateDirectory else { return false }
        // An exact hit need not enumerate or sort the rest of the cache.
        // Validate the requested entry again and keep its work-file link pinned.
        guard Entry(entry, now: Date()) != nil, MusicTools.isMPEG4(entry) else {
            Self.unlinkEntry(entry)
            return false
        }
        do {
            try FileManager.default.linkItem(at: entry, to: file)
            return true
        } catch { return false }
    }

    func retain(_ file: URL, for trackID: String) {
        guard let entry = entry(for: trackID), let audio = Entry(file, now: Date()),
              audio.bytes <= Self.cacheByteLimit else { return }
        let manager = FileManager.default
        do {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
            guard isPrivateDirectory else { return }
            if Entry(entry, now: Date()) != nil { return }
            Self.unlinkEntry(entry)
            trim(bytes: Self.cacheByteLimit - audio.bytes, count: Self.maximumEntries - 1)
            try manager.linkItem(at: file, to: entry)
        } catch {
            // A cache miss or a separate volume leaves playback on its original file.
        }
    }

    func remove(_ trackID: String) {
        if let entry = entry(for: trackID), isPrivateDirectory { Self.unlinkEntry(entry) }
    }

    func prune() {
        guard isPrivateDirectory else { return }
        trim(bytes: Self.cacheByteLimit, count: Self.maximumEntries)
    }

    private func trim(bytes: Int, count: Int) {
        var bytesRemaining = bytes
        var slotsRemaining = count
        for candidate in entries() {
            if slotsRemaining > 0, candidate.bytes <= bytesRemaining {
                bytesRemaining -= candidate.bytes
                slotsRemaining -= 1
            } else {
                Self.unlinkEntry(candidate.url)
            }
        }
    }

    private static func unlinkEntry(_ file: URL) {
        _ = file.withUnsafeFileSystemRepresentation { path in
            path.map { unlink($0) } ?? -1
        }
    }

    private func entry(for trackID: String) -> URL? {
        guard MusicTrack.canonicalURL(for: trackID) != nil else { return nil }
        return directory.appendingPathComponent(trackID)
    }

    private var isPrivateDirectory: Bool {
        var metadata = stat()
        return directory.withUnsafeFileSystemRepresentation { path in
            guard let path, lstat(path, &metadata) == 0 else { return false }
            return metadata.st_mode & S_IFMT == S_IFDIR && metadata.st_mode & 0o077 == 0 && metadata.st_uid == getuid()
        }
    }

    private func entries() -> [Entry] {
        guard let contents = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        else { return [] }
        let now = Date()
        return contents.compactMap { file in
            guard MusicTrack.canonicalURL(for: file.lastPathComponent) != nil else { return nil }
            guard let entry = Entry(file, now: now) else {
                Self.unlinkEntry(file)
                return nil
            }
            return entry
        }.sorted { $0.modified > $1.modified }
    }

    private struct Entry {
        let url: URL
        let bytes: Int
        let modified: Date

        init?(_ file: URL, now: Date) {
            var metadata = stat()
            let isRegular = file.withUnsafeFileSystemRepresentation { path in
                guard let path, lstat(path, &metadata) == 0 else { return false }
                return metadata.st_mode & S_IFMT == S_IFREG && metadata.st_mode & 0o077 == 0
                    && metadata.st_uid == getuid()
            }
            guard isRegular, (1...Int64(MusicRecentAudio.maxBytes)).contains(metadata.st_size) else { return nil }
            let modified = Date(timeIntervalSince1970: TimeInterval(metadata.st_mtimespec.tv_sec)
                + TimeInterval(metadata.st_mtimespec.tv_nsec) / 1_000_000_000)
            guard (0..<MusicRecentAudio.maximumAge).contains(now.timeIntervalSince(modified)) else { return nil }
            url = file
            bytes = Int(metadata.st_size)
            self.modified = modified
        }
    }
}

enum MusicTools {
    struct ExtractorOutput {
        var data = Data()
        var bytes = 0
        var limitExceeded = false
        var ok = false
    }

    private struct ToolError: LocalizedError {
        let text: String
        var errorDescription: String? { text }
    }

    static let ytOptions = [
        "--ignore-config", "--no-cache-dir", "--no-remote-components", "--no-progress",
        "--quiet", "--socket-timeout", "10", "--retries", "1", "--extractor-retries", "1"
    ]

    static let formsOfYouTubeHost = ["youtube.com", "www.youtube.com", "m.youtube.com", "music.youtube.com", "youtu.be"]

    static func canonicalVideoURL(_ input: String) -> String? {
        canonicalVideoID(input).flatMap(MusicTrack.canonicalURL(for:))
    }

    static func canonicalVideoID(_ input: String) -> String? {
        guard let url = URLComponents(string: input), let host = url.host?.lowercased(),
              formsOfYouTubeHost.contains(host), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.user == nil, url.password == nil, url.port == nil else { return nil }

        let parts = url.path.split(separator: "/")
        let id: String?
        if host == "youtu.be", parts.count == 1 {
            id = String(parts[0])
        } else if host != "youtu.be", url.path == "/watch" {
            let matches = (url.queryItems ?? []).filter { $0.name == "v" }
            id = matches.count == 1 ? matches.first?.value : nil
        } else if host != "youtu.be", parts.count == 2, parts[0] == "shorts" {
            id = String(parts[1])
        } else { return nil }
        guard let id, MusicTrack.canonicalURL(for: id) != nil else { return nil }
        return id
    }

    static func path(for tool: String) throws -> URL {
        for directory in ["/opt/homebrew/bin", "/usr/local/bin"] {
            let path = directory + "/" + tool
            if FileManager.default.isExecutableFile(atPath: path) { return URL(fileURLWithPath: path) }
        }
        throw ToolError(text: String(localized: "Could not find \(tool). Install it with Homebrew to play music."))
    }

    static func privateFolder() throws -> URL {
        // Short path for Darwin's Unix-domain socket. mkdtemp creates it atomically with mode 0700.
        var template = Array("/tmp/maxmusic-audio.XXXXXX".utf8CString)
        guard let folder = template.withUnsafeMutableBufferPointer({ buffer -> String? in
            guard let base = buffer.baseAddress, mkdtemp(base) != nil else { return nil }
            return String(cString: base)
        }) else {
            throw ToolError(text: String(localized: "Could not create the temporary audio folder."))
        }
        return URL(fileURLWithPath: folder, isDirectory: true)
    }

    static func discard(_ folder: URL) {
        try? FileManager.default.removeItem(at: folder)
    }

    static func startExtractor(
        _ arguments: [String], to file: URL? = nil, maxBytes: Int,
        progress: (@MainActor @Sendable (Int) -> Void)? = nil,
        completion: @escaping @MainActor (ExtractorOutput) -> Void
    ) throws -> Process {
        let process = try child("yt-dlp", arguments: arguments)
        let output = Pipe()
        process.standardOutput = output
        let target = try file.map { url -> FileHandle in
            guard FileManager.default.createFile(atPath: url.path, contents: nil,
                attributes: [.posixPermissions: 0o600]) else {
                throw ToolError(text: String(localized: "Could not prepare the temporary audio file."))
            }
            return try FileHandle(forWritingTo: url)
        }
        try process.run()
        try? output.fileHandleForWriting.close()
        DispatchQueue.global(qos: .userInitiated).async {
            var result = ExtractorOutput()
            var nextSignal = 4 * 1024
            let reader = output.fileHandleForReading
            do {
                // Reuse a single bounded buffer for the entire transfer. The
                // decoder only sees the file and never receives audio over GCD.
                try withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 32 * 1024) { buffer in
                    guard let base = buffer.baseAddress else { throw CocoaError(.fileReadUnknown) }
                    while true {
                        let count = Darwin.read(reader.fileDescriptor, base, buffer.count)
                        if count < 0 && errno == EINTR { continue }
                        guard count >= 0 else { throw CocoaError(.fileReadUnknown) }
                        if count == 0 { break }
                        if count > maxBytes - result.bytes {
                            result.limitExceeded = true
                            process.stopMusicChild()
                            break
                        }
                        if let target {
                            var offset = 0
                            while offset < count {
                                let written = Darwin.write(target.fileDescriptor, base + offset, count - offset)
                                if written < 0 && errno == EINTR { continue }
                                guard written > 0 else { throw CocoaError(.fileWriteUnknown) }
                                offset += written
                            }
                        } else { result.data.append(base, count: count) }
                        result.bytes += count
                        if let progress, result.bytes >= nextSignal {
                            let available = result.bytes
                            // Short first fragment, then sparse updates for the rest of the track.
                            let step = available < 128 * 1024 ? 8 : (available < 512 * 1024 ? 32 : 128)
                            nextSignal = available + step * 1024
                            DispatchQueue.main.async { progress(available) }
                        }
                    }
                }
                result.ok = !result.limitExceeded
                try target?.close()
            } catch {
                process.stopMusicChild()
                result.ok = false
                try? target?.close()
            }
            try? reader.close()
            process.waitUntilExit()
            result.ok = result.ok && process.terminationStatus == 0
            Task { @MainActor in completion(result) }
        }
        return process
    }

    static func isMPEG4(_ file: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return false }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 8), header.count == 8 else { return false }
        return header.dropFirst(4).elementsEqual("ftyp".utf8)
    }

    private static let standardAAC = "bestaudio[protocol=https][ext=m4a][format_id=140]"
    private static let aacAudio = "bestaudio[protocol=https][ext=m4a]"
    private static let playbackAudioFormat = [standardAAC, aacAudio + "[abr>=96][abr<=160]", aacAudio].joined(separator: "/")
    private static let fallbackAudio = "bestaudio[protocol=https]"

    static func downloadAudio(url: String, to file: URL, maxBytes: Int, forPlayback: Bool = false,
                              preferDirect: Bool = false, progress: (@MainActor @Sendable (Int) -> Void)? = nil,
                              completion: @escaping @MainActor (ExtractorOutput) -> Void) throws -> Process {
        let preferredFormat = forPlayback ? playbackAudioFormat : aacAudio
        let format = preferDirect ? preferredFormat : preferredFormat + "/" + fallbackAudio
        let playbackOptions: [String]
        if preferDirect {
            playbackOptions = ["--extractor-args", "youtube:skip=hls;player_client=visionos;webpage_skip=initial_data;player_skip=initial_data",
                               "--socket-timeout", "6", "--retries", "0", "--extractor-retries", "0"]
        } else {
            playbackOptions = forPlayback ? ["--extractor-args", "youtube:skip=hls;webpage_skip=initial_data;player_skip=initial_data"] : []
        }
        let arguments = ytOptions + playbackOptions + [
            "--no-playlist", "--match-filter", "!is_live", "--max-filesize", "\(maxBytes)",
            "--format", format, "--output", "-", "--", url
        ]
        return try startExtractor(arguments, to: file, maxBytes: maxBytes, progress: progress, completion: completion)
    }

    @MainActor
    static func downloadOffline(_ track: MusicTrack, _ file: URL, _ maxBytes: Int,
                                _ finished: @escaping @MainActor (Bool) -> Void) throws -> () -> Void {
        guard let url = track.sourceURL else { throw ToolError(text: String(localized: "This track has an invalid link.")) }
        let process = try downloadAudio(url: url, to: file, maxBytes: maxBytes) { output in
            finished(output.ok && output.bytes > 0)
        }
        return { process.stopMusicChild() }
    }

    static func startPlayer(
        file: URL, folder: URL, looping: Bool, volume: Double, completion: @escaping @MainActor (Int32) -> Void
    ) throws -> Process {
        let process = try child("mpv", arguments: [
            "--no-config", "--no-terminal", "--no-video", "--audio-display=no", "--ytdl=no",
            "--no-load-scripts", "--input-media-keys=no",
            "--cache=no", "--demuxer-max-bytes=4MiB", "--demuxer-max-back-bytes=1MiB", "--idle=no",
            "--loop-file=\(looping ? "inf" : "no")", "--volume=\(volume * 100)",
            "--input-ipc-server=\(folder.appendingPathComponent("player.sock").path)", "--", file.path
        ])
        process.standardOutput = FileHandle.nullDevice
        process.terminationHandler = { finished in
            let status = finished.terminationStatus
            Task { @MainActor in completion(status) }
        }
        try process.run()
        return process
    }

    private static func child(_ tool: String, arguments: [String]) throws -> Process {
        let process = Process()
        process.executableURL = try path(for: tool)
        process.arguments = arguments
        process.environment = ["PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
                               "HOME": NSHomeDirectory(), "LANG": "en_US.UTF-8"]
        if tool == "yt-dlp" {
            // The optional JS helper inherits these flags only for this process.
            // Avoid an aggressive heap cap that could break longer tracks.
            process.environment?["DENO_V8_FLAGS"] = "--optimize-for-size,--max-semi-space-size=2"
        }
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        return process
    }

    enum PlayerCommand {
        case pause(Bool), loop(Bool), seek(Double), volume(Double), duration, timePosition

        var arguments: [Any] {
            switch self {
            case .pause(let paused): return ["set_property", "pause", paused]
            case .loop(let looping): return ["set_property", "loop-file", looping ? "inf" : "no"]
            case .seek(let seconds): return ["set_property", "time-pos", seconds]
            case .volume(let level): return ["set_property", "volume", level * 100]
            case .duration: return ["get_property", "duration"]
            case .timePosition: return ["get_property", "time-pos"]
            }
        }
    }

    static func send(_ command: PlayerCommand, socketPath: String) -> Bool {
        response(to: command, socketPath: socketPath)?["error"] as? String == "success"
    }

    static func duration(socketPath: String) -> Double? {
        guard let reply = response(to: .duration, socketPath: socketPath), reply["error"] as? String == "success",
              let value = reply["data"] as? Double, value.isFinite, value > 0 else { return nil }
        return value
    }

    static func hasOpenedAudio(socketPath: String) -> Bool {
        send(.timePosition, socketPath: socketPath)
    }

    private static func response(to command: PlayerCommand, socketPath: String) -> [String: Any]? {
        var address = sockaddr_un()
        guard socketPath.utf8.count < MemoryLayout.size(ofValue: address.sun_path) else { return nil }
        let client = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard client >= 0 else { return nil }
        defer { Darwin.close(client) }

        var timeout = timeval(tv_sec: 1, tv_usec: 0)
        var noSignal: Int32 = 1
        _ = setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { target in
            target.copyBytes(from: socketPath.utf8CString.map { UInt8(bitPattern: $0) })
        }
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                // mpv creates its socket after the child has started.
                let deadline = DispatchTime.now() + .milliseconds(800)
                while Darwin.connect(client, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) != 0 {
                    guard errno == ENOENT || errno == ECONNREFUSED, DispatchTime.now() < deadline else { return false }
                    Thread.sleep(forTimeInterval: 0.025)
                }
                return true
            }
        }
        guard connected, var wire = try? JSONSerialization.data(
            withJSONObject: ["command": command.arguments, "request_id": 1]
        ) else { return nil }
        wire.append(10)
        let sent = wire.withUnsafeBytes { buffer -> Bool in
            guard let base = buffer.baseAddress else { return false }
            var offset = 0
            while offset < buffer.count {
                let count = Darwin.send(client, base.advanced(by: offset), buffer.count - offset, 0)
                guard count > 0 else { return false }
                offset += count
            }
            return true
        }
        guard sent else { return nil }
        var response = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while response.count < 8_192 {
            let count = buffer.withUnsafeMutableBytes { recv(client, $0.baseAddress, $0.count, 0) }
            guard count > 0 else { return nil }
            response.append(contentsOf: buffer.prefix(count))
            for line in response.split(separator: 10) {
                if let reply = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                   reply["request_id"] as? Int == 1 {
                    return reply
                }
            }
        }
        return nil
    }
}

private extension Process {
    func stopMusicChild() {
        if isRunning { terminate() }
    }
}
