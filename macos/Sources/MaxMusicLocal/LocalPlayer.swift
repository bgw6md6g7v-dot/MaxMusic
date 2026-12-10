import AVFAudio
import Combine
import Foundation

struct LocalTrack: Codable, Equatable, Identifiable {
    let url: URL
    var id: URL { url }
    var title: String { url.deletingPathExtension().lastPathComponent }
}

@MainActor
final class LocalPlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published private(set) var tracks: [LocalTrack] = []
    @Published private(set) var current: LocalTrack?
    @Published private(set) var isPlaying = false
    @Published var error: String?
    @Published var repeatTrack = false {
        didSet { player?.numberOfLoops = repeatTrack ? -1 : 0 }
    }

    private let queueFile: URL
    private var player: AVAudioPlayer?
    private var queueReadable = true

    init(queueFile: URL) {
        self.queueFile = queueFile
        super.init()
        guard FileManager.default.fileExists(atPath: queueFile.path) else { return }
        do {
            let handle = try FileHandle(forReadingFrom: queueFile)
            defer { try? handle.close() }
            let data = try handle.read(upToCount: 1_048_577) ?? Data()
            guard data.count <= 1_048_576 else { throw CocoaError(.fileReadTooLarge) }
            tracks = (try JSONDecoder().decode([LocalTrack].self, from: data)).filter(\.url.isFileURL)
        } catch {
            queueReadable = false
            self.error = "La file d’écoute n’a pas pu être ouverte. Son fichier est conservé."
        }
    }

    var position: TimeInterval { player?.currentTime ?? 0 }
    var duration: TimeInterval { player?.duration ?? 0 }

    func matchingTracks(_ query: String) -> [LocalTrack] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return tracks }
        return tracks.filter {
            $0.title.range(of: term, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]) != nil
        }
    }

    func add(_ urls: [URL]) {
        var known = Set(tracks.map(\.url))
        let additions = urls.filter(\.isFileURL).map(\.standardizedFileURL).filter { known.insert($0).inserted }
        if !additions.isEmpty { save(tracks + additions.map(LocalTrack.init)) }
    }

    func remove(_ track: LocalTrack) {
        save(tracks.filter { $0 != track })
        if !tracks.contains(track), current == track { stop() }
    }

    func play(_ track: LocalTrack) {
        do {
            let replacement = try AVAudioPlayer(contentsOf: track.url)
            replacement.delegate = self
            replacement.numberOfLoops = repeatTrack ? -1 : 0
            player?.stop()
            player = replacement
            current = track
            isPlaying = replacement.play()
            error = isPlaying ? nil : "La lecture a été refusée par le système."
        } catch {
            self.error = "Impossible de lire « \(track.title) ». Vérifiez le fichier et son format audio."
        }
    }

    func togglePlayback() {
        guard let player else {
            if let first = tracks.first { play(first) }
            return
        }
        if player.isPlaying {
            player.pause()
            isPlaying = false
        } else {
            isPlaying = player.play()
        }
    }

    func seek(_ seconds: TimeInterval) {
        guard let player, seconds.isFinite else { return }
        player.currentTime = min(max(0, seconds), player.duration)
        objectWillChange.send()
    }

    func move(_ step: Int) {
        guard let current, let index = tracks.firstIndex(of: current) else { return }
        if tracks.indices.contains(index + step) { play(tracks[index + step]) }
        else if step < 0 { seek(0) }
    }

    func stop() {
        player?.stop()
        player = nil
        current = nil
        isPlaying = false
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let identifier = ObjectIdentifier(player)
        Task { @MainActor in
            guard let currentPlayer = self.player, ObjectIdentifier(currentPlayer) == identifier else { return }
            self.isPlaying = false
            if flag { self.move(1) }
        }
    }

    private func save(_ candidate: [LocalTrack]) {
        do {
            let files = FileManager.default
            // Preserve an unreadable queue even after its error alert is dismissed.
            guard queueReadable || !files.fileExists(atPath: queueFile.path) else {
                throw CocoaError(.fileWriteUnknown)
            }
            let bytes = try JSONEncoder().encode(candidate)
            guard bytes.count <= 1_048_576 else { throw CocoaError(.fileWriteOutOfSpace) }
            try files.createDirectory(at: queueFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: queueFile, options: .atomic)
            tracks = candidate
            queueReadable = true
            error = nil
        } catch {
            self.error = "La file d’écoute n’a pas pu être enregistrée."
        }
    }
}
