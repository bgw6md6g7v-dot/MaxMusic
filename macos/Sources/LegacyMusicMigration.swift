import Darwin
import Foundation

/// Moves ownership to MaxMusic by copying application data once. The historical
/// DashDocs files stay available for rollback and are never opened for writing.
enum LegacyMusicMigration {
    enum Failure: LocalizedError {
        case unexpectedLibrary, unexpectedEntry

        var errorDescription: String? {
            switch self {
            case .unexpectedLibrary: String(localized: "The library folder has an unexpected format.")
            case .unexpectedEntry: String(localized: "The library contains an unexpected link or file type.")
            }
        }
    }

    private static let preferenceKeys = [
        "music.repeatMode", "music.shuffleEnabled", "music.volume", "music.isMuted",
        "maxmusic.nearby.profile", "maxmusic.nearby.friends"
    ]

    static func prepareDefaultLibrary() throws {
        let files = FileManager.default
        let support = try files.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                    appropriateFor: nil, create: true)
        try copyLibrary(from: support.appendingPathComponent("DashDocs/Musique", isDirectory: true),
                        to: support.appendingPathComponent("MaxMusic/Musique", isDirectory: true))
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: preferencesMarker),
              let legacy = defaults.persistentDomain(forName: "fr.rafael.Dashdocs") else { return }
        copyPreferences(legacy, to: defaults)
    }

    private static let preferencesMarker = "maxmusic.migratedDashDocsPreferences"

    static func copyPreferences(_ legacy: [String: Any], to defaults: UserDefaults) {
        guard !defaults.bool(forKey: preferencesMarker) else { return }
        for key in preferenceKeys where defaults.object(forKey: key) == nil {
            if let value = legacy[key] { defaults.set(value, forKey: key) }
        }
        defaults.set(true, forKey: preferencesMarker)
    }

    static func copyLibrary(from source: URL, to destination: URL) throws {
        let files = FileManager.default
        guard !files.fileExists(atPath: destination.path) else {
            guard try kind(of: destination) == .typeDirectory else { throw Failure.unexpectedLibrary }
            return
        }
        guard !isSymbolicLink(destination), !isSymbolicLink(source) else { throw Failure.unexpectedLibrary }
        guard files.fileExists(atPath: source.path) else { return }
        guard try kind(of: source) == .typeDirectory else { throw Failure.unexpectedLibrary }
        let root = destination.deletingLastPathComponent()
        try files.createDirectory(at: root, withIntermediateDirectories: true,
                                  attributes: [.posixPermissions: 0o700])
        let stage = root.appendingPathComponent(".migration-" + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: stage, withIntermediateDirectories: false,
                                  attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: stage) }
        for name in ["Playlists.json", "Collection.json", "Pochettes", "Hors ligne"] {
            let entry = source.appendingPathComponent(name)
            if isSymbolicLink(entry) { throw Failure.unexpectedEntry }
            guard files.fileExists(atPath: entry.path) else { continue }
            try copyItem(from: entry, to: stage.appendingPathComponent(name))
        }
        do {
            try MusicOfflineStore.rebindCopiedEdits(
                from: source.appendingPathComponent("Hors ligne"), to: stage.appendingPathComponent("Hors ligne")
            )
            let result = stage.withUnsafeFileSystemRepresentation { sourcePath in
                destination.withUnsafeFileSystemRepresentation { destinationPath in
                    renamex_np(sourcePath, destinationPath, UInt32(RENAME_EXCL))
                }
            }
            guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        } catch {
            // Another launch may have finished the same migration. Keep the first complete result.
            guard (try? kind(of: destination)) == .typeDirectory else { throw error }
        }
    }

    private static func copyItem(from source: URL, to destination: URL) throws {
        let files = FileManager.default
        let type = try kind(of: source)
        if type == .typeDirectory {
            try files.createDirectory(at: destination, withIntermediateDirectories: false,
                                      attributes: [.posixPermissions: 0o700])
            // Ignore an in-progress download's staging directories and Finder metadata.
            for child in try files.contentsOfDirectory(at: source, includingPropertiesForKeys: nil) {
                let name = child.lastPathComponent
                guard !name.hasPrefix(".") || (name == ".montages" && source.lastPathComponent == "Hors ligne") else { continue }
                try copyItem(from: child, to: destination.appendingPathComponent(name))
            }
        } else if type == .typeRegular {
            let result = source.withUnsafeFileSystemRepresentation { sourcePath in
                destination.withUnsafeFileSystemRepresentation { destinationPath in
                    copyfile(sourcePath, destinationPath, nil, UInt32(COPYFILE_ALL | COPYFILE_CLONE | COPYFILE_NOFOLLOW_SRC))
                }
            }
            guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        } else {
            throw Failure.unexpectedEntry
        }
    }

    private static func kind(of file: URL) throws -> FileAttributeType? {
        try FileManager.default.attributesOfItem(atPath: file.path)[.type] as? FileAttributeType
    }

    private static func isSymbolicLink(_ file: URL) -> Bool {
        (try? kind(of: file)) == .typeSymbolicLink
    }
}
