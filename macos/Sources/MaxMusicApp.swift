import AppKit
import Combine
import Darwin
import SwiftUI
import WidgetKit

enum MaxMusicCommand {
    case songs, search, playlists, favorites, history, queue, lyrics, soundShare, miniPlayer, importAudio,
         newPlaylist, mobileBridge, profile, editProfile

    static let invoked = Notification.Name("MaxMusicCommandInvoked")
}

@main
enum MaxMusicApp {
    @MainActor
    static func main() {
        if #available(macOS 15, *) {
            PlayerApp.main()
        } else {
            SonomaPlayerApp.main()
        }
    }

    // AppKit creates the player asynchronously. The sole SwiftUI scene must
    // never substitute for it, even if Settings was visible on the last quit.
    @available(macOS 15, *)
    private struct PlayerApp: App {
        @NSApplicationDelegateAdaptor(MaxMusicDelegate.self) private var delegate

        var body: some Scene {
            settings(for: delegate)
                .defaultLaunchBehavior(.suppressed)
                .restorationBehavior(.disabled)
        }
    }

    private struct SonomaPlayerApp: App {
        @NSApplicationDelegateAdaptor(MaxMusicDelegate.self) private var delegate

        var body: some Scene { settings(for: delegate) }
    }

    @MainActor
    private static func settings(for delegate: MaxMusicDelegate) -> some Scene {
        Settings { MaxMusicSettingsScene(delegate: delegate) }
            .commands {
                CommandGroup(replacing: .newItem) {}
                CommandMenu(String(localized: "Account")) {
                    Button(String(localized: "Show My Profile")) { delegate.perform(.profile) }
                    Button(String(localized: "Edit My Profile…")) { delegate.perform(.editProfile) }
                }
                CommandGroup(after: .toolbar) {
                    Button(String(localized: "Open MaxMusic")) { delegate.showPlayer() }.keyboardShortcut("1")
                    Button(String(localized: "Songs")) { delegate.perform(.songs) }
                    Button(String(localized: "Search")) { delegate.perform(.search) }.keyboardShortcut("f")
                    Button("Playlists") { delegate.perform(.playlists) }.keyboardShortcut("2")
                    Button(String(localized: "Favorites")) { delegate.perform(.favorites) }.keyboardShortcut("3")
                    Button(String(localized: "Recently Played")) { delegate.perform(.history) }.keyboardShortcut("4")
                    Button(String(localized: "Queue")) { delegate.perform(.queue) }.keyboardShortcut("5")
                    Button(String(localized: "Synced Lyrics…")) { delegate.perform(.lyrics) }.keyboardShortcut("l", modifiers: [.command, .option])
                    Divider()
                    Button(String(localized: "Toggle MiniPlayer")) { delegate.perform(.miniPlayer) }.keyboardShortcut("m", modifiers: [.command, .shift])
                    Button("SoundShare") { delegate.perform(.soundShare) }
                    Button(String(localized: "Catalog on iPhone and iPad…")) { delegate.perform(.mobileBridge) }
                }
            }
    }
}

