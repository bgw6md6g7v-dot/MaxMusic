import AVFoundation
import Foundation

@main
struct AudioEditorTests {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    private static let rate = 44_100.0

    static func main() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DashDocsAudioEditor-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = try makeSource(in: directory)
        let original = try Data(contentsOf: source)
        let duration = try MusicAudioEditor.duration(of: source)
        try require(abs(duration - 6) < 0.026, "Durée du téléchargement au format M4A avec extension .audio")

        let cuts = [
            MusicAudioCut(start: 2, end: 3.5),
            MusicAudioCut(start: 5, end: duration),
            MusicAudioCut(start: 0, end: 1),
        ]
        let destination = directory.appendingPathComponent("Découpe.m4a")
        try MusicAudioEditor.validate(cuts, duration: duration)
        try MusicAudioEditor.render(source: source, destination: destination, removing: cuts)
        let rendered = try MusicAudioEditor.duration(of: destination)
        try require(abs(rendered - 2.5) < 0.026, "La durée restante est d’environ 2,5 s (tolérance d’un paquet AAC)")
        let player = try AVAudioPlayer(contentsOf: destination)
        try require(player.prepareToPlay(), "La copie est lisible dans le lecteur DashDocs")
        for (time, left, right) in [(0.2, 550.0, 575.0), (1.1, 770.0, 795.0), (1.8, 880.0, 905.0)] {
            let measured = try measureTones(in: destination, from: time)
            try require(abs(measured.left - left) < 6 && abs(measured.right - right) < 6,
                        "Les parties conservées restent dans l’ordre et en stéréo (\(measured))")
        }

        try reject([], duration, .noCut)
        try reject([.init(start: 0, end: 3), .init(start: 3, end: duration)], duration, .entireTrack)
        try reject([.init(start: 2, end: 4), .init(start: 3, end: 5)], duration, .overlappingRanges)
        try reject([.init(start: -1, end: 3)], duration, .invalidRange)
        try reject([.init(start: 3, end: 3)], duration, .invalidRange)
        try reject([.init(start: 1, end: .nan)], duration, .invalidRange)
        try reject([.init(start: 1, end: duration + 0.01)], duration, .invalidRange)
        try MusicAudioEditor.validate([.init(start: 0, end: 1), .init(start: 1, end: 2)], duration: duration)

        let beforeConflict = try Data(contentsOf: destination)
        do {
            try MusicAudioEditor.render(source: source, destination: destination, removing: cuts)
            throw Failure(description: "Le moteur devait refuser l’écrasement d’un fichier")
        } catch MusicAudioEditor.Failure.occupiedDestination {}
        let afterConflict = try Data(contentsOf: destination)
        try require(beforeConflict == afterConflict, "Le fichier existant est conservé")

