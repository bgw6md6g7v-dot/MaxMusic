import AVFoundation
import Foundation

@main
struct OfflineTests {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    @MainActor
    private final class TransferDriver {
        struct Pending {
            let track: MusicTrack
            let file: URL
            let byteLimit: Int
            let finish: @MainActor (Bool) -> Void
        }

        var active: Pending?
        private(set) var starts: [String] = []
        private(set) var stops = 0

        func start(track: MusicTrack, file: URL, byteLimit: Int,
                   completion: @escaping @MainActor (Bool) -> Void) throws -> () -> Void {
            try require(active == nil, "Un seul téléchargement à la fois")
            active = Pending(track: track, file: file, byteLimit: byteLimit, finish: completion)
            starts.append(track.id)
            return { self.stops += 1 }
        }

        func end(success: Bool = true, data: Data = OfflineTests.audio) throws {
            guard let active else { throw Failure(description: "Téléchargement actif attendu") }
            self.active = nil
            try data.write(to: active.file)
            active.finish(success)
        }
    }

    private static let audio = Data([0, 0, 0, 16] + Array("ftyp".utf8) + Array(repeating: 0, count: 20))

    @MainActor
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("DashDocsOfflineTests-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("Cache", isDirectory: true)
        let a = track("aaaaaaaaaaa")
        let b = track("bbbbbbbbbbb")
        let c = track("ccccccccccc")
        let first = playlist([a, b])
        let model = MusicOfflineDownloads(directory: directory, byteQuota: 64, trackQuota: 2)
        let driver = TransferDriver()

        try require(!FileManager.default.fileExists(atPath: directory.path), "Initialisation sans création de dossier")
        try require(model.downloadedCount(in: [a, b]) == 0, "Cache absent")
        model.enqueue(first)
        model.resumeIfPossible(transfer: driver.start, onAvailable: {})
        model.resumeIfPossible(transfer: driver.start, onAvailable: {})
        try require(driver.starts == [a.id], "Démarrage unique")
        let stagingA = driver.active!.file.deletingLastPathComponent()
        try require(model.file(for: a.id) == nil, "Un transfert partiel reste invisible")
        try driver.end()
        try await waitForExit(model)
        try require(model.file(for: a.id) != nil, "Le titre vérifié devient disponible")
        try require(!FileManager.default.fileExists(atPath: stagingA.path), "Le dossier temporaire est déplacé")

        model.resumeIfPossible(transfer: driver.start, onAvailable: {})
        let stagingB = driver.active!.file.deletingLastPathComponent()
        model.cancel()
        try require(model.isTransferring && driver.stops == 1, "Annulation en attente de sortie du processus")
        try driver.end()
        try await waitForExit(model)
        try require(model.progress?.phase == .cancelled && model.file(for: b.id) == nil,
                    "Une fin tardive n’annule pas la demande d’arrêt")
        try require(!FileManager.default.fileExists(atPath: stagingB.path), "Le fichier partiel est retiré")

        let reopened = MusicOfflineDownloads(directory: directory, byteQuota: 64, trackQuota: 2)
        try require(reopened.downloadedCount(in: [a, b]) == 1, "Cache persistant après réouverture")
        try checkOfflinePaths(in: directory, model: reopened, downloaded: a)
        let abandoned = try makeOldStage(in: directory, named: "audio")
        let foreign = try makeOldStage(in: directory, named: "notes.txt")
        reopened.enqueue(playlist([a, b, c]))
        reopened.resumeIfPossible(transfer: driver.start, onAvailable: {})
        try require(driver.starts == [a.id, b.id, b.id] && driver.active?.byteLimit == 36,
                    "Le titre partagé est réutilisé et la limite tient compte du solde")
        try require(!FileManager.default.fileExists(atPath: abandoned.path) &&
                    FileManager.default.fileExists(atPath: foreign.path),
                    "Les anciens fichiers partiels reconnus sont les seuls à être nettoyés")
        reopened.suspendTransfer()
        reopened.suspendTransfer()
        try require(driver.stops == 2, "La suspension envoie un seul signal")
        try driver.end()
        try await waitForExit(reopened)
        try require(reopened.file(for: b.id) == nil && reopened.progress?.failures == 0,
                    "La suspension écarte le fichier, sans erreur de titre")
        reopened.resumeIfPossible(transfer: driver.start, onAvailable: {})
        try require(driver.starts.last == b.id, "Reprise au titre suspendu")
        try driver.end()
        try await waitForExit(reopened)
        reopened.resumeIfPossible(transfer: driver.start, onAvailable: {})
        try require(reopened.progress?.phase == .failed && reopened.progress?.completed == 2,
                    "Le quota conserve les titres terminés et arrête le lot")
        try require(reopened.file(for: c.id) == nil && driver.active == nil, "Pas de transfert au-delà du quota")

        let truncatedFile = reopened.file(for: b.id)!
        try audio.dropLast().write(to: truncatedFile)
        try require(reopened.file(for: b.id) == nil, "La taille enregistrée détecte une troncature")
        reopened.enqueue(playlist([b]))
        reopened.resumeIfPossible(transfer: driver.start, onAvailable: {})
        try driver.end(data: Data(repeating: 0, count: 20))
        try await waitForExit(reopened)
        reopened.resumeIfPossible(transfer: driver.start, onAvailable: {})
        try require(reopened.progress?.failures == 1 && reopened.file(for: b.id) == nil,
                    "Un fichier sans signature audio demeure indisponible")

        reopened.enqueue(playlist([b]))
        reopened.resumeIfPossible(transfer: driver.start, onAvailable: {})
        try driver.end(data: Data(audio.prefix(8) + Data(repeating: 1, count: 32)))
        try await waitForExit(reopened)
        reopened.resumeIfPossible(transfer: driver.start, onAvailable: {})
        try require(reopened.progress?.failures == 1 && reopened.file(for: b.id) == nil,
                    "Le quota est aussi vérifié au moment de valider le fichier")

        let unrelated = directory.appendingPathComponent("autre.txt")
        try Data("Préserver".utf8).write(to: unrelated)
        try reopened.removeDownloadedTracks([a, b, track("../autre.txt")])
        try require(reopened.downloadedCount(in: [a, b, c]) == 0, "Retrait des seuls titres sélectionnés")
        try require(FileManager.default.fileExists(atPath: unrelated.path), "Préservation du fichier étranger")
        try await checkAudioEdit(in: root.appendingPathComponent("Édition", isDirectory: true))
        try await checkLocalAudio(in: root.appendingPathComponent("Import", isDirectory: true))
        print("Hors ligne : séquence, déduplication, suspension, annulation, reprise, intégrité, quota et préservation vérifiés.")
    }

