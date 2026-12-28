import AVFAudio
import Foundation

/// A growing file is never published in the library. AVAudioPlayer snapshots
/// the sample table at open, so a fragment ending is NOT the end of the song.
@MainActor
final class MusicProgressiveAudio {
    private var player: NativeMusicPlayer?
    private var consumed: Double = 0
    private var nextProbe = 8
    private var available = 0
    private(set) var started = false
    private(set) var paused = false
    private var lastVolume = 0.0
    private let file: URL

    init(file: URL) { self.file = file }

    var elapsed: Double { player?.position.elapsed ?? consumed }

    func setPaused(_ value: Bool) -> Bool {
        guard player?.setPaused(value) ?? true else { return false }
        paused = value
        return true
    }

    func setVolume(_ value: Double) {
        lastVolume = value
        player?.setVolume(value)
    }

    func stop() {
        player?.stop()
        player = nil
    }

    /// Prefer the file decoder. Fall back to a bounded complete first fragment.
    func received(_ bytes: Int, volume: Double) {
        available = bytes
        lastVolume = volume
        guard player == nil, bytes >= nextProbe else { return }
        nextProbe = bytes + (started ? 32 : 8) * 1024
        guard let boundary = Self.firstFragment(file, available: bytes) else {
            nextProbe = Int.max
            return
        }
        guard bytes >= boundary else { nextProbe = boundary; return }
        let completion: (Bool) -> Void = { [weak self] success in
            guard let self, let active = self.player else { return }
            self.player = nil
            guard success, let end = active.position.duration else { return }
            self.consumed = end
            self.nextProbe = 8
            self.received(self.available, volume: self.lastVolume)
        }
        let decoder = try? NativeMusicPlayer(file: file, completion: completion)
        let prefix = !started && decoder == nil && bytes > boundary
            ? try? NativeMusicPlayer(file: file, completePrefix: boundary, completion: completion) : nil
        guard let candidate = decoder ?? prefix,
              let length = candidate.position.duration, length > consumed + 0.12 else { return }

        candidate.setVolume(volume)
        if consumed > 0 { candidate.seek(to: consumed) }
        guard paused ? candidate.setPaused(true) : candidate.start() else { return }
        player = candidate
        started = true
    }

    // Only the usual fragmented AAC layout is eligible. Extended/unsupported
    // boxes, absent metadata and invalid lengths fall back to complete playback.
    nonisolated static func firstFragment(_ file: URL, available: Int) -> Int? {
        guard let input = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? input.close() }
        var offset = 0
        var metadata = false
        var fragment = false
        for _ in 0..<32 {
            guard offset + 8 <= available else { return offset + 8 }
            guard (try? input.seek(toOffset: UInt64(offset))) != nil,
                  let header = try? input.read(upToCount: 8), header.count == 8 else { return nil }
            let size = header.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
            guard size >= 8, size <= MusicRecentAudio.maxBytes - offset else { return nil }
            let kind = header.suffix(4)
            if offset == 0 && !kind.elementsEqual("ftyp".utf8) { return nil }
            if kind.elementsEqual("moov".utf8) { metadata = true }
            if kind.elementsEqual("moof".utf8) { fragment = true }
            if kind.elementsEqual("mdat".utf8) {
                return metadata && fragment && size > 8 ? offset + size : nil
            }
            offset += size
        }
        return nil
    }
}
