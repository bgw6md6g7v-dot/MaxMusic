import AVFAudio
import Darwin
import Foundation
import Network

@MainActor
private final class FixturePlayer {
    let source: URL
    let player: AVAudioPlayer
    private(set) var scheduledHostTime: Double = 0

    init(_ url: URL) throws {
        source = url
        player = try AVAudioPlayer(contentsOf: url)
        player.volume = 0
        guard player.prepareToPlay() else { throw SharingFailure("Préparer l’audio synthétique") }
    }

    var playback: MusicSharingPlayback { playback(preserveExisting: false) }

    func playback(preserveExisting: Bool) -> MusicSharingPlayback {
        MusicSharingPlayback(file: source,
                             prepare: { (preserveExisting && self.player.isPlaying) || self.pause(nil) },
                             play: { self.play($0, $1) }, pause: { self.pause($0) },
                             position: { self.player.currentTime }, resumeExisting: { self.player.isPlaying })
    }

    func play(_ position: Double, _ delay: Double) -> Bool {
        player.pause()
        player.currentTime = position
        scheduledHostTime = ProcessInfo.processInfo.systemUptime + delay
        return player.play(atTime: player.deviceCurrentTime + delay)
    }

    private func pause(_ position: Double?) -> Bool {
        player.pause()
        if let position { player.currentTime = position }
        return true
    }
}

/// Use the Bluetooth preparation path and reproduce forwarding latency
/// without depending on the machine’s radios.
@MainActor
private final class DelayedLoopbackTunnel: MusicSharingTunnel {
    weak var peer: DelayedLoopbackTunnel?
    private var publications = Set<UInt16>()
    private(set) var stopped = false

    func publish(localPort: UInt16) { publications.insert(localPort) }
    func withdraw(localPort: UInt16) { publications.remove(localPort) }

    func forward(remotePort: UInt16) async throws -> UInt16 {
        guard peer?.publications.contains(remotePort) == true else { throw SharingFailure("Port non publié") }
        try await Task.sleep(for: .milliseconds(260))
        guard !stopped else { throw SharingFailure("Tunnel fermé") }
        return remotePort
    }

    func stop() { stopped = true }
}

private struct SharingFailure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

