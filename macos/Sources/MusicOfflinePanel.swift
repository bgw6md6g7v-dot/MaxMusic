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
                        .accessibilityLabel("Progression du téléchargement")
                }
                Button("Annuler", action: cancel).help("Annuler le téléchargement")
            } else if available < playlist.tracks.count {
                Button(available == 0 ? "Télécharger" : "Compléter", action: download)
                    .disabled(offline.progress?.isBusy == true)
                    .help("Conserver les titres sur ce Mac pour les lire sans connexion")
            }
            if available > 0 && offline.progress?.isBusy != true {
                musicIcon("Retirer les téléchargements", symbol: "trash") { confirmRemoval = true }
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
        .confirmationDialog("Retirer les fichiers hors ligne ?", isPresented: $confirmRemoval, titleVisibility: .visible) {
            Button("Retirer les fichiers", role: .destructive) { remove(); refreshAvailability() }
        } message: {
            Text("Les titres restent dans la bibliothèque. La copie hors ligne est commune aux playlists qui utilisent les mêmes titres.")
        }
    }

    private var status: String {
        if let current {
            switch current.phase {
            case .queued: return "Téléchargement en attente"
            case .downloading: return "\(current.completed) sur \(current.total) téléchargés"
            case .failed: return current.message ?? "Téléchargement incomplet"
            case .completed, .cancelled: break
            }
        }
        if available == playlist.tracks.count { return "Disponible hors ligne" }
        return available == 0 ? "Non téléchargée" : "\(available) titres sur \(playlist.tracks.count) hors ligne"
    }

    private func refreshAvailability() {
        available = offline.downloadedCount(in: playlist.tracks)
    }
}
