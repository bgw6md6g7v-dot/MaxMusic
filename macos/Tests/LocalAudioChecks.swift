import AVFoundation
import Foundation

@main
struct LocalAudioChecks {
    @MainActor
    static func main() async throws {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: folder) }
        let audio = folder.appendingPathComponent("Synthetic.wav")
        let excerpt = folder.appendingPathComponent("Excerpt.m4a")
        let queue = folder.appendingPathComponent("Queue.json")
        let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44_100)!
        buffer.frameLength = 44_100
        for index in 0..<Int(buffer.frameLength) {
            buffer.floatChannelData![0][index] = sin(Float(index) * 2 * .pi * 440 / 44_100) * 0.1
        }
        try AVAudioFile(forWriting: audio, settings: format.settings).write(from: buffer)
        let original = try Data(contentsOf: audio)
        let player = LocalPlayer(queueFile: queue)
        player.add([audio, audio, URL(string: "https://example.com/audio.wav")!])
        assert(player.tracks.count == 1 && player.tracks[0].url == audio)
        player.play(player.tracks[0])
        assert(player.current?.url == audio && player.duration > 0)
        player.seek(0.3)
        assert(abs(player.position - 0.3) < 0.1)
        player.stop()
        let reopened = LocalPlayer(queueFile: queue)
        assert(reopened.tracks == player.tracks)
        reopened.remove(reopened.tracks[0])
        assert(LocalPlayer(queueFile: queue).tracks.isEmpty)

        let search = LocalPlayer(queueFile: folder.appendingPathComponent("SearchQueue.json"))
        let accented = folder.appendingPathComponent("Été.wav")
        let homonym = folder.appendingPathComponent("Autres/Été.wav")
        search.add([accented, audio, homonym])
        assert(search.matchingTracks("  \n") == search.tracks)
        assert(search.matchingTracks("EtE").map(\.url) == [accented, homonym])
        assert(search.matchingTracks("absent").isEmpty)
        assert(search.tracks.map(\.url) == [accented, audio, homonym])

        let invalid = Data("invalid".utf8)
        try invalid.write(to: queue, options: .atomic)
        let unreadable = LocalPlayer(queueFile: queue)
        unreadable.error = nil
        unreadable.add([audio])
        let retainedQueue = try Data(contentsOf: queue)
        assert(retainedQueue == invalid)

        try await AudioExcerpt.write(from: audio, to: excerpt, start: 0.20, end: 0.65)
        let duration = try AVAudioPlayer(contentsOf: excerpt).duration
        let sourceAfter = try Data(contentsOf: audio)
        assert(abs(duration - 0.45) < 0.10 && sourceAfter == original)
        do {
            try await AudioExcerpt.write(from: audio, to: excerpt, start: 0.20, end: 0.65)
            fatalError("Un fichier d’extrait existant a été écrasé.")
        } catch AudioExcerpt.Failure.occupiedDestination {}
        print("Lecture, position, recherche locale, file réouverte, source préservée et copie M4A validées.")
    }
}
