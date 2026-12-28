import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum MusicArtworkTarget: Hashable, Sendable {
    case playlist(UUID)
    case track(playlistID: UUID, trackID: String)

    var maximumPixels: Int {
        switch self {
        case .playlist: return 128
        case .track: return 96
        }
    }

    var maximumBytes: Int {
        switch self {
        case .playlist: return 16 * 1024
        case .track: return 8 * 1024
        }
    }
}

enum MusicArtworkError: LocalizedError {
    case unreadable, tooLarge, encoding

    var errorDescription: String? {
        switch self {
        case .unreadable: return String(localized: "Choose a readable image.")
        case .tooLarge: return String(localized: "The image exceeds 64 MiB or 120 megapixels.")
        case .encoding: return String(localized: "Could not compress the artwork.")
        }
    }
}

/// Only derived covers are persisted. The actor serializes local I/O and decoding.
actor MusicArtworkStore {
    private static let maximumSourceBytes = 64 * 1024 * 1024
    private static let cacheLimit = 12
    private static let displaySizes = [32, 48, 64, 80, 96, 128]

    private struct DisplayKey: Hashable {
        let id: UUID
        let minimumSidePixels: Int
    }

    private let directory: URL
    private var images: [DisplayKey: CGImage] = [:]
    private var recency: [DisplayKey] = []

    init(directory: URL) { self.directory = directory }

    func store(source: URL, for target: MusicArtworkTarget) throws -> UUID {
        try Task.checkCancellation()
        let access = source.startAccessingSecurityScopedResource()
        defer { if access { source.stopAccessingSecurityScopedResource() } }
        let data = try autoreleasepool { try Self.thumbnailData(source: source, target: target) }
        try Task.checkCancellation()

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let id = UUID()
        let destination = fileURL(id)
        do {
            try data.write(to: destination, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
        return id
    }

    func image(for id: UUID, minimumSidePixels: Int = 128) -> CGImage? {
        guard !Task.isCancelled else { return nil }
        let side = Self.displaySizes.first { $0 >= minimumSidePixels } ?? 128
        let key = DisplayKey(id: id, minimumSidePixels: side)
        if let image = images[key] {
            recency.removeAll { $0 == key }
            recency.append(key)
            return image
        }
        let url = fileURL(id)
        let smallJPEG: CGImage? = autoreleasepool {
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true,
                  let bytes = values.fileSize, bytes > 0, bytes <= 16 * 1024,
                  let source = Self.open(url),
                  CGImageSourceGetType(source) as String? == UTType.jpeg.identifier else { return nil }
            return Self.thumbnail(source, maximumPixels: Self.displayMaximum(source, minimumSidePixels: side))
        }
        guard let smallJPEG, !Task.isCancelled else { return nil }
        if recency.count >= Self.cacheLimit { images.removeValue(forKey: recency.removeFirst()) }
        recency.append(key)
        images[key] = smallJPEG
        return smallJPEG
    }

    func releaseCache() {
        images.removeAll()
        recency.removeAll()
    }

    func remove(_ ids: Set<UUID>) {
        for id in ids {
            try? FileManager.default.removeItem(at: fileURL(id))
        }
        recency.removeAll { key in
            guard ids.contains(key.id) else { return false }
            images.removeValue(forKey: key)
            return true
        }
    }

    private func fileURL(_ id: UUID) -> URL {
        directory.appendingPathComponent(id.uuidString).appendingPathExtension("jpg")
    }

    private static func open(_ url: URL) -> CGImageSource? {
        CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
    }

    private static func displayMaximum(_ source: CGImageSource, minimumSidePixels: Int) -> Int {
        guard minimumSidePixels < 128,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else { return 128 }
        let shortest = min(width, height)
        let longest = max(width, height)
        // A square artwork tile crops the long edge. Keep enough pixels on both axes at display scale.
        let target = ceil(Double(minimumSidePixels) * Double(longest) / Double(shortest))
        return Int(min(target, Double(min(longest, 128))))
    }

    private static func thumbnail(_ source: CGImageSource, maximumPixels: Int) -> CGImage? {
        let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maximumPixels,
            kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary)
        guard let image, max(image.width, image.height) <= maximumPixels else { return nil }
        return image
    }

    private static func thumbnailData(source url: URL, target: MusicArtworkTarget) throws -> Data {
        guard let resource = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              resource.isRegularFile == true, let size = resource.fileSize, size > 0 else {
            throw MusicArtworkError.unreadable
        }
        guard size <= maximumSourceBytes else { throw MusicArtworkError.tooLarge }
        guard let source = open(url), let type = CGImageSourceGetType(source),
              UTType(type as String)?.conforms(to: .image) == true,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else { throw MusicArtworkError.unreadable }
        guard width <= 120_000_000 / height else { throw MusicArtworkError.tooLarge }
        guard let image = thumbnail(source, maximumPixels: target.maximumPixels),
              let color = CGColorSpace(name: CGColorSpace.sRGB),
              let canvas = CGContext(data: nil, width: image.width, height: image.height,
                                     bitsPerComponent: 8, bytesPerRow: 0, space: color,
                                     bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw MusicArtworkError.unreadable
        }

        // A new bitmap bakes orientation, composites transparency and carries no source metadata.
        let rect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        canvas.setFillColor(CGColor(gray: 1, alpha: 1))
        canvas.fill(rect)
        canvas.draw(image, in: rect)
        guard let flattened = canvas.makeImage() else { throw MusicArtworkError.encoding }
        for quality in [0.77, 0.62, 0.48, 0.33] {
            try Task.checkCancellation()
            let data = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
                throw MusicArtworkError.encoding
            }
            CGImageDestinationAddImage(destination, flattened,
                [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
            guard CGImageDestinationFinalize(destination) else { throw MusicArtworkError.encoding }
            if data.length <= target.maximumBytes { return data as Data }
        }
        throw MusicArtworkError.encoding
    }
}
