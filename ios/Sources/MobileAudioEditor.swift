import AVFoundation
import SwiftUI

@MainActor
struct MobileAudioEditor: View {
    private let title: String
    private let source: URL
    private let hasEdit: Bool
    private let save: @MainActor (URL) async throws -> Void
    private let restore: @MainActor () async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var preview: MusicAudioPreview
    @State private var duration: Double?
    @State private var peaks: [Float] = []
    @State private var isLoadingWaveform = false
    @State private var cuts: [MusicAudioCut] = []
    @State private var startText = "0:00"
    @State private var endText = ""
    @State private var failure: String?
    @State private var isSaving = false

    init(title: String, source: URL, hasEdit: Bool,
         save: @escaping @MainActor (URL) async throws -> Void,
         restore: @escaping @MainActor () async throws -> Void) {
        self.title = title
        self.source = source
        self.hasEdit = hasEdit
        self.save = save
        self.restore = restore
        _preview = State(initialValue: MusicAudioPreview(url: source, beforePlayback: {
            #if os(iOS)
            do {
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playback)
                try session.setActive(true)
            } catch {
                return false
            }
            #endif
            return true
        }))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text(title)
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)
                    if let duration {
                        editor(duration: duration)
                    } else if failure == nil {
                        ProgressView("Preparing file…")
                    }
                    if let message = failure {
                        Label(message, systemImage: "exclamationmark.circle")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    if isSaving {
                        ProgressView("Saving edit…")
                    } else if hasEdit {
                        Button("Restore Original", systemImage: "arrow.uturn.backward") {
                            commit(restore)
                        }
                        .buttonStyle(.borderless)
                    }
                }
                .frame(maxWidth: 540)
                .padding(20)
                .frame(maxWidth: .infinity)
                .disabled(isSaving)
            }
            .navigationTitle("Trim Audio")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", systemImage: "xmark") { dismiss() }
                        .disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: saveChanges)
                        .disabled(isSaving || cuts.isEmpty)
                        .fontWeight(.semibold)
                }
            }
        }
        .interactiveDismissDisabled(isSaving)
        .onDisappear { preview.stop() }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { preview.stop() }
        }
        #if os(iOS)
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { event in
            if event.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt ==
                AVAudioSession.InterruptionType.began.rawValue { preview.stop() }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)) { event in
            if event.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt ==
                AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue { preview.stop() }
        }
        #endif
        .task(id: source) { await loadSource() }
    }

    private func editor(duration: Double) -> some View {
        let selection = selectedRange(duration: duration)
        return VStack(alignment: .leading, spacing: 14) {
            MobileTrimTimeline(
                duration: duration, peaks: peaks, cuts: cuts, selection: selection, preview: preview,
                setStart: { updateHandle(start: true, position: $0, duration: duration) },
                setEnd: { updateHandle(start: false, position: $0, duration: duration) }
            )
            .overlay {
                if isLoadingWaveform && peaks.isEmpty {
                    ProgressView().accessibilityLabel("Generating waveform").allowsHitTesting(false)
                }
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 16) { timeFields }
                VStack(alignment: .leading) { timeFields }
            }
            if selection == nil {
                Text("Enter start and end times within the track.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { selectionActions(selection, duration: duration) }
                VStack(alignment: .leading, spacing: 10) { selectionActions(selection, duration: duration) }
            }
            MobileTrimPreviewControls(preview: preview, selection: selection, duration: duration, cuts: cuts)
            if !cuts.isEmpty { cutList }
            LabeledContent("Remaining Duration", value: MobileTrimTime.display(remaining(from: duration)))
                .font(.callout.monospacedDigit())
            if hasEdit {
                Text("The markers refer to the original audio. Saving replaces the current edit.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .onChange(of: startText) { _, _ in preview.stop() }
        .onChange(of: endText) { _, _ in preview.stop() }
    }

    @ViewBuilder private var timeFields: some View {
        timeField(String(localized: "Start"), text: $startText)
        timeField(String(localized: "End"), text: $endText)
    }

    private func timeField(_ label: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.footnote).foregroundStyle(.secondary)
            TextField(label, text: text, prompt: Text(verbatim: MobileTrimTime.display(0.125)))
                .textFieldStyle(.roundedBorder)
                .font(.body.monospacedDigit())
                #if os(iOS)
                .keyboardType(.numbersAndPunctuation)
                #endif
        }
    }

    @ViewBuilder private func selectionActions(_ selection: MusicAudioCut?, duration: Double) -> some View {
        Button("Remove Selection", systemImage: "scissors") {
            applySelection(selection, keeping: false, duration: duration)
        }
        .buttonStyle(.bordered)
        .disabled(selection == nil)
        Button("Keep Selection", systemImage: "crop") {
            applySelection(selection, keeping: true, duration: duration)
        }
        .modifier(MobileTrimActionStyle(reduceTransparency: reduceTransparency))
        .disabled(selection == nil)
    }

    private var cutList: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Removed Sections").font(.subheadline.weight(.semibold)).accessibilityAddTraits(.isHeader)
            ForEach(cuts.indices, id: \.self) { index in
                let cut = cuts[index]
                HStack {
                    Text("\(MobileTrimTime.display(cut.start)) – \(MobileTrimTime.display(cut.end))")
                        .font(.callout.monospacedDigit())
                    Spacer()
                    Button("Undo Removal", systemImage: "arrow.uturn.backward") {
                        preview.stop()
                        cuts.remove(at: index)
                        failure = nil
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .frame(minWidth: 44, minHeight: 44)
                }
            }
        }
    }

    private func selectedRange(duration: Double) -> MusicAudioCut? {
        guard let start = MobileTrimTime.seconds(startText), let end = MobileTrimTime.seconds(endText),
              start >= 0, start < end, start < duration, end <= duration + 0.0005 else { return nil }
        return MusicAudioCut(start: start, end: min(end, duration))
    }

    private func updateHandle(start: Bool, position: Double, duration: Double) {
        let spacing = min(0.001, duration / 2)
        if start {
            let end = MobileTrimTime.seconds(endText) ?? duration
            startText = MobileTrimTime.display(min(position, max(0, end - spacing)))
        } else {
            let begin = MobileTrimTime.seconds(startText) ?? 0
            endText = MobileTrimTime.display(max(position, min(duration, begin + spacing)))
        }
    }

    private func remaining(from duration: Double) -> Double {
        max(0, duration - cuts.reduce(0) { $0 + $1.end - $1.start })
    }

    private func applySelection(_ selection: MusicAudioCut?, keeping: Bool, duration: Double) {
        guard let selection else { return }
        let additions: [MusicAudioCut]
        if keeping {
            additions = [
                MusicAudioCut(start: 0, end: selection.start),
                MusicAudioCut(start: selection.end, end: duration),
            ].filter { $0.end > $0.start }
        } else {
            additions = [selection]
        }
        var merged: [MusicAudioCut] = []
        for cut in (cuts + additions).sorted(by: { $0.start < $1.start }) {
            if let last = merged.last, cut.start <= last.end {
                merged[merged.count - 1] = MusicAudioCut(start: last.start, end: max(last.end, cut.end))
            } else {
                merged.append(cut)
            }
        }
        do {
            if !merged.isEmpty { try MusicAudioEditor.validate(merged, duration: duration) }
            preview.stop()
            cuts = merged
            failure = nil
        } catch { failure = error.localizedDescription }
    }

    private func loadSource() async {
        isLoadingWaveform = true
        defer { isLoadingWaveform = false }
        do {
            let length = try await Self.background { [source] in try MusicAudioEditor.duration(of: source) }
            guard !Task.isCancelled else { return }
            duration = length
            endText = MobileTrimTime.display(length)
        } catch {
            if !Task.isCancelled { failure = error.localizedDescription }
            return
        }
        if let values = try? await Self.background({ [source] in try MusicAudioWaveform.load(url: source, bins: 224) }),
           !Task.isCancelled {
            peaks = values
        }
    }

    private func saveChanges() {
        let stagedCuts = cuts
        commit {
            let manager = FileManager.default
            let folder = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try manager.createDirectory(at: folder, withIntermediateDirectories: false)
            defer { try? manager.removeItem(at: folder) }
            let edited = folder.appendingPathComponent("audio.m4a")
            try await Self.background { [source] in
                try MusicAudioEditor.render(source: source, destination: edited, removing: stagedCuts)
            }
            try await save(edited)
        }
    }

    private func commit(_ action: @escaping @MainActor () async throws -> Void) {
        guard !isSaving else { return }
        preview.stop()
        failure = nil
        isSaving = true
        Task {
            defer { isSaving = false }
            do {
                try await action()
                dismiss()
            } catch { failure = error.localizedDescription }
        }
    }

    private nonisolated static func background<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
        let worker = Task.detached(priority: .utility, operation: operation)
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }
}

