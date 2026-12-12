import Combine
import CoreTransferable
import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#endif

@main
struct MaxMusicMobile: App {
    var body: some Scene {
        WindowGroup { MobileMusicView() }
    }
}

private struct MobileMusicView: View {
    @Environment(\.horizontalSizeClass) private var width
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @StateObject private var player = MobileMusicPlayer()
    @StateObject private var model = MobileLibraryModel()
    @StateObject private var soundShare = MusicSharingCoordinator()
    @State private var onlineInput = ""
    @State private var editTrack: MobileTrack?
    @State private var playlistItem: MobilePlaylistItem?
    @State private var catalog: [MobileNativeTrack] = []
    @State private var unavailableSources = 0
    @State private var playlists: [MobileAudiusPlaylist] = []
    @State private var selectedPlaylist: String?
    #if MAXMUSIC_PRIVATE_SOURCES
    @State private var youtubeResults: [MobileYouTubeCatalog.Result] = []
    @State private var youtubeRequest: YouTubeRequest?
    #endif
    @State private var searchScope = SearchScope.tracks
    @FocusState private var searchFocused: Bool
    @State private var searchTerm: String?
    @State private var searchTask: Task<Void, Never>?
    @State private var searchLoading = false
    @State private var searchError: String?
    @State private var download: Download?
    @State private var downloadTask: Task<Void, Never>?
    @State private var playbackTask: Task<Void, Never>?
    @State private var queue: [MobilePlaylistItem] = []
    @State private var queuePosition: Int?
    @State private var repeatTrack = false
    @State private var mobileNotice: String?

    private enum SearchScope: CaseIterable {
        case tracks, playlists
        #if MAXMUSIC_PRIVATE_SOURCES
        case youtube
        #endif

        var title: LocalizedStringKey {
            switch self {
            case .tracks: "Tracks"
            case .playlists: "Playlists"
            #if MAXMUSIC_PRIVATE_SOURCES
            case .youtube: "YouTube"
            #endif
            }
        }

        var placeholder: String {
            #if MAXMUSIC_PRIVATE_SOURCES
            if self == .youtube { return String(localized: "Track or YouTube link") }
            #endif
            return String(localized: "Track, artist, or audio link")
        }
    }

    #if MAXMUSIC_PRIVATE_SOURCES
    private enum YouTubeRequest: Equatable {
        case search(String, MobileYouTubeCatalog.Kind)
        case playlist(String)
    }
    #endif

    private struct Download {
        let id = UUID()
        let title: String
        var fraction: Double?
    }

    var body: some View {
        Group {
            if width == .regular {
                NavigationSplitView {
                    library
                } detail: {
                    playerDetail
                }
            } else {
                NavigationStack {
                    compactLibrary
                }
            }
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            if phase == .active {
                soundShare.configure(
                    willJoin: { [weak player = self.player] in player?.stop() },
                    observeGuestOutput: { _ in {} })
                soundShare.setSelectionPreparation { [weak player = self.player] in
                    guard let player, player.canPrepareForSharing else { return nil }
                    try await player.prepareForSharing()
                    try Task.checkCancellation()
                    guard player.isPlaying else { return nil }
                    return Self.shareSelection(player)
                }
                player.playbackChanged = { [weak player = self.player, weak soundShare = self.soundShare] in
                    guard let player, let soundShare else { return }
                    Self.updateSoundSharePlayback(player, soundShare)
                }
                player.sharedOutputInterrupted = { [weak soundShare = self.soundShare] in soundShare?.interruptOutput() }
                player.sharedTrackEnded = { [weak soundShare = self.soundShare] in soundShare?.trackEnded() ?? false }
                player.hasSharedSession = { [weak soundShare = self.soundShare] in soundShare?.activePeer != nil }
                player.sharedPlaybackCommand = { [weak soundShare = self.soundShare] requested in
                    guard let soundShare else { return false }
                    return soundShare.requestPlaying(requested ?? !(soundShare.isPlaying || soundShare.isBuffering))
                }
                Self.updateSoundSharePlayback(player, soundShare)
                soundShare.nearby.updateMobileForeground(true)
                soundShare.nearby.resumeVisibility()
                soundShare.retryConnectionIfNeeded()
                refreshRemoteQueue()
            }
            if phase == .background { soundShare.nearby.updateMobileForeground(false) }
        }
        .task {
            do {
                model.tracks = try await model.store.tracks()
                model.loading = false
            } catch {
                model.loading = false
                model.failure = error.localizedDescription
            }
        }
        .fileImporter(isPresented: $model.showsImporter, allowedContentTypes: [.audio], allowsMultipleSelection: true) {
            handleImport($0)
        }
        .onReceive(player.remoteTrackSkip) { offset in
            if let index = queuePosition { playQueued(index + offset) }
        }
        .onChange(of: queuePosition) { _, _ in refreshRemoteQueue() }
        .onChange(of: queue.count) { _, _ in refreshRemoteQueue() }
        .onReceive(soundShare.$title.combineLatest(soundShare.$isPlaying, soundShare.$isGuest)) { title, playing, isGuest in
            player.setSharedNowPlaying(title: isGuest ? title : nil, playing: playing)
        }
        .sheet(isPresented: $model.showsSharing) {
            MusicSharingSheet(nearby: soundShare.nearby, activePeer: soundShare.activePeer,
                              pendingPeer: soundShare.pendingPeer, failure: soundShare.failure,
                              join: soundShare.join, leave: soundShare.leave)
        }
        .sheet(item: $editTrack) { track in
            MobileAudioEditor(title: track.title, source: model.store.originalAudioURL(for: track),
                              hasEdit: model.store.hasEdit(for: track), save: { rendered in
                try await model.store.saveEdit(for: track, rendered: rendered)
                if player.track?.id == track.id { play(track, autoplay: false) }
            }, restore: {
                try await model.store.restoreOriginal(for: track)
                if player.track?.id == track.id { play(track, autoplay: false) }
            })
        }
        .sheet(item: $playlistItem) { item in
            MobileAddToPlaylistView(store: model.store, item: item)
        }
        .onReceive(player.$finishedPlayback.dropFirst()) { _ in
            handleEndOfTrack()
        }
        .onChange(of: player.onlineFailure) { _, error in
            if let error { model.failure = error }
        }
        .confirmationDialog("Remove from Library?", isPresented: Binding(
            get: { model.removal != nil },
            set: { if !$0 { model.removal = nil } }
        ), titleVisibility: .visible) {
            if let track = model.removal {
                Button("Remove Copy", role: .destructive) { remove(track) }
            }
        } message: {
            Text("\(MobileProduct.name) will remove its imported copy from the library.")
        }
        .alert("Music", isPresented: Binding(
            get: { model.failure != nil },
            set: { if !$0 { model.failure = nil } }
        )) {
            Button("OK") { model.failure = nil }
        } message: {
            Text(model.failure ?? "")
        }
    }