    @MainActor
    private static func checkLocalAudio(in root: URL) async throws {
        let files = FileManager.default
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        let source = root.appendingPathComponent("Enregistrement.m4a")
        try writeFixture(to: source)
        let before = try Data(contentsOf: source)
        let suite = "fr.rafael.MaxMusic.local-test." + UUID().uuidString
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let model = MusicLibrary(playlistFile: root.appendingPathComponent("Playlists.json"),
                                 preferences: preferences, managesSystemMedia: false)
        defer { model.shutdown() }
        let playlistID = await model.importLocalAudio(from: [root.appendingPathComponent("Absent.mp3"), source])
        guard let playlist = model.playlists.first(where: { $0.id == playlistID }),
              let track = playlist.tracks.first, let copy = model.offline.file(for: track.id)
        else { throw Failure(description: "Le fichier importé doit être dans une playlist locale") }
        try require(track.isLocal && MusicTrack.canonicalURL(for: track.id) == nil && track.title == "Enregistrement",
                    "Un fichier local ne doit jamais être traité comme une URL YouTube")
        let importedContents = try Data(contentsOf: copy)
        try require(importedContents == before, "La copie doit garder le contenu d'origine")
        try model.offline.removeDownloadedTracks([track])
        try require(model.offline.file(for: track.id) != nil, "Le nettoyage des téléchargements préserve les imports")
        model.setVolume(0)
        model.play(track)
        try require(model.playback == .playing(track), "La copie locale doit utiliser le lecteur natif")
        let originalContents = try Data(contentsOf: source)
        try require(originalContents == before, "L'import laisse l'original intact")
        print("Import local et lecture AAC vérifiés.")
    }

    @MainActor
    private static func checkOfflinePaths(in directory: URL, model: MusicOfflineDownloads, downloaded: MusicTrack) throws {
        let files = FileManager.default
        guard let original = model.file(for: downloaded.id) else {
            throw Failure(description: "Le titre d’origine est attendu")
        }
        let originalDirectory = original.deletingLastPathComponent()
        let extraEntry = originalDirectory.appendingPathComponent(".addition")
        try Data().write(to: extraEntry)
        try require(model.file(for: downloaded.id) == nil, "Un dossier avec une entrée supplémentaire est refusé")
        try files.removeItem(at: extraEntry)

        let folderAlias = track("hhhhhhhhhhh")
        let folderLink = directory.appendingPathComponent(folderAlias.id)
        try files.createSymbolicLink(at: folderLink, withDestinationURL: originalDirectory)
        try require(model.file(for: folderAlias.id) == nil, "Le dossier d’un titre ne peut pas être un lien symbolique")
        try files.removeItem(at: folderLink)

        let fileAlias = track("iiiiiiiiiii")
        let aliasFolder = directory.appendingPathComponent(fileAlias.id)
        try files.createDirectory(at: aliasFolder, withIntermediateDirectories: false)
        let fileLink = aliasFolder.appendingPathComponent(original.lastPathComponent)
        try files.createSymbolicLink(at: fileLink, withDestinationURL: original)
        try require(model.file(for: fileAlias.id) == nil, "Le fichier d’un titre ne peut pas être un lien symbolique")
        try files.removeItem(at: aliasFolder)
        try require(model.file(for: downloaded.id) != nil, "Le titre d’origine est préservé")
    }