private struct MobileTrimActionStyle: ViewModifier {
    let reduceTransparency: Bool

    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 26, macOS 26, *), !reduceTransparency {
            content.buttonStyle(.glass)
        } else {
            content.buttonStyle(.bordered)
        }
    }
}

private struct MobileTrimTimeline: View {
    let duration: Double
    let peaks: [Float]
    let cuts: [MusicAudioCut]
    let selection: MusicAudioCut?
    let preview: MusicAudioPreview
    let setStart: (Double) -> Void
    let setEnd: (Double) -> Void
    private let inset: CGFloat = 22

    var body: some View {
        GeometryReader { proxy in
            let left = self.inset
            let width = max(1, proxy.size.width - 2 * left)
            let height = proxy.size.height
            let start = selection?.start ?? 0
            let end = selection?.end ?? duration
            let x = { (time: Double) in left + width * min(1, max(0, time / duration)) }
            let time = { (position: CGFloat) in Double(min(1, max(0, (position - left) / width))) * duration }
            ZStack {
                RoundedRectangle(cornerRadius: 12).fill(.quaternary)
                Canvas { context, size in
                    let selected = CGRect(x: x(start), y: 0, width: max(0, x(end) - x(start)), height: height)
                    context.fill(Path(selected), with: .color(.accentColor.opacity(0.16)))
                    var wave = Path()
                    wave.move(to: CGPoint(x: left, y: size.height / 2))
                    wave.addLine(to: CGPoint(x: size.width - left, y: size.height / 2))
                    for (index, level) in peaks.enumerated() {
                        let position = left + width * (CGFloat(index) + 0.5) / CGFloat(peaks.count)
                        let halfHeight = max(0.5, (size.height / 2 - 7) * CGFloat(level))
                        wave.move(to: CGPoint(x: position, y: size.height / 2 - halfHeight))
                        wave.addLine(to: CGPoint(x: position, y: size.height / 2 + halfHeight))
                    }
                    context.stroke(wave, with: .color(.secondary), lineWidth: 1)
                    for cut in cuts {
                        let removed = CGRect(x: x(cut.start), y: 0, width: max(0, x(cut.end) - x(cut.start)), height: height)
                        context.fill(Path(removed), with: .color(.red.opacity(0.19)))
                    }
                }
                .accessibilityHidden(true)
                MobileTrimPlayhead(preview: preview, height: height, x: x)
                handle(String(localized: "Start"), at: start, x: x(start), height: height, time: time, set: setStart)
                handle(String(localized: "End"), at: end, x: x(end), height: height, time: time, set: setEnd)
            }
            .coordinateSpace(name: "MobileTrimTimeline")
        }
        .frame(height: 88)
    }

