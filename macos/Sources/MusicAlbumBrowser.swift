import AVFAudio
import AVFoundation
import SwiftUI

struct MusicAlbumBrowser<PlaylistRows: View, PlaylistDetail: View>: View {
    let tracks: [MusicTrack]
    let music: MusicLibrary
    @Binding var openedID: String?
    let showsPlaylistDetail: Bool
    @ViewBuilder var playlistRows: () -> PlaylistRows
    @ViewBuilder var playlistDetail: () -> PlaylistDetail
    @State private var groups: [Album] = []
    @State private var loading = true

    private struct Album: Identifiable {
        var id: String { name }
        let name: String
        let tracks: [MusicTrack]
    }

    var body: some View {
        Group {
            if showsPlaylistDetail {
                playlistDetail()
            } else if let opened = groups.first(where: { $0.id == openedID }) {
                VStack(alignment: .leading, spacing: 10) {
                    Button(String(localized: "Albums and Playlists"), systemImage: "chevron.left") { openedID = nil }
                        .buttonStyle(.borderless)
                    HStack {
                        Text(opened.name).font(.headline).accessibilityAddTraits(.isHeader)
                        Spacer()
                        Button(String(localized: "Play Album"), systemImage: "play.fill") { music.playCollection(opened.tracks) }
                    }
                    albumTracks(opened)
                }
            } else {
                MusicListRows(title: String(localized: "Albums and Playlists")) {
                    Section {
                        albumRows
                    } header: {
                        sectionHeading("Albums")
                    }
                    Section {
                        playlistRows()
                    } header: {
                        sectionHeading("Playlists")
                    }
                }
            }
        }
        .task(id: tracks) { await loadAlbums() }
    }

    @ViewBuilder private var albumRows: some View {
        if loading && groups.isEmpty {
            ProgressView(String(localized: "Loading albums…"))
                .controlSize(.small)
                .musicListRow()
        } else if groups.isEmpty {
            Text(String(localized: "No Albums"))
                .foregroundStyle(.secondary)
                .musicListRow()
        } else {
            ForEach(groups) { album in
                let count = album.tracks.count
                let detail = count == 1 ? String(localized: "1 song") : String(localized: "\(count) songs")
                Button { openedID = album.id } label: {
                    MusicListRowLabel(title: album.name, showsDisclosure: true) {
                        MusicListGlyph(symbol: "square.stack")
                    } detail: {
                        Text(detail)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(album.name)
                .accessibilityValue(detail)
                .musicListRow()
            }
        }
    }

    private func sectionHeading(_ title: String) -> some View {
        Text(title)
            .font(.headline)
            .foregroundStyle(.primary)
            .padding(.horizontal, MusicListStyle.inset)
            .accessibilityAddTraits(.isHeader)
    }

    private func albumTracks(_ album: Album) -> some View {
        MusicListRows(title: album.name) {
            ForEach(album.tracks) { track in
                Button {
                    music.playCollection(album.tracks, startAt: track.id)
                } label: {
                    MusicListRowLabel(title: track.title) {
                        MusicListGlyph(symbol: "play")
                    } detail: {
                        if let artist = track.artist { Text(artist) }
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(String(localized: "Play \(track.title)"))
                .contextMenu {
                    Button(String(localized: "Play Next"), action: { music.playNext(track) })
                    Button(String(localized: "Add to Queue"), action: { music.addToQueue(track) })
                }
                .musicListRow()
            }
        }
    }

    @MainActor private func loadAlbums() async {
        loading = true
        var collected: [String: [MusicTrack]] = [:]
        for track in tracks {
            guard !Task.isCancelled else { return }
            guard let file = music.offline.file(for: track.id) else { continue }
            let options = MusicTools.isMPEG4(file) ? [AVURLAssetOverrideMIMETypeKey: "audio/mp4"] : nil
            let asset = AVURLAsset(url: file, options: options)
            guard let tags = try? await asset.load(.commonMetadata),
                  let item = AVMetadataItem.metadataItems(from: tags, filteredByIdentifier: .commonIdentifierAlbumName).first,
                  let name = (try? await item.load(.stringValue))?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty else { continue }
            collected[String(name.prefix(300)), default: []].append(track)
        }
        guard !Task.isCancelled else { return }
        groups = collected.map { .init(name: $0.key, tracks: $0.value) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        if let openedID, !groups.contains(where: { $0.id == openedID }) { self.openedID = nil }
        loading = false
    }
}
