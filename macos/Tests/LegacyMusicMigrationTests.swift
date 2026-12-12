import Foundation

@main
struct LegacyMusicMigrationTests {
    static func main() throws {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: folder) }
        let source = folder.appendingPathComponent("DashDocs/Musique")
        let offline = source.appendingPathComponent("Hors ligne")
        let destination = folder.appendingPathComponent("MaxMusic/Musique")
        try files.createDirectory(at: offline, withIntermediateDirectories: true)
        let playlist = source.appendingPathComponent("Playlists.json")
        let track = offline.appendingPathComponent("track.m4a")
        try Data("playlist".utf8).write(to: playlist)
        try Data("track".utf8).write(to: track)
        try Data("staging".utf8).write(to: offline.appendingPathComponent(".partial"))
        let trackID = "synthetic1Z"
        let audio = Data([0, 0, 0, 20, 102, 116, 121, 112, 1, 2, 3, 4])
        let sourceStore = MusicOfflineStore(directory: offline, byteQuota: .max, trackQuota: .max)
        let sourceTrackFolder = offline.appendingPathComponent(trackID)
        try files.createDirectory(at: sourceTrackFolder, withIntermediateDirectories: false)
        let sourceOriginal = sourceTrackFolder.appendingPathComponent("\(audio.count).audio")
        try audio.write(to: sourceOriginal)
        let staging = try sourceStore.stageEdit()
        let edited = staging.appendingPathComponent("audio.m4a")
        try audio.write(to: edited)
        let cut = MusicAudioCut(start: 0.1, end: 0.2)
        try sourceStore.commitEdit(edited, trackID: trackID, version: MusicOfflineStore.fileVersion(sourceOriginal)!, cuts: [cut])
        try LegacyMusicMigration.copyLibrary(from: source, to: destination)
        let copiedStore = MusicOfflineStore(directory: destination.appendingPathComponent("Hors ligne"), byteQuota: .max, trackQuota: .max)
        let copiedOriginal = copiedStore.file(for: trackID)!
        assert(MusicOfflineStore.fileVersion(copiedOriginal) != MusicOfflineStore.fileVersion(sourceOriginal))
        assert(copiedStore.edit(for: trackID, original: copiedOriginal)?.cuts == [cut])
        assert(sourceStore.edit(for: trackID, original: sourceOriginal)?.cuts == [cut])
        let migratedPlaylist = destination.appendingPathComponent("Playlists.json")
        let migratedTrack = destination.appendingPathComponent("Hors ligne/track.m4a")
        let migratedPlaylistBytes = try Data(contentsOf: migratedPlaylist)
        let migratedTrackBytes = try Data(contentsOf: migratedTrack)
        assert(migratedPlaylistBytes == Data("playlist".utf8))
        assert(migratedTrackBytes == Data("track".utf8))
        assert(!files.fileExists(atPath: destination.appendingPathComponent("Hors ligne/.partial").path))
        try Data("new".utf8).write(to: migratedPlaylist)
        try LegacyMusicMigration.copyLibrary(from: source, to: destination)
        let current = try Data(contentsOf: migratedPlaylist)
        let original = try Data(contentsOf: playlist)
        assert(current == Data("new".utf8) && original == Data("playlist".utf8))
        let link = source.appendingPathComponent("Collection.json")
        try files.createSymbolicLink(at: link, withDestinationURL: playlist)
        let invalid = folder.appendingPathComponent("maxmusic-invalid/Musique")
        do {
            try LegacyMusicMigration.copyLibrary(from: source, to: invalid)
            fatalError("Le lien symbolique aurait dû être rejeté.")
        } catch LegacyMusicMigration.Failure.unexpectedEntry {
            assert(!files.fileExists(atPath: invalid.path))
        }
        let suite = "MaxMusic.tests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(0.2, forKey: "music.volume")
        LegacyMusicMigration.copyPreferences(["music.volume": 0.9, "music.repeatMode": "track", "secret": "synthetic"], to: defaults)
        assert(defaults.double(forKey: "music.volume") == 0.2)
        assert(defaults.string(forKey: "music.repeatMode") == "track")
        assert(defaults.object(forKey: "secret") == nil)
        print("Migration MaxMusic vérifiée : copie, montage réassocié, idempotence, liens refusés, préférences filtrées.")
    }
}
