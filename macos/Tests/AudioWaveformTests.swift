import AVFoundation
import Foundation

@main
struct AudioWaveformTests {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    @MainActor
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("DashDocsWaveform-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }

        let stereo = root.appendingPathComponent("stereo.caf")
        let segments: [Float] = [0.2, 0.8, 0, 0.4]
        try writeAudio(to: stereo, frameCount: 48_000, channels: 2) { frame, channel in
            let envelope = segments[frame / 12_000]
            let phase = Double(frame) * Double.pi * 0.5
            return envelope * Float(sin(phase)) * (channel == 0 ? 0.5 : -1)
        }
        let original = try Data(contentsOf: stereo)
        let peaks = try MusicAudioWaveform.load(url: stereo, bins: 4)
        try check(peaks.count == 4, "Quatre segments stéréo")
        for (peak, expected) in zip(peaks, [Float(0.25), 1, 0, 0.5]) {
            try check(abs(peak - expected) < 0.001, "Enveloppe et échelle normalisées")
        }
        let unchanged = try Data(contentsOf: stereo)
        try check(original == unchanged, "Original conservé à l’octet près")

        let short = root.appendingPathComponent("short.caf")
        try writeAudio(to: short, frameCount: 11, channels: 1) { frame, _ in
            Float(frame) / 10
        }
        let shortPeaks = try MusicAudioWaveform.load(url: short, bins: 4)
        for (peak, expected) in zip(shortPeaks, [Float(0.1), 0.4, 0.7, 1]) {
            try check(abs(peak - expected) < 0.001, "Aucune trame omise lorsque les groupes sont inégaux")
        }
        try check(shortPeaks.count == 4, "Quatre segments pour onze trames")
        let singleFrames = try MusicAudioWaveform.load(url: short, bins: 320)
        try check(singleFrames.count == 11, "Un segment minimum par trame pour un très court extrait")

        let silence = root.appendingPathComponent("silence.caf")
        try writeAudio(to: silence, frameCount: 4_000, channels: 1) { _, _ in 0 }
        let silentPeaks = try MusicAudioWaveform.load(url: silence, bins: Int.max)
        try check(silentPeaks.count == 2_048 && silentPeaks.allSatisfy { $0 == 0 },
                  "Résolution bornée et silence préservé")
        let task = Task { try MusicAudioWaveform.load(url: stereo) }
        task.cancel()
        do {
            _ = try await task.value
            throw Failure(description: "Le calcul doit respecter l’annulation")
        } catch is CancellationError {}
        print("Forme d’onde vérifiée : stéréo, normalisation, petits fichiers, silence, limites et annulation.")
    }

    private static func writeAudio(to url: URL, frameCount: Int, channels: UInt32,
                                   sample: (Int, UInt32) -> Float) throws {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: channels),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)),
              let pcm = buffer.floatChannelData else { throw Failure(description: "Signal de test indisponible") }
        buffer.frameLength = AVAudioFrameCount(frameCount)
        for channel in 0..<channels {
            for frame in 0..<frameCount {
                pcm[Int(channel)][frame] = sample(frame, channel)
            }
        }
        var settings = format.settings
        settings[AVLinearPCMIsNonInterleaved] = false
        let file = try AVAudioFile(forWriting: url, settings: settings,
                                   commonFormat: .pcmFormatFloat32, interleaved: false)
        try file.write(from: buffer)
    }

    private static func check(_ condition: Bool, _ description: String) throws {
        guard condition else { throw Failure(description: description) }
    }
}
