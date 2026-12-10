import AVFoundation
import Darwin
import Foundation

/// Exports one time range to a new M4A. The original remains open in read-only mode.
enum AudioExcerpt {
    enum Failure: LocalizedError {
        case invalidRange, occupiedDestination, unavailable

        var errorDescription: String? {
            switch self {
            case .invalidRange: "Choisissez un début et une fin dans la durée du titre."
            case .occupiedDestination: "Choisissez un nom de fichier qui n’existe pas encore."
            case .unavailable: "Ce fichier ne peut pas être exporté en M4A."
            }
        }
    }

    static func write(from source: URL, to destination: URL, start: Double, end: Double) async throws {
        let files = FileManager.default
        guard source.isFileURL, destination.isFileURL,
              source.standardizedFileURL.resolvingSymlinksInPath() != destination.standardizedFileURL.resolvingSymlinksInPath(),
              !files.fileExists(atPath: destination.path) else { throw Failure.occupiedDestination }
        let asset = AVURLAsset(url: source)
        let duration = try await asset.load(.duration).seconds
        guard duration.isFinite, start.isFinite, end.isFinite, start >= 0, end > start, end <= duration + 0.001 else {
            throw Failure.invalidRange
        }
        guard let exporter = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A),
              exporter.supportedFileTypes.contains(.m4a) else { throw Failure.unavailable }
        let stage = destination.deletingLastPathComponent().appendingPathComponent(".maxmusic-\(UUID()).m4a")
        defer { try? files.removeItem(at: stage) }
        exporter.timeRange = CMTimeRange(start: .init(seconds: start, preferredTimescale: 60_000),
                                         end: .init(seconds: min(end, duration), preferredTimescale: 60_000))
        if #available(macOS 15, *) {
            try await exporter.export(to: stage, as: .m4a)
        } else {
            exporter.outputURL = stage
            exporter.outputFileType = .m4a
            await exporter.export()
            guard exporter.status == .completed else { throw exporter.error ?? Failure.unavailable }
        }
        try Task.checkCancellation()
        let renamed = stage.withUnsafeFileSystemRepresentation { sourcePath in
            destination.withUnsafeFileSystemRepresentation { destinationPath in
                renamex_np(sourcePath, destinationPath, UInt32(RENAME_EXCL))
            }
        }
        guard renamed == 0 else {
            if errno == EEXIST { throw Failure.occupiedDestination }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}
