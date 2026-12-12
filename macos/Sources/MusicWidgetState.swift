import CoreFoundation
import Foundation

/// The widget receives playback status only. URLs, playlists and searches remain in the app.
public struct MusicWidgetSnapshot: Codable, Equatable, Sendable {
    public enum Phase: String, Codable, Sendable {
        case idle, preparing, playing, paused
    }

    public let schema: Int
    public let phase: Phase
    public let title: String?
    public let canAdvance: Bool
    public let ownerPID: Int32

    public init(phase: Phase, title: String? = nil, canAdvance: Bool = false) {
        let cleanTitle = title.map {
            let shortened = $0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(120)
            return shortened.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        schema = 1
        self.title = phase == .idle || cleanTitle == "" ? nil : cleanTitle
        self.phase = self.title == nil ? .idle : phase
        self.canAdvance = self.phase != .idle && canAdvance
        ownerPID = ProcessInfo.processInfo.processIdentifier
    }

    fileprivate var isValid: Bool {
        guard schema == 1, ownerPID > 0 else { return false }
        if phase == .idle { return title == nil && !canAdvance }
        guard let title else { return false }
        return !title.isEmpty && title.count <= 120 &&
            title == title.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

enum MusicWidgetSnapshotError: Error { case saveFailed }

public struct MusicWidgetSnapshotStore {
    public static let kind = "fr.rafael.MaxMusic.music"
    private let domain: CFString
    private let key = "music" as CFString
    private let dataLimit = 4_096

    public init(domain: String = "fr.rafael.MaxMusic.widget.status") {
        self.domain = domain as CFString
    }

    public func read() -> MusicWidgetSnapshot? {
        guard let data = CFPreferencesCopyAppValue(key, domain) as? Data,
              data.count <= dataLimit,
              let snapshot = try? JSONDecoder().decode(MusicWidgetSnapshot.self, from: data),
              snapshot.isValid else { return nil }
        return snapshot
    }

    public func write(_ snapshot: MusicWidgetSnapshot) throws {
        let data = try JSONEncoder().encode(snapshot)
        guard snapshot.isValid, data.count <= dataLimit else { throw MusicWidgetSnapshotError.saveFailed }
        CFPreferencesSetAppValue(key, data as CFData, domain)
        guard CFPreferencesAppSynchronize(domain) else { throw MusicWidgetSnapshotError.saveFailed }
    }
}

public enum MusicWidgetAction: String, CaseIterable, Sendable {
    case pause, resume, next, open

    public static let widgetCommandNotification = Notification.Name("fr.rafael.MaxMusic.widget.music.command")

    public var url: URL { URL(string: "maxmusic://music/\(rawValue)")! }

    public static func parse(_ url: URL) -> Self? {
        allCases.first { $0.url.absoluteString == url.absoluteString }
    }

    public func applies(to snapshot: MusicWidgetSnapshot) -> Bool {
        switch self {
        case .pause: snapshot.phase == .playing
        case .resume: snapshot.phase == .paused
        case .next: snapshot.canAdvance && (snapshot.phase == .playing || snapshot.phase == .paused)
        case .open: true
        }
    }
}
