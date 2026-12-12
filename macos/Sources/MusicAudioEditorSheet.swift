import SwiftUI

struct MusicAudioEditorSheet: View {
    struct PlaylistReference: Identifiable {
        let id: UUID
        let name: String
    }

    private enum WaveformState {
        case loading
        case ready([Float])
        case unavailable
    }

    let title: String
    let downloaded: Bool
    let playlists: [PlaylistReference]
    let load: @MainActor () async throws -> MusicSavedAudioEdit
    let save: @MainActor ([MusicAudioCut]) async throws -> Void
    let restore: @MainActor () throws -> Void
    let finish: (String?) -> Void
    let openPlaylist: (UUID) -> Void
    var loadWaveform: (@MainActor () async throws -> [Float])? = nil
    var preview: MusicAudioPreview? = nil

    @State private var original: MusicSavedAudioEdit?
    @State private var waveform: WaveformState = .loading
    @State private var cuts: [MusicAudioCut] = []
    @State private var selectedCut: MusicAudioCut?
    @State private var draftStart = ""
    @State private var draftEnd = ""
    @State private var message: String?
    @State private var pendingSave: [MusicAudioCut]?

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            VStack(alignment: .leading, spacing: 4) {
                Label(String(localized: "Trim Audio"), systemImage: "scissors")
                    .font(.title3.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Text(title)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help(title)
            }

            ScrollView {
                details
                    .padding(.vertical, 2)
            }
            .defaultScrollAnchor(.top)
            .frame(maxHeight: original == nil ? 150 : 355)
            .disabled(pendingSave != nil)

            Divider()
            HStack(spacing: 10) {
                if pendingSave != nil {
                    ProgressView().controlSize(.small)
                    Text(String(localized: "Saving…")).foregroundStyle(.secondary)
                } else if original?.cuts.isEmpty == false {
                    Button(String(localized: "Restore Original"), action: restoreOriginal)
                        .musicActionStyle()
                }
                Spacer(minLength: 0)
                Button(original == nil ? String(localized: "Close") : String(localized: "Cancel")) {
                    preview?.stop()
                    finish(nil)
                }
                .musicActionStyle()
                .keyboardShortcut(.cancelAction)
                .disabled(pendingSave != nil)
                if let original {
                    Button(String(localized: "Save")) {
                        preview?.stop()
                        pendingSave = cuts
                    }
                    .musicActionStyle(prominent: true)
                    .keyboardShortcut(.defaultAction)
                    .disabled(pendingSave != nil || cuts == original.cuts)
                }
            }
        }
        .padding(22)
        .frame(width: 558)
        .background(MaxMusicPalette.backdrop)
        .tint(MaxMusicPalette.accent)
        .interactiveDismissDisabled(pendingSave != nil)
        .onDisappear { preview?.stop() }
        .task {
            guard downloaded else { return }
            do {
                let edit = try await load()
                guard !Task.isCancelled else { return }
                original = edit
                cuts = edit.cuts.sorted { $0.start < $1.start }
                let initial = edit.cuts.first ?? MusicAudioCut(start: 0, end: min(15, edit.duration / 4))
                setSelection(initial)
                selectedCut = edit.cuts.first
            } catch {
                if !Task.isCancelled { message = error.localizedDescription }
                return
            }
        }
        .task(id: original != nil && pendingSave == nil) {
            guard original != nil, pendingSave == nil, case .loading = waveform else { return }
            guard let loadWaveform else {
                waveform = .unavailable
                return
            }
            do {
                let peaks = try await loadWaveform()
                if !Task.isCancelled { waveform = peaks.isEmpty ? .unavailable : .ready(peaks) }
            } catch {
                if !Task.isCancelled { waveform = .unavailable }
            }
        }
        .task(id: pendingSave) {
            guard let cuts = pendingSave else { return }
            defer { pendingSave = nil }
            message = nil
            do {
                if cuts.isEmpty {
                    try restore()
                } else {
                    try await save(cuts)
                }
                if !Task.isCancelled {
                    finish(cuts.isEmpty ? String(localized: "Original restored. Applies on next playback.") :
                        String(localized: "Edit saved. Applies on next playback."))
                }
            } catch {
                if !Task.isCancelled { message = error.localizedDescription }
            }
        }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let original {
                editor(for: original.duration)
            } else if !downloaded {
                Label(playlists.isEmpty ? String(localized: "Add the song to a playlist, then download the playlist.") :
                    String(localized: "Download the song from a playlist to edit the audio."), systemImage: "arrow.down.circle")
                    .fixedSize(horizontal: false, vertical: true)
            } else if message == nil {
                ProgressView(String(localized: "Reading duration…"))
                    .controlSize(.small)
            }

