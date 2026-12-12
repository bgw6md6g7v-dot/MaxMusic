import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct MusicLyricsSheet: View {
    @ObservedObject var music: MusicLibrary
    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var document: URL?
    @State private var lyrics: [MaxMusicLyric] = []
    @State private var failure: String?
    @State private var pausedPosition: Double?

    var body: some View {
        Group {
            if music.playback.track == nil {
                Text(locale.language.languageCode == .french ?
                     "Lancez un titre pour afficher ses paroles ici." : "Play a song to see lyrics here.")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                trackLyrics
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(MusicPlaybackPanel.lyrics.title(in: locale))
        .onChange(of: music.playback.track?.id) { lyricTrackChanged() }
        .onReceive(music.playbackPositionChanged) { pausedPosition = music.position().elapsed }
        .task(id: document) {
            guard let document else { return }
            do {
                let content = try await MaxMusicLyrics.load(at: document)
                guard !Task.isCancelled else { return }
                lyrics = content
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
    }

    private var trackLyrics: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Paroles").font(.title2.weight(.semibold))
                    if let track = music.playback.track {
                        Text(track.title).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer()
                Button("Ouvrir des paroles…", systemImage: "doc.badge.plus", action: choose)
                    .labelStyle(.iconOnly)
                    .help("Ouvrir des paroles…")
            }
            Divider()
            if let failure {
                Text(failure).foregroundStyle(.secondary)
            } else if lyrics.isEmpty {
                Text(document == nil ? "Ouvre un fichier LRC pour afficher ses paroles synchronisées." :
                        "Lecture des paroles…").foregroundStyle(.secondary)
                Spacer(minLength: 0)
            } else if case .playing = music.playback {
                TimelineView(.periodic(from: .now, by: 0.4)) { _ in
                    transcript(at: music.position().elapsed)
                }
            } else {
                transcript(at: pausedPosition ?? music.position().elapsed)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func transcript(at position: Double) -> some View {
        let current = MaxMusicLyrics.index(at: position, in: lyrics)
        return ScrollViewReader { reader in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    ForEach(lyrics.indices, id: \.self) { index in
                        let lyric = lyrics[index]
                        Button { music.seek(to: lyric.time) } label: {
                            Text(lyric.text)
                                .font(.title3.weight(index == current ? .semibold : .regular))
                                .foregroundStyle(index == current ? .primary : .secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .id(index)
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(index == current ? .isSelected : [])
                    }
                }
                .padding(.vertical, 8)
            }
            .onChange(of: current, initial: true) {
                guard let current else { return }
                if reduceMotion { reader.scrollTo(current, anchor: .center) }
                else { withAnimation(.easeOut(duration: 0.18)) { reader.scrollTo(current, anchor: .center) } }
            }
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.title = "Ouvrir les paroles"
        panel.allowedContentTypes = [UTType(filenameExtension: "lrc") ?? .plainText]
        panel.canChooseDirectories = false
        let completion: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            if url != document { lyricTrackChanged(); document = url }
        }
        panel.begin(completionHandler: completion)
    }

    private func lyricTrackChanged() {
        document = nil
        lyrics = []
        failure = nil
        pausedPosition = nil
    }
}
