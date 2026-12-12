import AVFAudio
import CoreAudio
import Foundation
import MediaPlayer

@main
struct PlaybackTests {
    private struct Failure: Error, CustomStringConvertible { let description: String }

    @MainActor
    static func main() async throws {
        let tracks = (1...5).map { MusicTrack(id: "synthetic\($0)Z", title: "Titre \($0)", artist: nil, duration: 6) }
        try testQueue(tracks)
        try testOutputLoss()
        try testPlayerDisplay()
        try testLibraryTracks()
        try testRecentAudio()
        try await testLocalPlayback(tracks)
        try await testAutoplay(tracks)
        print("File d’attente, ordre aléatoire réversible, lecture locale, cache temporaire, pause, position, volume, historique et préférences vérifiés.")
    }

    @MainActor private static func testLibraryTracks() throws {
        let suite = "MaxMusic.Tests.LibraryTracks.\(UUID().uuidString)"
        guard let preferences = UserDefaults(suiteName: suite) else { throw Failure(description: "Préférences de test") }
        let folder = try MusicTools.privateFolder()
        defer {
            preferences.removePersistentDomain(forName: suite)
            MusicTools.discard(folder)
        }
        let file = folder.appendingPathComponent("Playlists.json")
        let z = MusicTrack(id: "synthetic1Z", title: "Zèbre", artist: nil, duration: nil)
        let a = MusicTrack(id: "synthetic2Z", title: "Avion", artist: nil, duration: nil)
        let playlists = [MusicPlaylist(id: UUID(), name: "Première", tracks: [z, a]),
                         MusicPlaylist(id: UUID(), name: "Seconde", tracks: [z])]
        try JSONEncoder().encode(playlists).write(to: file)
        let library = MusicLibrary(playlistFile: file, preferences: preferences, managesSystemMedia: false)
        try check(library.libraryTracks == [a, z], "Les titres partagés entre playlists sont dédupliqués et triés")
        library.deletePlaylist(id: playlists[0].id)
        try check(library.libraryTracks == [z], "Supprimer une playlist invalide le résultat mémorisé")
    }

    @MainActor private static func testPlayerDisplay() throws {
        let suite = "MaxMusic.Tests.PlayerDisplay.\(UUID().uuidString)"
        guard let preferences = UserDefaults(suiteName: suite) else { throw Failure(description: "Préférences de test") }
        let folder = try MusicTools.privateFolder()
        defer {
            preferences.removePersistentDomain(forName: suite)
            MusicTools.discard(folder)
        }
        let file = folder.appendingPathComponent("Playlists.json")
        let player = MusicLibrary(playlistFile: file, preferences: preferences, managesSystemMedia: false)
        try check(player.playerDisplay == MusicPlayerDisplay(), "L’artiste et les durées sont masqués par défaut")
        let edited = MusicPlayerDisplay(showsArtist: true, showsTimes: true)
        player.setPlayerDisplay(edited)
        try check(player.playerDisplay == edited, "La barre obtient les deux options immédiatement")
        let reopened = MusicLibrary(playlistFile: file, preferences: preferences, managesSystemMedia: false)
        try check(reopened.playerDisplay == edited, "Les préférences du lecteur survivent à la relance")
    }

    private static func testOutputLoss() throws {
        let speakers = MusicAudioOutput(device: 1, transport: kAudioDeviceTransportTypeBuiltIn)
        let bluetooth = MusicAudioOutput(device: 2, transport: kAudioDeviceTransportTypeBluetooth)
        let bluetoothLE = MusicAudioOutput(device: 3, transport: kAudioDeviceTransportTypeBluetoothLE)
        try check(!speakers.requiresPause(afterSwitchTo: bluetooth), "Continuer lors du passage des haut-parleurs au Bluetooth")
        try check(bluetooth.requiresPause(afterSwitchTo: speakers), "Mettre en pause avant de poursuivre sur les haut-parleurs")
        try check(bluetoothLE.requiresPause(afterSwitchTo: nil), "Mettre en pause si la sortie Bluetooth LE n’est plus disponible")
        try check(bluetooth.requiresPause(afterSwitchTo: bluetoothLE), "Mettre en pause si un autre périphérique Bluetooth devient la sortie")
        try check(!bluetooth.requiresPause(afterSwitchTo: bluetooth), "Ignorer les notifications répétées pour la même sortie")
    }