@main
struct SharingTests {
    @MainActor static func main() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: temp) }
        let source = temp.appendingPathComponent("audio.caf")
        let mismatch = temp.appendingPathComponent("different.caf")
        let slowLinkSource = temp.appendingPathComponent("slow-link.caf")
        try audio(source, sample: 0)
        try audio(mismatch, sample: 0.001)
        try audio(slowLinkSource, sample: 0.04, seconds: 26)
        try require(MusicSharingInvite("DD1:8.8.8.8:8080:bad") == nil, "Rejeter les adresses hors réseau local")
        let secret = Data(repeating: 1, count: 32)
        let local = MusicSharingInvite(host: .ipv6(IPv6Address("fe80::42")!), port: 43210,
                                       key: secret, streamsAudio: true)
        let publicAddress = MusicSharingInvite(host: .ipv6(IPv6Address("2001:4860:4860::8888")!),
                                               port: 43210, key: secret, streamsAudio: true)
        try require(MusicSharingInvite(local.text)?.host == local.host &&
                    MusicSharingInvite(local.text)?.streamsAudio == true, "Conserver une adresse IPv6 locale dans l’invitation")
        try require(MusicSharingInvite(publicAddress.text) == nil, "Refuser une adresse IPv6 publique")
        let clock = MusicSharingClock(sent: 100, receivedByPeer: 121.005, returnedByPeer: 121.007, received: 100.012)
        try require(abs((clock?.offset ?? 0) - 21) < 0.002, "Convertir deux horloges monotones décalées")
        try require(MusicSharingClock(sent: 10, receivedByPeer: 50, returnedByPeer: 50, received: 11) == nil,
                    "Refuser un aller-retour trop long")
        try await rejectsWrongFile(source: source, mismatch: mismatch)
        try await rejectsWrongKey(source: source)
        try await adjustsDrift(source: source)
        try await joinsExistingPlayback(source: source)
        try await parksAndResumesWithoutLeaving(source: source, replacement: mismatch)
        try await joinsAfterDelayedTunnelPreparation(source: slowLinkSource)
        try await switchesBothDirections(source: source, mismatch: mismatch)
        var samplePositions: [Double] = []
        var clockSkews: [Double] = []
        var memPairs: [(UInt64, UInt64)] = []
        for iteration in 0..<5 {
            var baseline: UInt64 = 0
            var shared: UInt64 = 0
            if iteration % 2 == 0 { baseline = try await soloPair(source: source) }
            let stats = try await run(source: source)
            shared = stats.footprint
            if iteration % 2 != 0 { baseline = try await soloPair(source: source) }
            memPairs.append((baseline, shared))
            samplePositions.append(stats.positionDelta)
            clockSkews.append(stats.scheduledDelta)
        }
        let median: ([Double]) -> Double = { $0.sorted()[$0.count / 2] }
        let difference = memPairs.map { Double(Int64($0.1) - Int64($0.0)) / 1_048_576 }
        let before = memPairs.map { Double($0.0) / 1_048_576 }
        let after = memPairs.map { Double($0.1) / 1_048_576 }
        print("Paires RAM Mio avant/pendant : \(zip(before, after).map { String(format: "%.3f / %.3f", $0, $1) }.joined(separator: ", "))")
        print(String(format: "Empreinte physique médiane %.3f → %.3f Mio, écart apparié médian %+.3f Mio.",
                     median(before), median(after), median(difference)))
        print(String(format: "Décalage des échéances médian %.3f ms, maximum %.3f ms. Écart de position AVAudioPlayer médian %.3f ms, maximum %.3f ms.",
                     median(clockSkews), clockSkews.max() ?? 0, median(samplePositions), samplePositions.max() ?? 0))
        print("Démarrage, saut, pause, arrêt, correction de dérive, mauvais fichier, mauvaise clé et limites horloge vérifiés sur deux lecteurs natifs en boucle locale.")
    }

    @MainActor
    private static func joinsExistingPlayback(source: URL) async throws {
        let first = try FixturePlayer(source)
        let host = MusicSharingSession(playback: first.playback(preserveExisting: true), streamTitle: "Piste synthétique", allowLoopback: true)
        var joiningCalls = 0
        let guest = MusicSharingSession(playback: nil, willJoin: { joiningCalls += 1 }, allowLoopback: true)
        defer { guest.leave(); host.leave() }

        try require(first.play(1, 0), "Lancer l’hôte avant l’invitation")
        let originalSchedule = first.scheduledHostTime
        host.host()
        try await until("Invitation diffusée DD2") { host.invitation?.hasPrefix("DD2:") == true }
        guard let invitation = host.invitation else { throw SharingFailure("Invitation DD2 absente") }
        guest.join(invitation)
        let deadline = ProcessInfo.processInfo.systemUptime + 20
        while !guest.playing && guest.failure == nil && host.failure == nil && ProcessInfo.processInfo.systemUptime < deadline {
            try require(first.player.isPlaying && first.scheduledHostTime == originalSchedule, "L’hôte poursuit sa lecture")
            try await Task.sleep(for: .milliseconds(20))
        }
        try require(guest.playing && host.playing,
                    "Un invité sans fichier reçoit la lecture : \(host.failure ?? "—"), \(guest.failure ?? "—")")
        try require(joiningCalls == 1 && guest.streamTitle == "Piste synthétique", "Titre transmis et préparation unique")
        let start = guest.position
        try await until("La position de l’invité progresse sur le flux") { guest.position > start + 0.15 }
        try require(abs(first.player.currentTime - guest.position) < 0.30,
                    "L’invité rejoint la lecture en cours : \(first.player.currentTime), \(guest.position)")
        guest.leave()
        try await until("Le départ de l’invité ferme la session") { host.phase == .idle }
        try require(host.closedByPeer, "Identifier un départ explicite et éviter la reconnexion")
        try require(first.player.isPlaying && first.scheduledHostTime == originalSchedule, "L’hôte continue seul")
        print("Flux DD2 : un invité sans fichier rejoint la position courante et laisse l’hôte jouer.")
    }

    @MainActor
    private static func parksAndResumesWithoutLeaving(source: URL, replacement: URL) async throws {
        let first = try FixturePlayer(source)
        let next = try FixturePlayer(replacement)
        let host = MusicSharingSession(playback: first.playback(preserveExisting: true),
                                       streamTitle: "Piste de test", allowLoopback: true)
        var simulateHeadphoneRemoval: (() -> Void)?
        let guest = MusicSharingSession(playback: nil, observeGuestOutput: { lostOutput in
            simulateHeadphoneRemoval = lostOutput
            return { simulateHeadphoneRemoval = nil }
        }, allowLoopback: true)
        defer { guest.leave(); host.leave() }

        try require(first.play(0.5, 0), "Lancer la piste avant le partage")
        host.host()
        try await until("Invitation pour les commandes partagées") { host.invitation != nil }
        guest.join(host.invitation!)
        try await until("Les deux lecteurs démarrent") { host.playing && guest.playing }

        try require(host.requestPlayback(false), "Traiter la pause de la source")
        try await until("La pause de la source s’applique sans fermer la session") {
            host.phase == .ready && guest.phase == .ready && !host.playing && !guest.playing
        }
        let parked = host.position
        try require(!first.player.isPlaying && parked > 0.5, "Conserver la position de reprise")
        try require(guest.requestPlayback(true), "L’invité peut reprendre après la pause de la source")
        try await until("La reprise initiée par l’invité relance les deux lecteurs") { host.playing && guest.playing }
        try require(abs(host.position - parked) < 0.15 && abs(guest.position - parked) < 0.30,
                    "Reprendre à la position partagée")

        try require(guest.requestPlayback(false), "Traiter la pause de l’invité")
        try await until("La pause de l’invité s’applique sans fermer la session") {
            host.phase == .ready && guest.phase == .ready && !host.playing && !guest.playing
        }
        try require(host.requestPlayback(true), "La source peut reprendre après la pause de l’invité")
        try await until("La reprise depuis la source relance les deux lecteurs") { host.playing && guest.playing }

        try require(simulateHeadphoneRemoval != nil, "Observer le retrait des écouteurs de l’invité")
        simulateHeadphoneRemoval?()
        try await until("Le retrait des écouteurs arrête le son sur les deux appareils") {
            host.phase == .ready && guest.phase == .ready && !host.playing && !guest.playing
        }
        try require(host.requestPlayback(true) && guest.requestPlayback(true, allowSafetyRelease: false),
                    "Ignorer les commandes qui ne peuvent lever la protection")
        try await Task.sleep(for: .milliseconds(150))
        try require(!host.pending && !guest.pending && !first.player.isPlaying,
                    "L’autre appareil et les commandes système ne réactivent pas les haut-parleurs")
        try require(guest.requestPlayback(true), "Autoriser la reprise explicite sur l’appareil concerné")
        try await until("Les deux lecteurs reprennent après la confirmation locale") { host.playing && guest.playing }

        first.player.pause()
        host.trackEnded()
        try await until("La fin du titre laisse SoundShare disponible") {
            host.phase == .ready && guest.phase == .ready && host.atEnd && guest.atEnd
        }
        try require(!host.playing && !guest.playing && host.invitation == nil && guest.invitation == nil,
                    "Fin du titre sans lecture ni nouvelle invitation")
        try require(host.replaceTrack(next.playback, title: "Piste suivante"), "Changer de piste après la fin")
        try await until("Le titre suivant démarre dans la même session") {
            host.playing && guest.playing && !host.atEnd && !guest.atEnd && guest.streamTitle == "Piste suivante"
        }
        print("SoundShare : pauses dans les deux sens, protection audio, reprise et fin de piste validées.")
    }

    @MainActor
    private static func joinsAfterDelayedTunnelPreparation(source: URL) async throws {
        let first = try FixturePlayer(source)
        let host = MusicSharingSession(playback: nil, allowLoopback: true, loopbackControlDelay: .milliseconds(320))
        let guest = MusicSharingSession(playback: nil, allowLoopback: true, loopbackControlDelay: .milliseconds(320))
        let receiverTunnel = DelayedLoopbackTunnel()
        let senderTunnel = DelayedLoopbackTunnel()
        senderTunnel.peer = receiverTunnel
        receiverTunnel.peer = senderTunnel
        defer { guest.leave(); host.leave() }

        try require(first.play(0.7, 0), "Lancer avant la préparation du tunnel")
        host.host(playback: first.playback(preserveExisting: true), title: "Test tunnel", tunnel: senderTunnel)
        try await until("Invitation sur tunnel disponible") { host.invitation != nil }
        guest.join(host.invitation!, tunnel: receiverTunnel)
        try await until("Le flux préparé pour Bluetooth démarre : \(host.failure ?? "—"), \(guest.failure ?? "—")",
                        seconds: 12) {
            host.playing && guest.playing && guest.playbackConfirmed
        }
        try require((host.roundTripMilliseconds ?? 0) > 500, "Accepter le temps aller-retour du lien Bluetooth de test")
        let start = guest.position
        try await until("Le flux reste audible au-delà des cinq premières secondes", seconds: 8) {
            guest.playbackConfirmed && guest.position > start + 5.2
        }
        let delta = abs(host.position - guest.position)
        try require(delta < 0.30,
                    "Rejoindre le point de lecture courant après deux relais lents : \(host.position) / \(guest.position)")
        try require(!senderTunnel.stopped && !receiverTunnel.stopped, "Garder les tunnels pendant la lecture")
        guest.leave()
        try await until("Le départ explicite arrive par le tunnel") { host.phase == .idle && host.closedByPeer }
        print(String(format: "Bluetooth simulé avec 260 ms par ouverture et contrôle à plus de 500 ms : audio continu, écart %.0f ms.",
                     delta * 1000))
    }

    @MainActor
    private static func switchesBothDirections(source: URL, mismatch: URL) async throws {
        let first = try FixturePlayer(source)
        let replacement = try FixturePlayer(mismatch)
        let next = try FixturePlayer(source)
        var hostReception = 0
        var guestReception = 0
        let host = MusicSharingSession(playback: nil, willJoin: {
            hostReception += 1
            first.player.pause()
        }, allowLoopback: true)
        let guest = MusicSharingSession(playback: nil, willJoin: {
            guestReception += 1
            replacement.player.pause()
        }, allowLoopback: true)
        defer { guest.leave(); host.leave() }

        try require(first.play(0.5, 0), "Lancer le premier titre")
        host.host(playback: first.playback(preserveExisting: true), title: "Premier titre")
        try await until("Invitation disponible") { host.invitation != nil }
        guest.join(host.invitation!)
        try await until("Lecture initiale et remplacement négocié") {
            host.playing && guest.playing && host.canReplaceTrack && guest.canReplaceTrack
        }
        try require(guest.streamTitle == "Premier titre" && guestReception == 1, "Rejoindre d’abord l’hôte")
        try require(guest.replaceTrack(replacement.playback, title: "Titre invité"), "Choisir un titre sur l’invité")
        try await until("L’invité devient le lecteur source") {
            guard host.failure == nil, guest.failure == nil else { return true }
            return host.playing && guest.playing && guest.isHost && host.streamTitle == "Titre invité"
        }
        try require(host.playing && guest.playing && replacement.player.isPlaying && !first.player.isPlaying,
                    "Les deux lecteurs prennent le titre sélectionné par l’invité : \(host.failure ?? "—"), \(guest.failure ?? "—")")
        try require(hostReception == 1 && guestReception == 1 && !host.isHost && guest.isHost,
                    "Ultérieurement l’invité devient la source sans s’interrompre lui-même")
        try await until("La nouvelle lecture progresse des deux côtés") {
            host.position > 0.15 && guest.position > 0.15
        }
        try require(abs(host.position - guest.position) < 0.30, "Synchroniser la position sur le nouveau titre")
        try require(host.replaceTrack(next.playback, title: "Titre hôte"), "Reprendre la main sur le premier appareil")
        try await until("Le premier appareil reprend le flux") {
            guard host.failure == nil, guest.failure == nil else { return true }
            return host.playing && guest.playing && host.isHost && guest.streamTitle == "Titre hôte"
        }
        try require(host.playing && guest.playing && next.player.isPlaying && !replacement.player.isPlaying,
                    "Les deux lecteurs prennent le titre sélectionné par le premier hôte : \(host.failure ?? "—"), \(guest.failure ?? "—")")
        try require(hostReception == 1 && guestReception == 2 && host.isHost && !guest.isHost,
                    "Les deux rôles peuvent changer dans les deux sens")
        try require(host.invitation == nil && guest.invitation == nil, "Conserver la session sans réinvitation")

        let preferred = try FixturePlayer(mismatch)
        let competing = try FixturePlayer(source)
        next.player.pause()
        try require(guest.replaceTrack(competing.playback, title: "Demande simultanée de l’invité"),
                    "Accepter la demande concurrente de l’invité")
        try require(host.replaceTrack(preferred.playback, title: "Choix simultané de l’hôte"),
                    "L’hôte arbitre un choix concurrent")
        try await until("Arbitrer des changements de titre concurrents") {
            guard host.failure == nil, guest.failure == nil else { return true }
            return host.playing && guest.playing && guest.streamTitle == "Choix simultané de l’hôte"
        }
        try require(host.playing && guest.playing && preferred.player.isPlaying && !competing.player.isPlaying &&
                    host.isHost && !guest.isHost && !guest.hasPendingTrackSelection,
                    "Un seul titre est joué et la demande écartée ne reste pas en attente")
        print("SoundShare : changements dans les deux sens et choix concurrents vérifiés sans réinvitation.")
    }

    @MainActor
    private static func run(source: URL) async throws -> (footprint: UInt64, scheduledDelta: Double, positionDelta: Double) {
        let first = try FixturePlayer(source)
        let second = try FixturePlayer(source)
        let host = MusicSharingSession(playback: first.playback, allowLoopback: true)
        let guest = MusicSharingSession(playback: second.playback, allowLoopback: true)
        defer { guest.leave(); host.leave() }
        host.host()
        try await until("Invitation disponible") { host.invitation != nil }
        guard let invite = host.invitation else { throw SharingFailure("Créer une invitation") }
        guest.join(invite)
        try await until("Préparer les deux lecteurs \(host.phase), \(guest.phase)") { host.phase == .ready && guest.phase == .ready }
        host.propose(playing: true, position: 0)
        try await until("Démarrer les deux lecteurs") { host.playing && guest.playing }
        try await Task.sleep(for: .milliseconds(300))
        try require(first.player.isPlaying && second.player.isPlaying, "Lecture audio réellement active")
        let footprint = try currentFootprint()
        let positionDelta = abs(first.player.currentTime - second.player.currentTime) * 1000
        let scheduledDelta = abs(first.scheduledHostTime - second.scheduledHostTime) * 1000
        host.propose(playing: true, position: 2, seeks: true)
        try await until("Sauter au même endroit") { !host.pending && !guest.pending && first.player.currentTime >= 2 && second.player.currentTime >= 2 }
        host.propose(playing: false, position: first.player.currentTime)
        try await until("Mettre les deux lecteurs en pause") { !host.playing && !guest.playing }
        try require(!first.player.isPlaying && !second.player.isPlaying, "Pause audio réellement active")
        guest.leave()
        try await until("Fermer synchroniquement après départ") { host.phase == .idle }
        return (footprint, scheduledDelta, positionDelta)
    }

    @MainActor
    private static func soloPair(source: URL) async throws -> UInt64 {
        let first = try FixturePlayer(source)
        let second = try FixturePlayer(source)
        try require(first.play(0, 0.15) && second.play(0, 0.15), "Préparer deux lectures natives de référence")
        try await Task.sleep(for: .milliseconds(450))
        try require(first.player.isPlaying && second.player.isPlaying, "Mesurer avec les deux lecteurs actifs")
        let value = try currentFootprint()
        _ = first.playback.pause(nil)
        _ = second.playback.pause(nil)
        return value
    }

    @MainActor
    private static func adjustsDrift(source: URL) async throws {
        let first = try FixturePlayer(source)
        let second = try FixturePlayer(source)
        let host = MusicSharingSession(playback: first.playback, allowLoopback: true, monitorInterval: 0.28)
        let guest = MusicSharingSession(playback: second.playback, allowLoopback: true)
        defer { guest.leave(); host.leave() }
        host.host()
        try await until("Invitation pour le test de dérive") { host.invitation != nil }
        guest.join(host.invitation!)
        try await until("Préparer le test de dérive") { host.phase == .ready && guest.phase == .ready }
        host.propose(playing: true, position: 0)
        try await until("Démarrer le test de dérive : \(host.failure ?? "—"), \(guest.failure ?? "—")") { host.playing && guest.playing }
        second.player.currentTime += 0.45
        try require(abs(first.player.currentTime - second.player.currentTime) > 0.35, "Imposer une dérive de test")
        try await until("Corriger la dérive") {
            first.player.isPlaying && second.player.isPlaying
                && abs(first.player.currentTime - second.player.currentTime) < 0.045
        }
    }

    @MainActor
    private static func rejectsWrongFile(source: URL, mismatch: URL) async throws {
        let first = try FixturePlayer(source)
        let second = try FixturePlayer(mismatch)
        let host = MusicSharingSession(playback: first.playback, allowLoopback: true)
        let guest = MusicSharingSession(playback: second.playback, allowLoopback: true)
        defer { guest.leave(); host.leave() }
        host.host()
        try await until("Créer une invitation pour le mauvais fichier") { host.invitation != nil }
        guest.join(host.invitation!)
        try await until("Refuser le mauvais fichier") { host.failure != nil && guest.failure != nil }
        try require(!first.player.isPlaying && !second.player.isPlaying, "Ne démarrer aucun lecteur si l’empreinte diffère")
    }

    @MainActor
    private static func rejectsWrongKey(source: URL) async throws {
        let first = try FixturePlayer(source)
        let second = try FixturePlayer(source)
        let host = MusicSharingSession(playback: first.playback, allowLoopback: true)
        let guest = MusicSharingSession(playback: second.playback, allowLoopback: true)
        defer { guest.leave(); host.leave() }
        host.host()
        try await until("Créer une invitation pour une clé erronée") { host.invitation != nil }
        guard let invitation = MusicSharingInvite(host.invitation!, allowLoopback: true) else {
            throw SharingFailure("Invitation de test invalide")
        }
        let forged = MusicSharingInvite(host: invitation.host, port: invitation.port, key: Data(repeating: 0, count: 32))
        guest.join(forged.text)
        try await until("Rejeter l’authentification avec une clé différente") { host.failure != nil && guest.failure != nil }
        try require(!first.player.isPlaying && !second.player.isPlaying, "Une mauvaise clé ne déclenche aucune lecture")
    }

    @MainActor
    private static func until(_ message: @autoclosure () -> String, seconds: TimeInterval = 4,
                              _ condition: () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + seconds
        while !condition() && ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(for: .milliseconds(12))
        }
        try require(condition(), message())
    }

    private static func require(_ value: Bool, _ label: String) throws {
        if !value { throw SharingFailure(label) }
    }

    private static func currentFootprint() throws -> UInt64 {
        var usage = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
            }
        }
        guard result == 0 else { throw SharingFailure("Mesurer l’empreinte physique") }
        return usage.ri_phys_footprint
    }

    private static func audio(_ file: URL, sample: Float, seconds: UInt32 = 10) throws {
        let frameCount = 16_000 * seconds
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1),
              let data = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount),
              let channel = data.floatChannelData?[0] else { throw SharingFailure("Créer une piste synthétique") }
        data.frameLength = frameCount
        channel.initialize(repeating: sample, count: Int(frameCount))
        try AVAudioFile(forWriting: file, settings: format.settings).write(from: data)
    }
}
