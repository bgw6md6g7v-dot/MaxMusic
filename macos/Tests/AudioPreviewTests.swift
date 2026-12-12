import AVFAudio
import Foundation

@main
struct AudioPreviewTests {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    @MainActor static func main() async throws {
        let testFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("DashDocsPreview-" + UUID().uuidString + ".caf")
        defer { try? FileManager.default.removeItem(at: testFile) }
        try makeFixture(at: testFile)

        let preview = MusicAudioPreview(url: testFile, volume: { 0 })
        defer { preview.stop() }
        preview.toggle(from: 0.1, to: 1.4, skipping: [MusicAudioCut(start: 0.4, end: 0.95)])
        try await wait("L’aperçu démarre dans la première plage") { preview.isPlaying }
        try await wait("Le curseur saute l’intervalle retiré") { preview.currentTime >= 0.95 }
        try check(preview.currentTime < 1.4, "L’aperçu joue la deuxième plage")
        try await wait("Fin de l’aperçu") { !preview.isPlaying }
        try check(abs(preview.currentTime - 1.4) < 0.01, "L’aperçu se termine à la borne choisie")

        preview.toggle(from: 0.2, to: 2)
        try await wait("Relance de l’aperçu") { preview.isPlaying }
        preview.seek(to: 1.2)
        try await wait("Déplacement du curseur") { preview.isPlaying && preview.currentTime >= 1.2 }
        preview.toggle(from: 0.2, to: 2)
        try check(!preview.isPlaying, "La pause arrête le lecteur temporaire")
        let position = preview.currentTime
        try await Task.sleep(for: .milliseconds(130))
        try check(preview.currentTime == position, "Le curseur reste sur la position de pause")
        preview.toggle(from: 0.2, to: 2)
        try await wait("Reprise à la position de pause") { preview.isPlaying && preview.currentTime >= position }
        preview.stop()
        try check(!preview.isPlaying, "La fermeture libère la lecture")

        let denied = MusicAudioPreview(url: testFile, volume: { 0 }, beforePlayback: { false })
        denied.toggle(from: 0, to: 1)
        try await wait("La coexistence de deux lecteurs est refusée") { denied.error != nil }
        try check(!denied.isPlaying, "Aucune lecture sans mise en pause préalable")
        print("Aperçu audio : saut des coupes, bornes, déplacement, pause et reprise vérifiés.")
    }

    private static func makeFixture(at url: URL) throws {
        let sampleRate = 48_000.0
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1),
              let samples = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 120_000),
              let channel = samples.floatChannelData?[0] else { throw Failure(description: "Signal synthétique") }
        samples.frameLength = 120_000
        channel.initialize(repeating: 0, count: Int(samples.frameLength))
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: samples)
    }

    @MainActor private static func wait(_ message: String, condition: () -> Bool) async throws {
        for _ in 0..<120 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw Failure(description: message)
    }

    private static func check(_ condition: Bool, _ message: String) throws {
        if !condition { throw Failure(description: message) }
    }
}