    private func handle(_ label: String, at value: Double, x: CGFloat, height: CGFloat,
                        time: @escaping (CGFloat) -> Double, set: @escaping (Double) -> Void) -> some View {
        Capsule()
            .fill(Color.accentColor)
            .frame(width: 5, height: 58)
            .frame(width: 44, height: height)
            .contentShape(Rectangle())
            .position(x: x, y: height / 2)
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("MobileTrimTimeline")).onChanged {
                set(time($0.location.x))
            })
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
            .accessibilityValue(MobileTrimTime.display(value))
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: set(min(duration, value + 1))
                case .decrement: set(max(0, value - 1))
                @unknown default: break
                }
            }
    }
}

private struct MobileTrimPreviewControls: View {
    @ObservedObject var preview: MusicAudioPreview
    let selection: MusicAudioCut?
    let duration: Double
    let cuts: [MusicAudioCut]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Menu {
                    Button("Preview Selection", systemImage: "play") {
                        if let selection { preview.toggle(from: selection.start, to: selection.end) }
                    }
                    .disabled(selection == nil)
                    Button("Preview Edit", systemImage: "waveform") {
                        preview.toggle(from: 0, to: duration, skipping: cuts)
                    }
                } label: {
                    Label("Preview", systemImage: "headphones")
                }
                .buttonStyle(.bordered)
                if preview.isPlaying {
                    Button("Stop Preview", systemImage: "stop.fill", action: preview.stop)
                        .buttonStyle(.borderless)
                }
            }
            if let error = preview.error {
                Label(error, systemImage: "exclamationmark.circle")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct MobileTrimPlayhead: View {
    @ObservedObject var preview: MusicAudioPreview
    let height: CGFloat
    let x: (Double) -> CGFloat

    var body: some View {
        if preview.isPlaying {
            Rectangle().fill(.primary).frame(width: 1, height: height)
                .position(x: x(preview.currentTime), y: height / 2)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

enum MobileTrimTime {
    static func display(_ time: Double) -> String {
        guard time.isFinite, (0..<Double(Int.max / 1_000)).contains(time) else { return "—" }
        let milliseconds = Int((time * 1_000).rounded())
        let seconds = milliseconds / 1_000
        let minutes = seconds / 60
        let whole = minutes < 60
            ? String(format: "%d:%02d", minutes, seconds % 60)
            : String(format: "%d:%02d:%02d", minutes / 60, minutes % 60, seconds % 60)
        return milliseconds % 1_000 == 0 ? whole : whole + (Locale.current.decimalSeparator == "," ? "," : ".") + String(format: "%03d", milliseconds % 1_000)
    }

    static func seconds(_ text: String) -> Double? {
        guard text.utf8.count <= 20 else { return nil }
        let fields = text.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":", omittingEmptySubsequences: false)
        guard (1...3).contains(fields.count), let last = fields.last else { return nil }
        let parts = last.split(omittingEmptySubsequences: false) { $0 == "." || $0 == "," }
        let digits = { (value: Substring) in !value.isEmpty && value.utf8.allSatisfy { (48...57).contains($0) } }
        guard (1...2).contains(parts.count), parts.allSatisfy(digits),
              parts.count == 1 || parts[1].count <= 3,
              let seconds = Double(parts.joined(separator: ".")), seconds.isFinite else { return nil }
        if fields.count == 1 { return seconds }
        guard seconds < 60 else { return nil }
        var minutes: Double = 0
        for (index, field) in fields.dropLast().enumerated() {
            guard digits(field), let value = Double(field), value.isFinite,
                  !(fields.count == 3 && index == 1 && value >= 60) else { return nil }
            minutes = minutes * 60 + value
        }
        let total = minutes * 60 + seconds
        return total.isFinite ? total : nil
    }
}
