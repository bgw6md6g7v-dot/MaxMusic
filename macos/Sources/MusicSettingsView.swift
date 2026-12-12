import AppKit
import SwiftUI

@MainActor
struct MusicSettingsView: View {
    private enum Pane: CaseIterable {
        case general, playback

        var symbol: String {
            switch self {
            case .general: "gearshape"
            case .playback: "play.circle"
            }
        }
    }

    private struct Preferences {
        var repeatMode: MusicRepeatMode
        var shuffled: Bool
        var volume: Double
        var muted: Bool
        var autoplay: Bool

        @MainActor
        init(library: MusicLibrary) {
            repeatMode = library.repeatMode
            shuffled = library.shuffleEnabled
            volume = library.volume
            muted = library.isMuted
            autoplay = library.autoplayEnabled
        }
    }

    @Environment(\.locale) private var locale
    @Environment(\.dismiss) private var dismiss
    @State private var pane: Pane = .general
    @State private var original: Preferences
    @State private var draft: Preferences
    @State private var display: MusicPlayerDisplay
    private let music: MusicLibrary

    init(music: MusicLibrary) {
        self.music = music
        let current = Preferences(library: music)
        _original = State(initialValue: current)
        _draft = State(initialValue: current)
        _display = State(initialValue: music.playerDisplay)
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 8) {
                Text(title(for: pane))
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                HStack(spacing: 6) {
                    ForEach(Pane.allCases, id: \.self) { item in
                        Button { pane = item } label: {
                            VStack(spacing: 3) {
                                Image(systemName: item.symbol)
                                    .font(.system(size: 20, weight: .medium))
                                    .frame(height: 22)
                                Text(title(for: item)).font(.caption)
                            }
                            .frame(width: 74, height: 45)
                            .background(pane == item ? Color.primary.opacity(0.08) : .clear,
                                        in: .rect(cornerRadius: 9))
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(pane == item ? .isSelected : [])
                    }
                }
            }
            .padding(.top, 8)
            .padding(.bottom, 10)

            Divider()

            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 12) {
                switch pane {
                case .general:
                    GridRow {
                        rowLabel(text("Répétition :", "Repeat:"))
                        Picker(text("Répétition", "Repeat"), selection: $draft.repeatMode) {
                            Text(text("Désactivée", "Off")).tag(MusicRepeatMode.off)
                            Text(text("Morceau", "Song")).tag(MusicRepeatMode.track)
                            Text(text("File d’attente", "Queue")).tag(MusicRepeatMode.playlist)
                        }
                        .labelsHidden()
                        .frame(width: 175)
                    }
                    GridRow {
                        rowLabel(text("Ordre de lecture :", "Playback order:"))
                        Toggle(text("Mélanger les morceaux", "Shuffle songs"), isOn: $draft.shuffled)
                            .toggleStyle(.checkbox)
                    }
                    GridRow(alignment: .firstTextBaseline) {
                        rowLabel(text("Barre de lecture :", "Player bar:"))
                        VStack(alignment: .leading, spacing: 9) {
                            Toggle(text("Afficher l’artiste", "Show artist"), isOn: $display.showsArtist)
                            Toggle(text("Afficher le temps écoulé et la durée", "Show elapsed time and duration"),
                                   isOn: $display.showsTimes)
                        }
                        .toggleStyle(.checkbox)
                    }
                case .playback:
                    GridRow {
                        rowLabel(text("Volume :", "Volume:"))
                        HStack(spacing: 10) {
                            Slider(value: Binding(get: { draft.volume }, set: { changeVolume($0) }), in: 0...1) {
                                Text(text("Volume de lecture", "Playback volume"))
                            }
                            .labelsHidden()
                            .frame(width: 175)
                            .accessibilityValue(draft.volume.formatted(.percent.precision(.fractionLength(0))))
                            Text(draft.volume, format: .percent.precision(.fractionLength(0)))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                        }
                    }
                    GridRow {
                        Color.clear.frame(width: 164, height: 0).accessibilityHidden(true)
                        Toggle(text("Couper le son", "Mute sound"), isOn: $draft.muted)
                            .toggleStyle(.checkbox)
                    }
                    GridRow(alignment: .firstTextBaseline) {
                        rowLabel(text("Lecture automatique :", "Autoplay:"))
                        VStack(alignment: .leading, spacing: 5) {
                            Toggle(text("Continuer à la fin de la file", "Continue after the queue"),
                                   isOn: $draft.autoplay)
                                .toggleStyle(.checkbox)
                            Text(text("Enchaîne les morceaux disponibles hors ligne dans la bibliothèque.",
                                      "Continues with songs available offline in the library."))
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .padding(.top, 24)
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            Divider()

            HStack(spacing: 8) {
                Spacer()
                Button(text("Annuler", "Cancel"), action: close)
                    .keyboardShortcut(.cancelAction)
                Button("OK", action: apply)
                    .keyboardShortcut(.defaultAction)
            }
            .controlSize(.large)
            .padding(.horizontal, 16)
            .padding(.vertical, 11)
        }
        .frame(width: 650, height: 408)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear { display = music.playerDisplay }
    }

    private func title(for item: Pane) -> String {
        switch item {
        case .general: text("Général", "General")
        case .playback: text("Lecture", "Playback")
        }
    }

    private func text(_ french: String, _ english: String) -> String {
        locale.language.languageCode == .french ? french : english
    }

    private func rowLabel(_ title: String) -> some View {
        Text(title)
            .frame(width: 164, alignment: .trailing)
            .accessibilityHidden(true)
    }

    private func changeVolume(_ value: Double) {
        draft.volume = value
        if value > 0 { draft.muted = false }
    }

    private func apply() {
        if draft.repeatMode != original.repeatMode { music.setRepeatMode(draft.repeatMode) }
        if draft.shuffled != original.shuffled, draft.shuffled != music.shuffleEnabled { music.toggleShuffle() }
        let changedVolume = draft.volume != original.volume
        if changedVolume { music.setVolume(draft.volume) }
        if changedVolume || draft.muted != original.muted {
            if draft.muted != music.isMuted { music.toggleMute() }
        }
        if draft.autoplay != original.autoplay { music.setAutoplayEnabled(draft.autoplay) }
        music.setPlayerDisplay(display)
        close()
    }

    private func close() {
        let current = Preferences(library: music)
        original = current
        draft = current
        display = music.playerDisplay
        dismiss()
    }

}
