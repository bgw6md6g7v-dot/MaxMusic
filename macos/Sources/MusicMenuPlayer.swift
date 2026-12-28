import AppKit
import Darwin
import SwiftUI

// Same outline as Assets/MaxMusic.icon/Assets/Monogram.svg, without the icon background.
struct MaxMusicMark: Shape {
    func path(in rect: CGRect) -> Path {
        let scale = min(rect.width / 226.5, rect.height / 219)
        var path = Path()
        func polygon(_ points: [(CGFloat, CGFloat)]) {
            for (index, point) in points.enumerated() {
                let p = CGPoint(x: rect.midX + (point.0 - 250.3) * scale,
                                y: rect.midY + (point.1 - 249.5) * scale)
                if index == 0 { path.move(to: p) } else { path.addLine(to: p) }
            }
            path.closeSubpath()
        }
        polygon([(137.1,140),(196.55,140),(250.3,225.65),(304.2,140),(363.55,140),
                 (362.95,359),(304,359),(250.05,274.2),(196.45,359),(137.05,359)])
        polygon([(187.5,183.65),(187,315.3),(225.55,249.5)])
        polygon([(313.55,183.35),(274.55,250.15),(313.05,315.5)])
        return path
    }
}

// One session for both surfaces. Only the visible surface owns a view hierarchy.
@MainActor
final class MusicMenuMode: NSObject, NSPopoverDelegate {
    private(set) var compact = false
    var mount: (() -> Void)?
    var unmount: (() -> Void)?
    var navigation = MusicPage.Navigation()
    private var item: NSStatusItem?
    private var popover: NSPopover?
    var scope = MusicSearchScope.tracks
    var playlistID: UUID?
    weak var window: NSWindow?
    weak var music: MusicLibrary?
    var sharing: MusicSharingCoordinator?
    var query = ""
    var submitted = ""
    var confirmed = false

    var panelVisible: Bool { popover?.isShown == true }

    func enter() {
        guard !compact else { return }
        let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        guard let button = status.button else {
            NSStatusBar.system.removeStatusItem(status)
            if window == nil { mount?() }
            return
        }
        item = status
        let image = NSImage(size: NSSize(width: 13, height: 13), flipped: true) { rect in
            let outline = NSBezierPath(cgPath: MaxMusicMark().path(in: rect).cgPath)
            outline.windingRule = .evenOdd
            NSColor.black.setFill()
            outline.fill()
            return true
        }
        image.isTemplate = true
        button.image = image
        button.toolTip = String(localized: "MaxMusic — Mini Player and Search")
        button.setAccessibilityLabel("MaxMusic")
        button.target = self
        button.action = #selector(toggle)
        compact = true
        unmount?()
        music?.releasePresentationCaches()
        trimUnusedPages()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.compact, self.popover == nil else { return }
            self.toggle()
        }
    }

    @objc func toggle() {
        if let popover {
            // performClose ignores a request while the volume or SoundShare popover is attached.
            if popover.isShown { popover.close() }
            else { self.popover = nil }
            return
        }
        guard let music, let sharing, item != nil else { restore(); return }
        let surface = NSPopover()
        surface.behavior = .transient
        surface.animates = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        surface.delegate = self
        let host = NSHostingController(rootView: MusicMenuPlayer(music: music, sharing: sharing, mode: self))
        host.sizingOptions = []
        surface.contentViewController = host
        popover = surface
        fit(height: host.view.fittingSize.height)
        reveal(surface, attempts: 50)
    }

    private var anchor: NSRect? {
        guard let button = item?.button, let window = button.window else { return nil }
        return window.convertToScreen(button.convert(button.bounds, to: nil))
    }

    private var panelFrame: NSRect? { popover?.contentViewController?.view.window?.frame }

    var isAnchored: Bool {
        guard let anchor, let frame = panelFrame else { return false }
        return frame.minX <= anchor.midX && anchor.midX <= frame.maxX
            && abs(frame.maxY - anchor.minY) < 24
    }

    var anchorReport: String {
        "button=\(String(describing: anchor)) popup=\(String(describing: panelFrame))"
    }

    private func reveal(_ surface: NSPopover, attempts: Int) {
        guard popover === surface else { return }
        guard let button = item?.button, let anchor, anchor.width > 0,
              NSScreen.screens.contains(where: {
                  $0.frame.contains(CGPoint(x: anchor.midX, y: anchor.midY)) && anchor.maxY >= $0.frame.maxY - 48
              }) else {
            guard attempts > 0 else { restore(); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.025) { [weak self, weak surface] in
                if let surface { self?.reveal(surface, attempts: attempts - 1) }
            }
            return
        }
        surface.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        surface.contentViewController?.view.window?.makeFirstResponder(nil)
    }

    func fit(height: CGFloat) {
        let size = NSSize(width: 336, height: ceil(height))
        if popover?.contentSize != size { popover?.contentSize = size }
    }

    func popoverDidClose(_ notification: Notification) {
        guard let surface = notification.object as? NSPopover, surface === popover else { return }
        surface.delegate = nil
        popover = nil
        trimUnusedPages()
    }

    private func trimUnusedPages() {
        // Return freed layout and decoding pages once, outside the audio and UI threads.
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.35) {
            _ = malloc_zone_pressure_relief(nil, 0)
        }
    }

    func expand() { restore() }

    func restore() {
        guard compact else { return }
        compact = false
        let oldItem = item
        item = nil
        let old = popover
        popover = nil
        old?.close()
        // Keep the anchor alive during AppKit's dismissal, independent of the new key window.
        if let oldItem {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                NSStatusBar.system.removeStatusItem(oldItem)
            }
        }
        NSApp.activate(ignoringOtherApps: true)
        mount?()
        guard let window else { return }
        window.makeKeyAndOrderFront(nil)
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, !self.compact, let window, window === self.window else { return }
            if !NSApp.isActive { NSApp.activate(ignoringOtherApps: true) }
            if !window.isKeyWindow { window.makeKeyAndOrderFront(nil) }
        }
    }
}