            if let message {
                Label(message, systemImage: "exclamationmark.circle")
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !playlists.isEmpty { playlistReferences }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func editor(for duration: Double) -> some View {
        let range = selection(for: duration)
        let renderedRange = range ?? MusicAudioCut(start: 0, end: duration)
        return VStack(alignment: .leading, spacing: 11) {
            timeline(duration: duration, range: renderedRange)
                .padding(7)
                .musicPanel(cornerRadius: 10)

            HStack(spacing: 10) {
                timeField(String(localized: "Start"), text: $draftStart)
                timeField(String(localized: "End"), text: $draftEnd)
                Spacer(minLength: 6)
                if let range {
                    Text(String(localized: "Selection · \(Self.format(range.end - range.start))"))
                        .foregroundStyle(.secondary)
                }
            }
            .font(.callout.monospacedDigit())
            if range == nil {
                Label(String(localized: "Enter a start and end time within the track."), systemImage: "exclamationmark.circle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            if let preview {
                AudioTrimTransport(preview: preview, duration: duration, selection: range, cuts: cuts)
            }

            HStack(spacing: 8) {
                Button(String(localized: "Remove Selection"), systemImage: "scissors") {
                    apply(range, keeping: false, duration: duration)
                }
                .musicActionStyle()
                .disabled(range == nil)
                .help(String(localized: "Remove the section between the two markers"))
                Button(String(localized: "Keep Selection"), systemImage: "crop") {
                    apply(range, keeping: true, duration: duration)
                }
                .musicActionStyle()
                .disabled(range == nil)
                .help(String(localized: "Remove everything before and after the selection"))
                Spacer(minLength: 4)
                Text(String(localized: "Remaining · \(Self.format(remaining(in: duration)))"))
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }

            if !cuts.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(String(localized: "Removed Sections"))
                        .font(.callout.weight(.semibold)).accessibilityAddTraits(.isHeader)
                    ForEach(cuts.indices, id: \.self) { index in
                        cutRow(cuts[index])
                    }
                }
            }
        }
        .onChange(of: draftStart) { _, _ in selectionChanged() }
        .onChange(of: draftEnd) { _, _ in selectionChanged() }
    }

    private func selectionChanged() {
        preview?.stop()
        message = nil
    }

