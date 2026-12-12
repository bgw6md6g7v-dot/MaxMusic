import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct MusicPage: View {
    @ObservedObject var music: MusicLibrary
    @ObservedObject var soundShare: MusicSharingCoordinator
    @ObservedObject private var collection: MusicCollection
    private let resizeForMiniPlayer: ((Bool) -> Bool)?
    private let resizeForPlaybackPanel: ((MusicPlaybackPanel?) -> Void)?
    @FocusState private var searchFocused: Bool
    @State private var confirmHistoryClear = false
    @State private var scope = Scope.search
    @State private var query = ""
    @State private var localSearchTerm = ""
    @State private var searchScope = MusicSearchScope.tracks
    @State private var lastQuery = ""
    @State private var playlistFilter = ""
    @State private var playlistOrder = PlaylistOrder.recent
    @State private var playlistTrackFilter = ""
    @State private var sortPlaylistTracks = false
    @State private var selectedAlbumID: String?
    @State private var selectedPlaylistID: UUID?
    @State private var playlistReturnScope = Scope.playlists
    @State private var presentedSheet: PresentedSheet?
    @State private var showDeleteConfirmation = false
    @State private var isImportingArtwork = false
    @State private var artworkError: String?
    @State private var transferMessage: String?
    @State private var showMissingAudio = false
    @State private var isMiniPlayer = false
    @State private var isImportingAudio = false
    @State private var songsQuery = ""
    @State private var onlyFavoriteSongs = false
    @State private var visibleSongCount: Int?
    @AppStorage("MaxMusic.Songs.SortField") private var songsSortField = MusicSongSortField.artist
    @AppStorage("MaxMusic.Songs.SortDescending") private var songsSortDescending = false
    @State private var selectedArtist: String?
    @State private var playbackPanel: MusicPlaybackPanel?
    @State private var showsSoundShare = false
    @State private var profileSheetHeight: CGFloat = 665

    init(music: MusicLibrary, soundShare: MusicSharingCoordinator,
         resizeForMiniPlayer: ((Bool) -> Bool)? = nil,
         resizeForPlaybackPanel: ((MusicPlaybackPanel?) -> Void)? = nil) {
        self.music = music
        self.soundShare = soundShare
        self.resizeForMiniPlayer = resizeForMiniPlayer
        self.resizeForPlaybackPanel = resizeForPlaybackPanel
        collection = music.collection
    }

    private enum Scope: String {
        case search = "Recherche"
        case artists = "Artistes"
        case playlists = "Playlists"
        case songs = "Morceaux"
        case favorites = "Favoris"
        case history = "Récents"

        var symbol: String {
            switch self {
            case .search: "magnifyingglass"
            case .artists: "music.mic"
            case .playlists: "music.note.list"
            case .songs: "music.note"
            case .favorites: "heart"
            case .history: "clock"
            }
        }

    }

    private enum PlaylistOrder: String, CaseIterable {
        case recent = "Dernières créées", name = "Nom", count = "Nombre de titres"
    }

    private enum PresentedSheet: Identifiable {
        case name(NameForm)
        case audio(MusicTrack)
        case mobileBridge
        case profile
        case editProfile

        var id: String {
            switch self {
            case .name(let form): return form.id.uuidString
            case .audio(let track): return track.id
            case .mobileBridge: return "mobileBridge"
            case .profile: return "profile"
            case .editProfile: return "editProfile"
            }
        }
    }

    private struct NameForm {
        enum Change {
            case create(MusicTrack?)
            case playlist(MusicPlaylist)
            case track(MusicTrack, UUID)
        }

        let id = UUID()
        let change: Change

        var title: String {
            switch change {
            case .create: return "Nouvelle playlist"
            case .playlist: return "Renommer la playlist"
            case .track: return "Renommer le titre"
            }
        }

        var confirmation: String {
            switch change {
            case .create(let track): return track == nil ? "Créer" : "Créer et ajouter"
            case .playlist, .track: return "Renommer"
            }
        }

        var nameLabel: String {
            if case .track = change { return "Titre" }
            return "Nom de la playlist"
        }

        var maximumLength: Int {
            if case .track = change { return 300 }
            return 80
        }

        var initialName: String {
            switch change {
            case .create: return ""
            case .playlist(let playlist): return playlist.name
            case .track(let track, _): return track.title
            }
        }

        var addedTrack: String? {
            if case .create(let track) = change { return track?.title }
            return nil
        }
    }

    private var selectedPlaylist: MusicPlaylist? {
        guard let selectedPlaylistID else { return nil }
        return music.playlists.first { $0.id == selectedPlaylistID }
    }

    private var showsSearchError: Bool {
        scope == .search && !lastQuery.isEmpty
            && (music.youtubePlaylist != nil || music.playback.track == nil)
    }

    var body: some View {
        GeometryReader { geometry in
            if isMiniPlayer {
                miniPlayer
            } else {
                HStack(spacing: 0) {
                    let usablePanelWidth = max(0, geometry.size.width - 360)
                    let panelWidth = min(playbackPanel?.preferredWidth ?? 0, usablePanelWidth)
                    sidebar(compact: geometry.size.width - panelWidth < 730)
                    VStack(spacing: 0) {
                        workspace
                        playerBar
                            .frame(maxWidth: 610)
                            .padding(.horizontal, 14)
                            .padding(.bottom, 13)
                    }
                    if let playbackPanel {
                        playbackPanelContent(playbackPanel)
                            .frame(width: panelWidth)
                            .frame(maxHeight: .infinity)
                            .background(MaxMusicPalette.rail)
                            .overlay(alignment: .leading) {
                                Color(nsColor: .separatorColor)
                                    .frame(width: 1)
                                    .accessibilityHidden(true)
                                    .allowsHitTesting(false)
                            }
                    }
                }
            }
        }
        .ignoresSafeArea(.container, edges: .top)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
            profileSheetHeight = min(665, max(360, height - 24))
        }
        .background(MaxMusicPalette.backdrop)
        .tint(MaxMusicPalette.accent)
        .onReceive(NotificationCenter.default.publisher(for: MaxMusicCommand.invoked)) { notification in
            guard let command = notification.object as? MaxMusicCommand else { return }
            handle(command)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { _ in
            resizeForPlaybackPanel?(playbackPanel)
        }
        .onChange(of: scope) { previous, next in
            if previous == .search, next != .search { resetSearch() }
        }
        .sheet(item: $presentedSheet) { sheet in
            switch sheet {
            case .name(let form):
                MusicNameSheet(
                    title: form.title, confirmation: form.confirmation, trackTitle: form.addedTrack,
                    nameLabel: form.nameLabel, maximumLength: form.maximumLength, initialName: form.initialName,
                    cancel: { presentedSheet = nil }, submit: { saveName(form, name: $0) }
                )
            case .audio(let track):
                audioEditor(for: track)
            case .mobileBridge:
                MusicMacBridgeSheet(bridge: .shared)
            case .profile:
                MaxMusicProfileSheet(nearby: soundShare.nearby, height: profileSheetHeight)
            case .editProfile:
                SoundShareProfileEditor(profile: soundShare.nearby.profile, save: soundShare.nearby.updateProfile)
            }
        }
        .confirmationDialog("Effacer l’historique d’écoute ?", isPresented: $confirmHistoryClear, titleVisibility: .visible) {
            Button("Effacer l’historique", role: .destructive, action: collection.clearHistory)
        }
        .confirmationDialog(
            "Supprimer la playlist « \(selectedPlaylist?.name ?? "") » ?", isPresented: $showDeleteConfirmation,
            titleVisibility: .visible, presenting: selectedPlaylist
        ) { playlist in
            Button("Supprimer la playlist", role: .destructive) {
                music.deletePlaylist(id: playlist.id)
                if !music.playlists.contains(where: { $0.id == playlist.id }) {
                    selectedPlaylistID = nil
                }
            }
        } message: { _ in
            Text("Les titres restent accessibles depuis la recherche.")
        }
        .alert("Fichier audio indisponible", isPresented: $showMissingAudio) {
            Button("Fermer", role: .cancel) {}
        } message: {
            Text("Pour enregistrer une copie, ajoutez le titre à une playlist et téléchargez cette playlist depuis la bibliothèque.")
        }
    }

    private var workspace: some View {
        VStack(alignment: .leading, spacing: 0) {
            workspaceHeader
                .padding(.bottom, scope == .search ? 4 : 12)
            if scope == .search {
                Divider()
                    .padding(.horizontal, -22)
            }
            if isImportingArtwork || isImportingAudio {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(isImportingAudio ? "Importation des fichiers audio…" : "Optimisation de la pochette…").font(.callout)
                }
                .padding(.bottom, 10)
                .accessibilityElement(children: .combine)
            }
            if let transferMessage {
                HStack(spacing: 8) {
                    Label(transferMessage, systemImage: "checkmark.circle").font(.callout)
                    Spacer(minLength: 4)
                    musicIcon("Fermer le message", symbol: "xmark") { self.transferMessage = nil }
                }
                .foregroundStyle(.secondary)
            }
            if let error = artworkError ?? collection.error ?? (showsSearchError ? nil : music.error) {
                errorMessage(error).padding(.bottom, 10)
            }
            Group {
                switch scope {
                case .artists: artists
                case .playlists: albumsAndPlaylists
                case .songs: songsList(libraryTracks)
                case .search: searchResults
                case .favorites: collectionTracks(collection.favorites, history: false)
                case .history: collectionTracks(collection.history.map(\.track), history: true)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .padding(.horizontal, 22)
        .padding(.top, scope == .search ? 6 : 16)
        .padding(.bottom, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var playerBar: some View {
        MusicPlayerBar(music: music, soundShare: soundShare, showsSoundShare: $showsSoundShare,
                       playbackPanel: playbackPanel, togglePanel: togglePlaybackPanel,
                       editSoundShareProfile: editSoundShareProfile)
    }

    private func editSoundShareProfile() {
        showsSoundShare = false
        presentedSheet = .editProfile
    }

    @ViewBuilder
    private func playbackPanelContent(_ panel: MusicPlaybackPanel) -> some View {
        switch panel {
        case .lyrics:
            MusicLyricsSheet(music: music)
        case .queue:
            MusicQueueView(music: music)
        }
    }

    private func togglePlaybackPanel(_ panel: MusicPlaybackPanel) {
        let next = playbackPanel == panel ? nil : panel
        resizeForPlaybackPanel?(next)
        playbackPanel = next
    }

    private var miniPlayer: some View {
        MusicPlayerBar(music: music, soundShare: soundShare, showsSoundShare: $showsSoundShare,
                       expand: toggleMiniPlayer, editSoundShareProfile: editSoundShareProfile)
        .padding(.horizontal, 4)
        .padding(.top, 14)
        .padding(.bottom, 5)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func toggleMiniPlayer() {
        let next = !isMiniPlayer
        showsSoundShare = false
        if resizeForMiniPlayer?(next) == true { isMiniPlayer = next }
    }

    private func handle(_ command: MaxMusicCommand) {
        if command == .miniPlayer { toggleMiniPlayer(); return }
        if command == .soundShare { showsSoundShare.toggle(); return }
        if isMiniPlayer { toggleMiniPlayer() }
        switch command {
        case .songs: reveal(.songs)
        case .search: reveal(.search)
        case .playlists: reveal(.playlists)
        case .favorites: reveal(.favorites)
        case .history: reveal(.history)
        case .queue: togglePlaybackPanel(.queue)
        case .lyrics: togglePlaybackPanel(.lyrics)
        case .profile: presentedSheet = .profile
        case .editProfile: presentedSheet = .editProfile
        case .importAudio: pickAudio()
        case .newPlaylist: presentedSheet = .name(NameForm(change: .create(nil)))
        case .mobileBridge: presentedSheet = .mobileBridge
        case .miniPlayer, .soundShare: break
        }
    }

    private func importAudio(_ urls: [URL]) {
        guard !isImportingAudio, !urls.isEmpty else { return }
        isImportingAudio = true
        artworkError = nil
        Task { @MainActor in
            defer { isImportingAudio = false }
            if let id = await music.importLocalAudio(from: urls) {
                showPlaylist(id)
                transferMessage = "Fichiers audio importés"
            }
        }
    }

    private func pickAudio() {
        guard !isImportingAudio else { return }
        let panel = NSOpenPanel()
        panel.title = "Importer des fichiers audio"
        panel.allowedContentTypes = [.audio]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        let completion: (NSApplication.ModalResponse) -> Void = { response in
            if response == .OK { importAudio(panel.urls) }
        }
        if let window = NSApp.keyWindow { panel.beginSheetModal(for: window, completionHandler: completion) }
        else { panel.begin(completionHandler: completion) }
    }

    private var workspaceHeader: some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                if scope != .search {
                    Text(scope.rawValue)
                        .font(.largeTitle.weight(.semibold))
                        .lineLimit(1)
                        .layoutPriority(1)
                        .accessibilityAddTraits(.isHeader)
                    if scope == .songs { songsSearchStatus }
                }
            }
            if scope != .search { Spacer(minLength: 4) }
            switch scope {
            case .songs: songsHeaderActions
            case .playlists where selectedAlbumID == nil && selectedPlaylist == nil: playlistTools
            case .search: searchHeader
            case .artists: libraryActions
            case .history where !collection.history.isEmpty: historyActions
            default:
                if resizeForMiniPlayer != nil {
                    musicIcon("Mini-lecteur", symbol: "arrow.down.right.and.arrow.up.left", action: toggleMiniPlayer)
                }
            }
        }
        .frame(minHeight: 42, alignment: .topLeading)
    }

    private var libraryActions: some View {
        HStack(spacing: 8) {
            Button("Favoris", systemImage: "heart") { reveal(.favorites) }
                .labelStyle(.iconOnly)
                .help("Afficher les favoris")
            Button("Importer des fichiers audio…", systemImage: "plus", action: pickAudio)
                .labelStyle(.iconOnly)
                .help("Importer des fichiers audio…")
                .disabled(isImportingAudio)
        }
        .buttonStyle(.borderless)
        .controlSize(.large)
    }

    private var historyActions: some View {
        Button {
            confirmHistoryClear = true
        } label: {
            Label("Effacer l’historique…", systemImage: "trash")
                .labelStyle(.iconOnly)
                .frame(width: 34, height: 34)
                .background(MaxMusicPalette.rail, in: .circle)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .help("Effacer l’historique d’écoute")
    }

    private func sidebar(compact: Bool) -> some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    navigationButton(.search, compact: compact)
                    sidebarSection("Bibliothèque", compact: compact)
                    navigationButton(.playlists, compact: compact)
                    navigationButton(.songs, compact: compact)
                    navigationButton(.artists, compact: compact)
                    navigationButton(.history, compact: compact)
                }
                .padding(.horizontal, compact ? 7 : 10)
                .padding(.bottom, 12)
            }
            .padding(.top, 52)
            Divider()
            MaxMusicProfileButton(nearby: soundShare.nearby, compact: compact) { presentedSheet = .profile }
        }
        .frame(width: compact ? 53 : 208, alignment: .leading)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(MaxMusicPalette.rail)
        .overlay(alignment: .trailing) { Divider().allowsHitTesting(false) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Navigation MaxMusic")
    }

    @ViewBuilder private func sidebarSection(_ title: String, compact: Bool) -> some View {
        if compact { Divider().padding(.vertical, 8) }
        else {
            Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                .padding(.leading, 6).padding(.top, 20).padding(.bottom, 3)
                .accessibilityAddTraits(.isHeader)
        }
    }

    private func navigationButton(_ item: Scope, compact: Bool) -> some View {
        Button {
            reveal(item)
        } label: {
            sidebarLabel(item.rawValue, compact: compact, selected: scope == item) {
                Image(systemName: item.symbol)
                    .accessibilityHidden(true)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(item.rawValue)
        .accessibilityAddTraits(scope == item ? .isSelected : [])
        .help(item.rawValue)
    }

    private func sidebarLabel<Icon: View>(_ title: String, compact: Bool, selected: Bool,
                                          @ViewBuilder icon: () -> Icon) -> some View {
        HStack(spacing: 8) {
            icon().font(.system(size: 15))
                .foregroundStyle(Color(nsColor: .systemBlue))
                .frame(width: 20)
            if !compact {
                Text(title)
                Spacer(minLength: 0)
            }
        }
        .font(.callout.weight(selected ? .semibold : .regular))
        .foregroundStyle(selected ? MaxMusicPalette.accent : .primary)
        .frame(maxWidth: .infinity, minHeight: 32, alignment: compact ? .center : .leading)
        .padding(.horizontal, compact ? 0 : 17)
        .background(selected ? Color.primary.opacity(0.23) : Color.clear, in: .rect(cornerRadius: 8))
        .contentShape(.rect)
    }

    private func reveal(_ item: Scope) {
        if item == .playlists { resetPlaylistSelection() }
        if item == .artists { selectedArtist = nil }
        scope = item
        if item == .search {
            Task { @MainActor in
                await Task.yield()
                searchFocused = true
            }
        }
    }

    private var libraryTracks: [MusicTrack] {
        music.libraryTracks
    }

    private var albumsAndPlaylists: some View {
        MusicAlbumBrowser(tracks: libraryTracks, music: music, openedID: $selectedAlbumID,
                          showsPlaylistDetail: selectedPlaylist != nil) {
            playlistRows
        } playlistDetail: {
            if let playlist = selectedPlaylist { playlistDetails(playlist) }
        }
    }

    private var artists: some View {
        VStack(alignment: .leading, spacing: 12) {
            let items = libraryTracks
            if items.isEmpty {
                ContentUnavailableView("Bibliothèque vide", systemImage: "music.note",
                    description: Text("Importez des fichiers audio ou ajoutez des titres à une playlist."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let selectedArtist {
                Button("Tous les artistes", systemImage: "chevron.left") { self.selectedArtist = nil }
                    .buttonStyle(.borderless)
                Text(selectedArtist).font(.headline).accessibilityAddTraits(.isHeader)
                tracks(items.filter { artistName(for: $0) == selectedArtist }, playlistID: nil, title: selectedArtist)
            } else {
                let grouped = Dictionary(grouping: items, by: artistName)
                MusicListRows(title: "Artistes") {
                    ForEach(grouped.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }, id: \.self) { name in
                        let count = trackCount(grouped[name]?.count ?? 0)
                        Button {
                            selectedArtist = name
                        } label: {
                            MusicListRowLabel(title: name, showsDisclosure: true) {
                                MusicListGlyph(symbol: "music.mic")
                            } detail: {
                                Text(count)
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(name)
                        .accessibilityValue(count)
                        .musicListRow()
                    }
                }
            }
        }
    }

    private var songsHeaderActions: some View {
        HStack(spacing: 8) {
            Menu {
                Picker("Morceaux affichés", selection: $onlyFavoriteSongs) {
                    Text("Tous les morceaux").tag(false)
                    Text("Favoris seulement").tag(true)
                }
                .pickerStyle(.inline)
                .labelsHidden()
                Divider()
                Menu("Options de tri") {
                    Picker("Trier par", selection: $songsSortField) {
                        ForEach(MusicSongSortField.allCases, id: \.self) { field in
                            Text(field.rawValue).tag(field)
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                    Divider()
                    Picker("Ordre de tri", selection: $songsSortDescending) {
                        Text("Croissant").tag(false)
                        Text("Décroissant").tag(true)
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                }
            } label: {
                Label("Filtrer les morceaux", systemImage: onlyFavoriteSongs
                      ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease")
                    .labelStyle(.iconOnly)
                    .frame(width: 38, height: 38)
                    .background(MaxMusicPalette.rail, in: .circle)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Filtrer ou trier les morceaux")
            songsFilter
        }
    }

    private var songsFilter: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField("Rechercher dans Morceaux", text: $songsQuery)
                .textFieldStyle(.plain)
                .accessibilityLabel("Rechercher dans Morceaux")
            if !songsQuery.isEmpty {
                Button("Effacer la recherche", systemImage: "xmark.circle.fill") {
                    songsQuery = ""
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Effacer la recherche")
            }
        }
        .padding(.horizontal, 10)
        .frame(minHeight: 38)
        .frame(maxWidth: 222)
        .background(MaxMusicPalette.rail, in: .capsule)
    }

    @ViewBuilder private var songsSearchStatus: some View {
        if let visibleSongCount {
            let count = visibleSongCount == 0 ? "Aucun titre" : trackCount(visibleSongCount)
            Text(count).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
    }

    private func songsList(_ items: [MusicTrack]) -> some View {
        MusicSongsList(
            tracks: items,
            favoriteIDs: Set(collection.favorites.map(\.id)),
            offline: music.offline,
            query: songsQuery,
            onlyFavorites: onlyFavoriteSongs,
            field: songsSortField,
            descending: songsSortDescending,
            visibleCount: $visibleSongCount
        ) { visible, labels in
            tracks(visible, playlistID: nil, title: "Morceaux", detailLabels: labels)
        }
    }

    private func artistName(for track: MusicTrack) -> String {
        guard let artist = track.artist?.trimmingCharacters(in: .whitespacesAndNewlines), !artist.isEmpty else {
            return "Artiste inconnu"
        }
        return artist
    }

    private func errorMessage(_ error: String, retry: (() -> Void)? = nil) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Color(nsColor: .systemOrange))
                .accessibilityHidden(true)
            Text(error).frame(maxWidth: .infinity, alignment: .leading)
            if let retry {
                Button("Réessayer", action: retry).buttonStyle(.borderless)
                    .disabled(music.isSearching)
            }
            Button("Fermer le message", systemImage: "xmark") {
                if artworkError != nil { artworkError = nil }
                else if collection.error != nil { collection.clearError() }
                else { music.clearError() }
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .help("Fermer le message")
        }
        .font(.callout)
        .padding(8)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
    }

    private func saveName(_ form: NameForm, name: String) -> String? {
        music.clearError()
        let saved: Bool
        switch form.change {
        case .create(let track):
            if let id = music.createPlaylist(named: name) {
                if let track { music.add(track, to: id) }
                showPlaylist(id)
                saved = true
            } else {
                saved = false
            }
        case .playlist(let playlist):
            saved = music.renamePlaylist(id: playlist.id, to: name)
        case .track(let track, let playlistID):
            saved = music.renameTrack(id: track.id, in: playlistID, to: name)
        }
        guard saved else {
            let error = music.error ?? "La modification n’a pas pu être enregistrée."
            music.clearError()
            return error
        }
        presentedSheet = nil
        return nil
    }

    private var searchTerm: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var searchHeader: some View {
        VStack(spacing: 9) {
            MusicSearchControls(
                query: $query,
                placeholder: searchScope == .tracks ? "Rechercher un titre ou un artiste" : "Rechercher une playlist",
                isSearching: music.isSearching, searchFocus: $searchFocused,
                search: search, cancel: cancelSearch, clear: clearSearch
            )
            .frame(maxWidth: 570)
            searchTabs
        }
        .padding(.bottom, 6)
        .frame(maxWidth: .infinity)
        .onChange(of: searchScope) {
            if !lastQuery.isEmpty, searchTerm == lastQuery {
                search(lastQuery)
            } else {
                resetSearch()
            }
        }
        .onChange(of: searchTerm) {
            if searchTerm != lastQuery { resetSearch() }
        }
        .task(id: searchTerm) {
            let term = searchTerm
            guard !term.isEmpty else { localSearchTerm = ""; return }
            do { try await Task.sleep(for: .milliseconds(150)) }
            catch { return }
            localSearchTerm = term
        }
    }

    private var searchTabs: some View {
        HStack(spacing: 2) {
            ForEach(MusicSearchScope.allCases, id: \.self) { tab in
                let selected = searchScope == tab
                Button {
                    if !selected { searchScope = tab }
                } label: {
                    Text(tab.rawValue)
                        .font(.callout.weight(selected ? .semibold : .regular))
                        .foregroundStyle(selected ? .primary : .secondary)
                        .frame(width: 82, height: 27)
                        .background(selected ? MaxMusicPalette.panel : .clear, in: .capsule)
                        .overlay {
                            if selected { Capsule().strokeBorder(.primary.opacity(0.10)).allowsHitTesting(false) }
                        }
                        .contentShape(.capsule)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(3)
        .background(MaxMusicPalette.rail, in: .capsule)
        .overlay { Capsule().strokeBorder(.primary.opacity(0.09)).allowsHitTesting(false) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Type de résultat")
    }

    @ViewBuilder private var searchResults: some View {
        if searchTerm.isEmpty {
            MusicDiscoveryGrid(select: searchCategory)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                if showsSearchError, let error = music.error {
                    errorMessage(error, retry: retrySearch)
                }
                if let playlist = music.youtubePlaylist {
                    youtubePlaylistDetails(playlist)
                } else if searchScope == .tracks || !music.results.isEmpty {
                    trackSearchResults
                } else {
                    playlistSearchResults
                }
            }
            .padding(.top, 12)
        }
    }

    @ViewBuilder private var trackSearchResults: some View {
        let items = matchingTracks(searchTerm)
        if items.isEmpty {
            searchStatus
        } else {
            tracks(items, playlistID: nil, title: "Titres trouvés", playInOrder: music.results.isEmpty)
        }
    }

    private func matchingTracks(_ term: String) -> [MusicTrack] {
        var seen = Set<String>()
        var matches: [MusicTrack] = []
        if term == localSearchTerm {
            for track in music.playlists.lazy.flatMap(\.tracks)
            where matchesSearch(track.title, term) || track.artist.map({ matchesSearch($0, term) }) == true {
                if seen.insert(track.id).inserted { matches.append(track) }
            }
        }
        for track in music.results where seen.insert(track.id).inserted { matches.append(track) }
        return matches
    }

    private func matchesSearch(_ text: String, _ term: String) -> Bool {
        text.range(of: term, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]) != nil
    }

    @ViewBuilder private var playlistSearchResults: some View {
        let term = searchTerm
        let local = term == localSearchTerm ? music.playlists.filter { matchesSearch($0.name, term) } : []
        let localIDs = Set(local.lazy.compactMap(\.youtubePlaylistID))
        let remote = localIDs.isEmpty ? music.searchPlaylists : music.searchPlaylists.filter { !localIDs.contains($0.id) }
        if local.isEmpty && remote.isEmpty {
            searchStatus
        } else {
            MusicListRows(title: "Playlists trouvées") {
                if !local.isEmpty {
                    searchSectionTitle("Bibliothèque")
                    ForEach(local) { playlist in playlistRow(playlist) }
                }
                if !remote.isEmpty {
                    searchSectionTitle("Catalogue")
                    ForEach(remote) { playlist in catalogPlaylistRow(playlist) }
                }
            }
        }
    }

    private func searchSectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.callout.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.leading, MusicListStyle.inset)
            .padding(.top, 12)
            .padding(.bottom, 6)
            .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder private var searchStatus: some View {
        if !music.isSearching, !showsSearchError || music.error == nil {
            VStack(spacing: 7) {
                if lastQuery.isEmpty {
                    Text("Retour pour rechercher dans le catalogue")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Aucun résultat")
                        .font(.title2.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                    Text("Essayez un autre titre ou une autre orthographe.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func searchCategory(_ name: String) {
        query = name
        search(name)
    }

    private func catalogPlaylistRow(_ playlist: MusicYouTubePlaylist) -> some View {
        let detail = [playlist.author, playlist.trackCount.map(trackCount)].compactMap { $0 }
            .filter { !$0.isEmpty }.joined(separator: " · ")
        return Button { music.openYouTubePlaylist(playlist) } label: {
            MusicListRowLabel(title: playlist.title, showsDisclosure: true) {
                MusicListGlyph(symbol: "music.note.list")
            } detail: {
                if !detail.isEmpty { Text(detail) }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(playlist.title)
        .accessibilityValue(detail)
        .musicListRow()
    }

    private func youtubePlaylistDetails(_ playlist: MusicYouTubePlaylistPreview) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Button("Retour aux résultats", systemImage: "chevron.left", action: closeYouTubePlaylist)
                .buttonStyle(.borderless)
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(playlist.title).font(.title2.weight(.semibold)).lineLimit(2)
                        .help(playlist.title).accessibilityAddTraits(.isHeader)
                    if !playlist.tracks.isEmpty {
                        Text(trackCount(playlist.tracks.count))
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
                .layoutPriority(1)
                Spacer(minLength: 0)
                if !playlist.tracks.isEmpty {
                    Button("Lire", systemImage: "play.fill") { music.playCollection(playlist.tracks) }
                        .musicActionStyle()
                        .accessibilityLabel("Lire la playlist")
                    Button("Importer", systemImage: "plus") {
                        if let id = music.importYouTubePlaylist(playlist) {
                            music.closeYouTubePlaylist()
                            transferMessage = "Playlist importée"
                            showPlaylist(id)
                        }
                    }
                    .musicActionStyle(prominent: true)
                    .accessibilityLabel("Importer la playlist dans la bibliothèque")
                }
            }
            if music.isSearching && playlist.tracks.isEmpty {
                ProgressView("Chargement de la playlist…")
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if playlist.tracks.isEmpty {
                if music.error == nil {
                    ContentUnavailableView("Aucun titre disponible", systemImage: "music.note.list")
                }
            } else {
                if playlist.isTruncated {
                    Label("Seuls les titres affichés seront importés.", systemImage: "info.circle")
                        .font(.callout).foregroundStyle(.secondary)
                }
                tracks(playlist.tracks, playlistID: nil, title: playlist.title, playInOrder: true)
            }
        }
    }

    private func retrySearch() {
        if let opened = music.youtubePlaylist,
           let result = music.searchPlaylists.first(where: { $0.id == opened.id }) {
            music.openYouTubePlaylist(result)
        } else {
            search(lastQuery)
        }
    }

    private func orderedPlaylists(matching query: String, order: PlaylistOrder) -> [MusicPlaylist] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = term.isEmpty ? music.playlists : music.playlists.filter {
            $0.name.localizedStandardContains(term)
        }
        let sorted: [MusicPlaylist]
        switch order {
        case .recent: sorted = Array(matches.reversed())
        case .name: sorted = matches.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        case .count: sorted = matches.sorted { $0.tracks.count > $1.tracks.count }
        }
        return sorted
    }

    private var visiblePlaylists: [MusicPlaylist] {
        let sorted = orderedPlaylists(matching: playlistFilter, order: playlistOrder)
        guard !collection.pinnedPlaylistIDs.isEmpty else { return sorted }
        let pins = Set(collection.pinnedPlaylistIDs)
        return sorted.filter { pins.contains($0.id) } + sorted.filter { !pins.contains($0.id) }
    }

    private func collectionTracks(_ items: [MusicTrack], history: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if items.isEmpty {
                ContentUnavailableView(history ? "Aucune écoute récente" : "Aucun favori",
                    systemImage: history ? "clock.arrow.circlepath" : "heart",
                    description: Text(history ? "Les titres écoutés apparaissent ici." : "Utilise le menu d’un titre pour l’ajouter aux favoris."))
                    .frame(maxHeight: .infinity)
            } else {
                if !history {
                    HStack {
                        Text(trackCount(items.count)).foregroundStyle(.secondary)
                        Spacer()
                        Button("Lire", systemImage: "play.fill") { music.playCollection(items) }
                            .musicActionStyle(prominent: true)
                    }
                    .font(.callout)
                    .padding(.top, 10)
                }
                tracks(items, playlistID: nil, title: history ? "Écoutes récentes" : "Titres favoris", history: history)
                if history {
                    Text(trackCount(items.count)).font(.caption).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                }
            }
        }
    }

    @ViewBuilder private var playlistRows: some View {
        let playlists = visiblePlaylists
        if playlists.isEmpty {
            Text(playlistFilter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                 ? "Aucune playlist" : "Aucune playlist ne correspond au filtre.")
                .foregroundStyle(.secondary)
                .musicListRow()
        } else {
            ForEach(playlists, content: playlistRow)
        }
    }

    private func collectionFilter(_ label: String, term: Binding<String>) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            TextField(label, text: term).textFieldStyle(.plain)
            if !term.wrappedValue.isEmpty {
                Button("Effacer le filtre", systemImage: "xmark.circle.fill") { term.wrappedValue = "" }
                    .labelStyle(.iconOnly).buttonStyle(.borderless)
            }
        }
        .padding(.horizontal, 10)
        .frame(minHeight: 38)
        .frame(maxWidth: 222)
        .background(.regularMaterial, in: .capsule)
    }

    private var playlistTools: some View {
        HStack(spacing: 8) {
            Menu {
                Picker("Trier par", selection: $playlistOrder) {
                    ForEach(PlaylistOrder.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
            } label: {
                Label("Trier les playlists", systemImage: "line.3.horizontal.decrease")
                    .labelStyle(.iconOnly)
                    .frame(width: 38, height: 38)
                    .background(.regularMaterial, in: .circle)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Trier les playlists")

            Menu {
                Button("Importer des fichiers audio…", systemImage: "waveform.badge.plus", action: pickAudio)
                    .disabled(isImportingAudio)
                Button("Importer une playlist M3U…", systemImage: "square.and.arrow.down") {
                    chooseFile(title: "Importer une playlist", types: playlistFileTypes, receive: receivePlaylist)
                }
            } label: {
                Label("Importer", systemImage: "arrow.down.to.line")
                    .labelStyle(.iconOnly)
                    .frame(width: 28, height: 28)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Importer de l’audio ou une playlist")

            Button("Nouvelle playlist", systemImage: "plus") {
                presentedSheet = .name(NameForm(change: .create(nil)))
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .help("Nouvelle playlist")
            collectionFilter("Filtrer les playlists", term: $playlistFilter)
        }
    }

    private func playlistRow(_ playlist: MusicPlaylist) -> some View {
        let count = trackCount(playlist.tracks.count)
        let pinned = collection.isPinned(playlist.id)
        return Button { showPlaylist(playlist.id) } label: {
            MusicListRowLabel(title: playlist.name, showsDisclosure: true) {
                if playlist.artworkID == nil {
                    MusicListGlyph(symbol: "music.note.list")
                } else {
                    MusicCover(id: playlist.artworkID, symbol: "music.note.list",
                               size: MusicListStyle.iconWidth, load: music.artworkImage)
                }
            } detail: {
                if pinned {
                    Label(count, systemImage: "pin.fill")
                } else {
                    Text(count)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(playlist.name)
        .accessibilityValue(pinned ? "Épinglée, \(count)" : count)
        .musicListRow()
    }

    private func resetPlaylistSelection() {
        playlistTrackFilter = ""
        sortPlaylistTracks = false
        selectedAlbumID = nil
        selectedPlaylistID = nil
        playlistReturnScope = .playlists
    }

    private func showPlaylist(_ id: UUID) {
        let destination: Scope = if scope == .search { .search }
            else if scope == .playlists && selectedPlaylistID != nil { playlistReturnScope }
            else { .playlists }
        reveal(.playlists)
        playlistReturnScope = destination
        selectedPlaylistID = id
    }

    @ViewBuilder private func audioEditor(for track: MusicTrack) -> some View {
        if let source = music.offline.file(for: track.id) {
            MusicAudioEditorPlayback(source: source, music: music) { preview in
                audioEditorSheet(for: track, source: source, preview: preview)
            }
        } else {
            audioEditorSheet(for: track, source: nil, preview: nil)
        }
    }

    private func audioEditorSheet(for track: MusicTrack, source: URL?, preview: MusicAudioPreview?) -> MusicAudioEditorSheet {
        MusicAudioEditorSheet(
            title: track.title,
            downloaded: source != nil,
            playlists: music.playlists(containing: track.id).map { .init(id: $0.id, name: $0.name) },
            load: { try await music.audioEdit(for: track.id) },
            save: { try await music.saveAudioEdit($0, for: track.id) },
            restore: { try music.restoreOriginalAudio(for: track.id) },
            finish: { message in
                presentedSheet = nil
                if let message { transferMessage = message }
            },
            openPlaylist: { id in
                presentedSheet = nil
                showPlaylist(id)
            },
            loadWaveform: source.map { url in
                {
                    let worker = Task.detached(priority: .utility) { try MusicAudioWaveform.load(url: url) }
                    return try await withTaskCancellationHandler {
                        try await worker.value
                    } onCancel: {
                        worker.cancel()
                    }
                }
            },
            preview: preview
        )
    }

    private func playlistDetails(_ playlist: MusicPlaylist) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Button(playlistReturnScope == .search ? Scope.search.rawValue : "Albums et playlists", systemImage: "chevron.left") {
                reveal(playlistReturnScope)
            }
                .buttonStyle(.borderless)
                .help("Revenir à la bibliothèque")
                .padding(.top, 10)

            HStack(spacing: 14) {
                MusicCover(id: playlist.artworkID, symbol: "music.note.list", size: 72, load: music.artworkImage)
                VStack(alignment: .leading, spacing: 4) {
                    Text(playlist.name)
                        .font(.title2.weight(.semibold))
                        .lineLimit(2)
                        .help(playlist.name)
                        .accessibilityAddTraits(.isHeader)
                    Text(trackCount(playlist.tracks.count))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .layoutPriority(1)
                Spacer(minLength: 0)
                if !playlist.tracks.isEmpty {
                    Button("Lire", systemImage: "play.fill") { music.playPlaylist(id: playlist.id) }
                        .buttonStyle(.borderedProminent)
                        .accessibilityLabel("Lire la playlist")
                }
                playlistMenu(playlist)
            }
            .padding(12)
            .musicPanel()

            if playlist.tracks.isEmpty {
                ContentUnavailableView("Playlist vide", systemImage: "music.note.list",
                    description: Text("Ajoute des titres depuis la recherche."))
            } else {
                MusicOfflinePanel(playlist: playlist, offline: music.offline,
                    download: { music.downloadPlaylist(id: playlist.id) },
                    cancel: music.cancelOfflineDownload,
                    remove: { music.removeOfflineFilesPlaylist(id: playlist.id) })
                HStack(spacing: 8) {
                    TextField("Filtrer les titres", text: $playlistTrackFilter)
                        .textFieldStyle(.roundedBorder)
                    Toggle("Trier par titre", systemImage: "arrow.up.arrow.down", isOn: $sortPlaylistTracks)
                        .labelStyle(.iconOnly)
                        .toggleStyle(.button)
                        .help(sortPlaylistTracks ? "Rétablir l’ordre de la playlist" : "Trier par titre")
                }
                let filtered = filteredTracks(playlist.tracks)
                if filtered.isEmpty {
                    ContentUnavailableView("Aucune correspondance", systemImage: "magnifyingglass")
                } else {
                    tracks(filtered, playlistID: playlist.id, title: playlist.name)
                }
            }
        }
    }

    private func filteredTracks(_ items: [MusicTrack]) -> [MusicTrack] {
        let term = playlistTrackFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        let matched = term.isEmpty ? items : items.filter {
            $0.title.localizedStandardContains(term) || $0.artist?.localizedStandardContains(term) == true
        }
        return sortPlaylistTracks ? matched.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending } : matched
    }

    private func playlistMenu(_ playlist: MusicPlaylist) -> some View {
        let canExport = !playlist.tracks.isEmpty && playlist.tracks.allSatisfy {
            MusicTrack.canonicalURL(for: $0.id) != nil
        }
        return Menu {
            Button(collection.isPinned(playlist.id) ? "Désépingler" : "Épingler", systemImage: "pin") {
                collection.togglePin(playlist.id)
            }
            Button("Renommer la playlist…", systemImage: "pencil") {
                presentedSheet = .name(NameForm(change: .playlist(playlist)))
            }
            coverActions(.playlist(playlist.id), exists: playlist.artworkID != nil)
            Button("Exporter en M3U8…", systemImage: "square.and.arrow.up") { exportPlaylist(playlist) }
                .disabled(!canExport)
            Divider()
            Button("Supprimer la playlist…", systemImage: "trash", role: .destructive) {
                showDeleteConfirmation = true
            }
        } label: {
            Label("Options de la playlist", systemImage: "ellipsis")
                .labelStyle(.iconOnly)
                .frame(width: 30, height: 32)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Options de la playlist")
    }

    private var playlistFileTypes: [UTType] {
        [UTType(filenameExtension: "m3u8") ?? .plainText, UTType(filenameExtension: "m3u") ?? .plainText]
    }

    private func chooseFile(title: String, types: [UTType], receive: @escaping (URL) -> Void) {
        let panel = NSOpenPanel()
        panel.title = title
        panel.allowedContentTypes = types
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        let completion: (NSApplication.ModalResponse) -> Void = { answer in
            if answer == .OK, let url = panel.url { receive(url) }
        }
        if let window = NSApp.keyWindow { panel.beginSheetModal(for: window, completionHandler: completion) }
        else { panel.begin(completionHandler: completion) }
    }

    private func receivePlaylist(_ url: URL) {
        do {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let imported = try MusicPlaylistTransfer.read(from: url)
            guard let id = music.importPlaylist(name: imported.name, tracks: imported.tracks) else { return }
            transferMessage = imported.skippedCount == 0 ? "Playlist importée"
                : "Playlist importée · \(imported.skippedCount) entrées ignorées"
            showPlaylist(id)
        } catch {
            guard (error as NSError).code != NSUserCancelledError else { return }
            artworkError = error.localizedDescription
        }
    }

    private func exportPlaylist(_ playlist: MusicPlaylist) {
        let panel = NSSavePanel()
        panel.title = "Exporter la playlist"
        panel.allowedContentTypes = [UTType(filenameExtension: "m3u8") ?? .plainText]
        panel.nameFieldStringValue = "\(playlist.name.replacingOccurrences(of: "/", with: "-")).m3u8"
        panel.begin { answer in
            guard answer == .OK, let url = panel.url else { return }
            do {
                try MusicPlaylistTransfer.write(playlist, to: url)
                transferMessage = "Playlist exportée"
            } catch {
                artworkError = error.localizedDescription
            }
        }
    }

    private func tracks(_ items: [MusicTrack], playlistID: UUID?, title: String,
                        history: Bool = false, playInOrder: Bool = false,
                        detailLabels: [String: String] = [:]) -> some View {
        trackList(items, playlistID: playlistID, title: title, history: history, playInOrder: playInOrder,
                  detailLabels: detailLabels)
            .equatable()
    }

    private func trackList(_ items: [MusicTrack], playlistID: UUID?, title: String,
                           history: Bool = false, playInOrder: Bool = false,
                           detailLabels: [String: String] = [:]) -> MusicTrackList {
        MusicTrackList(
            tracks: items, playlistID: playlistID, title: title,
            detailLabels: detailLabels,
            activeTrackID: music.playback.track?.id,
            favoriteIDs: Set(collection.favorites.map(\.id)), isHistory: history,
            destinations: playlistID == nil ? music.playlists.map { .init(id: $0.id, name: $0.name) } : [],
            canChangeArtwork: !isImportingArtwork,
            play: { track, playlistID in
                if let playlistID { music.playPlaylist(id: playlistID, startAt: track.id) }
                else if scope != .search || playInOrder { music.playCollection(items, startAt: track.id) }
                else { music.play(track) }
            },
            add: { music.add($0, to: $1) },
            remove: { music.remove(trackID: $0, from: $1) },
            createPlaylist: { presentedSheet = .name(NameForm(change: .create($0))) },
            rename: { presentedSheet = .name(NameForm(change: .track($0, $1))) },
            editAudio: { presentedSheet = .audio($0) },
            exportAudio: { track in
                if let localFile = music.offline.playbackFile(for: track.id) {
                    exportMusicSharingFile(localFile, title: track.title)
                } else {
                    showMissingAudio = true
                }
            },
            chooseCover: chooseCover, removeCover: removeCover,
            loadArtwork: music.artworkImage,
            playNext: music.playNext, enqueue: music.addToQueue,
            favorite: collection.toggleFavorite, removeRecent: collection.removeFromHistory
        )
    }

    @ViewBuilder private func coverActions(_ target: MusicArtworkTarget, exists: Bool) -> some View {
        Button(exists ? "Remplacer la pochette…" : "Choisir une pochette…", systemImage: "photo") {
            chooseCover(target)
        }
        .disabled(isImportingArtwork)
        if exists {
            Button("Retirer la pochette", systemImage: "photo.badge.minus") { removeCover(target) }
                .disabled(isImportingArtwork)
        }
    }

    private func chooseCover(_ target: MusicArtworkTarget) {
        guard !isImportingArtwork else { return }
        chooseFile(title: "Choisir une pochette", types: [.image]) { url in
            receiveArtwork(url, target: target)
        }
    }

    private func removeCover(_ target: MusicArtworkTarget) {
        artworkError = nil
        _ = music.removeArtwork(for: target)
    }

    private func receiveArtwork(_ url: URL, target: MusicArtworkTarget) {
        artworkError = nil
        isImportingArtwork = true
        Task { @MainActor in
            defer { isImportingArtwork = false }
            _ = await music.setArtwork(from: url, for: target)
        }
    }

    private func trackCount(_ count: Int) -> String {
        count == 1 ? "1 titre" : "\(count) titres"
    }

    private func search(_ query: String) {
        localSearchTerm = query
        lastQuery = query
        transferMessage = nil
        music.search(query, scope: searchScope)
    }

    private func cancelSearch() {
        music.cancelSearch()
        if music.results.isEmpty && music.searchPlaylists.isEmpty && music.youtubePlaylist == nil { lastQuery = "" }
    }

    private func closeYouTubePlaylist() {
        music.closeYouTubePlaylist()
        if music.searchPlaylists.isEmpty && music.results.isEmpty { lastQuery = "" }
    }

    private func clearSearch() {
        query = ""
        resetSearch()
        searchFocused = true
    }

    private func resetSearch() {
        guard !lastQuery.isEmpty || music.isSearching else { return }
        if showsSearchError { music.clearError() }
        lastQuery = ""
        music.clearSearchResults()
    }
}

@MainActor
private struct MusicAudioEditorPlayback<Content: View>: View {
    @StateObject private var preview: MusicAudioPreview
    @ObservedObject var music: MusicLibrary
    let content: (MusicAudioPreview) -> Content

    init(source: URL, music: MusicLibrary, @ViewBuilder content: @escaping (MusicAudioPreview) -> Content) {
        self.music = music
        self.content = content
        _preview = StateObject(wrappedValue: MusicAudioPreview(url: source, volume: { [weak music] in
            guard let music, !music.isMuted else { return 0 }
            return Float(music.volume)
        }, beforePlayback: { [weak music] in
            await music?.pauseForAudioPreview() ?? false
        }))
    }

    var body: some View {
        content(preview)
            .onChange(of: music.playback) { _, state in
                switch state {
                case .playing, .preparing: preview.stop()
                case .paused, .idle: break
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.willResignActiveNotification)) { _ in
                preview.stop()
            }
            .onDisappear(perform: preview.stop)
    }
}

private struct MusicSearchControls: View {
    @Binding var query: String
    let placeholder: String
    let isSearching: Bool
    let searchFocus: FocusState<Bool>.Binding
    let search: (String) -> Void
    let cancel: () -> Void
    let clear: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField(placeholder, text: $query)
                .textFieldStyle(.plain)
                .accessibilityLabel("Recherche")
                .focused(searchFocus)
                .onSubmit(submit)
                .onExitCommand { if isSearching { cancel() } }
            if !query.isEmpty {
                Button("Effacer la recherche", systemImage: "xmark.circle.fill", action: clear)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 38)
        .background(MaxMusicPalette.rail, in: .capsule)
        .overlay {
            Capsule().strokeBorder(searchFocus.wrappedValue ? Color(nsColor: .keyboardFocusIndicatorColor) :
                                   Color.primary.opacity(0.08), lineWidth: searchFocus.wrappedValue ? 2 : 1)
                .allowsHitTesting(false)
        }
    }

    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func submit() {
        let term = self.term
        guard !term.isEmpty, !isSearching else { return }
        search(term)
    }
}

private struct MusicTrackList: View, Equatable {
    struct Destination: Identifiable, Equatable {
        let id: UUID
        let name: String
    }

    let tracks: [MusicTrack]
    let playlistID: UUID?
    let title: String
    let detailLabels: [String: String]
    let activeTrackID: String?
    let favoriteIDs: Set<String>
    let isHistory: Bool
    let destinations: [Destination]
    let canChangeArtwork: Bool
    let play: (MusicTrack, UUID?) -> Void
    let add: (MusicTrack, UUID) -> Void
    let remove: (String, UUID) -> Void
    let createPlaylist: (MusicTrack) -> Void
    let rename: (MusicTrack, UUID) -> Void
    let editAudio: (MusicTrack) -> Void
    let exportAudio: (MusicTrack) -> Void
    let chooseCover: (MusicArtworkTarget) -> Void
    let removeCover: (MusicArtworkTarget) -> Void
    let loadArtwork: @MainActor (UUID?, Int) async -> CGImage?
    let playNext: (MusicTrack) -> Void
    let enqueue: (MusicTrack) -> Void
    let favorite: (MusicTrack) -> Void
    let removeRecent: (String) -> Void

    // Only the list's inputs invalidate its rows. The actions bind to the same library and page.
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.activeTrackID == rhs.activeTrackID && lhs.playlistID == rhs.playlistID
            && lhs.title == rhs.title && lhs.destinations == rhs.destinations && lhs.tracks == rhs.tracks
            && lhs.detailLabels == rhs.detailLabels
            && lhs.canChangeArtwork == rhs.canChangeArtwork && lhs.favoriteIDs == rhs.favoriteIDs
            && lhs.isHistory == rhs.isHistory
    }

    var body: some View {
        MusicListRows(title: title) {
            ForEach(tracks) { track in row(track) }
        }
    }

    private func row(_ track: MusicTrack) -> some View {
        let active = track.id == activeTrackID
        let detail = detailLabels[track.id] ?? track.artist ?? ""
        let duration = track.duration.flatMap { seconds -> Int? in
            (0...86_400).contains(seconds) ? Int(seconds) : nil
        }
        return HStack(spacing: 8) {
            Button { play(track, playlistID) } label: {
                MusicListRowLabel(title: track.title) {
                    if let artworkID = track.artworkID, playlistID != nil {
                        MusicCover(id: artworkID, symbol: "music.note",
                                   size: MusicListStyle.iconWidth, load: loadArtwork)
                            .overlay(alignment: .bottomTrailing) {
                                if active {
                                    Image(systemName: "speaker.wave.2.fill")
                                        .font(.system(size: 7, weight: .semibold))
                                        .padding(3)
                                        .background(MaxMusicPalette.panel, in: .circle)
                                }
                            }
                    } else {
                        MusicListGlyph(symbol: active ? "speaker.wave.2.fill" : "play.fill")
                    }
                } detail: {
                    if !detail.isEmpty { Text(detail) }
                }
            }
            .buttonStyle(.plain)
            .accessibilityHint("Lancer la lecture")
            .accessibilityLabel(active ? "En cours · \(track.title)" : "Lire \(track.title)")
            .accessibilityValue(detail)
            .help("Lire \(track.title)")
            if let duration {
                Text(String(format: "%d:%02d", duration / 60, duration % 60))
                    .font(MusicListStyle.detailFont.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .accessibilityLabel("\(duration / 60) minutes \(duration % 60) secondes")
            }
            if favoriteIDs.contains(track.id) {
                musicIcon("Retirer des favoris", symbol: "heart.fill", active: true) { favorite(track) }
            }
            trackMenu(track)
        }
        .musicListRow(active: active)
        .contextMenu { trackActions(track, selection: [track]) }
    }

    private func trackMenu(_ track: MusicTrack) -> some View {
        Menu {
            trackActions(track, selection: [track])
        } label: {
            Label("Options pour \(track.title)", systemImage: "ellipsis")
                .labelStyle(.iconOnly)
                .frame(width: 24, height: 24)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Options du titre")
    }

    @ViewBuilder func trackActions(_ track: MusicTrack, selection: [MusicTrack]) -> some View {
        Button("Écouter ensuite", systemImage: "text.line.first.and.arrowtriangle.forward") {
            selection.reversed().forEach(playNext)
        }
        Button("Ajouter à la file", systemImage: "text.badge.plus") { selection.forEach(enqueue) }
        if selection.count == 1 {
            let liked = favoriteIDs.contains(track.id)
            Button(liked ? "Retirer des favoris" : "Ajouter aux favoris", systemImage: liked ? "heart.slash" : "heart") {
                favorite(track)
            }
            if let link = MusicTrack.canonicalURL(for: track.id), let url = URL(string: link) {
                ShareLink(item: url) {
                    Label("Partager le lien…", systemImage: "square.and.arrow.up")
                }
            }
            Button("Enregistrer le fichier audio…", systemImage: "square.and.arrow.down") { exportAudio(track) }
            if isHistory {
                Button("Retirer des écoutes récentes", systemImage: "minus.circle") { removeRecent(track.id) }
            }
            Divider()
            Button("Découper l’audio…", systemImage: "scissors") { editAudio(track) }
            if let playlistID {
                let target = MusicArtworkTarget.track(playlistID: playlistID, trackID: track.id)
                Button("Renommer le titre…", systemImage: "pencil") { rename(track, playlistID) }
                Button(track.artworkID == nil ? "Choisir une pochette…" : "Remplacer la pochette…",
                       systemImage: "photo") { chooseCover(target) }
                    .disabled(!canChangeArtwork)
                if track.artworkID != nil {
                    Button("Retirer la pochette", systemImage: "photo.badge.minus") { removeCover(target) }
                        .disabled(!canChangeArtwork)
                }
                Divider()
                Button("Retirer de cette playlist", systemImage: "minus.circle", role: .destructive) {
                    remove(track.id, playlistID)
                }
            } else {
                if !destinations.isEmpty {
                    Section("Ajouter à une playlist") {
                        ForEach(destinations) { target in
                            Button(target.name) { add(track, target.id) }
                        }
                    }
                    Divider()
                }
                Button("Nouvelle playlist…") { createPlaylist(track) }
            }
        }
    }
}

struct MusicCover: View {
    let id: UUID?
    let symbol: String
    let size: CGFloat
    let load: @MainActor (UUID?, Int) async -> CGImage?
    @Environment(\.displayScale) private var displayScale
    @State private var image: CGImage?

    private struct ArtworkRequest: Equatable {
        let id: UUID
        let pixels: Int
    }

    var body: some View {
        if let id {
            let request = ArtworkRequest(id: id, pixels: Int(ceil(min(128, size * displayScale))))
            tile(image)
                .task(id: request) {
                    let loaded = await load(id, request.pixels)
                    guard !Task.isCancelled else { return }
                    image = loaded
                }
                .onDisappear { image = nil }
        } else {
            tile(nil)
        }
    }

    private func tile(_ artwork: CGImage?) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8).fill(MaxMusicPalette.highlight)
            if let artwork {
                Image(decorative: artwork, scale: 1)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: symbol)
                    .font(.system(size: size * 0.38, weight: .medium))
                    .foregroundStyle(MaxMusicPalette.accent)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .accessibilityHidden(true)
    }
}

private struct MusicNameSheet: View {
    let title: String
    let confirmation: String
    let trackTitle: String?
    let nameLabel: String
    let maximumLength: Int
    let cancel: () -> Void
    let submit: (String) -> String?
    @State private var name: String
    @State private var error: String?
    @FocusState private var nameFocused: Bool

    init(title: String, confirmation: String, trackTitle: String?, nameLabel: String, maximumLength: Int,
         initialName: String,
         cancel: @escaping () -> Void, submit: @escaping (String) -> String?) {
        self.title = title
        self.confirmation = confirmation
        self.trackTitle = trackTitle
        self.nameLabel = nameLabel
        self.maximumLength = maximumLength
        self.cancel = cancel
        self.submit = submit
        _name = State(initialValue: initialName)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
                if let trackTitle {
                    Text("Ajouter « \(trackTitle) »")
                        .font(.callout).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(nameLabel).font(.callout).accessibilityHidden(true)
                TextField(nameLabel, text: $name)
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel(nameLabel)
                    .focused($nameFocused)
                    .onChange(of: name) { _, _ in error = nil }
                if let message = error ?? lengthError {
                    Label(message, systemImage: "exclamationmark.circle")
                        .font(.callout)
                }
            }
            HStack {
                Spacer()
                Button("Annuler", action: cancel)
                    .musicActionStyle()
                    .keyboardShortcut(.cancelAction)
                Button(confirmation) { error = submit(name) }
                    .musicActionStyle(prominent: true)
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || lengthError != nil)
            }
        }
        .padding(24)
        .frame(width: 360)
        .onAppear { nameFocused = true }
    }

    private var lengthError: String? {
        guard name.trimmingCharacters(in: .whitespacesAndNewlines).count > maximumLength else { return nil }
        return "Saisis au maximum \(maximumLength) caractères."
    }
}

extension MusicLibrary {
    func soundShareSelection() -> MusicSharingCoordinator.Selection? {
        guard let selection = makeSharingSelection() else { return nil }
        return .init(id: selection.id.uuidString, title: selection.title,
            playback: MusicSharingPlayback(
                file: selection.file, fileExtension: selection.fileExtension,
                prepare: { [weak self] in self?.prepareSharedPlayback(selection) ?? false },
                play: { [weak self] in self?.playShared(selection, position: $0, delay: $1) ?? false },
                pause: { [weak self] in self?.pauseShared(selection, position: $0) ?? false },
                position: { [weak self] in self?.position().elapsed ?? 0 },
                finish: { [weak self] in self?.finishSharedPlayback(selection) },
                resumeExisting: { [weak self] in self?.isPlayingSharedSelection(selection) ?? false },
                allowResumingAudio: { [weak self] in self?.allowResumingSharedAudio(selection) }
            ))
    }
}
