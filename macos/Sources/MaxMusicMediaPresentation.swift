import Foundation
import ImageIO

actor MaxMusicArtwork {
    private static let store = MaxMusicArtwork()
    private static let maximumEntries = 12
    private static let maximumBytes = 2 * 1_024 * 1_024
    private let thumbnails = NSCache<NSString, CGImage>()
    private var order: [(key: NSString, cost: Int)] = []
    private var totalCost = 0

    private init() {
        thumbnails.countLimit = Self.maximumEntries
        thumbnails.totalCostLimit = Self.maximumBytes
    }

    static func image(at url: URL, pixels: Int = 160) async -> CGImage? {
        await store.load(url, pixels: min(384, max(32, pixels)))
    }

    static func image(data: Data, key: String, pixels: Int = 160) async -> CGImage? {
        await store.load(data, key: key, pixels: min(384, max(32, pixels)))
    }

    private func load(_ url: URL, pixels: Int) -> CGImage? {
        guard url.isFileURL, !Task.isCancelled else { return nil }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
              values.isRegularFile == true, let size = values.fileSize, (1...16_777_216).contains(size)
        else { return nil }
        let revision = values.contentModificationDate?.timeIntervalSinceReferenceDate ?? 0
        let key = "file|\(url.path)|\(pixels)|\(size)|\(revision)" as NSString
        return thumbnail(for: key, pixels: pixels) {
            CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
        }
    }

    private func load(_ data: Data, key: String, pixels: Int) -> CGImage? {
        guard (1...16_777_216).contains(data.count), !Task.isCancelled else { return nil }
        return thumbnail(for: "data|\(key)|\(pixels)|\(data.count)" as NSString, pixels: pixels) {
            CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
        }
    }

    private func thumbnail(for key: NSString, pixels: Int, source: () -> CGImageSource?) -> CGImage? {
        if let index = order.firstIndex(where: { $0.key == key }) {
            let existing = order.remove(at: index)
            if let result = thumbnails.object(forKey: key) {
                order.append(existing)
                return result
            }
            totalCost -= existing.cost
        }
        return autoreleasepool {
            guard !Task.isCancelled, let source = source(),
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? Int,
                  let height = properties[kCGImagePropertyPixelHeight] as? Int,
                  width > 0, height > 0, width <= 64_000_000 / height,
                  let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: pixels,
                    kCGImageSourceShouldCacheImmediately: true,
                  ] as CFDictionary), !Task.isCancelled
            else { return nil }
            let cost = thumbnail.bytesPerRow * thumbnail.height
            if cost <= Self.maximumBytes {
                while order.count >= Self.maximumEntries || totalCost + cost > Self.maximumBytes {
                    let oldest = order.removeFirst()
                    thumbnails.removeObject(forKey: oldest.key)
                    totalCost -= oldest.cost
                }
                thumbnails.setObject(thumbnail, forKey: key, cost: cost)
                order.append((key, cost))
                totalCost += cost
            }
            return thumbnail
        }
    }
}

struct MaxMusicLyric: Equatable, Sendable {
    let time: TimeInterval
    let text: String
}

enum MaxMusicLyrics {
    enum Failure: LocalizedError {
        case invalid

        var errorDescription: String? { String(localized: "Choose a UTF-8 LRC file with timestamped lyrics.") }
    }

    static func load(at url: URL) async throws -> [MaxMusicLyric] {
        let worker = Task.detached(priority: .utility) {
            guard url.isFileURL else { throw Failure.invalid }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard (try url.resourceValues(forKeys: [.isRegularFileKey])).isRegularFile == true
            else { throw Failure.invalid }
            let reader = try FileHandle(forReadingFrom: url)
            defer { try? reader.close() }
            guard let data = try reader.read(upToCount: 65_537), data.count <= 65_536,
                  let content = String(data: data, encoding: .utf8) else { throw Failure.invalid }
            let result = parse(content)
            guard !result.isEmpty else { throw Failure.invalid }
            try Task.checkCancellation()
            return result
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    static func parse(_ content: String) -> [MaxMusicLyric] {
        var lines: [MaxMusicLyric] = []
        var offset: TimeInterval = 0
        for line in content.split(whereSeparator: \.isNewline).prefix(2_000) {
            var remaining = line.trimmingCharacters(in: .whitespacesAndNewlines)[...]
            var times: [TimeInterval] = []
            while remaining.first == "[", let end = remaining.firstIndex(of: "]"), times.count < 12 {
                let tag = remaining[remaining.index(after: remaining.startIndex)..<end]
                remaining = remaining[remaining.index(after: end)...]
                if tag.hasPrefix("offset:"), let milliseconds = Int(tag.dropFirst(7)), abs(Double(milliseconds)) <= 60_000 {
                    offset = Double(milliseconds) / 1_000
                } else if let value = timestamp(tag) {
                    times.append(value)
                }
            }
            let text = remaining.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            for time in times.prefix(2_000 - lines.count) {
                lines.append(.init(time: time, text: String(text.prefix(512))))
            }
            if lines.count == 2_000 { break }
        }
        return lines.map { .init(time: max(0, $0.time + offset), text: $0.text) }.sorted { $0.time < $1.time }
    }

    static func index(at position: TimeInterval, in lyrics: [MaxMusicLyric]) -> Int? {
        var low = 0
        var high = lyrics.count
        while low < high {
            let middle = low + (high - low) / 2
            if lyrics[middle].time <= position { low = middle + 1 }
            else { high = middle }
        }
        return low == 0 ? nil : low - 1
    }

    private static func timestamp(_ tag: Substring) -> TimeInterval? {
        let parts = tag.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, let minutes = Int(parts[0]), (0...599).contains(minutes),
              let seconds = Double(parts[1]), seconds.isFinite, (0..<60).contains(seconds)
        else { return nil }
        return Double(minutes * 60) + seconds
    }
}
