import SwiftUI

struct MobilePlaylistsView: View {
    let store: MobileAudioStore
    let tracks: [MobileTrack]
    let playPlaylist: ([MobilePlaylistItem], Int) -> Void
    let edit: (MobileTrack) -> Void
    let downloadPlaylist: ([MobilePlaylistItem], String) -> Void

    @State private var playlists: [MobilePlaylist] = []
    @State private var showsCreate = false
    @State private var name = ""
    @State private var error: String?

    var body: some View {
        List(playlists) { playlist in
            NavigationLink {
                MobilePlaylistDetail(store: store, tracks: tracks, play: playPlaylist,
                                     edit: edit, download: downloadPlaylist, reload: load, playlist: playlist)
            } label: {
                Label {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(playlist.name)
                        Text("\(playlist.items.count) tracks")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } icon: {
                    Image(systemName: "music.note.list")
                }
            }
        }
        .overlay {
            if playlists.isEmpty {
                ContentUnavailableView("No Playlists", systemImage: "music.note.list",
                                       description: Text("Create a playlist to organize your tracks."))
            }
        }
        .navigationTitle("Playlists")
        .toolbar {
            Button("Create Playlist", systemImage: "plus") {
                name = ""
                showsCreate = true
            }
        }
        .task { await load() }
        .alert("New Playlist", isPresented: $showsCreate) {
            TextField("Name", text: $name)
            Button("Cancel", role: .cancel) {}
            Button("Create") {
                let name = name
                Task {
                    do {
                        _ = try await store.createPlaylist(name: name)
                        await load()
                    } catch { self.error = error.localizedDescription }
                }
            }
            .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .mobileLibraryAlert($error)
    }

    private func load() async {
        do { playlists = try await store.playlists() }
        catch { self.error = error.localizedDescription }
    }
}

private struct MobilePlaylistDetail: View {
    let store: MobileAudioStore
    let tracks: [MobileTrack]
    let play: ([MobilePlaylistItem], Int) -> Void
    let edit: (MobileTrack) -> Void
    let download: ([MobilePlaylistItem], String) -> Void
    let reload: @MainActor () async -> Void

    @State var playlist: MobilePlaylist
    @State private var showsRename = false
    @State private var showsDelete = false
    @State private var showsAdd = false
    @State private var name = ""
    @State private var error: String?
    @State private var saving = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let local = Dictionary(tracks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let savedVideos = Dictionary(tracks.compactMap { track in track.videoID.map { ($0, track) } },
                                     uniquingKeysWith: { first, _ in first })
        let catalog = Dictionary(tracks.compactMap { track in track.catalogID.map { ($0, track) } },
                                 uniquingKeysWith: { first, _ in first })
        List {
            if playlist.items.isEmpty {
                ContentUnavailableView("Empty Playlist", systemImage: "music.note.list",
                                       description: Text("Add tracks from your library or from search."))
            } else {
                Section {
                    Button("Play Playlist", systemImage: "play.fill") { play(playlist.items, 0) }
                    if playlist.items.contains(where: {
                        switch $0 {
                        case .local: false
                        case .catalogAudio(let id, _): catalog[id] == nil
                        case .youtubeVideo: false
                        }
                    }) {
                        Button("Download Playlist", systemImage: "arrow.down.circle") {
                            download(playlist.items, playlist.name)
                        }
                        .disabled(saving)
                    }
                }
                Section("Tracks") {
                    ForEach(playlist.items) { item in
                        playlistRow(item, local: local, savedVideos: savedVideos, catalog: catalog)
                    }
                    .onMove(perform: move)
                }
            }
        }
        .navigationTitle(playlist.name)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Add Tracks", systemImage: "plus") { showsAdd = true }
                    .disabled(tracks.isEmpty || saving)
            }
            ToolbarItem(placement: .secondaryAction) {
                EditButton().disabled(playlist.items.count < 2 || saving)
            }
            ToolbarItem(placement: .secondaryAction) {
                Button("Rename", systemImage: "pencil") {
                    name = playlist.name
                    showsRename = true
                }
                .disabled(saving)
            }
            ToolbarItem(placement: .secondaryAction) {
                Button("Delete Playlist", systemImage: "trash", role: .destructive) {
                    showsDelete = true
                }
                .disabled(saving)
            }
        }
        .sheet(isPresented: $showsAdd) {
            MobileChooseLocalTracks(tracks: tracks, existing: Set(playlist.trackIDs)) { ids in
                change { try await store.addTracks(ids, to: playlist.id) }
            }
        }
        .alert("Rename Playlist", isPresented: $showsRename) {
            TextField("Name", text: $name)
            Button("Cancel", role: .cancel) {}
            Button("Save") {
                let name = name
                change { try await store.renamePlaylist(id: playlist.id, name: name) }
            }
            .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .confirmationDialog("Delete Playlist?", isPresented: $showsDelete, titleVisibility: .visible) {
            Button("Delete Playlist", role: .destructive, action: delete)
        } message: {
            Text("Its tracks will stay in your library.")
        }
        .mobileLibraryAlert($error)
    }

