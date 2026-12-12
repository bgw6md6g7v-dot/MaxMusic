import Foundation

enum MusicPlaylistTransfer {
    struct ImportedPlaylist {
        let name: String
        let tracks: [MusicTrack]
        let skippedCount: Int
    }

    enum Failure: LocalizedError {
        case unreadable, tooLarge, trackLimit, noTracks, invalidTrack, destinationExists

        var errorDescription: String? {
            switch self {
            case .unreadable: String(localized: "Choose a local M3U8 playlist encoded in UTF-8.")
            case .tooLarge: String(localized: "The M3U8 file exceeds 1 MiB.")
            case .trackLimit: String(localized: "An M3U8 playlist can contain up to 1,000 tracks.")
            case .noTracks: String(localized: "The playlist contains no valid YouTube links.")
            case .invalidTrack: String(localized: "The playlist contains a track without a valid YouTube link.")
            case .destinationExists: String(localized: "A file already has that name. Choose a different location or name.")
            }
        }
    }

    static let maximumTracks = 1_000
    private static let maximumBytes = 1_048_576
    private static let metadataPrefix = "#EXTINF:"
    private static let namePrefix = "#PLAYLIST:"

    static func read(from file: URL) throws -> ImportedPlaylist {
        guard file.isFileURL, try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw Failure.unreadable
        }
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        let data = try input.read(upToCount: maximumBytes + 1) ?? Data()
        guard data.count <= maximumBytes else { throw Failure.tooLarge }
        guard var source = String(data: data, encoding: .utf8) else { throw Failure.unreadable }
        if source.first == "\u{FEFF}" { source.removeFirst() }

        var name = cleanLabel(file.deletingPathExtension().lastPathComponent, maximum: 80)
        var notes: (title: String, duration: Double?)?
        var tracks: [MusicTrack] = []
        var known = Set<String>()
        var skipped = 0
        var trackLimitExceeded = false
        source.enumerateLines { rawLine, stop in
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { return }
            if line.hasPrefix(namePrefix) {
                let label = cleanLabel(String(line.dropFirst(namePrefix.count)), maximum: 80)
                if !label.isEmpty { name = label }
            } else if line.hasPrefix(metadataPrefix) {
                notes = parseMetadata(line.dropFirst(metadataPrefix.count))
            } else if !line.hasPrefix("#") {
                if line.utf8.count <= 4_096,
                   let id = MusicTrack.canonicalID(from: line), known.insert(id).inserted {
                    guard tracks.count < maximumTracks else {
                        trackLimitExceeded = true
                        stop = true
                        return
                    }
                    let title = notes.map(\.title).flatMap { $0.isEmpty ? nil : $0 } ?? id
                    tracks.append(.init(id: id, title: title, artist: nil, duration: notes?.duration))
                } else {
                    skipped += 1
                }
                notes = nil
            }
        }
        if trackLimitExceeded { throw Failure.trackLimit }
        guard !tracks.isEmpty else { throw Failure.noTracks }
        return .init(name: name.isEmpty ? String(localized: "Playlist Imported") : name, tracks: tracks, skippedCount: skipped)
    }

    static func write(_ playlist: MusicPlaylist, to file: URL) throws {
        guard file.isFileURL else { throw Failure.unreadable }
        guard playlist.tracks.count <= maximumTracks else { throw Failure.trackLimit }
        let name = cleanLabel(playlist.name, maximum: 80)
        var data = Data("#EXTM3U\n\(namePrefix)\(name)\n".utf8)
        for track in playlist.tracks {
            guard let url = MusicTrack.canonicalURL(for: track.id) else { throw Failure.invalidTrack }
            let title = cleanLabel(track.title, maximum: 300)
            let duration = validDuration(track.duration).map { Int($0.rounded(.down)) } ?? -1
            data.append(contentsOf: "\(metadataPrefix)\(duration),\(title.isEmpty ? track.id : title)\n\(url)\n".utf8)
            guard data.count <= maximumBytes else { throw Failure.tooLarge }
        }
        do {
            try data.write(to: file, options: .withoutOverwriting)
        } catch let cocoaError as CocoaError where cocoaError.code == .fileWriteFileExists {
            throw Failure.destinationExists
        }
    }

    private static func parseMetadata(_ text: Substring) -> (title: String, duration: Double?)? {
        guard let separator = text.firstIndex(of: ",") else { return nil }
        let duration = Double(text[..<separator].trimmingCharacters(in: .whitespaces))
        let label = cleanLabel(String(text[text.index(after: separator)...]), maximum: 300)
        return (label, validDuration(duration))
    }

    private static func validDuration(_ value: Double?) -> Double? {
        guard let value, value.isFinite, (0...2_592_000).contains(value) else { return nil }
        return value
    }

    private static func cleanLabel(_ input: String, maximum: Int) -> String {
        let space: Unicode.Scalar = " "
        let scalars = input.unicodeScalars.prefix(maximum * 4).map { scalar in
            CharacterSet.controlCharacters.contains(scalar) || CharacterSet.newlines.contains(scalar)
                ? space : scalar
        }
        let singleLine = String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespaces)
        return String(singleLine.prefix(maximum))
    }
}