    private static func testRecentAudio() throws {
        let manager = FileManager.default
        let work = try MusicTools.privateFolder()
        defer { MusicTools.discard(work) }
        let cache = MusicRecentAudio(directory: work.appendingPathComponent("recent"))
        let audio = work.appendingPathComponent("audio")
        try Data([0, 0, 0, 8, 102, 116, 121, 112]).write(to: audio)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: audio.path)
        let ids = (1...7).map { "synthetic\($0)Z" }
        try check(!cache.restore(ids[0], to: work.appendingPathComponent("miss")), "Un échec de cache doit rester sans effet")
        for (index, id) in ids.enumerated() {
            let source = work.appendingPathComponent("audio-\(index)")
            try manager.copyItem(at: audio, to: source)
            try manager.setAttributes([.modificationDate: Date(timeIntervalSinceNow: Double(index - 8))],
                                      ofItemAtPath: source.path)
            cache.retain(source, for: id)
        }
        let cached = try manager.contentsOfDirectory(atPath: cache.directory.path)
        try check(Set(cached) == Set(ids.dropFirst()), "Ne conserver que les six copies récentes")
        let restored = work.appendingPathComponent("restored")
        let recent = cache.directory.appendingPathComponent(ids[2])
        try check(cache.restore(ids[2], to: restored), "Réutiliser une piste après plusieurs changements de titre")
        let inode = try manager.attributesOfItem(atPath: restored.path)[.systemFileNumber] as? NSNumber
        let cachedInode = try manager.attributesOfItem(atPath: recent.path)[.systemFileNumber] as? NSNumber
        try check(inode != nil && inode == cachedInode, "Réutiliser le fichier sans copie")
        try manager.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -90_000)],
                                  ofItemAtPath: recent.path)
        let fresh = work.appendingPathComponent("fresh")
        try check(cache.restore(ids[3], to: fresh) && manager.fileExists(atPath: recent.path),
                  "Un accès direct valide n’inspecte pas les autres copies")
        try check(!cache.restore(ids[2], to: work.appendingPathComponent("expired"))
            && !manager.fileExists(atPath: recent.path), "Expirer le cache après un jour")
        try check(manager.fileExists(atPath: restored.path), "Préserver le fichier de travail déjà lié")

        let invalid = cache.directory.appendingPathComponent(ids[0])
        try manager.createSymbolicLink(at: invalid, withDestinationURL: audio)
        try check(!cache.restore(ids[0], to: work.appendingPathComponent("symbolic"))
            && manager.fileExists(atPath: audio.path), "Écarter un lien symbolique sans toucher à sa cible")

        let large = work.appendingPathComponent("large")
        try manager.copyItem(at: audio, to: large)
        let handle = try FileHandle(forWritingTo: large)
        try handle.truncate(atOffset: UInt64(MusicRecentAudio.cacheByteLimit))
        try handle.close()
        cache.retain(large, for: ids[0])
        let remaining = try manager.contentsOfDirectory(atPath: cache.directory.path)
        try check(remaining == [ids[0]], "Borner le cache à 32 Mio au total")

        let oversized = work.appendingPathComponent("oversized")
        try manager.copyItem(at: audio, to: oversized)
        let oversizedHandle = try FileHandle(forWritingTo: oversized)
        try oversizedHandle.truncate(atOffset: UInt64(MusicRecentAudio.maxBytes))
        try oversizedHandle.close()
        cache.retain(oversized, for: ids[1])
        let legacy = cache.directory.appendingPathComponent(ids[1])
        try check(!manager.fileExists(atPath: legacy.path), "Ne pas ajouter au cache un titre plus lourd que son budget")
        try manager.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -10)],
                                  ofItemAtPath: oversized.path)
        try manager.linkItem(at: oversized, to: legacy)
        cache.prune()
        let pruned = try manager.contentsOfDirectory(atPath: cache.directory.path)
        try check(pruned == [ids[0]] && manager.fileExists(atPath: oversized.path),
                  "Ramener un cache préexistant à 32 Mio en conservant la source de lecture")
    }

    private static func testQueue(_ tracks: [MusicTrack]) throws {
        let a = tracks[0], b = tracks[1], c = tracks[2], d = tracks[3], e = tracks[4]
        var queue = MusicPlaybackQueue()
        queue.replace(with: [a, b, c, d], startAt: 1, shuffled: false)
        queue.setShuffled(true)
        try check(queue.current == b && Set((0..<queue.upcomingCount).compactMap(queue.upcomingTrack(at:))) == Set([c, d]), "Conserver le titre pendant le mélange")
        queue.setShuffled(false)
        try check(queue.current == b && (0..<queue.upcomingCount).compactMap(queue.upcomingTrack(at:)) == [c, d], "Restaurer l’ordre des titres à venir")
        queue.enqueue(e, first: true)
        queue.enqueue(a, first: false)
        try check((0..<queue.upcomingCount).compactMap(queue.upcomingTrack(at:)) == [e, c, d, a], "Ajouter en tête et en fin de file")
        queue.move(from: [0, 1], to: 4, shuffled: false)
        try check((0..<queue.upcomingCount).compactMap(queue.upcomingTrack(at:)) == [d, a, e, c], "Déplacer plusieurs lignes en conservant leur ordre")
        queue.setShuffled(true)
        queue.setShuffled(false)
        try check((0..<queue.upcomingCount).compactMap(queue.upcomingTrack(at:)) == [d, a, e, c], "Conserver le nouvel ordre manuel")
        queue.remove(at: [1, 2])
        try check((0..<queue.upcomingCount).compactMap(queue.upcomingTrack(at:)) == [d, c], "Retirer uniquement les titres sélectionnés")
        let invalid = queue.chooseUpcoming(at: -1)
        let chosen = queue.chooseUpcoming(at: 1)
        try check(!invalid && chosen && queue.current == c && (0..<queue.upcomingCount).compactMap(queue.upcomingTrack(at:)) == [d], "Lire la sélection sans perdre les titres sautés")
        queue.goBack()
        try check(queue.current == b, "Revenir au titre précédent")
        queue.clearUpcoming()
        try check(queue.current == b && (0..<queue.upcomingCount).compactMap(queue.upcomingTrack(at:)).isEmpty && !queue.hasNext(wrapping: false), "Vider les titres à venir sans arrêter le titre courant")
        queue.advance(wrapping: true)
        try check(queue.current == a, "Répéter la file depuis le début")

        queue = MusicPlaybackQueue()
        queue.enqueue(e, first: false)
        try check(queue.current == nil && queue.hasNext(wrapping: false), "Autoriser l’ajout avant de démarrer la lecture")
        queue.advance(wrapping: false)
        try check(queue.current == e && !queue.hasNext(wrapping: true), "Répéter un titre sur son lecteur existant")
    }

    @MainActor
    private static func testLocalPlayback(_ tracks: [MusicTrack]) async throws {
        let token = UUID().uuidString
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("DashDocsPlaybackTest-" + token)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let suite = "fr.rafael.Dashdocs.PlaybackTests." + token
        guard let preferences = UserDefaults(suiteName: suite) else { throw Failure(description: "Préférences de test") }
        defer {
            preferences.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let playlistFile = root.appendingPathComponent("Playlists.json")
        try makeAudio(in: root, tracks: Array(tracks.prefix(2)))

        let music = MusicLibrary(playlistFile: playlistFile, preferences: preferences)
        defer { music.shutdown() }
        music.setVolume(0)
        music.play(tracks[0])
        try check(music.playback == .playing(tracks[0]), "Lecture immédiate de la copie locale, sans extraction réseau")
        let controls = MPRemoteCommandCenter.shared()
        let nowPlaying = MPNowPlayingInfoCenter.default()
        try check(controls.playCommand.isEnabled && controls.togglePlayPauseCommand.isEnabled
            && controls.previousTrackCommand.isEnabled && !controls.nextTrackCommand.isEnabled,
            "Activer la reprise et protéger la fin de file")
        music.pauseForLostAudioOutput()
        music.pauseForLostAudioOutput()
        try check(music.playback == .paused(tracks[0]), "Perte de la sortie audio : pause native sans reprise")
        music.handleMediaAction(.play)
        try check(music.playback == .paused(tracks[0]), "Préserver la pause de sécurité après changement de sortie")
        music.seek(to: 4)
        try check(abs(music.position().elapsed - 4) < 0.1 && music.position().canSeek, "Déplacement précis en pause")
        music.previous()
        try check(music.position().elapsed < 0.1, "Revenir au début du titre courant")
        music.togglePause()
        try await Task.sleep(nanoseconds: 200_000_000)
        try check(music.playback == .playing(tracks[0]) && music.position().elapsed > 0.035, "Reprise et progression native")
        let generation = music.automaticPauseGeneration
        music.handleMediaAction(.pause)
        music.pauseFromSystem()
        try check(music.playback == .paused(tracks[0]) && music.automaticPauseGeneration == generation + 1,
                  "La pause système est transmise au lecteur actif sans le relancer")
        try check(nowPlaying.playbackState == .paused && nowPlaying.nowPlayingInfo != nil,
                  "Conserver le lecteur système pendant la pause")
        music.handleMediaAction(.play)
        try check(music.playback == .playing(tracks[0]) && nowPlaying.playbackState == .playing,
                  "Reprendre le lecteur depuis la commande système")
        music.handleMediaAction(.toggle)
        try check(music.playback == .paused(tracks[0]), "Basculer en pause depuis la commande système")
        music.handleMediaAction(.toggle)
        music.playNext(tracks[1])
        try check(controls.nextTrackCommand.isEnabled, "Activer la commande suivante dès l’ajout d’un titre")
        music.handleMediaAction(.next)
        try check(music.playback == .playing(tracks[1]) && music.canGoBack, "Lire la suite locale et conserver l’historique")
        music.seek(to: 4)
        music.handleMediaAction(.previous)
        try check(music.playback == .playing(tracks[0]), "L’appui triple revient au titre précédent même après trois secondes")
        music.seek(to: .infinity)
        try check(music.position().elapsed < 1, "Ignorer une position non finie")
        music.stop()
        try check(nowPlaying.playbackState == .stopped && nowPlaying.nowPlayingInfo == nil
            && !controls.playCommand.isEnabled, "Libérer les commandes système à l’arrêt")
        try check(music.playback == .idle && (0..<music.upcomingCount).compactMap(music.upcomingTrack(at:)).isEmpty && !music.canAdvance
            && !music.position().canSeek, "Nettoyer l’état de lecture et la file après arrêt")
        try check(music.offline.downloadedCount(in: Array(tracks.prefix(2))) == 2, "Préserver la copie locale après lecture")
        try check(music.collection.history.map(\.id) == [tracks[0].id, tracks[1].id], "Tracer chaque titre lu une fois dans l’historique")

        music.setVolume(0.4)
        music.toggleMute()
        music.toggleShuffle()
        let reopened = MusicLibrary(playlistFile: playlistFile, preferences: preferences)
        try check(reopened.volume == 0.4 && reopened.isMuted && reopened.shuffleEnabled, "Persister le volume, le silence et le mélange")
        reopened.setVolume(4)
        try check(reopened.volume == 1 && !reopened.isMuted, "Borner le volume et réactiver le son")
        try testCollection(in: root, track: tracks[0])
        try await testExternalPlayback(in: root, music: music, preferences: preferences)
    }

    @MainActor
    private static func testAutoplay(_ tracks: [MusicTrack]) async throws {
        let root = try MusicTools.privateFolder()
        let suite = "fr.rafael.MaxMusic.AutoplayTests." + UUID().uuidString
        guard let preferences = UserDefaults(suiteName: suite) else { throw Failure(description: "Préférences de test") }
        defer {
            preferences.removePersistentDomain(forName: suite)
            MusicTools.discard(root)
        }

        let playlistFile = root.appendingPathComponent("Playlists.json")
        let music = MusicLibrary(playlistFile: playlistFile, preferences: preferences, managesSystemMedia: false)
        defer { music.shutdown() }
        let (first, queued, local, online) = (tracks[0], tracks[1], tracks[2], tracks[3])
        try makeAudio(in: root, tracks: [first, queued, local])
        guard let playlist = music.createPlaylist(named: "Lecture automatique") else { throw Failure(description: "Playlist de test") }
        for track in [online, local, first, queued] { music.add(track, to: playlist) }
        music.setVolume(0)
        try check(!music.autoplayEnabled && !music.canAutoplay, "Lecture automatique désactivée par défaut, indisponible au repos")

        music.play(first)
        try check(music.canAutoplay, "Un titre hors ligne est disponible dans la bibliothèque")
        try await playThroughEnd(music, expecting: .idle)

        music.setAutoplayEnabled(true)
        let reopened = MusicLibrary(playlistFile: playlistFile, preferences: preferences, managesSystemMedia: false)
        try check(reopened.autoplayEnabled, "Persister l’activation de la lecture automatique")
        music.playCollection([first, queued])
        try await playThroughEnd(music, expecting: .playing(queued))
        try await playThroughEnd(music, expecting: .playing(local))
        try await playThroughEnd(music, expecting: .idle)
        try check(music.error == nil && !music.collection.history.contains(where: { $0.track == online }),
                  "La continuation s’arrête après les titres disponibles, sans téléchargement ni cycle")

        music.playCollection([first, queued])
        music.clearQueue()
        try await playThroughEnd(music, expecting: .idle)
        music.playCollection([first, queued])
        music.removeFromQueue(at: IndexSet(integer: 0))
        try await playThroughEnd(music, expecting: .idle)

        music.play(first)
        music.setRepeatMode(.track)
        guard let duration = music.position().duration else { throw Failure(description: "Durée de test") }
        music.seek(to: duration - 0.02)
        try await Task.sleep(for: .milliseconds(300))
        try check(music.playback == .playing(first) && music.position().elapsed < 2,
                  "La répétition d’un titre prime sur la lecture automatique")
        music.stop()
        try await Task.sleep(for: .milliseconds(100))
        try check(music.playback == .idle, "Un arrêt manuel ne relance jamais la lecture")
        print("Lecture automatique locale : activation, ordre explicite, épuisement, vidage, répétition et arrêt manuel vérifiés.")
    }

    @MainActor
    private static func playThroughEnd(_ music: MusicLibrary, expecting expected: MusicPlayback) async throws {
        guard let duration = music.position().duration else { throw Failure(description: "Durée de test") }
        music.seek(to: duration - 0.02)
        for _ in 0..<40 where music.playback != expected { try await Task.sleep(for: .milliseconds(50)) }
        try check(music.playback == expected, "Après fin naturelle, état attendu \(expected), état obtenu \(music.playback)")
    }

    @MainActor
    private static func testCollection(in root: URL, track: MusicTrack) throws {
        let file = root.appendingPathComponent("CollectionTest.json")
        let collection = MusicCollection(file: file)
        let pin = UUID()
        collection.togglePin(pin)
        collection.toggleFavorite(track)
        for index in 0..<102 {
            let id = "history" + String(format: "%04d", index)
            collection.recordPlayed(.init(id: id, title: "Écoute \(index)", artist: nil, duration: nil))
        }
        let reopened = MusicCollection(file: file)
        try check(reopened.history.count == 100 && reopened.history.first?.track.title == "Écoute 101",
                  "Enregistrer les cent derniers titres")
        try check(reopened.isPinned(pin) && reopened.isFavorite(track.id), "Retrouver favoris et playlists épinglées")
        reopened.clearHistory()
        reopened.toggleFavorite(track)
        reopened.removePin(pin)
        let empty = MusicCollection(file: file)
        try check(empty.history.isEmpty && empty.favorites.isEmpty && empty.pinnedPlaylistIDs.isEmpty,
                  "Persister la suppression de l’historique, des favoris et des épingles")
    }

    @MainActor
    private static func testExternalPlayback(in root: URL, music: MusicLibrary,
                                             preferences: UserDefaults) async throws {
        let ffmpeg = "/opt/homebrew/bin/ffmpeg"
        guard FileManager.default.isExecutableFile(atPath: ffmpeg),
              FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/mpv") else { return }
        let track = MusicTrack(id: "synthetic3Z", title: "Test mpv", artist: nil, duration: nil)
        let ogg = root.appendingPathComponent("silence.ogg")
        let encoder = Process()
        encoder.executableURL = URL(fileURLWithPath: ffmpeg)
        encoder.arguments = ["-hide_banner", "-loglevel", "error", "-i", root.appendingPathComponent("silence.caf").path,
                             "-c:a", "libopus", ogg.path]
        try encoder.run()
        encoder.waitUntilExit()
        try check(encoder.terminationStatus == 0, "Encoder le scénario mpv")
        try storeMedia(Data(contentsOf: ogg), for: track, in: root)
        try await testAutomaticPauseFailure(root: root, track: track, preferences: preferences)
        music.setVolume(0)
        music.play(track)
        for _ in 0..<30 where !music.position().canSeek { try await Task.sleep(nanoseconds: 50_000_000) }
        try check(music.position().canSeek && music.collection.history.first?.id == track.id,
                  "Récupérer la durée et confirmer le titre ouvert dans mpv")
        music.pauseForLostAudioOutput()
        for _ in 0..<30 where music.playback != .paused(track) { try await Task.sleep(nanoseconds: 50_000_000) }
        music.pauseForLostAudioOutput()
        try check(music.playback == .paused(track), "Perte de la sortie audio : pause mpv sans reprise")
        music.togglePause()
        for _ in 0..<30 where music.playback != .playing(track) { try await Task.sleep(for: .milliseconds(50)) }
        music.handleMediaAction(.pause)
        for _ in 0..<30 where music.playback != .paused(track) { try await Task.sleep(for: .milliseconds(50)) }
        music.handleMediaAction(.play)
        for _ in 0..<30 where music.playback != .playing(track) { try await Task.sleep(for: .milliseconds(50)) }
        try check(music.playback == .playing(track), "Reprendre mpv depuis la commande système")
        music.handleMediaAction(.pause)
        for _ in 0..<30 where music.playback != .paused(track) { try await Task.sleep(for: .milliseconds(50)) }
        try check(music.playback == .paused(track), "Pauser mpv depuis la commande système")
        music.seek(to: 3)
        for _ in 0..<30 where abs(music.position().elapsed - 3) >= 0.1 { try await Task.sleep(nanoseconds: 50_000_000) }
        try check(abs(music.position().elapsed - 3) < 0.1, "Confirmer la position dans mpv")
        music.setVolume(0.25)
        music.toggleMute()
        try await Task.sleep(nanoseconds: 200_000_000)
        try check(music.error == nil, "Confirmer les commandes de volume dans mpv")
        music.stop()
        try check(music.playback == .idle && music.offline.file(for: track.id) != nil,
                  "Arrêter mpv en conservant le fichier hors ligne")
        print("Fallback mpv vérifié sur un fichier Opus local (durée, déplacement, volume, pause, arrêt).")
    }

    @MainActor
    private static func testAutomaticPauseFailure(root: URL, track: MusicTrack, preferences: UserDefaults) async throws {
        let player = MusicLibrary(playlistFile: root.appendingPathComponent("PauseFailure.json"),
                                  preferences: preferences, sendPause: { _, _ in false })
        defer { player.shutdown() }
        player.setVolume(0)
        player.play(track)
        try check(player.playback == .playing(track), "Charger la piste de test mpv")
        player.pauseForLostAudioOutput()
        for _ in 0..<30 where player.playback != .idle { try await Task.sleep(for: .milliseconds(50)) }
        try check(player.playback == .idle && player.error != nil && player.automaticPauseGeneration == 1
            && player.offline.file(for: track.id) != nil,
            "Arrêter mpv si la commande de pause échoue, en préservant le fichier")
    }

    private static func makeAudio(in root: URL, tracks: [MusicTrack]) throws {
        let raw = root.appendingPathComponent("silence.caf")
        let encoded = root.appendingPathComponent("silence.m4a")
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1),
              let samples = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 96_000),
              let channel = samples.floatChannelData?[0] else { throw Failure(description: "Média synthétique") }
        samples.frameLength = 96_000
        channel.initialize(repeating: 0, count: Int(samples.frameLength))
        do {
            let audio = try AVAudioFile(forWriting: raw, settings: format.settings)
            try audio.write(from: samples)
        }
        let converter = Process()
        converter.executableURL = URL(fileURLWithPath: "/usr/bin/afconvert")
        converter.arguments = ["-f", "m4af", "-d", "aac", raw.path, encoded.path]
        try converter.run()
        converter.waitUntilExit()
        try check(converter.terminationStatus == 0, "Encoder le média synthétique")
        let bytes = try Data(contentsOf: encoded)
        for track in tracks { try storeMedia(bytes, for: track, in: root) }
    }

    private static func storeMedia(_ bytes: Data, for track: MusicTrack, in root: URL) throws {
        let destination = root.appendingPathComponent("Hors ligne", isDirectory: true)
            .appendingPathComponent(track.id, isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try bytes.write(to: destination.appendingPathComponent("\(bytes.count).audio"))
    }

    private static func check(_ condition: Bool, _ message: String) throws {
        guard condition else { throw Failure(description: message) }
    }
}
