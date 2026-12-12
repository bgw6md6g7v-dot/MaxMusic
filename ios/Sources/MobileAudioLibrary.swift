import AVFoundation
import Darwin
import Foundation

struct MobileTrack: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let title: String
    let fileExtension: String
    let attribution: String?
    let catalogID: UUID?
    let videoID: String?

    init(id: UUID, title: String, fileExtension: String, attribution: String? = nil,
         catalogID: UUID? = nil, videoID: String? = nil) {
        self.id = id
        self.title = title
        self.fileExtension = fileExtension
        self.attribution = attribution
        self.catalogID = catalogID
        self.videoID = videoID
    }

    var permitsLocalEditing: Bool {
        catalogID.map { !MobileAudiusCatalog.contains($0) } ?? true
    }

    var filename: String {
        guard let ext = Self.validExtension(fileExtension), !ext.isEmpty else { return id.uuidString }
        return id.uuidString + "." + ext
    }

    static func validExtension(_ value: String) -> String? {
        guard value.utf8.count <= 12, value.utf8.allSatisfy({
            (48...57).contains($0) || (97...122).contains($0)
        }) else { return nil }
        return value
    }
}

enum MobileLibraryError: LocalizedError {
    case unsupportedAudio
    case unavailableFile
    case invalidDownload
    case downloadTooLarge
    case downloadBusy
    case playlistNameInvalid
    case playlistUnavailable
    case playlistFull

    var errorDescription: String? {
        switch self {
        case .unsupportedAudio: String(localized: "This device cannot play this audio format.")
        case .unavailableFile: String(localized: "This audio file is unavailable.")
        case .invalidDownload: String(localized: "This HTTPS link does not provide a downloadable audio file.")
        case .downloadTooLarge: String(localized: "This file exceeds the 128 MiB download limit.")
        case .downloadBusy: String(localized: "A download is already in progress.")
        case .playlistNameInvalid: String(localized: "Enter a playlist name between 1 and 80 characters.")
        case .playlistUnavailable: String(localized: "This playlist is no longer available.")
        case .playlistFull: String(localized: "The playlist or track limit has been reached.")
        }
    }
}

enum MobilePlaylistItem: Identifiable, Codable, Equatable, Sendable {
    case local(UUID)
    case youtubeVideo(id: String, title: String)
    case catalogAudio(id: UUID, title: String)

    var id: String {
        switch self {
        case .local(let id): "local:" + id.uuidString
        case .youtubeVideo(let id, _): "youtube:" + id
        case .catalogAudio(let id, _): "catalog:" + id.uuidString
        }
    }

    fileprivate var normalized: Self? {
        switch self {
        case .local: return self
        case .youtubeVideo(let id, let title):
            guard id.utf8.count == 11, id.utf8.allSatisfy({
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
            }) else { return nil }
            return .youtubeVideo(id: id, title: MobileAudioStore.clean(title, limit: 160) ?? "YouTube")
        case .catalogAudio(let id, let title):
            return .catalogAudio(id: id, title: MobileAudioStore.clean(title, limit: 160) ?? "Online audio")
        }
    }
}

struct MobilePlaylist: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    var name: String
    var items: [MobilePlaylistItem]

    var trackIDs: [UUID] {
        items.compactMap { item in
            if case .local(let id) = item { return id }
            return nil
        }
    }
}