    private func timeField(_ label: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).foregroundStyle(.secondary)
            TextField(label, text: text, prompt: Text("0:00"))
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .frame(width: 92)
                .help(String(localized: "Enter seconds or a time such as 1:15.250"))
        }
    }

    private func timeline(duration: Double, range: MusicAudioCut) -> some View {
        let peaks: [Float]
        if case .ready(let values) = waveform {
            peaks = values
        } else {
            peaks = []
        }
        return VStack(alignment: .leading, spacing: 5) {
            AudioTrimTimeline(
                peaks: peaks, duration: duration, selection: range, cuts: cuts, preview: preview,
                selectStart: { position in
                    let end = selection(for: duration)?.end ?? range.end
                    let limit = max(0, end - min(0.001, duration / 2))
                    setSelection(MusicAudioCut(start: min(position, limit), end: end))
                },
                selectEnd: { position in
                    let start = selection(for: duration)?.start ?? range.start
                    let limit = min(duration, start + min(0.001, duration / 2))
                    setSelection(MusicAudioCut(start: start, end: max(position, limit)))
                }
            )
            .overlay {
                if peaks.isEmpty {
                    switch waveform {
                    case .loading:
                        ProgressView(String(localized: "Loading waveform…")).controlSize(.small)
                            .padding(5).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 5))
                            .allowsHitTesting(false)
                    case .unavailable:
                        Text(String(localized: "Waveform Unavailable"))
                            .font(.caption).foregroundStyle(.secondary)
                            .padding(5).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 5))
                            .allowsHitTesting(false)
                    case .ready: EmptyView()
                    }
                }
            }

            HStack {
                ForEach(0..<5) { tick in
                    if tick > 0 { Spacer(minLength: 0) }
                    Text(Self.format(duration * Double(tick) / 4, precise: false))
                }
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            .accessibilityHidden(true)
        }
    }

    private func cutRow(_ cut: MusicAudioCut) -> some View {
        HStack(spacing: 8) {
            Button {
                preview?.stop()
                selectedCut = cut
                setSelection(cut)
                preview?.seek(to: cut.start)
            } label: {
                Label("\(Self.format(cut.start)) – \(Self.format(cut.end))",
                      systemImage: selectedCut == cut ? "scope" : "minus.circle.fill")
                    .font(.callout.monospacedDigit())
            }
            .buttonStyle(.borderless)
            .help(String(localized: "Select the markers for this section to adjust them"))
            Spacer(minLength: 0)
            Button {
                preview?.stop()
                cuts.removeAll { $0 == cut }
                if selectedCut == cut { selectedCut = nil }
                message = nil
            } label: {
                Label(String(localized: "Undo Section Removal"), systemImage: "arrow.uturn.backward")
                    .labelStyle(.iconOnly)
            }
            .buttonStyle(.borderless)
            .help(String(localized: "Undo removal from \(Self.format(cut.start)) to \(Self.format(cut.end))"))
        }
        .padding(.vertical, 2)
    }

    private var playlistReferences: some View {
        DisclosureGroup(String(localized: "Related Playlists (\(playlists.count))")) {
            ForEach(playlists) { playlist in
                Button {
                    preview?.stop()
                    openPlaylist(playlist.id)
                } label: {
                    Label(playlist.name, systemImage: "music.note.list")
                        .lineLimit(1)
                        .padding(.vertical, 2)
                }
                .buttonStyle(.borderless)
                .help(String(localized: "Open playlist “\(playlist.name)”"))
            }
        }
        .font(.callout)
    }

    private func remaining(in duration: Double) -> Double {
        max(0, duration - cuts.reduce(0) { $0 + ($1.end - $1.start) })
    }

    private func setSelection(_ cut: MusicAudioCut) {
        draftStart = Self.format(cut.start)
        draftEnd = Self.format(cut.end)
    }

    private func selection(for duration: Double) -> MusicAudioCut? {
        guard let start = Self.seconds(draftStart), let end = Self.seconds(draftEnd),
              start >= 0, start < end, end <= duration + 0.0005, start < duration else { return nil }
        return MusicAudioCut(start: start, end: min(end, duration))
    }

    private func apply(_ selection: MusicAudioCut?, keeping: Bool, duration: Double) {
        guard let selection else { return }
        var pendingCuts = cuts.filter { $0 != selectedCut }
        if keeping {
            if selection.start > 0 { pendingCuts.append(MusicAudioCut(start: 0, end: selection.start)) }
            if selection.end < duration { pendingCuts.append(MusicAudioCut(start: selection.end, end: duration)) }
        } else {
            pendingCuts.append(selection)
        }
        let sorted = pendingCuts.sorted { $0.start < $1.start }
        var merged: [MusicAudioCut] = []
        for cut in sorted {
            if let last = merged.last, last.end >= cut.start {
                merged[merged.count - 1] = MusicAudioCut(start: last.start, end: max(last.end, cut.end))
            } else {
                merged.append(cut)
            }
        }
        do {
            if !merged.isEmpty { try MusicAudioEditor.validate(merged, duration: duration) }
            preview?.stop()
            cuts = merged
            selectedCut = nil
            message = nil
        } catch {
            message = error.localizedDescription
        }
    }

    private func restoreOriginal() {
        preview?.stop()
        do {
            try restore()
            finish(String(localized: "Original restored. Applies on next playback."))
        } catch {
            message = error.localizedDescription
        }
    }

    fileprivate static func format(_ seconds: Double, precise: Bool = true) -> String {
        guard seconds.isFinite, (0..<Double(Int.max / 1_000)).contains(seconds) else { return "—" }
        let milliseconds = Int((seconds * 1_000).rounded())
        let seconds = milliseconds / 1_000
        let minutes = seconds / 60
        let whole = minutes < 60
            ? String(format: "%d:%02d", minutes, seconds % 60)
            : String(format: "%d:%02d:%02d", minutes / 60, minutes % 60, seconds % 60)
        return !precise || milliseconds % 1_000 == 0 ? whole : whole + String(format: ",%03d", milliseconds % 1_000)
    }

    private static func seconds(_ text: String) -> Double? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count), let last = parts.last else { return nil }
        let decimal = last.split(omittingEmptySubsequences: false) { $0 == "." || $0 == "," }
        guard (1...2).contains(decimal.count), decimal.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }),
              decimal.count == 1 || decimal[1].count <= 3,
              let seconds = Double(decimal.joined(separator: ".")), seconds.isFinite else { return nil }
        if parts.count == 1 { return seconds }

        var minutes: Double = 0
        for (index, part) in parts.dropLast().enumerated() {
            guard !part.isEmpty, part.utf8.allSatisfy({ (48...57).contains($0) }),
                  let number = Double(part), number.isFinite else { return nil }
            if parts.count == 3 && index == 1 && number >= 60 { return nil }
            minutes = minutes * 60 + number
        }
        guard seconds < 60 else { return nil }
        let time = minutes * 60 + seconds
        return time.isFinite ? time : nil
    }
}

