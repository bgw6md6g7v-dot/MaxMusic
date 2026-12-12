import SwiftUI

struct MusicOfflinePanel: View {
    let playlist: MusicPlaylist
    @ObservedObject var offline: MusicOfflineDownloads
    let download: () -> Void
    let cancel: () -> Void
    let remove: () -> Void

    @State private var available = 0
    @State private var confirmRemoval = false

    private var current: MusicOfflineProgress? {
        guard let progress = offline.progress, progress.playlistID == playlist.id else { return nil }
        return progress
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: available == playlist.tracks.count ? "checkmark.circle.fill" : "arrow.down.circle")
                .foregroundStyle(available == playlist.tracks.count ? MaxMusicPalette.accent : .secondary)
                .accessibilityHidden(true)
            Text(status).font(.callout).lineLimit(2)
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
            if let current, current.isBusy {
                if current.phase == .downloading {
                    ProgressView(value: Double(current.completed), total: Double(max(1, current.total)))
                        .frame(width: 62)
                        .accessibilityLabel(String(localized: "Download Progress"))
                }
                Button(String(localized: "Cancel"), action: cancel).help(String(localized: "Cancel Download"))
            } else if available < playlist.tracks.count {
                Button(available == 0 ? String(localized: "Download") : String(localized: "Download Remaining Tracks"), action: download)
                    .disabled(offline.progress?.isBusy == true)
                    .help(String(localized: "Keep the tracks on this Mac to play them offline"))
            }
            if available > 0 && offline.progress?.isBusy != true {
                musicIcon(String(localized: "Remove Downloads"), symbol: "trash") { confirmRemoval = true }
            }
        }
        .padding(.horizontal, 10)
        .frame(minHeight: 37)
        .background(MaxMusicPalette.rail, in: .rect(cornerRadius: 9))
        .task(id: playlist) { refreshAvailability() }
        .onChange(of: offline.progress) { old, next in
            if old?.playlistID != next?.playlistID || next?.isBusy != true {
                refreshAvailability()
            }
        }
        .confirmationDialog(String(localized: "Remove Offline Files?"), isPresented: $confirmRemoval, titleVisibility: .visible) {
            Button(String(localized: "Remove Files"), role: .destructive) { remove(); refreshAvailability() }
        } message: {
            Text(String(localized: "Tracks stay in the library. Playlists with the same tracks share the offline copy."))
        }
    }

    private var status: String {
        if let current {
            switch current.phase {
            case .queued: return String(localized: "Download Pending")
            case .downloading: return String(localized: "\(current.completed) of \(current.total) downloaded")
            case .failed: return current.message ?? String(localized: "Download Incomplete")
            case .completed, .cancelled: break
            }
        }
        if available == playlist.tracks.count { return String(localized: "Available Offline") }
        return available == 0 ? String(localized: "Not Downloaded") : String(localized: "\(available) of \(playlist.tracks.count) tracks offline")
    }

    private func refreshAvailability() {
        available = offline.downloadedCount(in: playlist.tracks)
    }
}
