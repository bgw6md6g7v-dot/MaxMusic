import AVFAudio
import Combine
import Foundation

@MainActor
final class MusicAudioPreview: ObservableObject {
    @Published private(set) var currentTime: Double = 0
    @Published private(set) var isPlaying = false
    @Published private(set) var error: String?

    private struct Selection: Equatable {
        let start: Double
        let end: Double
        let cuts: [MusicAudioCut]
    }

    private struct Audio {
        let file: AVAudioFile
        let engine: AVAudioEngine
        let player: AVAudioPlayerNode
        let segments: [Range<AVAudioFramePosition>]
        let ticket: UUID
    }

    private let url: URL
    private let beforePlayback: @MainActor () async -> Bool
    private let volume: @MainActor () -> Float
    private var selection: Selection?
    private var pending: Task<Void, Never>?
    private var audio: Audio?
    private var timer: Timer?

    init(url: URL, volume: @escaping @MainActor () -> Float = { 1 },
         beforePlayback: @escaping @MainActor () async -> Bool = { true }) {
        self.url = url
        self.volume = volume
        self.beforePlayback = beforePlayback
    }

    func toggle(from start: Double, to end: Double, skipping cuts: [MusicAudioCut] = []) {
        guard start.isFinite, end.isFinite, start >= 0, end > start else { return }
        let next = Selection(start: start, end: end, cuts: cuts)
        if selection == next, isPlaying || pending != nil {
            if let audio { updateTime(audio) }
            stopAudio()
            return
        }
        let position = selection == next && currentTime >= start && currentTime < end ? currentTime : start
        begin(next, at: position)
    }

    func seek(to seconds: Double) {
        guard seconds.isFinite else { return }
        currentTime = max(0, seconds)
        if let selection, isPlaying || pending != nil {
            if currentTime >= selection.end {
                stopAudio()
            } else {
                begin(selection, at: max(currentTime, selection.start))
            }
        }
    }

    func stop() {
        stopAudio()
        selection = nil
    }

    private func begin(_ next: Selection, at seconds: Double) {
        stopAudio()
        selection = next
        currentTime = seconds
        error = nil
        pending = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let file = try AVAudioFile(forReading: url)
                let ready = await beforePlayback()
                guard !Task.isCancelled else { return }
                pending = nil
                guard ready else {
                    error = String(localized: "Pause the current track to listen to the preview.")
                    return
                }
                try play(next, at: seconds, file: file)
            } catch {
                stopAudio()
                self.error = (error as? PreviewFailure) == .empty
                    ? String(localized: "There is nothing left to preview at this position.")
                    : String(localized: "An audio preview is unavailable for this file.")
            }
        }
    }

    private func play(_ selection: Selection, at seconds: Double, file: AVAudioFile) throws {
        let rate = file.processingFormat.sampleRate
        let total = file.length
        guard rate.isFinite, rate > 0, total > 0, total <= AVAudioFramePosition(UInt32.max) else {
            throw PreviewFailure.unreadable
        }

        func frame(at time: Double) -> AVAudioFramePosition {
            let duration = Double(total) / rate
            return AVAudioFramePosition((min(max(time, 0), duration) * rate).rounded())
        }

        let limit = frame(at: selection.end)
        var cursor = max(frame(at: seconds), frame(at: selection.start))
        var segments: [Range<AVAudioFramePosition>] = []
        for cut in selection.cuts.sorted(by: { $0.start < $1.start }) {
            guard cut.start.isFinite, cut.end.isFinite, cut.end > cut.start else { continue }
            let lower = min(limit, frame(at: cut.start))
            let upper = min(limit, frame(at: cut.end))
            if upper <= cursor { continue }
            if cursor < lower { segments.append(cursor..<lower) }
            cursor = upper
        }
        if cursor < limit { segments.append(cursor..<limit) }
        guard let first = segments.first else { throw PreviewFailure.empty }

        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        engine.attach(player)
        if #available(macOS 27.0, iOS 27.0, *) {
            try engine.connectNode(player, to: engine.mainMixerNode, format: file.processingFormat)
        } else {
            engine.connect(player, to: engine.mainMixerNode, format: file.processingFormat)
        }
        player.volume = volume()
        try engine.start()

        let ticket = UUID()
        for (index, segment) in segments.enumerated() {
            if index == segments.count - 1 {
                player.scheduleSegment(file, startingFrame: segment.lowerBound,
                    frameCount: AVAudioFrameCount(segment.count), at: nil, completionCallbackType: .dataPlayedBack
                ) { [weak self] _ in
                    Task { @MainActor [weak self] in self?.finished(ticket: ticket) }
                }
            } else {
                player.scheduleSegment(file, startingFrame: segment.lowerBound,
                    frameCount: AVAudioFrameCount(segment.count), at: nil, completionHandler: nil)
            }
        }
        audio = Audio(file: file, engine: engine, player: player, segments: segments, ticket: ticket)
        currentTime = Double(first.lowerBound) / rate
        if #available(macOS 27.0, iOS 27.0, *) {
            try player.playAudio()
        } else {
            player.play()
        }
        isPlaying = true
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] timer in
            let updated = MainActor.assumeIsolated {
                guard let self, let audio = self.audio else { return false }
                self.updateTime(audio)
                return true
            }
            if !updated { timer.invalidate() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func updateTime(_ audio: Audio) {
        guard let time = audio.player.lastRenderTime,
              let played = audio.player.playerTime(forNodeTime: time),
              played.sampleTime >= 0 else { return }
        var frames = played.sampleTime
        for segment in audio.segments {
            if frames < segment.count {
                currentTime = Double(segment.lowerBound + frames) / audio.file.processingFormat.sampleRate
                return
            }
            frames -= AVAudioFramePosition(segment.count)
        }
    }

    private func finished(ticket: UUID) {
        guard audio?.ticket == ticket, let selection else { return }
        currentTime = selection.end
        stopAudio()
    }

    private func stopAudio() {
        pending?.cancel()
        pending = nil
        timer?.invalidate()
        timer = nil
        let last = audio
        audio = nil
        last?.player.stop()
        last?.engine.stop()
        isPlaying = false
    }

    private enum PreviewFailure: Error {
        case unreadable, empty
    }
}