private struct AudioTrimTimeline: View {
    let peaks: [Float]
    let duration: Double
    let selection: MusicAudioCut
    let cuts: [MusicAudioCut]
    let preview: MusicAudioPreview?
    let selectStart: (Double) -> Void
    let selectEnd: (Double) -> Void

    private let inset: CGFloat = 24

    var body: some View {
        GeometryReader { proxy in
            let extent = max(1, proxy.size.width - 2 * inset)
            let height = proxy.size.height
            let anchor = TimelineCoordinates(inset: inset, extent: extent, duration: duration)
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color(nsColor: .controlBackgroundColor))
                Canvas { context, size in
                    draw(in: context, size: size, coordinates: anchor)
                }
                .accessibilityHidden(true)
                if let preview {
                    Rectangle().fill(.clear).contentShape(Rectangle())
                        .gesture(SpatialTapGesture().onEnded { preview.seek(to: anchor.time(at: $0.location.x)) })
                        .accessibilityHidden(true)
                    AudioTrimPlayhead(preview: preview, coordinates: anchor)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                AudioTrimHandle(time: selection.start, isStart: true, height: height,
                                coordinates: anchor, set: selectStart)
                AudioTrimHandle(time: selection.end, isStart: false, height: height,
                                coordinates: anchor, set: selectEnd)
            }
            .coordinateSpace(name: "AudioTrimTimeline")
            .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary).allowsHitTesting(false) }
        }
        .frame(height: 102)
    }

    private func draw(in context: GraphicsContext, size: CGSize, coordinates: TimelineCoordinates) {
        let start = coordinates.x(at: selection.start)
        let end = coordinates.x(at: selection.end)
        let selected = CGRect(x: start, y: 0, width: max(0, end - start), height: size.height)
        context.fill(Path(selected), with: .color(.accentColor.opacity(0.16)))

        var ticks = Path()
        for index in 0...8 {
            let x = coordinates.x(at: duration * Double(index) / 8)
            ticks.move(to: CGPoint(x: x, y: 0))
            ticks.addLine(to: CGPoint(x: x, y: size.height))
        }
        context.stroke(ticks, with: .color(.secondary.opacity(0.18)), lineWidth: 0.5)

        let middle = size.height / 2
        var waveform = Path()
        waveform.move(to: CGPoint(x: inset, y: middle))
        waveform.addLine(to: CGPoint(x: size.width - inset, y: middle))
        for (index, sample) in peaks.enumerated() {
            let x = inset + coordinates.extent * (CGFloat(index) + 0.5) / CGFloat(peaks.count)
            let level = sample.isFinite ? min(1, max(0, CGFloat(sample))) : 0
            let half = max(0.5, (middle - 11) * level)
            waveform.move(to: CGPoint(x: x, y: middle - half))
            waveform.addLine(to: CGPoint(x: x, y: middle + half))
        }
        context.stroke(waveform, with: .color(.secondary.opacity(0.63)), lineWidth: 1)
        var selectionContext = context
        selectionContext.clip(to: Path(selected))
        selectionContext.stroke(waveform, with: .color(.accentColor), lineWidth: 1)

        for cut in cuts {
            let left = coordinates.x(at: cut.start)
            let width = coordinates.x(at: cut.end) - left
            let removed = CGRect(x: left, y: 0, width: max(0, width), height: size.height)
            context.fill(Path(removed), with: .color(.orange.opacity(0.18)))
            var patternContext = context
            patternContext.clip(to: Path(removed))
            var stripes = Path()
            var x = left - size.height
            while x < removed.maxX {
                stripes.move(to: CGPoint(x: x, y: size.height))
                stripes.addLine(to: CGPoint(x: x + size.height, y: 0))
                x += 8
            }
            patternContext.stroke(stripes, with: .color(.orange.opacity(0.55)), lineWidth: 0.75)
        }
    }

}

