import SwiftUI

struct MusicQueueView: View {
    @ObservedObject var music: MusicLibrary
    @ObservedObject private var collection: MusicCollection
    @Environment(\.locale) private var locale
    @State private var showsHistory = false
    @State private var confirmsHistoryClear = false
    init(music: MusicLibrary) {
        self.music = music
        collection = music.collection
    }

    var body: some View {
        playbackPanel.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var playbackPanel: some View {
        let count = music.upcomingCount
        let french = locale.language.languageCode == .french
        let autoplay = french ? "Lecture automatique" : "AutoPlay"
        let crossfade = french ? "Fondu enchaîné" : "Crossfade"
        let history = french ? "Historique" : "History"
        let queue = french ? "À suivre" : "Playing Next"
        let clear = french ? "Effacer" : "Clear"

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    music.setAutoplayEnabled(!music.autoplayEnabled)
                } label: {
                    panelOption(french ? "Lecture auto." : "AutoPlay", symbol: "infinity",
                                selected: music.autoplayEnabled)
                }
                .accessibilityLabel(autoplay)
                .accessibilityAddTraits(music.autoplayEnabled ? .isSelected : [])
                .help(french ? "Continuer avec des morceaux hors ligne après la fin de la file" :
                      "Continue with offline songs after the queue ends")
                .disabled(!music.canAutoplay)

                panelOption(french ? "Fondu" : "Crossfade",
                            symbol: "arrow.left.and.right.righttriangle.left.righttriangle.right")
                    .foregroundStyle(.tertiary)
                    .accessibilityLabel(crossfade)
                    .accessibilityValue(french ? "Indisponible" : "Unavailable")
                    .help(french ? "Fondu enchaîné indisponible" : "Crossfade unavailable")
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 8)
            .padding(.top, 8)

            HStack(spacing: 5) {
                ViewThatFits(in: .horizontal) {
                    Text(showsHistory ? history : (french ? "Reprendre la lecture" : "Continue Playing"))
                        .fixedSize()
                    Text(showsHistory ? history : queue)
                        .lineLimit(1)
                }
                .font(.system(size: 15, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 4)
                if showsHistory || !collection.history.isEmpty {
                    let destination = showsHistory ? queue : history
                    Button {
                        showsHistory.toggle()
                    } label: {
                        Image(systemName: showsHistory ? "list.bullet" : "clock.arrow.circlepath")
                            .frame(width: 24, height: 26)
                            .contentShape(.rect)
                    }
                    .accessibilityLabel(destination)
                    .buttonStyle(.borderless)
                    .help(destination)
                }
                Button(clear) {
                    if showsHistory { confirmsHistoryClear = true }
                    else { music.clearQueue() }
                }
                .buttonStyle(.borderless)
                .fixedSize()
                .disabled(showsHistory ? collection.history.isEmpty : count == 0)
            }
            .padding(.leading, 7)
            .padding(.trailing, 13)
            .frame(height: 32, alignment: .bottom)
            .padding(.bottom, 12)
            Divider()

            if showsHistory, !collection.history.isEmpty {
                historyList
            } else if count == 0 || showsHistory {
                Spacer(minLength: 0)
            } else {
                queueList(count: count)
            }
        }
        .overlay {
            if showsHistory ? collection.history.isEmpty : count == 0 {
                let message = showsHistory ?
                    (french ? "Aucune écoute récente." : "No recently played songs.") :
                    (french ? "Il n’y a aucun titre dans la file d’attente." : "There’s no music in the queue.")
                Text(message)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 165)
                    .padding(.horizontal, 10)
                    .padding(.top, 26)
                    .allowsHitTesting(false)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(MusicPlaybackPanel.queue.title(in: locale))
        .confirmationDialog(french ? "Effacer l’historique d’écoute ?" : "Clear listening history?",
                            isPresented: $confirmsHistoryClear, titleVisibility: .visible) {
            Button(clear, role: .destructive, action: collection.clearHistory)
        }
    }

    private var historyList: some View {
        List(collection.history) { entry in
            Button {
                music.play(entry.track)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.track.title).lineLimit(1)
                    if let artist = entry.track.artist {
                        Text(artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .contextMenu {
                Button(locale.language.languageCode == .french ? "Retirer de l’historique" : "Remove from History",
                       role: .destructive) { collection.removeFromHistory(entry.id) }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
    }

    private func panelOption(_ title: String, symbol: String, selected: Bool = false) -> some View {
        ViewThatFits(in: .horizontal) {
            Label(title, systemImage: symbol).fixedSize()
            Image(systemName: symbol)
        }
            .font(.system(size: 13))
            .padding(.horizontal, 4)
            .frame(maxWidth: .infinity, minHeight: 36)
            .background(selected ? MaxMusicPalette.highlight : .primary.opacity(0.06), in: .capsule)
            .contentShape(.capsule)
    }

    private func queueList(count: Int) -> some View {
        List {
            ForEach(0..<count, id: \.self) { index in
                if let track = music.upcomingTrack(at: index) { row(track, at: index, count: count) }
            }
            .onMove(perform: music.moveQueue)
            .onDelete(perform: music.removeFromQueue)
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .accessibilityLabel(locale.language.languageCode == .french ? "Titres à suivre" : "Upcoming tracks")
    }

    private func row(_ track: MusicTrack, at index: Int, count: Int) -> some View {
        let french = locale.language.languageCode == .french
        return HStack(spacing: 8) {
            Button {
                music.playQueuedTrack(at: index)
            } label: {
                HStack(spacing: 8) {
                    MusicCover(id: track.artworkID, symbol: "music.note", size: 31, load: music.artworkImage)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(track.title).font(.system(size: 13, weight: .medium)).lineLimit(1)
                        if let artist = track.artist {
                            Text(artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(french ? "Lire \(track.title)" : "Play \(track.title)")
            .help(track.title)
            Menu {
                Button(french ? "Lire maintenant" : "Play now", systemImage: "play.fill") { music.playQueuedTrack(at: index) }
                Button(french ? "Monter" : "Move up", systemImage: "arrow.up") { music.moveQueue(from: IndexSet(integer: index), to: index - 1) }
                    .disabled(index == 0)
                Button(french ? "Descendre" : "Move down", systemImage: "arrow.down") { music.moveQueue(from: IndexSet(integer: index), to: index + 2) }
                    .disabled(index + 1 == count)
                Divider()
                Button(french ? "Retirer de la file" : "Remove from Queue", systemImage: "minus.circle", role: .destructive) {
                    music.removeFromQueue(at: IndexSet(integer: index))
                }
            } label: {
                Label(french ? "Déplacer ou retirer \(track.title)" : "Move or remove \(track.title)", systemImage: "ellipsis")
                    .labelStyle(.iconOnly).frame(width: 26, height: 32)
            }
            .menuIndicator(.hidden)
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
        .frame(minHeight: 34)
    }
}