actor MobileAudioStore {
    private let folder: URL
    private let files = FileManager.default
    private var downloadInProgress = false
    private static let maximumPlaylists = 200
    private static let maximumPlaylistItems = 1_000
    private static let maximumPlaylistBytes = 16 * 1024 * 1024

    private var playlistIndex: URL { folder.appending(path: "playlists.json") }
    private var editsFolder: URL { folder.appending(path: "Edits", directoryHint: .isDirectory) }

    init(folder: URL? = nil) {
        self.folder = folder ?? URL.applicationSupportDirectory.appending(path: "MaxMusic Library")
    }

    private var index: URL { folder.appending(path: "library.json") }

    func tracks() throws -> [MobileTrack] {
        guard files.fileExists(atPath: index.path(percentEncoded: false)) else { return [] }
        return try JSONDecoder().decode([MobileTrack].self, from: Data(contentsOf: index))
    }

    func importTracks(_ sources: [URL]) throws -> [MobileTrack] {
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        var catalog = try tracks()
        var imported: [URL] = []
        do {
            for source in sources {
                try Task.checkCancellation()
                let hasScope = source.startAccessingSecurityScopedResource()
                defer { if hasScope { source.stopAccessingSecurityScopedResource() } }
                let title = source.deletingPathExtension().lastPathComponent
                let ext = source.pathExtension.lowercased()
                let track = MobileTrack(id: UUID(), title: Self.clean(title, limit: 160) ?? "Audio track",
                                        fileExtension: MobileTrack.validExtension(ext) ?? "")
                let destination = originalAudioURL(for: track)
                let coordinator = NSFileCoordinator()
                var coordinationError: NSError?
                var importError: Error?
                coordinator.coordinate(readingItemAt: source, options: [], error: &coordinationError) { url in
                    do {
                        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                        guard values.isRegularFile == true, values.isSymbolicLink != true else {
                            throw MobileLibraryError.unavailableFile
                        }
                        try files.copyItem(at: url, to: destination)
                    } catch {
                        importError = error
                    }
                }
                if files.fileExists(atPath: destination.path(percentEncoded: false)) {
                    imported.append(destination)
                }
                if let failure = coordinationError ?? importError { throw failure }
                guard let audio = try? AVAudioFile(forReading: destination), audio.length > 0 else {
                    throw MobileLibraryError.unsupportedAudio
                }
                catalog.append(track)
            }
            try Task.checkCancellation()
            try save(catalog)
        } catch {
            for file in imported { try? files.removeItem(at: file) }
            throw error
        }
        return catalog
    }

    nonisolated static func canDownload(_ url: URL) -> Bool {
        MobileAudioDownload.accepts(url)
            && (url.pathExtension.isEmpty || MobileAudioDownload.extensions.contains(url.pathExtension.lowercased()))
    }

    func downloadAudio(from url: URL, title: String? = nil, attribution: String? = nil, catalogID: UUID? = nil,
                       progress: @escaping @Sendable (Double?) -> Void = { _ in }) async throws -> MobileTrack {
        if let catalogID, let existing = try tracks().first(where: { $0.catalogID == catalogID }),
           let audio = try? AVAudioFile(forReading: originalAudioURL(for: existing)), audio.length > 0 {
            progress(1)
            return existing
        }
        guard Self.canDownload(url) else { throw MobileLibraryError.invalidDownload }
        guard !downloadInProgress else { throw MobileLibraryError.downloadBusy }
        downloadInProgress = true
        defer { downloadInProgress = false }

        let transfer = try await MobileAudioDownload.fetch(url, progress: progress)
        defer { try? files.removeItem(at: transfer.file) }
        try Task.checkCancellation()
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        var catalog = try tracks()
        let displayName = Self.clean(title, limit: 160)
            ?? Self.clean(transfer.filename, limit: 160)
            ?? "Audio track"
        let track = MobileTrack(id: UUID(), title: displayName, fileExtension: transfer.fileExtension,
                                attribution: Self.clean(attribution, limit: 700), catalogID: catalogID)
        let destination = originalAudioURL(for: track)
        do {
            try files.moveItem(at: transfer.file, to: destination)
            guard let audio = try? AVAudioFile(forReading: destination), audio.length > 0 else {
                throw MobileLibraryError.unsupportedAudio
            }
            try Task.checkCancellation()
            if let catalogID { catalog.removeAll { $0.catalogID == catalogID } }
            catalog.append(track)
            try save(catalog)
        } catch {
            // The UUID is unique to this attempt; existing media and the index are untouched.
            try? files.removeItem(at: destination)
            throw error
        }
        progress(1)
        return track
    }

    func remove(_ track: MobileTrack) throws -> [MobileTrack] {
        var catalog = try tracks()
        guard let index = catalog.firstIndex(where: { $0.id == track.id }) else { return catalog }
        let removed = catalog.remove(at: index)
        // A crash before catalogue commit must leave both copies readable.
        try save(catalog)
        try? files.removeItem(at: originalAudioURL(for: removed))
        try? files.removeItem(at: editedAudioURL(for: removed.id))
        return catalog
    }

    nonisolated func originalAudioURL(for track: MobileTrack) -> URL {
        folder.appending(path: track.filename)
    }

    nonisolated func hasEdit(for track: MobileTrack) -> Bool {
        let variant = editedAudioURL(for: track.id)
        let values = try? variant.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        return values?.isRegularFile == true && values?.isSymbolicLink == false
    }

    nonisolated func audioURL(for track: MobileTrack) -> URL {
        hasEdit(for: track) ? editedAudioURL(for: track.id) : originalAudioURL(for: track)
    }

    private nonisolated func editedAudioURL(for id: UUID) -> URL {
        folder.appending(path: "Edits", directoryHint: .isDirectory).appending(path: id.uuidString + ".m4a")
    }

    func saveEdit(for track: MobileTrack, rendered: URL) throws {
        guard let current = try tracks().first(where: { $0.id == track.id }),
              current.permitsLocalEditing, rendered.pathExtension.lowercased() == "m4a" else {
            throw MobileLibraryError.unavailableFile
        }
        try files.createDirectory(at: editsFolder, withIntermediateDirectories: true)
        let staging = editsFolder.appending(path: UUID().uuidString + ".m4a")
        defer { try? files.removeItem(at: staging) }
        try files.copyItem(at: rendered, to: staging)
        guard let audio = try? AVAudioFile(forReading: staging), audio.length > 0 else {
            throw MobileLibraryError.unsupportedAudio
        }
        try Task.checkCancellation()
        let destination = editedAudioURL(for: track.id)
        let result = staging.withUnsafeFileSystemRepresentation { source in
            destination.withUnsafeFileSystemRepresentation { target in
                guard let source, let target else { return Int32(-1) }
                return Darwin.rename(source, target)
            }
        }
        guard result == 0 else { throw CocoaError(.fileWriteUnknown) }
    }

    func restoreOriginal(for track: MobileTrack) throws {
        guard let current = try tracks().first(where: { $0.id == track.id }),
              files.fileExists(atPath: originalAudioURL(for: current).path(percentEncoded: false)) else {
            throw MobileLibraryError.unavailableFile
        }
        if hasEdit(for: current) { try files.removeItem(at: editedAudioURL(for: current.id)) }
    }

    func playlists() throws -> [MobilePlaylist] {
        guard files.fileExists(atPath: playlistIndex.path(percentEncoded: false)) else { return [] }
        let handle = try FileHandle(forReadingFrom: playlistIndex)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: Self.maximumPlaylistBytes + 1) ?? Data()
        guard data.count <= Self.maximumPlaylistBytes else { throw MobileLibraryError.playlistFull }
        let catalog = Set(try tracks().map(\.id))
        return try JSONDecoder().decode([MobilePlaylist].self, from: data).map { playlist in
            var validated = playlist
            validated.items = Self.validItems(playlist.items, catalog: catalog)
            return validated
        }
    }

    func createPlaylist(name: String, items: [MobilePlaylistItem] = []) throws -> MobilePlaylist {
        let title = try Self.playlistName(name)
        var current = try playlists()
        let validated = Self.validItems(items, catalog: Set(try tracks().map(\.id)))
        guard current.count < Self.maximumPlaylists && validated.count <= Self.maximumPlaylistItems else {
            throw MobileLibraryError.playlistFull
        }
        let playlist = MobilePlaylist(id: UUID(), name: title, items: validated)
        current.append(playlist)
        try savePlaylists(current)
        return playlist
    }

    func renamePlaylist(id: UUID, name: String) throws -> MobilePlaylist {
        let title = try Self.playlistName(name)
        return try modifyPlaylist(id: id) { $0.name = title }
    }

    func deletePlaylist(id: UUID) throws {
        let current = try playlists()
        guard current.contains(where: { $0.id == id }) else { return }
        try savePlaylists(current.filter { $0.id != id })
    }

    func addTracks(_ trackIDs: [UUID], to playlist: UUID) throws -> MobilePlaylist {
        try addItems(trackIDs.map(MobilePlaylistItem.local), to: playlist)
    }

    func addItems(_ items: [MobilePlaylistItem], to playlist: UUID) throws -> MobilePlaylist {
        let catalog = Set(try tracks().map(\.id))
        return try modifyPlaylist(id: playlist) { value in
            let combined = Self.validItems(value.items + items, catalog: catalog)
            guard combined.count <= Self.maximumPlaylistItems else { throw MobileLibraryError.playlistFull }
            value.items = combined
        }
    }

    func removeTrack(_ trackID: UUID, from playlist: UUID) throws -> MobilePlaylist {
        try removeItem(.local(trackID), from: playlist)
    }

    func removeItem(_ item: MobilePlaylistItem, from playlist: UUID) throws -> MobilePlaylist {
        try modifyPlaylist(id: playlist) { $0.items.removeAll { $0.id == item.id } }
    }

    func reorderPlaylist(id: UUID, items: [MobilePlaylistItem]) throws -> MobilePlaylist {
        try modifyPlaylist(id: id) { playlist in
            let index = Dictionary(uniqueKeysWithValues: playlist.items.map { ($0.id, $0) })
            let order = items.map(\.id)
            guard index.count == order.count, Set(index.keys) == Set(order) else {
                throw MobileLibraryError.playlistUnavailable
            }
            playlist.items = order.compactMap { index[$0] }
        }
    }

    private func modifyPlaylist(id: UUID, _ action: (inout MobilePlaylist) throws -> Void) throws -> MobilePlaylist {
        var current = try playlists()
        guard let index = current.firstIndex(where: { $0.id == id }) else { throw MobileLibraryError.playlistUnavailable }
        try action(&current[index])
        try savePlaylists(current)
        return current[index]
    }

    private static func validItems(_ items: [MobilePlaylistItem], catalog: Set<UUID>) -> [MobilePlaylistItem] {
        var seen = Set<String>()
        return items.compactMap { item in
            if case .local(let id) = item, !catalog.contains(id) { return nil }
            guard let item = item.normalized, seen.insert(item.id).inserted else { return nil }
            return item
        }
    }

    private static func playlistName(_ input: String) throws -> String {
        let trim = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trim.count <= 80, let name = clean(trim, limit: 80) else { throw MobileLibraryError.playlistNameInvalid }
        return name
    }

    fileprivate nonisolated static func clean(_ input: String?, limit: Int) -> String? {
        guard let input else { return nil }
        let cleaned = input.components(separatedBy: .controlCharacters).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let bounded = String(cleaned.prefix(limit))
        return bounded.isEmpty ? nil : bounded
    }

    private func savePlaylists(_ current: [MobilePlaylist]) throws {
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(current)
        guard data.count <= Self.maximumPlaylistBytes else { throw MobileLibraryError.playlistFull }
        try data.write(to: playlistIndex, options: .atomic)
    }

    private func save(_ catalog: [MobileTrack]) throws {
        try JSONEncoder().encode(catalog).write(to: index, options: .atomic)
    }
}