private struct AudioTrimHandle: View {
    let time: Double
    let isStart: Bool
    let height: CGFloat
    let coordinates: TimelineCoordinates
    let set: (Double) -> Void

    @GestureState private var dragOrigin: Double?

    var body: some View {
        let title = isStart ? String(localized: "Start of Selection") : String(localized: "End of Selection")
        ZStack(alignment: isStart ? .trailing : .leading) {
            Capsule()
                .fill(MaxMusicPalette.accent)
                .frame(width: 2, height: height)
            HStack(spacing: 2) {
                ForEach(0..<2) { _ in
                    Capsule().fill(.white).frame(width: 1, height: 8)
                }
            }
            .frame(width: 12, height: 24)
            .background(MaxMusicPalette.accent, in: Capsule())
        }
        // The left and right targets stay distinct when both marks are close.
        .frame(width: 24, height: height, alignment: isStart ? .trailing : .leading)
        .contentShape(Rectangle())
        .position(x: coordinates.x(at: time) + (isStart ? -11 : 11), y: height / 2)
        .gesture(
            DragGesture(minimumDistance: 1, coordinateSpace: .named("AudioTrimTimeline"))
                .updating($dragOrigin) { _, origin, _ in
                    if origin == nil { origin = time }
                }
                .onChanged { value in
                    set(coordinates.time(at: coordinates.x(at: dragOrigin ?? time) + value.translation.width))
                }
        )
        .help("\(title) · \(MusicAudioEditorSheet.format(time))")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(MusicAudioEditorSheet.format(time))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: set(min(coordinates.duration, time + 0.1))
            case .decrement: set(max(0, time - 0.1))
            @unknown default: break
            }
        }
    }
}

private struct TimelineCoordinates {
    let inset: CGFloat
    let extent: CGFloat
    let duration: Double

    func x(at time: Double) -> CGFloat {
        inset + extent * min(1, max(0, time / duration))
    }

    func time(at x: CGFloat) -> Double {
        duration * min(1, max(0, (x - inset) / extent))
    }
}

private struct AudioTrimPlayhead: View {
    @ObservedObject var preview: MusicAudioPreview
    let coordinates: TimelineCoordinates

    var body: some View {
        GeometryReader { proxy in
            Rectangle()
                .fill(.primary)
                .frame(width: 1)
                .position(x: coordinates.x(at: preview.currentTime), y: proxy.size.height / 2)
        }
    }
}

private struct AudioTrimTransport: View {
    @ObservedObject var preview: MusicAudioPreview
    let duration: Double
    let selection: MusicAudioCut?
    let cuts: [MusicAudioCut]

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Button(preview.isPlaying ? String(localized: "Stop Preview") : String(localized: "Preview Selection"),
                       systemImage: preview.isPlaying ? "stop.fill" : "play.fill") {
                    if preview.isPlaying {
                        preview.stop()
                    } else if let selection {
                        preview.toggle(from: selection.start, to: selection.end)
                    }
                }
                .disabled(!preview.isPlaying && selection == nil)
                Button(cuts.isEmpty ? String(localized: "Preview Original") : String(localized: "Preview Edit"), systemImage: "waveform") {
                    let audibleEnd = cuts.last.flatMap { $0.end == duration ? $0.start : nil } ?? duration
                    let time = preview.currentTime < audibleEnd ? preview.currentTime : 0
                    preview.toggle(from: time, to: duration, skipping: cuts)
                }
                .disabled(preview.isPlaying)
                .help(String(localized: "Click the waveform to choose a playback position"))
                Spacer(minLength: 4)
                let time = MusicAudioEditorSheet.format(preview.currentTime, precise: false)
                Text("\(time) / \(MusicAudioEditorSheet.format(duration, precise: false))")
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(String(localized: "Position \(time) in the original"))
            }
            if let error = preview.error {
                Label(error, systemImage: "speaker.slash")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
