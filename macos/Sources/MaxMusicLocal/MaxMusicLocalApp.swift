import AppKit
import AVFAudio

import SwiftUI
import UniformTypeIdentifiers

@main
struct MaxMusicLocalApp: App {
    @StateObject private var player = LocalPlayer(queueFile: FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("MaxMusic Local/Queue.json"))
    @State private var importing = false

    var body: some Scene {
        Window("MaxMusic", id: "player") {
            LocalMusicView(player: player, importing: $importing)
                .frame(minWidth: 450, minHeight: 360)
        }
        .defaultSize(width: 720, height: 480)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Ajouter des fichiers audio…") { importing = true }
                    .keyboardShortcut("o")
            }
        }
    }
}

private struct LocalMusicView: View {
    @ObservedObject var player: LocalPlayer
    @Binding var importing: Bool
    @State private var editing: LocalTrack?
    @State private var query = ""

    var body: some View {
        VStack(spacing: 0) {
            if player.tracks.isEmpty {
                ContentUnavailableView {
                    Label("Bibliothèque vide", systemImage: "music.note.list")
                } description: {
                    Text("Ajoutez des fichiers audio pour commencer.")
                } actions: {
                    Button("Ajouter des fichiers…") { importing = true }
                        .buttonStyle(.borderedProminent)
                }
            } else {
                let matches = player.matchingTracks(query)
                if matches.isEmpty {
                    ContentUnavailableView.search(text: query)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    trackList(matches)
                }
                Divider()
                playerControls
                    .padding(14)
            }
        }
        .searchable(text: $query, placement: .toolbar, prompt: "Rechercher un titre")
        .toolbar {
            Button("Ajouter des fichiers audio…", systemImage: "plus") { importing = true }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.audio], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls):
                let previousCount = player.tracks.count
                player.add(urls)
                if player.tracks.count > previousCount { query = "" }
            case .failure(let error): player.error = error.localizedDescription
            }
        }
        .alert("MaxMusic", isPresented: Binding(get: { player.error != nil }, set: { if !$0 { player.error = nil } })) {
            Button("Fermer", role: .cancel) { player.error = nil }
        } message: { Text(player.error ?? "") }
        .sheet(item: $editing) { track in
            ExcerptView(track: track)
        }
    }

    private func trackList(_ tracks: [LocalTrack]) -> some View {
        List(tracks) { track in
            HStack(spacing: 12) {
                Button {
                    player.play(track)
                } label: {
                    Label(track.title, systemImage: player.current == track ? "waveform" : "play.circle")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.borderless)
                .help("Lire « \(track.title) »")
                .lineLimit(1)
                Menu {
                    Button("Exporter un extrait…") { editing = track }
                    Button("Retirer de la file", role: .destructive) { player.remove(track) }
                } label: {
                    Label("Options pour \(track.title)", systemImage: "ellipsis.circle")
                        .labelStyle(.iconOnly)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
        }
    }

    private var playerControls: some View {
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                Text(player.current?.title ?? "Aucun titre en cours").lineLimit(1).font(.headline)
                Spacer()
                Button("Précédent", systemImage: "backward.end.fill") { player.move(-1) }
                    .disabled(player.current == nil)
                Button(player.isPlaying ? "Pause" : "Lire", systemImage: player.isPlaying ? "pause.fill" : "play.fill") {
                    player.togglePlayback()
                }
                .buttonStyle(.borderedProminent)
                Button("Suivant", systemImage: "forward.end.fill") { player.move(1) }
                    .disabled(player.current == nil)
                Toggle("Répéter le titre", systemImage: "repeat.1", isOn: $player.repeatTrack)
                    .toggleStyle(.button)
            }
            .labelStyle(.iconOnly)
            if player.duration > 0 {
                TimelineView(.periodic(from: .now, by: player.isPlaying ? 0.25 : 3_600)) { _ in
                    HStack(spacing: 10) {
                        Text(Self.time(player.position)).monospacedDigit()
                        Slider(value: Binding(get: { player.position }, set: { player.seek($0) }),
                               in: 0...max(0.001, player.duration)) {
                            Text("Position de lecture")
                        }
                        .labelsHidden()
                        Text(Self.time(player.duration)).monospacedDigit()
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
        }
    }

    private static func time(_ seconds: Double) -> String {
        let seconds = Int(seconds.rounded(.down))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

private struct ExcerptView: View {
    let track: LocalTrack
    @Environment(\.dismiss) private var dismiss
    @State private var start: Double = 0
    @State private var end: Double = 0
    @State private var duration: Double?
    @State private var exporting = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Exporter un extrait").font(.headline)
            Text(track.title).foregroundStyle(.secondary).lineLimit(1)
            if let duration {
                LabeledContent("Durée") { Text("\(duration, format: .number.precision(.fractionLength(2))) s") }
                TextField("Début (secondes)", value: $start, format: .number)
                TextField("Fin (secondes)", value: $end, format: .number)
            } else if error == nil {
                ProgressView().controlSize(.small)
            }
            if let error { Text(error).font(.callout).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Fermer", role: .cancel) { dismiss() }.disabled(exporting)
                Button("Enregistrer la copie…", action: export)
                    .buttonStyle(.borderedProminent)
                    .disabled(exporting || duration == nil || start < 0 || end <= start || end > (duration ?? 0) + 0.001)
            }
        }
        .padding(20)
        .frame(width: 360)
        .interactiveDismissDisabled(exporting)
        .task {
            do {
                let value = try AVAudioPlayer(contentsOf: track.url).duration
                duration = value
                end = value
            } catch { self.error = error.localizedDescription }
        }
    }

    private func export() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.mpeg4Audio]
        panel.nameFieldStringValue = track.title + " - EXTRAIT.m4a"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let range = (start, end)
        exporting = true
        error = nil
        Task { @MainActor in
            defer { exporting = false }
            do {
                try await AudioExcerpt.write(from: track.url, to: url, start: range.0, end: range.1)
                dismiss()
            } catch { self.error = error.localizedDescription }
        }
    }
}