        let cancelled = directory.appendingPathComponent("Annulé.m4a")
        let task = Task {
            while !Task.isCancelled { await Task.yield() }
            try MusicAudioEditor.render(source: source, destination: cancelled, removing: cuts)
        }
        task.cancel()
        do {
            try await task.value
            throw Failure(description: "Le moteur devait honorer l’annulation")
        } catch is CancellationError {}
        try require(!FileManager.default.fileExists(atPath: cancelled.path), "Aucun fichier après l’annulation")
        try checkAlternateContainers(source: source, in: directory)
        let after = try Data(contentsOf: source)
        try require(after == original, "Le téléchargement original reste strictement identique")
        print("Découpe : début, milieu, fin, durée stéréo, format local, lecture native, validations, annulation et préservation vérifiés.")
    }

    private static func checkAlternateContainers(source: URL, in directory: URL) throws {
        guard let tools = ["/opt/homebrew/bin", "/usr/local/bin"].first(where: {
            FileManager.default.isExecutableFile(atPath: $0 + "/ffmpeg") &&
            FileManager.default.isExecutableFile(atPath: $0 + "/ffprobe")
        }) else {
            print("Découpe WebM/Ogg : FFmpeg indisponible sur ce Mac, vérification non exécutée.")
            return
        }
        for container in ["webm", "ogg"] {
            let input = directory.appendingPathComponent(container + ".audio")
            let output = directory.appendingPathComponent(container + "-edit.m4a")
            let process = Process()
            process.executableURL = URL(fileURLWithPath: tools + "/ffmpeg")
            process.arguments = ["-v", "error", "-i", source.path, "-c:a", "libopus", "-f", container, input.path]
            try process.run()
            process.waitUntilExit()
            try require(process.terminationStatus == 0, "Création du titre d’essai " + container)
            let duration = try MusicAudioEditor.duration(of: input)
            try require(abs(duration - 6) < 0.026, "Durée du téléchargement " + container)
            try MusicAudioEditor.render(source: input, destination: output, removing: [
                MusicAudioCut(start: 0, end: 1), MusicAudioCut(start: 2, end: 3.5),
                MusicAudioCut(start: 5, end: duration),
            ])
            let rendered = try MusicAudioEditor.duration(of: output)
            try require(abs(rendered - 2.5) < 0.026, "Durée de sortie de " + container)
            let measured = try measureTones(in: output, from: 0.3)
            try require(abs(measured.left - 550) < 6 && abs(measured.right - 575) < 6,
                        "Contenu et canaux du premier segment de " + container)
        }
        let contents = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        try require(!contents.contains(where: { $0.hasPrefix("decode-") }), "Le fichier intermédiaire est supprimé")
        print("Découpe WebM/Ogg : durée, contenu stéréo et nettoyage du fichier de travail vérifiés.")
    }

    private static func makeSource(in directory: URL) throws -> URL {
        let original = directory.appendingPathComponent("original.m4a")
        let stored = directory.appendingPathComponent("source.audio")
        guard let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(rate)),
              let samples = buffer.floatChannelData else { throw Failure(description: "Format d’essai indisponible") }
        try autoreleasepool {
            let file = try AVAudioFile(forWriting: original, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: rate,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 128_000,
            ])
            buffer.frameLength = AVAudioFrameCount(rate)
            for frequency in [440.0, 550.0, 660.0, 770.0, 880.0, 990.0] {
                for channel in 0..<2 {
                    let step = (frequency + 25 * Double(channel)) * 2 * Double.pi / rate
                    for frame in 0..<Int(rate) {
                        samples[channel][frame] = Float(0.5 * sin(Double(frame) * step))
                    }
                }
                try file.write(from: buffer)
            }
        }
        try FileManager.default.moveItem(at: original, to: stored)
        return stored
    }

    private static func measureTones(in url: URL, from time: Double) throws -> (left: Double, right: Double) {
        let file = try AVAudioFile(forReading: url)
        let rate = file.processingFormat.sampleRate
        let count = AVAudioFrameCount(rate / 4)
        guard file.processingFormat.channelCount == 2,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: count),
              let samples = buffer.floatChannelData else {
            throw Failure(description: "Source stéréo requise")
        }
        file.framePosition = AVAudioFramePosition(time * rate)
        try file.read(into: buffer, frameCount: count)
        try require(buffer.frameLength == count, "Chaque extrait contient toute la plage d’essai")
        func frequency(_ channel: Int) -> Double {
            let signal = samples[channel]
            var crossings = 0
            for index in 1..<Int(count) {
                if signal[index - 1] <= 0 && signal[index] > 0 { crossings += 1 }
            }
            return Double(crossings) * rate / Double(count)
        }
        return (frequency(0), frequency(1))
    }

    private static func reject(
        _ cuts: [MusicAudioCut], _ duration: Double, _ expected: MusicAudioEditor.Failure
    ) throws {
        do {
            try MusicAudioEditor.validate(cuts, duration: duration)
            throw Failure(description: "Découpe invalide acceptée : \(cuts)")
        } catch let error as MusicAudioEditor.Failure {
            try require(error == expected, "Motif de rejet inattendu")
        }
    }

    private static func require(_ result: Bool, _ message: String) throws {
        if !result { throw Failure(description: message) }
    }
}
