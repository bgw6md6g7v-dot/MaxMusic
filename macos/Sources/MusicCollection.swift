import Combine
import Foundation

struct MusicHistoryEntry: Codable, Equatable, Identifiable {
    let track: MusicTrack
    let playedAt: Date

    var id: String { track.id }
}

@MainActor
final class MusicCollection: ObservableObject {
    private struct Contents: Codable, Equatable {
        var favorites: [MusicTrack] = []
        var history: [MusicHistoryEntry] = []
        var pinnedPlaylistIDs: [UUID] = []
    }

    private static let maximumHistory = 100
    private static let maximumFavorites = 500
    private static let maximumPins = 100
    private static let maximumBytes = 2 * 1024 * 1024

    private let file: URL
    private var readable = true
    @Published private var contents = Contents()
    @Published private(set) var error: String?

    var favorites: [MusicTrack] { contents.favorites }
    var history: [MusicHistoryEntry] { contents.history }
    var pinnedPlaylistIDs: [UUID] { contents.pinnedPlaylistIDs }

    init(file: URL) {
        self.file = file
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        do {
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            guard let data = try handle.read(upToCount: Self.maximumBytes + 1), data.count <= Self.maximumBytes else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let decoded = try JSONDecoder().decode(Contents.self, from: data)
            contents = Contents(
                favorites: Array(decoded.favorites.prefix(Self.maximumFavorites)),
                history: Array(decoded.history.prefix(Self.maximumHistory)),
                pinnedPlaylistIDs: Array(decoded.pinnedPlaylistIDs.prefix(Self.maximumPins))
            )
        } catch {
            readable = false
            self.error = "La collection enregistrée est illisible. Son fichier est conservé."
        }
    }

    func clearError() { error = nil }

    func isFavorite(_ trackID: String) -> Bool {
        contents.favorites.contains { $0.id == trackID }
    }

    func toggleFavorite(_ track: MusicTrack) {
        guard MusicTrack.canonicalURL(for: track.id) != nil || track.isLocal else { return }
        var updated = contents
        if let index = updated.favorites.firstIndex(where: { $0.id == track.id }) {
            updated.favorites.remove(at: index)
        } else {
            guard updated.favorites.count < Self.maximumFavorites else {
                error = "La collection contient déjà 500 favoris."
                return
            }
            updated.favorites.insert(track, at: 0)
        }
        save(updated)
    }

    func isPinned(_ playlistID: UUID) -> Bool { contents.pinnedPlaylistIDs.contains(playlistID) }

    func togglePin(_ playlistID: UUID) {
        if isPinned(playlistID) {
            removePin(playlistID)
            return
        }
        var updated = contents
        guard updated.pinnedPlaylistIDs.count < Self.maximumPins else {
            error = "La bibliothèque contient déjà 100 playlists épinglées."
            return
        }
        updated.pinnedPlaylistIDs.append(playlistID)
        save(updated)
    }

    func removePin(_ playlistID: UUID) {
        guard isPinned(playlistID) else { return }
        var updated = contents
        updated.pinnedPlaylistIDs.removeAll { $0 == playlistID }
        save(updated)
    }

    func recordPlayed(_ track: MusicTrack) {
        guard contents.history.first?.id != track.id,
              MusicTrack.canonicalURL(for: track.id) != nil || track.isLocal else { return }
        var updated = contents
        updated.history.removeAll { $0.id == track.id }
        updated.history.insert(MusicHistoryEntry(track: track, playedAt: Date()), at: 0)
        if updated.history.count > Self.maximumHistory { updated.history.removeLast() }
        save(updated)
    }

    func removeFromHistory(_ trackID: String) {
        var updated = contents
        updated.history.removeAll { $0.id == trackID }
        save(updated)
    }

    func clearHistory() {
        var updated = contents
        updated.history.removeAll()
        save(updated)
    }

    private func save(_ updated: Contents) {
        guard readable else {
            error = "Le fichier de collection doit être lisible avant de pouvoir le modifier."
            return
        }
        guard updated != contents else { return }
        do {
            let data = try JSONEncoder().encode(updated)
            guard data.count <= Self.maximumBytes else { throw CocoaError(.fileWriteOutOfSpace) }
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try data.write(to: file, options: .atomic)
            contents = updated
            if error != nil { error = nil }
        } catch {
            self.error = "La collection musicale n’a pas pu être enregistrée."
        }
    }
}