    private func playlistRow(_ item: MobilePlaylistItem, local: [UUID: MobileTrack],
                             savedVideos: [String: MobileTrack], catalog: [UUID: MobileTrack]) -> some View {
        let title: String, icon: String
        let track: MobileTrack?
        switch item {
        case .local(let id):
            track = local[id]
            title = track?.title ?? String(localized: "Unavailable track")
            icon = "music.note"
        case .youtubeVideo(let id, let name):
            track = savedVideos[id]
            title = track?.title ?? name
            icon = track == nil ? "network" : "arrow.down.circle"
        case .catalogAudio(let id, let name):
            track = catalog[id]
            title = track?.title ?? name
            icon = track == nil ? "network" : "arrow.down.circle"
        }

        return Button {
            if let index = playlist.items.firstIndex(where: { $0.id == item.id }) {
                play(playlist.items, index)
            }
        } label: {
            Label {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).foregroundStyle(.primary)
                    if let attribution = track?.attribution {
                        Text(attribution).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
            } icon: {
                Image(systemName: icon)
            }
        }
        .contextMenu {
            if let track, track.permitsLocalEditing {
                Button("Trim Audio", systemImage: "waveform.path", action: { edit(track) })
            }
            Button("Remove from Playlist", systemImage: "minus.circle", role: .destructive) {
                change { try await store.removeItem(item, from: playlist.id) }
            }
        }
    }

    private func move(from offsets: IndexSet, to target: Int) {
        var order = playlist.items
        order.move(fromOffsets: offsets, toOffset: target)
        change { try await store.reorderPlaylist(id: playlist.id, items: order) }
    }

    private func change(_ update: @escaping @MainActor () async throws -> MobilePlaylist) {
        guard !saving else { return }
        saving = true
        Task {
            defer { saving = false }
            do {
                playlist = try await update()
                await reload()
            } catch { self.error = error.localizedDescription }
        }
    }

    private func delete() {
        guard !saving else { return }
        saving = true
        Task {
            defer { saving = false }
            do {
                try await store.deletePlaylist(id: playlist.id)
                await reload()
                dismiss()
            } catch { self.error = error.localizedDescription }
        }
    }
}

private struct MobileChooseLocalTracks: View {
    let tracks: [MobileTrack]
    let existing: Set<UUID>
    let add: ([UUID]) -> Void

    @State private var selected = Set<UUID>()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let remaining = tracks.filter { !existing.contains($0.id) }
        NavigationStack {
            List(remaining) { track in
                Button {
                    if selected.contains(track.id) { selected.remove(track.id) }
                    else { selected.insert(track.id) }
                } label: {
                    HStack {
                        Text(track.title).foregroundStyle(.primary)
                        Spacer()
                        if selected.contains(track.id) {
                            Image(systemName: "checkmark").accessibilityHidden(true)
                        }
                    }
                }
                .accessibilityAddTraits(selected.contains(track.id) ? .isSelected : [])
            }
            .overlay {
                if remaining.isEmpty {
                    ContentUnavailableView("All tracks added", systemImage: "checkmark.circle")
                }
            }
            .navigationTitle("Add Tracks")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        add(remaining.map(\.id).filter(selected.contains))
                        dismiss()
                    }
                    .disabled(selected.isEmpty)
                }
            }
        }
    }
}

struct MobileAddToPlaylistView: View {
    let store: MobileAudioStore
    let item: MobilePlaylistItem

    @State private var playlists: [MobilePlaylist] = []
    @State private var showsCreate = false
    @State private var name = ""
    @State private var error: String?
    @State private var saving = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                ForEach(playlists) { playlist in
                    let contains = playlist.items.contains { $0.id == item.id }
                    Button {
                        add(to: playlist.id)
                    } label: {
                        HStack {
                            Text(playlist.name)
                            Spacer()
                            if contains { Image(systemName: "checkmark").accessibilityLabel("Already added") }
                        }
                    }
                    .disabled(contains || saving)
                }
                Button("New Playlist", systemImage: "plus") {
                    name = ""
                    showsCreate = true
                }
                .disabled(saving)
            }
            .navigationTitle("Add to Playlist")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
            .task {
                do { playlists = try await store.playlists() }
                catch { self.error = error.localizedDescription }
            }
            .alert("New Playlist", isPresented: $showsCreate) {
                TextField("Name", text: $name)
                Button("Cancel", role: .cancel) {}
                Button("Create and Add") {
                    let name = name
                    add { try await store.createPlaylist(name: name, items: [item]) }
                }
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .mobileLibraryAlert($error)
        }
    }

    private func add(to id: UUID) {
        add { try await store.addItems([item], to: id) }
    }

    private func add(_ storeItem: @escaping @MainActor () async throws -> MobilePlaylist) {
        guard !saving else { return }
        saving = true
        Task {
            defer { saving = false }
            do {
                _ = try await storeItem()
                dismiss()
            } catch { self.error = error.localizedDescription }
        }
    }
}

private extension View {
    func mobileLibraryAlert(_ text: Binding<String?>) -> some View {
        alert("Playlists", isPresented: Binding(get: { text.wrappedValue != nil },
                                               set: { if !$0 { text.wrappedValue = nil } })) {
            Button("OK") { text.wrappedValue = nil }
        } message: {
            Text(text.wrappedValue ?? "")
        }
    }
}
