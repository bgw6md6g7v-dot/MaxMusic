import Foundation

@main
struct PlaylistTransferTests {
    private struct Failure: Error, CustomStringConvertible { let description: String }

    @MainActor
    static func main() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("DashDocsPlaylistTransferTest-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let libraryFile = root.appendingPathComponent("Playlists.json")
        let music = MusicLibrary(playlistFile: libraryFile)
        try testTransfer(in: root, music: music, libraryFile: libraryFile)
    }

    @MainActor
    private static func testTransfer(in root: URL, music: MusicLibrary, libraryFile: URL) throws {
        let input = root.appendingPathComponent("Import.m3u8")
        let lines = ["\u{FEFF}#EXTM3U", "#PLAYLIST:A écouter", "#EXTINF:62.4,Premier, avec virgule",
            "https://youtu.be/synthetic1Z?t=12", "https://example.org/watch?v=synthetic2Z",
            "file:///tmp/secret", "https://www.youtube.com/shorts/synthetic2Z", "https://music.youtube.com/watch?v=synthetic1Z"]
        try Data(lines.joined(separator: "\r\n").utf8).write(to: input)
        let parsed = try MusicPlaylistTransfer.read(from: input)
        try check(parsed.name == "A écouter" && parsed.tracks.map(\.id) == ["synthetic1Z", "synthetic2Z"]
            && parsed.tracks[0].title == "Premier, avec virgule" && parsed.tracks[0].duration == 62.4
            && parsed.skippedCount == 3, "Importer CRLF et UTF-8 en conservant l’ordre des liens YouTube valides")

        let originalID = music.createPlaylist(named: "À écouter")
        let importedID = music.importPlaylist(name: parsed.name, tracks: parsed.tracks)
        guard let item = music.playlists.first(where: { $0.id == importedID }) else {
            throw Failure(description: "Enregistrer la playlist importée")
        }
        try check(originalID != importedID && item.name == "A écouter (2)" && item.tracks.count == 2,
                  "Importer atomiquement sous un nom distinct")
        let before = try Data(contentsOf: libraryFile)
        let invalid = MusicTrack(id: "introuvable!", title: "Invalide", artist: nil, duration: nil)
        let failedID = music.importPlaylist(name: "Invalide", tracks: [parsed.tracks[0], invalid])
        let after = try Data(contentsOf: libraryFile)
        try check(failedID == nil && before == after, "Préserver la bibliothèque si le modèle refuse la liste")

        let output = root.appendingPathComponent("Export.m3u8")
        let injected = MusicTrack(id: "synthetic3Z", title: "Ligne\nhttps://youtu.be/synthetic4Z", artist: nil, duration: nil)
        var exported = item
        exported.tracks.append(injected)
        try MusicPlaylistTransfer.write(exported, to: output)
        let encoded = try Data(contentsOf: output)
        let roundtrip = try MusicPlaylistTransfer.read(from: output)
        try check(roundtrip.name == item.name && roundtrip.tracks.count == 3 && roundtrip.skippedCount == 0
                  && roundtrip.tracks.last?.id == injected.id && roundtrip.tracks.last?.title.contains("\n") == false,
                  "Encoder un titre sur une ligne sans injecter un lien supplémentaire")
        do {
            try MusicPlaylistTransfer.write(item, to: output)
            throw Failure(description: "Bloquer l’écrasement d’un export existant")
        } catch MusicPlaylistTransfer.Failure.destinationExists {}
        let unchanged = try Data(contentsOf: output)
        try check(unchanged == encoded, "Préserver octet pour octet l’export existant")

        try Data(repeating: 0, count: 1_048_577).write(to: input)
        do {
            _ = try MusicPlaylistTransfer.read(from: input)
            throw Failure(description: "Limiter la taille de l’import")
        } catch MusicPlaylistTransfer.Failure.tooLarge {}
        let manyLinks = (0...1_000).map { String(format: "https://youtu.be/track%06d", $0) }.joined(separator: "\n")
        try Data(manyLinks.utf8).write(to: input)
        do {
            _ = try MusicPlaylistTransfer.read(from: input)
            throw Failure(description: "Limiter le nombre de titres de l’import")
        } catch MusicPlaylistTransfer.Failure.trackLimit {}
        print("Import et export M3U8 vérifiés (liens, quotas, noms, ordre, écriture atomique et protection contre l’écrasement).")
    }

    private static func check(_ condition: Bool, _ message: String) throws {
        guard condition else { throw Failure(description: message) }
    }
}