    private var library: some View {
        List {
            Section {
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                    TextField(searchScope.placeholder, text: $onlineInput)
                        .accessibilityLabel("Search for a track or artist")
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .submitLabel(.search)
                        .focused($searchFocused)
                        .onSubmit(openOnline)
                    if !onlineInput.isEmpty {
                        Button("Search", systemImage: "arrow.right.circle.fill", action: openOnline)
                            .buttonStyle(.borderless)
                            .labelStyle(.iconOnly)
                            .frame(minWidth: 44, minHeight: 44)
                    }
                }
                Picker("Search Scope", selection: Binding(get: { searchScope }, set: { selectSearchScope($0) })) {
                    ForEach(SearchScope.allCases, id: \.self) { scope in Text(scope.title).tag(scope) }
                }
                .pickerStyle(.segmented)
            } header: {
                Text("Search")
            } footer: {
                if searchScope == .tracks {
                    Text("Search uses the Openverse API. MaxMusic is independent of Openverse.")
                }
            }

            searchResultsSection

            Section {
                if let download {
                    VStack(alignment: .leading, spacing: 5) {
                        if let fraction = download.fraction {
                            ProgressView(value: fraction) { Text(download.title) }
                        } else {
                            ProgressView(download.title)
                        }
                        Button("Cancel", systemImage: "xmark.circle") { downloadTask?.cancel() }
                            .buttonStyle(.borderless)
                    }
                }
                if let mobileNotice {
                    HStack {
                        Text(mobileNotice).foregroundStyle(.secondary)
                        Spacer(minLength: 4)
                        Button("Dismiss", systemImage: "xmark") { self.mobileNotice = nil }
                            .buttonStyle(.borderless)
                            .labelStyle(.iconOnly)
                    }
                }
                NavigationLink {
                    MobilePlaylistsView(store: model.store, tracks: model.tracks,
                                        playPlaylist: startPlaylist, edit: startEditing,
                                        downloadPlaylist: startPlaylistDownload)
                } label: {
                    Label("Playlists", systemImage: "music.note.list")
                }
            } header: {
                Text("Library")
            }

            Section("Offline Tracks") {
                if model.loading || (model.tracks.isEmpty && model.isImporting) {
                    ProgressView(model.isImporting ? LocalizedStringKey("Importing…") : "Loading…")
                } else if model.tracks.isEmpty {
                    Button("Import Audio", systemImage: "plus") { model.showsImporter = true }
                } else {
                    ForEach(model.tracks) { track in libraryRow(track) }
                }
            }
        }
        .navigationTitle(MobileProduct.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                HStack(spacing: 5) {
                    Image("\(MobileProduct.name)Mark")
                        .renderingMode(.original)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 25, height: 25)
                        .clipShape(.rect(cornerRadius: 5))
                        .accessibilityHidden(true)
                    Text(MobileProduct.name).font(.headline)
                }
                .foregroundStyle(.primary)
                .accessibilityAddTraits(.isHeader)
            }
            if width != .regular {
                ToolbarItem(placement: .primaryAction) { listeningButton }
            }
            if !model.tracks.isEmpty {
                ToolbarItem(placement: .primaryAction) {
                    if model.isImporting { ProgressView().accessibilityLabel("Importing…") }
                    else { Button("Import", systemImage: "plus") { model.showsImporter = true } }
                }
            }
        }
    }

    @ViewBuilder private var searchResultsSection: some View {
        #if MAXMUSIC_PRIVATE_SOURCES
        if youtubeRequest != nil {
            youtubeSection
        } else if searchTerm != nil {
            catalogSection
        }
        #else
        if searchTerm != nil { catalogSection }
        #endif
    }

    #if MAXMUSIC_PRIVATE_SOURCES
    private var youtubeSection: some View {
        Section("YouTube") {
            if searchLoading {
                ProgressView("Searching YouTube…")
            } else if let searchError {
                Label(searchError, systemImage: "exclamationmark.circle").foregroundStyle(.secondary)
                Button("Try Again", systemImage: "arrow.clockwise") {
                    if let youtubeRequest { runYouTube(youtubeRequest) }
                }
            } else if youtubeResults.isEmpty {
                Text("No YouTube results.").foregroundStyle(.secondary)
            }
            if !searchLoading, searchError == nil, case .search(let query, let kind) = youtubeRequest {
                Button(kind == .video ? "Search YouTube Playlists" : "Search YouTube Tracks",
                       systemImage: kind == .video ? "music.note.list" : "music.note") {
                    runYouTube(.search(query, kind == .video ? .playlist : .video))
                }
            }
            ForEach(youtubeResults) { result in
                VStack(alignment: .leading, spacing: 6) {
                    Text(result.title).font(.body.weight(.medium))
                    if let creator = result.creator {
                        Text(creator).font(.caption).foregroundStyle(.secondary)
                    }
                    if result.kind == .video {
                        HStack(spacing: 16) {
                            Button("Play", systemImage: "play.fill") { startYouTubeResult(result) }
                            Button("Add to Playlist", systemImage: "text.badge.plus") {
                                playlistItem = .youtubeVideo(id: result.id, title: result.title)
                            }
                            .labelStyle(.iconOnly)
                        }
                        .buttonStyle(.borderless)
                    } else {
                        Button("View Tracks", systemImage: "music.note.list") { runYouTube(.playlist(result.id)) }
                            .buttonStyle(.borderless)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
    #endif

    private var catalogSection: some View {
        Section(selectedPlaylist ?? String(localized: "Results")) {
            if selectedPlaylist != nil {
                Button("All Results", systemImage: "chevron.left") {
                    if let searchTerm { searchCatalog(searchTerm) }
                }
                if !catalog.isEmpty {
                    Button("Save Playlist", systemImage: "plus", action: saveResultPlaylist)
                }
            }
            if searchLoading {
                ProgressView(catalog.isEmpty ? LocalizedStringKey("Searching…") : "Searching other catalogs…")
            } else if let searchError {
                Label(searchError, systemImage: "exclamationmark.circle").foregroundStyle(.secondary)
                Button("Try Again", systemImage: "arrow.clockwise", action: openOnline)
            } else if catalog.isEmpty && playlists.isEmpty {
                Text(unavailableSources == 0 ? LocalizedStringKey("No results found.") : "No tracks found in the available catalogs.")
                    .foregroundStyle(.secondary)
            }
            ForEach(playlists) { playlist in
                Button {
                    if let searchTerm { searchCatalog(searchTerm, playlist: playlist) }
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        Label(playlist.title, systemImage: "music.note.list").foregroundStyle(.primary)
                        Text(playlist.attribution).font(.caption).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                }
                .buttonStyle(.plain)
            }
            ForEach(catalog) { track in
                HStack(spacing: 4) {
                    Button {
                        clearQueue()
                        playResult(track)
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(track.title).foregroundStyle(.primary)
                            Text(track.attribution).font(.caption).foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if model.tracks.contains(where: { $0.catalogID == track.id }) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("Available offline")
                    } else if let url = track.downloadURL {
                        Button("Download \(track.title)", systemImage: "arrow.down.circle") {
                            startDownload(url, title: track.title, attribution: track.downloadAttribution ?? track.attribution, catalogID: track.id)
                        }
                        .labelStyle(.iconOnly)
                        .frame(minWidth: 44, minHeight: 44)
                        .buttonStyle(.borderless)
                        .disabled(download != nil)
                    }
                    Menu {
                        Button("Add to Playlist", systemImage: "text.badge.plus") {
                            playlistItem = .catalogAudio(id: track.id, title: track.title)
                        }
                        if let sourcePage = track.sourcePage {
                            Link(destination: sourcePage) { Label("Source", systemImage: "link") }
                        }
                        if let licensePage = track.licensePage {
                            Link(destination: licensePage) { Label("License", systemImage: "doc.text") }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .frame(minWidth: 44, minHeight: 44)
                            .accessibilityLabel("Actions for \(track.title)")
                    }
                    .buttonStyle(.borderless)
                }
            }
        }
    }

    private func libraryRow(_ track: MobileTrack) -> some View {
        HStack {
            Button {
                clearQueue()
                play(track)
            } label: {
                VStack(alignment: .leading, spacing: 3) {
                    Label(track.title, systemImage: player.track?.id == track.id ? "waveform" : "music.note")
                    if let attribution = track.attribution {
                        Text(attribution).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(player.track?.id == track.id ? .isSelected : [])
            Menu {
                Button("Add to Playlist", systemImage: "text.badge.plus") { playlistItem = .local(track.id) }
                if track.permitsLocalEditing {
                    Button("Edit Audio", systemImage: "waveform.path", action: { startEditing(track) })
                    audioShareLink(track)
                }
                Button("Remove from Library", systemImage: "trash", role: .destructive) {
                    model.removal = track
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .frame(minWidth: 44, minHeight: 44)
                    .accessibilityLabel("Actions for \(track.title)")
            }
            .buttonStyle(.borderless)
        }
    }

    private func startEditing(_ track: MobileTrack) {
        guard track.permitsLocalEditing else { return }
        clearQueue()
        player.stop()
        editTrack = track
    }

    private func selectSearchScope(_ scope: SearchScope) {
        guard searchScope != scope else { return }
        searchScope = scope
        selectedPlaylist = nil
        guard case .search(let query)? = try? MobileOnlineSource(onlineInput) else {
            searchTask?.cancel()
            searchLoading = false
            searchError = nil
            searchTerm = nil
            #if MAXMUSIC_PRIVATE_SOURCES
            resetYouTubeSearch()
            #endif
            catalog = []
            playlists = []
            return
        }
        searchCatalog(query)
    }

    private func openOnline() {
        searchFocused = false
        do {
            switch try MobileOnlineSource(onlineInput) {
            case .search(let term):
                searchCatalog(term)
            #if MAXMUSIC_PRIVATE_SOURCES
            case .youtubeVideo(let id):
                clearQueue()
                playYouTube(id, title: nil, creator: nil, continuingPlayback: player.isPlaying)
            case .youtubePlaylist(let id):
                runYouTube(.playlist(id))
            #endif
            case .audio(let url):
                clearQueue()
                let download = MobileAudioStore.canDownload(url) ? url : nil
                playOnline(url, downloadURL: download)
            }
        } catch { model.failure = error.localizedDescription }
    }

    #if MAXMUSIC_PRIVATE_SOURCES
    private func startYouTubeResult(_ result: MobileYouTubeCatalog.Result) {
        clearQueue()
        if case .playlist = youtubeRequest {
            queue = youtubeResults.filter { $0.kind == .video }.map { .youtubeVideo(id: $0.id, title: $0.title) }
            queuePosition = queue.firstIndex { $0.id == "youtube:" + result.id }
        }
        playYouTube(result.id, title: result.title, creator: result.creator, continuingPlayback: player.isPlaying)
    }

    private func playYouTube(_ id: String, title: String?, creator: String?, continuingPlayback: Bool) {
        if let offline = model.tracks.first(where: { $0.videoID == id }) {
            play(offline)
            return
        }
        resolveAndPlay(title: title ?? "YouTube", continuingPlayback: continuingPlayback, prepareInBackground: true) {
            let recent = MobileRecentYouTubeAudio.shared
            if let (transfer, metadata) = await recent.take(id) {
                defer { try? FileManager.default.removeItem(at: transfer.file) }
                try Task.checkCancellation()
                do {
                    try player.selectTemporaryYouTube(transfer, title: title ?? metadata?.title ?? "YouTube",
                                                     creator: creator ?? metadata?.creator)
                    return
                } catch {
                    await recent.remove(id)
                }
            }
            try Task.checkCancellation()
            let (transfer, stream) = try await MobileYouTubeCatalog.fetchAudio(id)
            defer { try? FileManager.default.removeItem(at: transfer.file) }
            try Task.checkCancellation()
            let name = title ?? stream.title ?? "YouTube"
            let artist = creator ?? stream.creator
            let audio = try player.selectTemporaryYouTube(transfer, title: name, creator: artist)
            if transfer.fileExtension == "m4a" {
                await recent.remember(id, playing: audio, metadata: .init(title: name, creator: artist))
            }
        }
    }

    private func runYouTube(_ request: YouTubeRequest) {
        searchTask?.cancel()
        searchScope = .youtube
        if case .search(let query, _) = request {
            searchTerm = query
        } else {
            searchTerm = nil
        }
        youtubeRequest = request
        youtubeResults = []
        catalog = []
        playlists = []
        selectedPlaylist = nil
        searchLoading = true
        searchError = nil
        searchTask = Task {
            defer { if !Task.isCancelled { searchLoading = false } }
            do {
                let found: [MobileYouTubeCatalog.Result]
                switch request {
                case .playlist(let id):
                    found = try await MobileYouTubeCatalog.playlistVideos(id)
                case .search(let query, let kind):
                    found = try await MobileYouTubeCatalog.search(query, kind: kind)
                }
                try Task.checkCancellation()
                youtubeResults = found
            } catch {
                if !Task.isCancelled { searchError = error.localizedDescription }
            }
        }
    }

    private func resetYouTubeSearch() {
        youtubeRequest = nil
        youtubeResults = []
    }
    #endif

    private func searchCatalog(_ term: String, playlist: MobileAudiusPlaylist? = nil) {
        #if MAXMUSIC_PRIVATE_SOURCES
        if playlist == nil && searchScope == .youtube {
            runYouTube(.search(term, .video))
            return
        }
        resetYouTubeSearch()
        #endif
        searchTask?.cancel()
        searchTerm = term
        selectedPlaylist = playlist?.title
        searchLoading = true
        searchError = nil
        unavailableSources = 0
        catalog = []
        playlists = []
        let scope = searchScope
        searchTask = Task {
            defer { if !Task.isCancelled { searchLoading = false } }
            do {
                if let playlist {
                    let tracks = try await MobileNativeCatalog.playlist(playlist.id)
                    try Task.checkCancellation()
                    catalog = tracks
                } else if scope == .playlists {
                    let found = try await MobileAudiusCatalog.searchPlaylists(term)
                    try Task.checkCancellation()
                    playlists = found
                } else {
                    let found = try await MobileNativeCatalog.search(term) { partial in
                        if !Task.isCancelled { catalog = partial }
                    }
                    try Task.checkCancellation()
                    catalog = found.tracks
                    unavailableSources = found.unavailableSources
                }
            } catch {
                if !Task.isCancelled { searchError = error.localizedDescription }
            }
        }
    }

    private func saveResultPlaylist() {
        guard let title = selectedPlaylist, !catalog.isEmpty else { return }
        let items = catalog.map { MobilePlaylistItem.catalogAudio(id: $0.id, title: $0.title) }
        Task {
            do {
                let playlist = try await model.store.createPlaylist(name: String(title.prefix(80)), items: items)
                mobileNotice = String(localized: "\(playlist.name) · Playlist saved")
            } catch { model.failure = error.localizedDescription }
        }
    }

    private func playOnline(_ url: URL, title: String? = nil, attribution: String? = nil, catalogID: UUID? = nil,
                            downloadURL: URL? = nil, downloadAttribution: String? = nil) {
        do { try player.selectOnline(url, title: title, attribution: attribution, catalogID: catalogID, downloadURL: downloadURL, downloadAttribution: downloadAttribution) }
        catch { model.failure = error.localizedDescription }
    }

    private func playResult(_ result: MobileNativeTrack, title: String? = nil) {
        if let offline = model.tracks.first(where: { $0.catalogID == result.id }) {
            play(offline)
        } else {
            playOnline(result.playbackURL, title: title ?? result.title, attribution: result.attribution, catalogID: result.id,
                       downloadURL: result.downloadURL, downloadAttribution: result.downloadAttribution)
        }
    }

    private func playCatalog(_ id: UUID, title: String, continuingPlayback: Bool) {
        if let offline = model.tracks.first(where: { $0.catalogID == id }) {
            play(offline)
            return
        }
        resolveAndPlay(title: title, continuingPlayback: continuingPlayback) {
            let result = try await MobileNativeCatalog.track(id)
            try Task.checkCancellation()
            playResult(result, title: title)
        }
    }

    private func resolveAndPlay(title: String, continuingPlayback: Bool, prepareInBackground: Bool = false,
                                action: @escaping @MainActor () async throws -> Void) {
        playbackTask?.cancel()
        player.stop(deactivateAudioSession: !continuingPlayback)
        player.prepareOnline(title: title)
        let transition = continuingPlayback || prepareInBackground ? MobileQueueTransition() : nil
        let task = Task {
            defer { transition?.finish() }
            do { try await action() }
            catch {
                if !Task.isCancelled {
                    player.stop()
                    model.failure = error.localizedDescription
                }
            }
        }
        transition?.start { [weak player] in
            guard !task.isCancelled else { return }
            task.cancel()
            player?.stop()
        }
        playbackTask = task
    }

    private func startDownload(_ url: URL, title: String, attribution: String? = nil, catalogID: UUID? = nil) {
        guard download == nil else { return }
        let current = Download(title: title)
        download = current
        mobileNotice = nil
        downloadTask = Task {
            defer {
                if download?.id == current.id { download = nil }
                downloadTask = nil
            }
            do {
                let track = try await model.store.downloadAudio(from: url, title: title, attribution: attribution, catalogID: catalogID) { fraction in
                    Task { @MainActor in
                        guard download?.id == current.id else { return }
                        download?.fraction = fraction
                    }
                }
                model.tracks = try await model.store.tracks()
                mobileNotice = String(localized: "\(track.title) · Available offline")
            } catch {
                if !Task.isCancelled { model.failure = error.localizedDescription }
            }
        }
    }

    private func startPlaylistDownload(_ items: [MobilePlaylistItem], _ title: String) {
        startDownloads(items, title: title)
    }

    private func startDownloads(_ items: [MobilePlaylistItem], title: String) {
        guard download == nil else { return }
        let storedCatalog = Set(model.tracks.compactMap(\.catalogID))
        let missing = items.compactMap { item -> UUID? in
            guard case .catalogAudio(let id, _) = item, !storedCatalog.contains(id) else { return nil }
            return id
        }
        guard !missing.isEmpty else {
            mobileNotice = String(localized: "All downloadable tracks are already available offline.")
            return
        }
        let batch = Array(missing.prefix(100))
        let current = Download(title: title)
        download = current
        mobileNotice = nil
        downloadTask = Task {
            defer {
                if download?.id == current.id { download = nil }
                downloadTask = nil
            }
            var completed = 0
            var streamingOnly = 0
            var failure: String?
            for (index, id) in batch.enumerated() {
                if Task.isCancelled { break }
                let progress: @Sendable (Double?) -> Void = { fraction in
                    Task { @MainActor in
                        guard download?.id == current.id else { return }
                        let next = (Double(index) + (fraction ?? 0)) / Double(batch.count)
                        download?.fraction = max(download?.fraction ?? 0, next)
                    }
                }
                do {
                    let result = try await MobileNativeCatalog.track(id)
                    guard let url = result.downloadURL else {
                        streamingOnly += 1
                        continue
                    }
                    _ = try await model.store.downloadAudio(from: url, title: result.title,
                                                            attribution: result.downloadAttribution ?? result.attribution, catalogID: id, progress: progress)
                    completed += 1
                } catch {
                    if Task.isCancelled { break }
                    failure = error.localizedDescription
                }
            }
            if let tracks = try? await model.store.tracks() { model.tracks = tracks }
            if completed == 0, let failure { model.failure = failure }
            else {
                let skipped = missing.count - completed - streamingOnly
                let partial = skipped > 0 ? String(localized: " · \(skipped) unfinished") : ""
                let online = streamingOnly > 0 ? String(localized: " · \(streamingOnly) streaming only") : ""
                mobileNotice = String(localized: "\(completed) tracks available offline") + partial + online
            }
        }
    }

    private func startPlaylist(_ items: [MobilePlaylistItem], _ index: Int) {
        guard items.indices.contains(index) else { return }
        clearQueue()
        queue = items
        playQueued(index)
    }

    private func playQueued(_ index: Int, continuingPlayback: Bool = false) {
        guard queue.indices.contains(index) else { return }
        playbackTask?.cancel()
        queuePosition = index
        switch queue[index] {
        case .local(let id):
            if let track = model.tracks.first(where: { $0.id == id }) {
                play(track)
            } else if queue.indices.contains(index + 1) {
                playQueued(index + 1, continuingPlayback: continuingPlayback)
            }
        case .youtubeVideo(let id, let title):
            #if MAXMUSIC_PRIVATE_SOURCES
            playYouTube(id, title: title, creator: nil, continuingPlayback: continuingPlayback || player.isPlaying)
            #else
            if let track = model.tracks.first(where: { $0.videoID == id }) {
                play(track)
            } else {
                mobileNotice = String(localized: "“\(title)” requires a local audio copy.")
                if queue.indices.contains(index + 1) {
                    playQueued(index + 1, continuingPlayback: continuingPlayback)
                } else {
                    stopPlayback()
                }
            }
            #endif
        case .catalogAudio(let id, let title):
            playCatalog(id, title: title, continuingPlayback: continuingPlayback || player.isPlaying)
        }
    }

    private func clearQueue() {
        playbackTask?.cancel()
        queue = []
        queuePosition = nil
    }

    private func stopPlayback() {
        clearQueue()
        player.stop()
    }

    private func handleEndOfTrack() {
        if repeatTrack {
            if soundShare.requestPlaying(true, allowSafetyRelease: false) { return }
            do { try player.resume() }
            catch { model.failure = error.localizedDescription }
        } else if let queuePosition, queue.indices.contains(queuePosition + 1) {
            playQueued(queuePosition + 1, continuingPlayback: true)
        }
    }

    @ViewBuilder private var compactLibrary: some View {
        if #available(iOS 26.0, *) {
            library.safeAreaBar(edge: .bottom, spacing: 0) { compactPlayer }
        } else {
            library.safeAreaInset(edge: .bottom, spacing: 0) { compactPlayer }
        }
    }

    @ViewBuilder private var compactPlayer: some View {
        if let shared = soundShare.title, soundShare.activePeer != nil, player.title == nil {
            sharedPlayerStatus(shared).padding(.horizontal).padding(.bottom, 8)
        } else if let title = player.title {
            playerPanel(title)
                .padding(.horizontal)
                .padding(.bottom, 8)
        }
    }

    private var playerDetail: some View {
        Group {
            if let shared = soundShare.title, soundShare.activePeer != nil, player.title == nil {
                sharedPlayerStatus(shared).padding(24)
            } else if let title = player.title {
                ScrollView {
                    playerPanel(title)
                        .frame(maxWidth: 450)
                        .frame(maxWidth: .infinity)
                        .padding(24)
                }
            } else {
                ContentUnavailableView("Player", systemImage: "play.circle",
                                       description: Text("Choose a track online or from your library."))
            }
        }
        .navigationTitle("Player")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) { listeningButton }
        }
    }

    private var listeningButton: some View {
        Button {
            model.showsSharing = true
        } label: {
            SoundShareMark(nearby: soundShare.nearby)
        }
        .accessibilityLabel("SoundShare")
    }

    private func sharedPlayerStatus(_ title: String) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Label(title, systemImage: "waveform.circle")
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                    .accessibilityLabel("SoundShare · \(title)")
                if soundShare.isBuffering {
                    ProgressView("Preparing audio…")
                        .controlSize(.small)
                        .font(.caption)
                }
            }
            Spacer()
            playButton
        }
        .padding(12)
        .playerSurface(reduceTransparency: reduceTransparency)
    }

    private static func updateSoundSharePlayback(_ player: MobileMusicPlayer, _ soundShare: MusicSharingCoordinator) {
        soundShare.updatePlayback(shareSelection(player), listening: player.isPlaying,
                                  canPrepare: player.canPrepareForSharing)
    }

    private static func shareSelection(_ player: MobileMusicPlayer) -> MusicSharingCoordinator.Selection? {
        guard let track = player.track, let playback = player.sharingPlayback() else { return nil }
        return .init(id: track.id.uuidString, title: track.title, playback: playback)
    }

    private func playerPanel(_ title: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.headline)
                .lineLimit(2)
                .accessibilityAddTraits(.isHeader)
            if player.isLoadingOnline {
                HStack {
                    ProgressView("Preparing track…").font(.callout)
                    Spacer()
                    Button("Cancel", systemImage: "xmark.circle", action: stopPlayback)
                        .labelStyle(.iconOnly)
                }
            } else if player.isPlaying, player.duration > 0 {
                TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                    positionRow
                }
            } else if player.duration > 0 {
                positionRow
            }
            HStack(spacing: 12) {
                if let queuePosition {
                    Button("Previous", systemImage: "backward.end.fill") { playQueued(queuePosition - 1) }
                        .disabled(queuePosition == 0)
                        .labelStyle(.iconOnly)
                }
                playButton
                if let queuePosition {
                    Button("Next", systemImage: "forward.end.fill") { playQueued(queuePosition + 1) }
                        .disabled(!queue.indices.contains(queuePosition + 1))
                        .labelStyle(.iconOnly)
                }
                Spacer(minLength: 0)
                Menu {
                    Button(repeatTrack ? LocalizedStringKey("Turn Off Repeat") : "Repeat Track", systemImage: "repeat") {
                        repeatTrack.toggle()
                    }
                    if let track = player.track {
                        if player.isTemporaryShare {
                            Button("Stop", systemImage: "stop.fill", action: stopPlayback)
                        } else if track.permitsLocalEditing {
                            Button("Edit Audio", systemImage: "waveform.path") { startEditing(track) }
                            audioShareLink(track)
                        }
                    } else if player.onlineSource != nil {
                        if let url = player.onlineDownloadURL {
                            Button("Download", systemImage: "arrow.down.circle") {
                                startDownload(url, title: title, attribution: player.onlineDownloadAttribution, catalogID: player.catalogID)
                            }
                            .disabled(download != nil)
                        }
                        Button("Stop", systemImage: "stop.fill", action: stopPlayback)
                    }
                } label: {
                    Label("Playback Options", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
                }
            }
            .controlSize(.large)
            if player.onlineSource != nil, !player.isLoadingOnline, !player.canPrepareForSharing {
                Text("This track is for individual listening.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .playerSurface(reduceTransparency: reduceTransparency)
    }

    private var positionRow: some View {
        VStack(spacing: 1) {
            Slider(value: Binding(get: { min(player.position, player.duration) },
                                  set: { player.seek(to: $0) }),
                   in: 0...max(0.01, player.duration))
                .disabled(soundShare.activePeer != nil)
                .accessibilityLabel("Playback Position")
            HStack {
                Text(clock(player.position))
                Spacer()
                Text(clock(player.duration))
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            .accessibilityHidden(true)
        }
    }

    private var playButton: some View {
        let isPlaying = soundShare.activePeer != nil ? soundShare.isPlaying || soundShare.isBuffering : player.isPlaying
        return Button(isPlaying ? String(localized: "Pause") : String(localized: "Play"), systemImage: isPlaying ? "pause.fill" : "play.fill") {
            if soundShare.requestPlaying(!isPlaying) { return }
            if isPlaying { player.pause() }
            else {
                do { try player.resume() }
                catch { model.failure = error.localizedDescription }
            }
        }
        .buttonStyle(.borderedProminent)
        .disabled(player.isLoadingOnline)
    }

    private func refreshRemoteQueue() {
        let hasPrevious = queuePosition.map { queue.indices.contains($0 - 1) } ?? false
        let hasNext = queuePosition.map { queue.indices.contains($0 + 1) } ?? false
        player.updateRemoteQueue(hasPrevious: hasPrevious, hasNext: hasNext)
    }

    private func audioShareLink(_ track: MobileTrack) -> some View {
        ShareLink(item: MobileAudioExport(track: track, url: model.store.audioURL(for: track)),
                  preview: SharePreview(track.title, image: Image(systemName: "music.note"))) {
            Label("Share Audio File", systemImage: "square.and.arrow.up")
        }
    }

    private func play(_ track: MobileTrack, autoplay: Bool = true) {
        do { try player.select(track, file: model.store.audioURL(for: track), autoplay: autoplay) }
        catch { model.failure = error.localizedDescription }
    }

    private func handleImport(_ result: Result<[URL], Error>) {
        model.isImporting = true
        Task { @MainActor in
            defer { model.isImporting = false }
            do { model.tracks = try await model.store.importTracks(result.get()) }
            catch { model.failure = error.localizedDescription }
        }
    }

    private func remove(_ track: MobileTrack) {
        Task { @MainActor in
            do {
                model.tracks = try await model.store.remove(track)
                if player.track?.id == track.id { player.stop() }
            } catch {
                model.failure = error.localizedDescription
            }
        }
    }

    private func clock(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds >= 0, seconds < Double(Int.max) else { return "0:00" }
        let seconds = Int(seconds)
        let minutes = seconds / 60
        return "\(minutes):" + String(format: "%02d", seconds % 60)
    }
}

/// The audio mode covers playback. This assertion only bridges the track
/// lookup between two audible items, and is balanced even on expiration.
@MainActor
private final class MobileQueueTransition {
    #if os(iOS)
    private var taskID = UIBackgroundTaskIdentifier.invalid
    #endif

    func start(onExpiration: @escaping @MainActor () -> Void) {
        #if os(iOS)
        taskID = UIApplication.shared.beginBackgroundTask(withName: "MaxMusic · next track") { [weak self] in
            MainActor.assumeIsolated {
                onExpiration()
                self?.finish()
            }
        }
        #endif
    }

    func finish() {
        #if os(iOS)
        guard taskID != .invalid else { return }
        let ending = taskID
        taskID = .invalid
        UIApplication.shared.endBackgroundTask(ending)
        #endif
    }
}

@MainActor
private final class MobileLibraryModel: ObservableObject {
    @Published var tracks: [MobileTrack] = []
    @Published var loading = true
    @Published var isImporting = false
    @Published var showsImporter = false
    @Published var showsSharing = false
    @Published var removal: MobileTrack?
    @Published var failure: String?
    let store = MobileAudioStore()
}

private extension View {
    @ViewBuilder func playerSurface(reduceTransparency: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 22)
        if reduceTransparency {
            self.background(.background, in: shape)
        } else if #available(iOS 26.0, *) {
            self.glassEffect(.regular, in: shape)
        } else {
            self.background(.regularMaterial, in: shape)
        }
    }
}

private struct MobileAudioExport: Transferable {
    let track: MobileTrack
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .audio) { audio in
            let values = try audio.url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else {
                throw MobileLibraryError.unavailableFile
            }
            return SentTransferredFile(audio.url, allowAccessingOriginalFile: false)
        }
        .suggestedFileName { item in
            let format = item.url.pathExtension
            return format.isEmpty ? item.track.title : "\(item.track.title).\(format)"
        }
    }
}
