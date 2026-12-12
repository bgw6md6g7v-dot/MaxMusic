import AppIntents
import AppKit
import SwiftUI
import WidgetKit

@MainActor
private enum MusicWidgetDelivery {
    enum Failure: Error { case invalidApplication }
    private static let bundleIdentifier = "fr.rafael.MaxMusic"

    private static var containingApplication: URL {
        Bundle.main.bundleURL.deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
    }

    static var liveSnapshot: MusicWidgetSnapshot? {
        guard let snapshot = MusicWidgetSnapshotStore().read(),
              let owner = NSRunningApplication(processIdentifier: snapshot.ownerPID),
              !owner.isTerminated, owner.bundleIdentifier == bundleIdentifier,
              owner.bundleURL?.standardizedFileURL.path == containingApplication.standardizedFileURL.path
        else { return nil }
        return snapshot
    }

    static func send(_ action: MusicWidgetAction) {
        guard action != .open, let snapshot = liveSnapshot, action.applies(to: snapshot) else {
            WidgetCenter.shared.reloadTimelines(ofKind: MusicWidgetSnapshotStore.kind)
            return
        }
        DistributedNotificationCenter.default().postNotificationName(MusicWidgetAction.widgetCommandNotification,
            object: action.url.absoluteString, userInfo: nil, deliverImmediately: true)
    }

    static func openMusic() async throws {
        let application = containingApplication
        guard NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier)?
            .standardizedFileURL.path == application.standardizedFileURL.path else {
            throw Failure.invalidApplication
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        configuration.promptsUserIfNeeded = false
        configuration.allowsRunningApplicationSubstitution = false
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            NSWorkspace.shared.open([MusicWidgetAction.open.url], withApplicationAt: application,
                                    configuration: configuration) { _, error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            }
        }
    }
}

struct PauseMusicIntent: AppIntent {
    static var title: LocalizedStringResource = "Pause"
    static var openAppWhenRun: Bool = false
    static var isDiscoverable: Bool = false

    func perform() async throws -> some IntentResult {
        await MusicWidgetDelivery.send(.pause)
        return .result()
    }
}

struct ResumeMusicIntent: AppIntent {
    static var title: LocalizedStringResource = "Resume Playback"
    static var openAppWhenRun: Bool = false
    static var isDiscoverable: Bool = false

    func perform() async throws -> some IntentResult {
        await MusicWidgetDelivery.send(.resume)
        return .result()
    }
}

struct NextMusicIntent: AppIntent {
    static var title: LocalizedStringResource = "Next Track"
    static var openAppWhenRun: Bool = false
    static var isDiscoverable: Bool = false

    func perform() async throws -> some IntentResult {
        await MusicWidgetDelivery.send(.next)
        return .result()
    }
}

struct OpenMusicIntent: AppIntent {
    static var title: LocalizedStringResource = "Open MaxMusic"
    static var openAppWhenRun: Bool = false
    static var isDiscoverable: Bool = false

    func perform() async throws -> some IntentResult {
        try await MusicWidgetDelivery.openMusic()
        return .result()
    }
}

private struct MusicWidgetEntry: TimelineEntry {
    let date: Date
    let snapshot: MusicWidgetSnapshot

    var status: String {
        switch snapshot.phase {
        case .idle: String(localized: "No Tracks")
        case .preparing: String(localized: "Preparing…")
        case .playing: String(localized: "Playing")
        case .paused: String(localized: "Paused")
        }
    }
}

private struct MusicWidgetProvider: TimelineProvider {
    func placeholder(in context: Context) -> MusicWidgetEntry {
        MusicWidgetEntry(date: .now, snapshot: .init(phase: .playing, title: String(localized: "Now Playing"), canAdvance: true))
    }

    func getSnapshot(in context: Context, completion: @escaping (MusicWidgetEntry) -> Void) {
        if context.isPreview {
            completion(placeholder(in: context))
        } else {
            Task { @MainActor in completion(currentEntry()) }
        }
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<MusicWidgetEntry>) -> Void) {
        Task { @MainActor in
            let entry = currentEntry()
            // The app pushes changes. This refresh also recovers from an unexpected termination.
            completion(Timeline(entries: [entry], policy: .after(entry.date.addingTimeInterval(15 * 60))))
        }
    }

    @MainActor
    private func currentEntry() -> MusicWidgetEntry {
        MusicWidgetEntry(date: .now, snapshot: MusicWidgetDelivery.liveSnapshot ?? .init(phase: .idle))
    }
}

private struct MusicWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: MusicWidgetEntry

    var body: some View {
        Group {
            if family == .systemMedium {
                HStack(spacing: 12) {
                    trackSummary
                    Spacer(minLength: 0)
                    controls
                }
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    trackSummary
                    Spacer(minLength: 0)
                    controls
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: family == .systemMedium ? .leading : .topLeading)
        .containerBackground(for: .widget) { Color(nsColor: .windowBackgroundColor) }
    }

    private var trackSummary: some View {
        VStack(alignment: .leading, spacing: 5) {
            Label("MaxMusic", systemImage: "music.note")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            if let title = entry.snapshot.title {
                Text(title)
                    .font(.headline)
                    .lineLimit(2)
                    .privacySensitive()
            }
            Text(entry.status)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var controls: some View {
        HStack(spacing: 8) {
            switch entry.snapshot.phase {
            case .idle, .preparing:
                Button(intent: OpenMusicIntent()) {
                    Label(String(localized: "Open"), systemImage: "arrow.up.right")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10)
                        .frame(height: 30)
                        .background(.primary.opacity(0.09), in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(String(localized: "Open MaxMusic"))
            case .playing:
                musicButton(PauseMusicIntent(), symbol: "pause.fill", title: "Pause")
            case .paused:
                musicButton(ResumeMusicIntent(), symbol: "play.fill", title: "Resume Playback")
            }
            if MusicWidgetAction.next.applies(to: entry.snapshot) {
                musicButton(NextMusicIntent(), symbol: "forward.end.fill", title: "Next Track")
            }
        }
    }

    private func musicButton<Intent: AppIntent>(_ intent: Intent, symbol: String, title: LocalizedStringKey) -> some View {
        Button(intent: intent) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .frame(width: 36, height: 30)
                .background(.primary.opacity(0.09), in: Capsule())
                .contentShape(Capsule())
                .accessibilityHidden(true)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(title))
    }
}

@main
struct NowPlayingWidget: Widget {
    let kind = MusicWidgetSnapshotStore.kind

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: MusicWidgetProvider()) { MusicWidgetView(entry: $0) }
            .configurationDisplayName("MaxMusic")
            .description(String(localized: "Pause, resume, or play the next track."))
            .supportedFamilies([.systemSmall, .systemMedium])
    }
}