@MainActor
final class MaxMusicDelegate: NSObject, NSApplicationDelegate, ObservableObject {
    @Published private(set) var music: MusicLibrary?
    private var soundShare: MusicSharingCoordinator?
    private let menuMode = MusicMenuMode()
    private var window: NSWindow?
    private var compactReturnFrame: NSRect?
    private var fullWindowFrame: NSRect?
    private var playbackPanelExpansion: CGFloat = 0
    private let windowFrameName = NSWindow.FrameAutosaveName("MaxMusic.player")
    private var subscriptions = Set<AnyCancellable>()
    private let idleSleep = MusicIdleSleepAssertion()
    private var preparingLibrary = false
    private var verificationSuite: String?
    private var widgetCommands: NSObjectProtocol?
    private var lastWidgetSnapshot: MusicWidgetSnapshot?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("--check-bundle") {
            NSApp.terminate(nil)
            return
        }
        if arguments.count == 3, ["--check-player", "--verify-macos", "--verify-menu", "--verify-compact", "--verify-search"].contains(arguments[1]) {
            runFixture(at: URL(fileURLWithPath: arguments[2], isDirectory: true), visible: arguments[1] != "--check-player")
            return
        }
        installMenus()
        widgetCommands = DistributedNotificationCenter.default().addObserver(
            forName: MusicWidgetAction.widgetCommandNotification, object: nil, queue: .main
        ) { [weak self] notification in
            guard let text = notification.object as? String, let url = URL(string: text),
                  let action = MusicWidgetAction.parse(url), action != .open else { return }
            MainActor.assumeIsolated { self?.applyWidgetAction(action) }
        }
        showPlayer()
    }

    private func installMenus() {
        guard let main = NSApp.mainMenu else { return }
        let library = addMenu(String(localized: "Library"), to: main)
        addItem(String(localized: "New Playlist…"), command: .newPlaylist, key: "n", modifiers: [.command, .shift], to: library)
        addItem(String(localized: "Import Audio Files…"), command: .importAudio, key: "o", to: library)

        let playback = addMenu(String(localized: "Playback"), to: main)
        addItem(String(localized: "Play or Pause"), action: #selector(togglePlayback), key: " ", modifiers: [.command, .shift], to: playback)
        addItem(String(localized: "Previous Track"), action: #selector(previousTrack), to: playback)
        addItem(String(localized: "Next Track"), action: #selector(nextTrack), to: playback)
        playback.addItem(.separator())
        addItem(String(localized: "Toggle Shuffle"), action: #selector(toggleShuffle), to: playback)
        addItem(String(localized: "Change Repeat Mode"), action: #selector(cycleRepeat), to: playback)
    }

    private func addMenu(_ title: String, to main: NSMenu) -> NSMenu {
        let menu = NSMenu(title: title)
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = menu
        let insertion = main.items.firstIndex { row in
            row.submenu === NSApp.windowsMenu || row.submenu === NSApp.helpMenu
        } ?? main.numberOfItems
        main.insertItem(item, at: insertion)
        return menu
    }

    private func addItem(_ title: String, command: MaxMusicCommand, key: String = "",
                         modifiers: NSEvent.ModifierFlags = .command, to menu: NSMenu) {
        let item = addItem(title, action: #selector(invoke(_:)), key: key, modifiers: modifiers, to: menu)
        item.representedObject = command
    }

    @discardableResult
    private func addItem(_ title: String, action: Selector, key: String = "",
                         modifiers: NSEvent.ModifierFlags = .command, to menu: NSMenu) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = modifiers
        item.target = self
        menu.addItem(item)
        return item
    }

    @objc private func invoke(_ item: NSMenuItem) {
        if let command = item.representedObject as? MaxMusicCommand { perform(command) }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        if urls.contains(where: { MusicWidgetAction.parse($0) == .open }) { showPlayer() }
    }

    /// Runs the actual packaged app on an isolated, muted, local fixture.
    /// No discovery, saved user state, or system media commands are activated.
    private func runFixture(at folder: URL, visible: Bool) {
        let files = FileManager.default
        let target = folder.resolvingSymlinksInPath()
        let temporary = files.temporaryDirectory.resolvingSymlinksInPath()
        let suite = "fr.rafael.MaxMusic.fixture." + UUID().uuidString
        guard target.deletingLastPathComponent().path == temporary.path,
              target.lastPathComponent.hasPrefix("maxmusic-fixture."),
              files.fileExists(atPath: target.appendingPathComponent("Hors ligne/synthetic1Z").path),
              let preferences = UserDefaults(suiteName: suite) else { Darwin.exit(64) }
        let music = MusicLibrary(playlistFile: target.appendingPathComponent("Playlists.json"), preferences: preferences,
                                 managesSystemMedia: false)
        self.music = music
        let track = MusicTrack(id: "synthetic1Z", title: "Synthetic", artist: nil, duration: nil)
        guard music.offline.playbackFile(for: track.id) != nil else { Darwin.exit(65) }
        if visible {
            verificationSuite = suite
            installMenus()
            music.setVolume(0)
            let sharing = MusicSharingCoordinator(nearby: MusicNearby(preferences: preferences))
            showPlayerWindow(music: music, soundShare: sharing, restoresFrame: false, preferences: preferences)
            NSApp.activate(ignoringOtherApps: true)
            if ProcessInfo.processInfo.arguments[1] == "--verify-search" {
                Task { @MainActor in
                    music.setVolume(0)
                    music.play(track)
                    menuMode.enter()
                    try? await Task.sleep(for: .seconds(1))
                    print("READY input")
                    fflush(stdout)
                    try? await Task.sleep(for: .seconds(18))
                    music.stop()
                    NSApp.terminate(nil)
                }
            } else if ProcessInfo.processInfo.arguments[1] == "--verify-compact" {
                Task { @MainActor in
                    music.play(track)
                    try? await Task.sleep(for: .seconds(3))
                    print("Anchor", menuMode.anchorReport)
                    guard menuMode.isAnchored, window == nil, music.playback == .playing(track) else { Darwin.exit(75) }
                    print("READY popover")
                    fflush(stdout)
                    try? await Task.sleep(for: .seconds(2))
                    menuMode.toggle()
                    try? await Task.sleep(for: .seconds(2))
                    guard !menuMode.panelVisible, window == nil, music.playback == .playing(track) else { Darwin.exit(76) }
                    print("READY hidden")
                    fflush(stdout)
                    try? await Task.sleep(for: .seconds(2))
                    menuMode.toggle()
                    try? await Task.sleep(for: .milliseconds(500))
                    menuMode.expand()
                    try? await Task.sleep(for: .seconds(1))
                    print("Front", NSApp.isActive, window?.isKeyWindow == true)
                    guard window?.isVisible == true, window?.isKeyWindow == true, NSApp.isActive, !menuMode.compact, music.playback == .playing(track) else { Darwin.exit(77) }
                    music.stop()
                    NSApp.terminate(nil)
                }
            } else if ProcessInfo.processInfo.arguments[1] == "--verify-menu" {
                verifyMenu(music, track)
            }
            return
        }
        Task { @MainActor in
            defer {
                music.shutdown()
                preferences.removePersistentDomain(forName: suite)
                NSApp.terminate(nil)
            }
            // Stabilize the AppKit and model at rest before measuring playback.
            print("READY idle")
            fflush(stdout)
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            music.setVolume(0)
            music.play(track)
            guard music.playback == .playing(track) else { Darwin.exit(1) }
            print("READY playback")
            fflush(stdout)
            try? await Task.sleep(for: .seconds(8))
        }
    }

    func applicationShouldOpenUntitledFile(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        showPlayer()
        return false
    }

    func showPlayer() {
        menuMode.restore()
        if let window {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
            return
        }
        guard !preparingLibrary else { return }
        preparingLibrary = true
        Task { @MainActor in
            defer { preparingLibrary = false }
            do {
                try await Task.detached(priority: .userInitiated) {
                    try LegacyMusicMigration.prepareDefaultLibrary()
                }.value
                openPlayer()
            } catch {
                let alert = NSAlert(error: error)
                alert.messageText = String(localized: "Could not open the MaxMusic library.")
                alert.runModal()
            }
        }
    }

    func perform(_ command: MaxMusicCommand) {
        showPlayer()
        NotificationCenter.default.post(name: MaxMusicCommand.invoked, object: command)
    }

    @objc private func togglePlayback() {
        if soundShare?.isGuest == true, let soundShare {
            _ = soundShare.requestPlaying(!soundShare.isPlaying)
        } else if let music, music.playback.track == nil {
            music.next()
        } else {
            music?.togglePause()
        }
    }

    @objc private func previousTrack() { music?.previous() }
    @objc private func nextTrack() { music?.next() }
    @objc private func toggleShuffle() { music?.toggleShuffle() }
    @objc private func cycleRepeat() {
        guard let music else { return }
        switch music.repeatMode {
        case .off: music.setRepeatMode(.playlist)
        case .playlist: music.setRepeatMode(.track)
        case .track: music.setRepeatMode(.off)
        }
    }

    private func openPlayer() {
        let music = MusicLibrary()
        let soundShare = MusicSharingCoordinator()
        self.music = music
        self.soundShare = soundShare
        configureSharing(music, soundShare)
        showPlayerWindow(music: music, soundShare: soundShare, restoresFrame: true)
        soundShare.nearby.resumeVisibility()
        if !didHandleLaunch {
            didHandleLaunch = true
            restorePlaylist(in: music, arguments: ProcessInfo.processInfo.arguments)
        }
    }

    private var didHandleLaunch = false

    // A deliberate one-shot launch option. Normal launches never start audio.
    private func restorePlaylist(in music: MusicLibrary, arguments: [String]) {
        guard arguments.count == 6, arguments[1] == "--resume-playlist",
              let id = UUID(uuidString: arguments[2]),
              let list = music.playlists.first(where: { $0.id == id }),
              list.tracks.contains(where: { $0.id == arguments[3] }),
              let seconds = Double(arguments[4]), seconds.isFinite, seconds >= 0,
              ["play", "pause"].contains(arguments[5]) else { return }
        music.playPlaylist(id: id, startAt: arguments[3])
        if case .playing = music.playback {
            if arguments[5] == "pause" { music.togglePause() }
            if seconds > 0, music.position().canSeek { music.seek(to: seconds) }
        } else if arguments[5] == "pause" {
            // Don't unexpectedly start audio if the saved file is no longer available.
            music.stop()
        }
    }

    private var usesWindowAutosave: Bool { verificationSuite == nil }

    private func showPlayerWindow(music: MusicLibrary, soundShare: MusicSharingCoordinator,
                                  restoresFrame: Bool, preferences: UserDefaults = .standard) {
        menuMode.music = music
        menuMode.sharing = soundShare
        menuMode.unmount = { [weak self] in
            guard let self, let window = self.window else { return }
            window.orderOut(nil)
            window.contentViewController = nil
            window.contentView = nil
            // A full-screen window owns a Space. Keep its shell until the user returns.
            guard !window.styleMask.contains(.fullScreen) else { return }
            self.compactReturnFrame = window.frame
            window.setFrameAutosaveName("")
            window.close()
            self.window = nil
        }
        menuMode.mount = { [weak self, weak music, weak soundShare] in
            guard let self, let music, let soundShare else { return }
            let existing = self.window
            let saved = existing?.frame ?? self.compactReturnFrame
            let playerWindow = existing ?? NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 520, height: 400),
                styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView],
                backing: .buffered, defer: true)
            playerWindow.title = restoresFrame ? "MaxMusic" : "MaxMusic — Vérification"
            playerWindow.titleVisibility = .hidden
            playerWindow.titlebarAppearsTransparent = true
            playerWindow.isReleasedWhenClosed = false
            playerWindow.contentMinSize = NSSize(width: 520, height: 400)
            let host = NSHostingController(rootView: MusicPage(
                music: music, soundShare: soundShare, menuMode: self.menuMode,
                resizeForMiniPlayer: { [weak self] in self?.setMiniPlayer($0) ?? false },
                resizeForPlaybackPanel: { [weak self] in self?.resizeForPlaybackPanel($0) }
            ).defaultAppStorage(preferences))
            host.sizingOptions = []
            playerWindow.contentViewController = host
            if let saved {
                playerWindow.setFrame(saved, display: false)
            } else if !restoresFrame || !playerWindow.setFrameUsingName(self.windowFrameName) {
                playerWindow.center()
            }
            if restoresFrame && existing == nil && self.playbackPanelExpansion == 0 {
                playerWindow.setFrameAutosaveName(self.windowFrameName)
            }
            self.compactReturnFrame = nil
            self.window = playerWindow
            self.menuMode.window = playerWindow
            playerWindow.makeKeyAndOrderFront(nil)
        }
        let startCompact = restoresFrame ? preferences.bool(forKey: "MaxMusic.StartCompact")
            : ProcessInfo.processInfo.arguments[1] == "--verify-compact"
        if startCompact { menuMode.enter() } else { menuMode.mount?() }
    }

    private func resizeForPlaybackPanel(_ panel: MusicPlaybackPanel?) {
        guard let window, fullWindowFrame == nil, !window.styleMask.contains(.fullScreen) else { return }
        var frame = window.frame
        let minimumWidth = window.frameRect(forContentRect: NSRect(origin: .zero, size: window.contentMinSize)).width
        let baseWidth = max(minimumWidth, frame.width - playbackPanelExpansion)
        let available = max(0, (window.screen?.visibleFrame.maxX ?? frame.maxX) - frame.minX - baseWidth)
        let expansion = min(panel?.preferredWidth ?? 0, available)
        guard playbackPanelExpansion != expansion else { return }

        if playbackPanelExpansion == 0 && usesWindowAutosave {
            window.saveFrame(usingName: windowFrameName)
            window.setFrameAutosaveName("")
        }
        playbackPanelExpansion = expansion
        frame.size.width = baseWidth + expansion
        window.setFrame(frame, display: true)
        if expansion == 0 && usesWindowAutosave {
            window.setFrameAutosaveName(windowFrameName)
            window.saveFrame(usingName: windowFrameName)
        }
    }

    private func setMiniPlayer(_ mini: Bool) -> Bool {
        guard let window else { return false }
        if mini {
            guard fullWindowFrame == nil, !window.styleMask.contains(.fullScreen) else { return false }
            if usesWindowAutosave && playbackPanelExpansion == 0 { window.saveFrame(usingName: windowFrameName) }
            fullWindowFrame = window.frame
            window.setFrameAutosaveName("")
            window.contentMinSize = NSSize(width: 320, height: 154)
            window.level = .floating
            let size = window.frameRect(forContentRect: NSRect(x: 0, y: 0, width: 320, height: 154)).size
            let frame = NSRect(x: window.frame.minX, y: window.frame.maxY - size.height,
                               width: size.width, height: size.height)
            window.setFrame(frame, display: true)
        } else if let frame = fullWindowFrame {
            fullWindowFrame = nil
            window.level = .normal
            window.contentMinSize = NSSize(width: 520, height: 400)
            window.setFrame(frame, display: true)
            if usesWindowAutosave && playbackPanelExpansion == 0 { window.setFrameAutosaveName(windowFrameName) }
        }
        return true
    }

    private func configureSharing(_ music: MusicLibrary, _ soundShare: MusicSharingCoordinator) {
        soundShare.configure(willJoin: { [weak music] in music?.suspendForGuestPlayback() },
                             observeGuestOutput: { [weak music] unavailable in
                                 music?.monitorSharedGuestOutput(onLoss: unavailable) ?? {}
                             })
        music.permitsProgressive = { [weak soundShare] in
            soundShare?.hasSession != true
        }
        music.requestSharedPlayback = { [weak soundShare] playing, allowSafetyRelease in
            soundShare?.requestPlaying(playing, allowSafetyRelease: allowSafetyRelease) ?? false
        }
        music.onSharedOutputInterrupted = { [weak soundShare] in soundShare?.interruptOutput() }
        music.onSharedTrackEnded = { [weak soundShare] in soundShare?.trackEnded() ?? false }
        soundShare.$isGuest.combineLatest(soundShare.$isPlaying)
            .sink { [weak self, weak music] isGuest, isPlaying in
                music?.setSharedGuestPlayback(playing: isGuest ? isPlaying : nil)
                self?.refreshWidget()
            }
            .store(in: &subscriptions)
        music.$playback.combineLatest(soundShare.$pendingPeer, soundShare.$activePeer)
            .map { playback, pendingPeer, activePeer in
                if pendingPeer != nil || activePeer != nil { return true }
                switch playback {
                case .preparing, .playing: return true
                case .idle, .paused: return false
                }
            }
            .removeDuplicates()
            .sink { [weak self] required in self?.idleSleep.setRequired(required) }
            .store(in: &subscriptions)
        music.$playback.receive(on: RunLoop.main)
            .sink { [weak music, weak soundShare] playback in
                guard let music, let soundShare, !music.isProgressive, music.playback == playback else { return }
                let isPlaying: Bool
                if case .playing = playback { isPlaying = true } else { isPlaying = false }
                let selection = isPlaying || soundShare.hasSession ? music.soundShareSelection() : nil
                soundShare.updatePlayback(selection, listening: isPlaying)
            }
            .store(in: &subscriptions)
        music.$playback.combineLatest(music.$canAdvance, soundShare.$title)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refreshWidget() }
            .store(in: &subscriptions)
    }

    private func refreshWidget() {
        guard let music, let soundShare else { return }
        let snapshot: MusicWidgetSnapshot
        if soundShare.isGuest, let title = soundShare.title {
            snapshot = .init(phase: soundShare.isPlaying ? .playing : .paused, title: title)
        } else {
            switch music.playback {
            case .idle: snapshot = .init(phase: .idle)
            case .preparing(let track): snapshot = .init(phase: .preparing, title: track.title)
            case .playing(let track): snapshot = .init(phase: .playing, title: track.title, canAdvance: music.canAdvance)
            case .paused(let track): snapshot = .init(phase: .paused, title: track.title, canAdvance: music.canAdvance)
            }
        }
        publishWidget(snapshot)
    }

    private func publishWidget(_ snapshot: MusicWidgetSnapshot) {
        guard snapshot != lastWidgetSnapshot else { return }
        if snapshot.phase == .idle, lastWidgetSnapshot == nil,
           MusicWidgetSnapshotStore().read()?.phase ?? .idle == .idle {
            lastWidgetSnapshot = snapshot
            return
        }
        guard (try? MusicWidgetSnapshotStore().write(snapshot)) != nil else { return }
        lastWidgetSnapshot = snapshot
        WidgetCenter.shared.reloadTimelines(ofKind: MusicWidgetSnapshotStore.kind)
    }

    private func applyWidgetAction(_ action: MusicWidgetAction) {
        guard let music, let snapshot = lastWidgetSnapshot, action.applies(to: snapshot) else { return }
        switch action {
        case .pause, .resume: music.togglePause()
        case .next: music.next()
        case .open: break
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard music?.offline.isEditing == true else { return .terminateNow }
        showPlayer()
        let alert = NSAlert()
        alert.messageText = String(localized: "An audio edit is in progress.")
        alert.informativeText = String(localized: "Wait for the edit to finish saving before quitting.")
        alert.runModal()
        return .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        if verificationSuite == nil, music != nil {
            UserDefaults.standard.set(menuMode.compact, forKey: "MaxMusic.StartCompact")
        }
        subscriptions.removeAll()
        idleSleep.setRequired(false)
        soundShare?.leave()
        soundShare?.nearby.stop()
        music?.shutdown()
        if let verificationSuite {
            UserDefaults(suiteName: verificationSuite)?.removePersistentDomain(forName: verificationSuite)
        }
        if let widgetCommands {
            DistributedNotificationCenter.default().removeObserver(widgetCommands)
            publishWidget(.init(phase: .idle))
        }
        if music != nil, soundShare != nil { MusicMacBridge.shared.stop(revoke: false) }
    }
}

private struct MaxMusicSettingsScene: View {
    @ObservedObject var delegate: MaxMusicDelegate

    var body: some View {
        if let music = delegate.music {
            MusicSettingsView(music: music)
        } else {
            ProgressView(String(localized: "Loading library…"))
                .frame(width: 650, height: 408)
        }
    }
}

extension MaxMusicDelegate {
    // Exercised only on the private, muted --verify-menu fixture.
    private func verifyMenu(_ library: MusicLibrary, _ track: MusicTrack) {
        Task { @MainActor in
            @MainActor func checkpoint(_ name: String) async {
                try? await Task.sleep(for: .seconds(2))
                print("UI", name, "active", NSApp.isActive, "panel", menuMode.panelVisible, "compact", menuMode.compact, "window", window?.isVisible == true, "playing", library.playback == .playing(track))
                print("READY " + name)
                fflush(stdout)
                try? await Task.sleep(for: .seconds(2))
            }
            guard library.compactMatches("signal", limit: 30).first?.id == track.id,
                  library.compactMatches("Piste", limit: 30).count == 30,
                  library.compactMatches("", limit: 30).isEmpty,
                  NSImage(systemSymbolName: "arrow.down.right", accessibilityDescription: nil) != nil
            else { Darwin.exit(70) }
            await checkpoint("window")
            library.play(track)
            await checkpoint("playing")
            menuMode.query = "Signal"
            menuMode.enter()
            await checkpoint("popover")
            print("Anchor", menuMode.anchorReport)
            guard menuMode.isAnchored, menuMode.panelVisible, window == nil, library.playback == .playing(track)
                else { Darwin.exit(71) }
            menuMode.toggle()
            await checkpoint("hidden")
            guard !menuMode.panelVisible, menuMode.compact, library.playback == .playing(track)
                else { Darwin.exit(72) }
            menuMode.toggle()
            try? await Task.sleep(for: .milliseconds(350))
            guard menuMode.panelVisible else { Darwin.exit(73) }
            menuMode.expand()
            await checkpoint("restored")
            guard !menuMode.compact, window?.contentViewController != nil, window?.isVisible == true, library.playback == .playing(track)
                else { Darwin.exit(74) }
            library.stop()
            NSApp.terminate(nil)
        }
    }
}
