import SwiftUI

enum MusicPlaybackPanel {
    case lyrics, queue

    var preferredWidth: CGFloat {
        switch self {
        case .lyrics: 258
        case .queue: 276
        }
    }

    var title: String {
        return switch self {
        case .lyrics: String(localized: "Lyrics")
        case .queue: String(localized: "Queue")
        }
    }
}

enum MusicPlayerMetrics {
    static let symbolFont = Font.system(size: 14, weight: .medium)
    static let buttonWidth: CGFloat = 29
    static let buttonHeight: CGFloat = 30
    static let controlSpacing: CGFloat = 3
    static let groupSpacing: CGFloat = 17
    static let sideInset: CGFloat = 22
}

struct MusicQueueButton: View {
    let isOpen: Bool
    let action: () -> Void

    var body: some View {
        playerIcon(String(localized: "Queue"), symbol: "list.bullet",
                   selected: isOpen, action: action)
            .accessibilityAddTraits(isOpen ? .isSelected : [])
    }
}

struct MusicPlayerBar: View {
    @ObservedObject var music: MusicLibrary
    @ObservedObject var soundShare: MusicSharingCoordinator
    @Binding var showsSoundShare: Bool
    var expand: (() -> Void)? = nil
    var playbackPanel: MusicPlaybackPanel? = nil
    var togglePanel: ((MusicPlaybackPanel) -> Void)? = nil
    var editSoundShareProfile: (() -> Void)? = nil

    var body: some View {
        Group {
            if let expand {
                miniControls(expand: expand)
            } else {
                floatingPlayer
            }
        }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(String(localized: "Player"))
    }

    private var floatingPlayer: some View {
        VStack(spacing: 3) {
            mainTransport
            if let track = music.playback.track, !preparing, !playsSharedStream {
                MusicProgressControl(music: music, playing: playing, showsTimes: music.playerDisplay.showsTimes)
                    .id(track.id)
            }
        }
        .padding(.horizontal, MusicPlayerMetrics.sideInset)
        .padding(.vertical, 8)
        .frame(minHeight: 52)
        .musicPlayerSurface()
    }

