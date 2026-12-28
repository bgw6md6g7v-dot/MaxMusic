import Foundation

@main
struct ProgressiveAudioTests {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    @MainActor static func main() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("MaxMusicProgressive-" + UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let (first, rest) = try fixture(in: root)
        let file = root.appendingPathComponent("partial.m4a")
        try first.dropLast().write(to: file)
        let output = try FileHandle(forWritingTo: file)
        defer { try? output.close() }
        try output.seekToEnd()
        let audio = MusicProgressiveAudio(file: file)
        defer { audio.stop() }

        audio.received(first.count - 1, volume: 0)
        try check(!audio.started && audio.elapsed == 0, "Premier fragment incomplet accepté")
        try output.write(contentsOf: first.suffix(1))
        audio.received(first.count, volume: 0)
        try await wait("Démarrage avant la fin du transfert") { audio.started && audio.elapsed > 0.1 }
        try check(audio.setPaused(true) && audio.paused, "Pause refusée")
        let pausedAt = audio.elapsed
        try output.write(contentsOf: rest)
        audio.received(first.count + rest.count, volume: 0)
        try await Task.sleep(for: .milliseconds(150))
        try check(abs(audio.elapsed - pausedAt) < 0.04, "Le transfert a interrompu la pause")
        try check(audio.setPaused(false) && !audio.paused, "Reprise refusée")

        // The first fragment lasts about one second. A restart at zero would
        // eventually pass the position check, so inspect the entire transition.
        var previous = pausedAt
        try await wait("La lecture ne dépasse pas le premier fragment") {
            let position = audio.elapsed
            try check(position >= previous - 0.08, "Retour en arrière de \(previous) à \(position)")
            previous = position
            return position > 1.35
        }
        audio.stop()
        let stoppedAt = audio.elapsed
        try await Task.sleep(for: .milliseconds(170))
        try check(audio.elapsed == stoppedAt, "La lecture continue après annulation")
        print("Lecture progressive AAC muette vérifiée · fragment incomplet, démarrage, pause, reprise, continuité et arrêt.")
    }

    private static func fixture(in root: URL) throws -> (Data, Data) {
        let source = root.appendingPathComponent("silence.mp4")
        let encoder = Process()
        encoder.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        encoder.arguments = ["ffmpeg", "-nostdin", "-loglevel", "error", "-f", "lavfi", "-i",
                             "anullsrc=r=48000:cl=stereo", "-t", "3", "-c:a", "aac",
                             "-movflags", "+empty_moov+default_base_moof+frag_keyframe",
                             "-frag_duration", "1000000", source.path]
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = (environment["PATH"] ?? "/usr/bin") + ":/opt/homebrew/bin:/usr/local/bin"
        encoder.environment = environment
        try encoder.run()
        encoder.waitUntilExit()
        try check(encoder.terminationStatus == 0, "Échec de la création du fichier AAC avec ffmpeg")

        // A short complete first fragment must start without artificial padding.
        let bytes = try Data(contentsOf: source)
        var first = Data(), fragment = Data()
        var offset = 0
        while offset + 8 <= bytes.count {
            let size = bytes[offset..<(offset + 4)].reduce(0) { $0 * 256 + Int($1) }
            try check(size >= 8 && size <= bytes.count - offset, "Boîte MP4 invalide")
            let kind = String(decoding: bytes[(offset + 4)..<(offset + 8)], as: UTF8.self)
            fragment.append(bytes[offset..<(offset + size)])
            offset += size
            if kind == "mdat" {
                if !first.isEmpty { return (first, fragment) }
                first = fragment
                fragment = Data()
            }
        }
        throw Failure(description: "Deux fragments AAC sont nécessaires")
    }

    @MainActor private static func wait(_ message: String, condition: () throws -> Bool) async throws {
        for _ in 0..<120 {
            if try condition() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw Failure(description: message)
    }

    private static func check(_ condition: Bool, _ message: String) throws {
        if !condition { throw Failure(description: message) }
    }
}