    @MainActor
    private static func checkAudioEdit(in directory: URL) async throws {
        let title = track("ddddddddddd")
        let folder = directory.appendingPathComponent(title.id, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let fixture = folder.appendingPathComponent("fixture.m4a")
        try writeFixture(to: fixture)
        let bytes = try Data(contentsOf: fixture)
        let original = folder.appendingPathComponent("\(bytes.count).audio")
        try FileManager.default.moveItem(at: fixture, to: original)
        let model = MusicOfflineDownloads(directory: directory)
        let originalPath = original.resolvingSymlinksInPath().path
        func path(_ file: URL?) -> String? { file?.resolvingSymlinksInPath().path }
        try require(path(model.playbackFile(for: title.id)) == originalPath,
                    "Lecture initiale de l’original (\(model.playbackFile(for: title.id)?.path ?? "absent"))")

        let edits = directory.appendingPathComponent(".montages")
        let abandoned = try makeOldStage(in: edits, named: "audio.m4a", prefix: ".edit-")
        let unrelated = try makeOldStage(in: edits, named: "notes.txt", prefix: ".edit-")
        let cuts = [MusicAudioCut(start: 0.25, end: 0.75), MusicAudioCut(start: 1.5, end: 1.75)]
        try await model.saveAudioEdit(cuts, for: title.id)
        try require(!FileManager.default.fileExists(atPath: abandoned.path) &&
                    FileManager.default.fileExists(atPath: unrelated.path),
                    "Nettoyage ciblé après interruption d’une ancienne découpe")
        let reopened = MusicOfflineDownloads(directory: directory)
        let saved = try await reopened.audioEdit(for: title.id)
        try require(saved.cuts == cuts && abs(saved.duration - 3) < 0.06, "Découpe persistante et durée originale")
        guard let edited = reopened.playbackFile(for: title.id), path(edited) != originalPath else {
            throw Failure(description: "Lecture de la version découpée attendue")
        }
        let editedDuration = try MusicAudioEditor.duration(of: edited)
        try require(abs(editedDuration - 2.25) < 0.06, "Le fichier lu est bien raccourci")
        let preserved = try Data(contentsOf: original)
        try require(preserved == bytes, "Conservation octet pour octet de la source")

        do {
            try await reopened.saveAudioEdit([MusicAudioCut(start: 0, end: 10)], for: title.id)
            throw Failure(description: "L’intervalle hors limites doit échouer")
        } catch is Failure {
            throw Failure(description: "L’intervalle hors limites doit échouer")
        } catch {
            let unchanged = try await reopened.audioEdit(for: title.id)
            try require(unchanged.cuts == cuts, "Un échec conserve la version précédente")
        }

        try reopened.restoreOriginalAudio(for: title.id)
        try require(path(reopened.playbackFile(for: title.id)) == originalPath &&
                    !FileManager.default.fileExists(atPath: edited.path), "Retour à l’original")

        try await reopened.saveAudioEdit(cuts, for: title.id)
        let handle = try FileHandle(forWritingTo: edited)
        try handle.truncate(atOffset: 12)
        try handle.close()
        try require(path(reopened.playbackFile(for: title.id)) == originalPath, "Repli si le montage est tronqué")
        try reopened.removeDownloadedTracks([title])
        try require(reopened.playbackFile(for: title.id) == nil &&
                    !FileManager.default.fileExists(atPath: edited.path), "Retrait explicite des deux versions locales")
        print("Montage intégré : persistance, version lue, original intact, échec et restauration vérifiés.")
    }

    private static func writeFixture(to file: URL) throws {
        let sampleRate = 48_000.0
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(sampleRate * 3)),
              let samples = buffer.floatChannelData?[0] else {
            throw Failure(description: "Impossible de créer le signal de test")
        }
        buffer.frameLength = buffer.frameCapacity
        for frame in 0..<Int(buffer.frameLength) {
            samples[frame] = Float(0.1 * sin(2 * .pi * 440 * Double(frame) / sampleRate))
        }
        let writer = try AVAudioFile(forWriting: file, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1
        ])
        try writer.write(from: buffer)
    }

    private static func track(_ id: String) -> MusicTrack {
        MusicTrack(id: id, title: id, artist: nil, duration: 1)
    }

    private static func playlist(_ tracks: [MusicTrack]) -> MusicPlaylist {
        MusicPlaylist(id: UUID(), name: "Playlist d’essai", tracks: tracks)
    }

    private static func makeOldStage(in directory: URL, named filename: String, prefix: String = ".stage-") throws -> URL {
        let folder = directory.appendingPathComponent(prefix + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data([0]).write(to: folder.appendingPathComponent(filename))
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -2 * 86400)],
                                              ofItemAtPath: folder.path)
        return folder
    }

    @MainActor
    private static func waitForExit(_ model: MusicOfflineDownloads) async throws {
        for _ in 0..<50 {
            if !model.isTransferring { return }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        throw Failure(description: "Le transfert doit terminer")
    }

    private static func require(_ result: Bool, _ message: String) throws {
        if !result { throw Failure(description: message) }
    }
}