    private func miniControls(expand: @escaping () -> Void) -> some View {
        VStack(spacing: 5) {
            ZStack(alignment: .topTrailing) {
                metadata(maxWidth: 182)
                    .frame(maxWidth: .infinity, minHeight: 39)
                    .padding(.horizontal, 32)
                playerIcon(String(localized: "Expand MaxMusic"), symbol: "arrow.up.left.and.arrow.down.right", action: expand)
            }
            if let track = music.playback.track, !preparing, !playsSharedStream {
                MusicProgressControl(music: music, playing: playing, showsTimes: music.playerDisplay.showsTimes)
                    .id(track.id)
            }
            HStack(spacing: 0) {
                HStack(spacing: MusicPlayerMetrics.groupSpacing) {
                    transportButtons
                    playbackOrder
                }
                Spacer(minLength: MusicPlayerMetrics.groupSpacing)
                soundShareControl
            }
        }
        .padding(.horizontal, MusicPlayerMetrics.sideInset)
        .padding(.vertical, 8)
        .musicPlayerSurface()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var mainTransport: some View {
        HStack(spacing: 12) {
            HStack(spacing: MusicPlayerMetrics.groupSpacing) {
                transportButtons
                playbackOrder
            }
            .fixedSize(horizontal: true, vertical: false)

            metadata(maxWidth: 184)
                .frame(maxWidth: .infinity)

            HStack(spacing: MusicPlayerMetrics.controlSpacing) {
                soundShareControl
                if let togglePanel {
                    MusicQueueButton(isOpen: playbackPanel == .queue) { togglePanel(.queue) }
                }
                if !playsSharedStream { MusicVolumeControl(music: music) }
            }
            .fixedSize(horizontal: true, vertical: false)
        }
    }

    private var soundShareControl: some View {
        MusicSoundShareControl(sharing: soundShare, active: soundShare.hasSession, isPresented: $showsSoundShare,
                               editProfile: editSoundShareProfile)
    }

    private var playbackOrder: some View {
        MusicPlaybackOrderControls(shuffled: music.shuffleEnabled, repeatMode: music.repeatMode,
                                   toggleShuffle: music.toggleShuffle, setRepeatMode: music.setRepeatMode)
            .disabled(playsSharedStream)
    }

    private var playsSharedStream: Bool {
        soundShare.hasSession && soundShare.title != nil && (soundShare.isGuest || music.playback.track == nil)
    }

    private var transportButtons: some View {
        HStack(spacing: MusicPlayerMetrics.controlSpacing) {
            playerIcon(String(localized: "Previous Track"), symbol: "backward.fill", action: music.previous)
                .disabled(playsSharedStream || !music.canGoBack)
            playerIcon(playing ? String(localized: "Pause") : String(localized: "Play"), symbol: playing ? "pause.fill" : "play.fill",
                       action: playOrPause)
                .disabled(!playsSharedStream && (preparing || (music.playback.track == nil && !music.canAdvance)))
            playerIcon(String(localized: "Next Track"), symbol: "forward.fill", action: music.next)
                .disabled(playsSharedStream || !music.canAdvance)
        }
    }

    private func metadata(maxWidth: CGFloat) -> some View {
        let title = playsSharedStream ? soundShare.title : music.playback.track?.title
        return VStack(spacing: 2) {
            Text(title ?? String(localized: "Nothing Playing"))
                .font(.callout.weight(.semibold))
                .foregroundStyle(title == nil ? .secondary : .primary)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(preparing ? String(localized: "Preparing track…") : title ?? String(localized: "Nothing Playing"))
                .accessibilityValue(preparing ? String(localized: "Preparing") : "")
            if music.playerDisplay.showsArtist, !playsSharedStream,
               let artist = music.playback.track?.artist, !artist.isEmpty {
                Text(artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .frame(maxWidth: maxWidth)
    }

    private var playing: Bool {
        if playsSharedStream { return soundShare.isPlaying }
        if case .playing = music.playback { return true }
        return false
    }

    private var preparing: Bool {
        if playsSharedStream { return soundShare.isBuffering }
        if case .preparing = music.playback { return true }
        return false
    }

    private func playOrPause() {
        if playsSharedStream { _ = soundShare.requestPlaying(!soundShare.isPlaying) }
        else if music.playback.track != nil { music.togglePause() }
        else { music.next() }
    }

}

private struct MusicPlaybackOrderControls: View {
    let shuffled: Bool
    let repeatMode: MusicRepeatMode
    let toggleShuffle: () -> Void
    let setRepeatMode: (MusicRepeatMode) -> Void

    var body: some View {
        HStack(spacing: 1) {
            playerIcon(String(localized: "Shuffle"), symbol: "shuffle",
                       selected: shuffled, action: toggleShuffle)
                .accessibilityValue(shuffled ? String(localized: "On") : String(localized: "Off"))
                .accessibilityAddTraits(shuffled ? .isSelected : [])
            playerIcon(String(localized: "Repeat · \(repeatLabel)"), symbol: repeatMode == .track ? "repeat.1" : "repeat",
                       selected: repeatMode != .off) {
                switch repeatMode {
                case .off: setRepeatMode(.playlist)
                case .playlist: setRepeatMode(.track)
                case .track: setRepeatMode(.off)
                }
            }
            .accessibilityAddTraits(repeatMode == .off ? [] : .isSelected)
        }
        .padding(.horizontal, 4)
        .background(.primary.opacity(0.06), in: .capsule)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(String(localized: "Playback Order"))
    }

    private var repeatLabel: String {
        switch repeatMode {
        case .track: String(localized: "Title")
        case .playlist: String(localized: "Current Playlist or Queue")
        case .off: String(localized: "Off")
        }
    }
}

private struct MusicProgressControl: View {
    let music: MusicLibrary
    let playing: Bool
    let showsTimes: Bool
    @State private var windowActive = NSApp.keyWindow != nil
    @State private var target: Double?
    @FocusState private var seekingFocused: Bool
    @State private var pausedPosition: MusicPlaybackPosition?

    var body: some View {
        Group {
            if playing && windowActive {
                TimelineView(.periodic(from: .now, by: 1)) { _ in progress(music.position()) }
            } else {
                progress(pausedPosition ?? music.position())
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            windowActive = true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            windowActive = false
        }
        .onChange(of: playing) { _, _ in pausedPosition = nil }
        .onReceive(music.playbackPositionChanged) {
            pausedPosition = music.position()
        }
    }

    private func progress(_ position: MusicPlaybackPosition) -> some View {
        HStack(spacing: 8) {
            if showsTimes {
                Text(clock(target ?? position.elapsed))
                    .frame(minWidth: 36, alignment: .trailing)
                    .accessibilityHidden(true)
            }
            if let duration = position.duration, duration.isFinite, duration > 0 {
                seekTrack(position, duration: duration)
            } else {
                Capsule().fill(.secondary.opacity(0.25)).frame(height: 3)
                    .accessibilityLabel(String(localized: "Playback Position Unavailable"))
            }
            if showsTimes {
                Text(position.duration.map(clock) ?? "—")
                    .frame(minWidth: 36, alignment: .leading)
                    .accessibilityHidden(true)
            }
        }
        .font(.caption.monospacedDigit())
        .foregroundStyle(.secondary)
        .frame(minHeight: 18)
    }

    private func seekTrack(_ position: MusicPlaybackPosition, duration: Double) -> some View {
        let elapsed = min(duration, max(0, target ?? position.elapsed))
        return GeometryReader { geometry in
            let width = max(1, geometry.size.width)
            let fraction = elapsed / duration
            ZStack(alignment: .leading) {
                Capsule().fill(.secondary.opacity(0.22)).frame(height: 3)
                Capsule().fill(MaxMusicPalette.accent).frame(width: width * fraction, height: 3)
                Circle().fill(MaxMusicPalette.accent).frame(width: 8, height: 8)
                    .offset(x: max(0, width - 8) * fraction)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { target = duration * min(1, max(0, $0.location.x / width)) }
                .onEnded {
                    music.seek(to: duration * min(1, max(0, $0.location.x / width)))
                    target = nil
                })
        }
        .frame(height: 18)
        .focusable()
        .focused($seekingFocused)
        .onKeyPress(.leftArrow) { music.seek(to: elapsed - 5); return .handled }
        .onKeyPress(.rightArrow) { music.seek(to: elapsed + 5); return .handled }
        .overlay {
            if seekingFocused {
                RoundedRectangle(cornerRadius: 4).strokeBorder(MaxMusicPalette.accent, lineWidth: 1)
                    .padding(-2)
                    .allowsHitTesting(false)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(String(localized: "Playback Position"))
        .accessibilityValue(String(localized: "\(clock(elapsed)) of \(clock(duration))"))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: music.seek(to: elapsed + 5)
            case .decrement: music.seek(to: elapsed - 5)
            @unknown default: break
            }
        }
        .disabled(!position.canSeek)
    }

    private func clock(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0, seconds <= 86_400 else { return "—" }
        let value = Int(seconds)
        if value >= 3600 { return String(format: "%d:%02d:%02d", value / 3600, value / 60 % 60, value % 60) }
        return String(format: "%d:%02d", value / 60, value % 60)
    }
}

private struct MusicVolumeControl: View {
    @ObservedObject var music: MusicLibrary
    @State private var showingVolume = false

    var body: some View {
        playerIcon(String(localized: "Volume and Stop"), symbol: symbol, selected: showingVolume) {
            showingVolume.toggle()
        }
            .accessibilityValue(music.isMuted ? String(localized: "Muted") : volumeLabel)
            .popover(isPresented: $showingVolume, arrowEdge: .top) {
                HStack(spacing: 10) {
                    musicIcon(music.isMuted ? String(localized: "Unmute") : String(localized: "Mute"), symbol: symbol, action: music.toggleMute)
                    Slider(value: Binding(get: { music.volume }, set: music.setVolume), in: 0...1)
                        .accessibilityLabel(String(localized: "Playback Volume"))
                        .accessibilityValue(volumeLabel)
                    musicIcon(String(localized: "Stop Playback"), symbol: "stop.fill") { music.stop(); showingVolume = false }
                        .disabled(music.playback.track == nil)
                }
                .padding(10)
                .frame(width: 210)
            }
    }

    private var volumeLabel: String { "\(Int((music.volume * 100).rounded())) %" }

    private var symbol: String {
        if music.isMuted || music.volume == 0 { return "speaker.slash" }
        return music.volume > 0.5 ? "speaker.wave.2" : "speaker.wave.1"
    }
}

private func playerIcon(_ title: String, symbol: String,
                        selected: Bool = false, action: @escaping () -> Void) -> some View {
    Button(action: action) {
        Image(systemName: symbol)
            .font(MusicPlayerMetrics.symbolFont)
            .frame(width: MusicPlayerMetrics.buttonWidth, height: MusicPlayerMetrics.buttonHeight)
            .contentShape(.rect)
            .accessibilityLabel(title)
    }
    .buttonStyle(MusicPlayerButtonStyle(selected: selected))
    .help(title)
}

struct MusicPlayerButtonStyle: ButtonStyle {
    let selected: Bool
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(isEnabled ? (selected ? Color(nsColor: .controlAccentColor) : .primary) : .secondary)
            .background(configuration.isPressed ? Color.primary.opacity(0.08) : .clear,
                        in: RoundedRectangle(cornerRadius: 7))
    }
}

func musicIcon(_ title: String, symbol: String, active: Bool = false, action: @escaping () -> Void) -> some View {
    Button(action: action) {
        Image(systemName: symbol)
            .accessibilityLabel(title)
            .frame(width: 30, height: 32)
            .foregroundStyle(active ? MaxMusicPalette.accent : .primary)
            .background(active ? MaxMusicPalette.highlight : Color.clear,
                        in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
    }
    .buttonStyle(.borderless)
    .help(title)
}