private struct MusicMenuPlayer: View {
    @ObservedObject var music: MusicLibrary
    @ObservedObject var sharing: MusicSharingCoordinator
    let mode: MusicMenuMode
    @State private var share = false
    @State private var text: String
    @State private var scope: MusicSearchScope
    @State private var confirmed: Bool
    @State private var selectedID: UUID?
    @FocusState private var focused: Bool
    @Environment(\.accessibilityReduceTransparency) private var opaque

    init(music: MusicLibrary, sharing: MusicSharingCoordinator, mode: MusicMenuMode) {
        self.music = music
        self.sharing = sharing
        self.mode = mode
        _text = State(initialValue: mode.query)
        _scope = State(initialValue: mode.scope)
        _confirmed = State(initialValue: mode.confirmed)
        _selectedID = State(initialValue: mode.playlistID)
    }

    var body: some View {
        VStack(spacing: 10) {
            MusicPlayerBar(music: music, soundShare: sharing, showsSoundShare: $share,
                           expand: mode.expand, embedded: true)
                .frame(height: 100)
            MusicSearchControls(query: $text, scope: $scope, confirmed: $confirmed, compact: true,
                                placeholder: scope == .tracks ? String(localized: "Song or Artist") : String(localized: "Search for a playlist"),
                                isSearching: music.isSearching, searchFocus: $focused, search: submit,
                                cancel: music.cancelSearch, clear: { text = ""; focused = true })
            if !term.isEmpty { results }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 18)
        .frame(width: 336)
        .fixedSize(horizontal: false, vertical: true)
        .background { if opaque { Color(nsColor: .windowBackgroundColor) } }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
            mode.fit(height: height)
        }
        .onExitCommand { mode.toggle() }
        .onChange(of: confirmed) { mode.confirmed = confirmed }
        .onChange(of: text) {
            confirmed = false
            mode.confirmed = false
            scope = .tracks
            mode.query = text
            back()
            if !mode.submitted.isEmpty && mode.submitted != term {
                mode.submitted = ""
                music.clearSearchResults()
            }
        }
        .onChange(of: scope) {
            mode.scope = scope
            back()
            if confirmed && !term.isEmpty && mode.submitted == term { submit(term) }
            else { mode.submitted = ""; music.clearSearchResults() }
        }
    }

    private var term: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func submit(_ value: String) {
        selectedID = nil
        mode.playlistID = nil
        mode.submitted = value
        mode.confirmed = true
        music.search(value, scope: scope)
    }

    private func back() {
        selectedID = nil
        mode.playlistID = nil
        if music.youtubePlaylist != nil { music.closeYouTubePlaylist() }
    }

    @ViewBuilder private var results: some View {
        if let id = selectedID, let playlist = music.playlists.first(where: { $0.id == id }) {
            details(playlist.name, tracks: playlist.tracks)
        } else if let preview = music.youtubePlaylist, !term.isEmpty {
            details(preview.title, tracks: preview.tracks)
        } else if scope == .playlists {
            let local = music.playlists.filter { term.isEmpty || $0.name.localizedStandardContains(term) }
            let ids = Set(local.compactMap(\.youtubePlaylistID))
            let remote = term.isEmpty ? [] : music.searchPlaylists.filter { !ids.contains($0.id) }
            if local.isEmpty && remote.isEmpty { status }
            else {
                viewport(count: local.count + remote.count) {
                    ForEach(local) { playlist in
                        playlistRow(playlist.name, detail: countLabel(playlist.tracks.count)) {
                            mode.playlistID = playlist.id
                            selectedID = playlist.id
                        }
                    }
                    ForEach(remote) { playlist in
                        playlistRow(playlist.title, detail: playlist.author ?? playlist.trackCount.map(countLabel)) {
                            music.openYouTubePlaylist(playlist)
                        }
                    }
                }
            }
        } else {
            let tracks = music.compactMatches(term, limit: 30, includeCatalog: term == mode.submitted)
            if tracks.isEmpty { status } else { trackRows(tracks, grouped: false) }
        }
    }

    private func countLabel(_ count: Int) -> String { count == 1 ? String(localized: "1 song") : "\(count) titres" }

    private var status: some View {
        Text(music.isSearching ? String(localized: "Searching…") : term.isEmpty ? String(localized: "No Playlists")
             : mode.submitted.isEmpty ? String(localized: "Press Return to search the catalog") : music.error ?? String(localized: "No Results"))
            .font(.callout).foregroundStyle(.secondary).lineLimit(2)
    }

    private func playlistRow(_ name: String, detail: String?, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Image(systemName: "music.note.list").frame(width: 22)
                VStack(alignment: .leading) {
                    Text(name).fontWeight(.medium)
                    if let detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
                }.lineLimit(1)
                Spacer()
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
            }.frame(height: 42).padding(.trailing, 12).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    @ViewBuilder private func details(_ name: String, tracks: [MusicTrack]) -> some View {
        HStack {
            Button(String(localized: "Back"), systemImage: "chevron.left", action: back)
            Text(name).font(.headline).lineLimit(1)
            Spacer()
            Button(String(localized: "Play Playlist"), systemImage: "play.fill") { music.playCollection(tracks) }
                .disabled(tracks.isEmpty)
        }.labelStyle(.iconOnly).buttonStyle(.borderless)
        if tracks.isEmpty {
            Text(music.isSearching ? String(localized: "Loading…") : music.error ?? String(localized: "Empty Playlist"))
                .foregroundStyle(.secondary).lineLimit(2)
        } else { trackRows(tracks, grouped: true) }
    }

    private func trackRows(_ tracks: [MusicTrack], grouped: Bool) -> some View {
        viewport(count: tracks.count) {
            ForEach(tracks) { track in
                Button {
                    if grouped { music.playCollection(tracks, startAt: track.id) }
                    else { music.play(track) }
                } label: {
                    HStack {
                        Image(systemName: music.playback.track?.id == track.id ? "speaker.wave.2.fill" : "play.fill")
                            .font(.caption).frame(width: 22)
                        VStack(alignment: .leading) {
                            Text(track.title).fontWeight(.medium)
                            if let artist = track.artist { Text(artist).font(.caption).foregroundStyle(.secondary) }
                        }.lineLimit(1)
                        Spacer()
                    }.frame(height: 42).padding(.trailing, 12).contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
        }
    }

    @ViewBuilder private func viewport<Rows: View>(count: Int, @ViewBuilder rows: () -> Rows) -> some View {
        if count <= 5 { VStack(spacing: 0, content: rows) }
        else {
            ScrollView {
                LazyVStack(spacing: 0, content: rows)
            }.frame(height: 210).modifier(MusicScrollEdges())
        }
    }
}

extension MusicLibrary {
    func compactMatches(_ term: String, limit: Int, includeCatalog: Bool = false) -> [MusicTrack] {
        guard limit > 0, !term.isEmpty else { return [] }
        var seen = Set<String>()
        var items = [MusicTrack]()
        for track in playlists.lazy.flatMap(\.tracks) {
            guard track.title.localizedStandardContains(term) || track.artist?.localizedStandardContains(term) == true,
                  seen.insert(track.id).inserted else { continue }
            items.append(track)
            if items.count == limit { return items }
        }
        guard includeCatalog else { return items }
        for track in (youtubePlaylist?.tracks ?? results) where seen.insert(track.id).inserted {
            items.append(track)
            if items.count == limit { break }
        }
        return items
    }
}
