import AVFoundation
import AudioToolbox
import Combine
import Darwin
import Foundation
import OSLog
#if os(iOS)
import MediaPlayer
#endif

@MainActor
final class MobileMusicPlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published private(set) var track: MobileTrack?
    @Published private(set) var isPlaying = false
    @Published private(set) var duration: TimeInterval = 0
    @Published private(set) var onlineTitle: String?
    @Published private(set) var isLoadingOnline = false
    @Published private(set) var onlineFailure: String?
    @Published private(set) var finishedPlayback = 0
    private(set) var onlineSource: URL?
    private(set) var onlineDownloadAttribution: String?
    private(set) var catalogID: UUID?
    private(set) var onlineDownloadURL: URL?
    var playbackChanged: (() -> Void)?
    var sharedOutputInterrupted: (() -> Void)?
    var sharedTrackEnded: (() -> Bool)?
    var sharedPlaybackCommand: ((_ playing: Bool?) -> Bool)?
    var hasSharedSession: (() -> Bool)?
    let remoteTrackSkip = PassthroughSubject<Int, Never>()
    private static let log = Logger(subsystem: "fr.rafael.MaxMusic", category: "Audio")

    private var player: AVAudioPlayer?
    private var audioURL: URL?
    private var temporaryShareFile: URL?
    private var sharingPreparation: UUID?
    private var onlinePlayer: AVPlayer?
    private var onlineStatus: NSKeyValueObservation?
    private var onlineEnd: AnyCancellable?
    private var headphonesLost = false
    private var sharingInterrupted = false
    private var sharingPrepared = false
    private var playbackReportScheduled = false
    #if os(iOS)
    private var audioObservations: IOSAudioEventObserver?
    private var remoteTargets: MobileRemoteTargets?
    private var sharedNowPlaying: (title: String, playing: Bool)?
    #endif

    var title: String? { track?.title ?? onlineTitle }
    var isTemporaryShare: Bool { temporaryShareFile != nil }
    var canPrepareForSharing: Bool {
        onlinePlayer != nil && onlineDownloadURL != nil &&
            catalogID.map { !MobileAudiusCatalog.contains($0) } == true && !isLoadingOnline
    }
    var position: TimeInterval {
        guard let onlinePlayer else { return player?.currentTime ?? 0 }
        let seconds = onlinePlayer.currentTime().seconds
        return seconds.isFinite ? max(0, seconds) : 0
    }

    func select(_ track: MobileTrack, file: URL, autoplay: Bool = true) throws {
        let next = try AVAudioPlayer(contentsOf: file)
        guard next.duration.isFinite, next.duration > 0 else { throw MobileLibraryError.unsupportedAudio }
        stop(deactivateAudioSession: !autoplay)
        next.delegate = self
        player = next
        self.track = track
        audioURL = file
        duration = next.duration
        reportPlaybackChange()
        if autoplay {
            do { try resume() }
            catch { stop(); throw error }
        }
    }

    func prepareForSharing() async throws {
        guard canPrepareForSharing, let url = onlineDownloadURL, let catalogID,
              let title, sharingPreparation == nil else { return }
        let token = UUID()
        sharingPreparation = token
        defer { if sharingPreparation == token { sharingPreparation = nil } }
        let attribution = onlineDownloadAttribution
        let transfer = try await MobileAudioDownload.fetch(url) { _ in }
        let files = FileManager.default
        let destination = transfer.file.appendingPathExtension(transfer.fileExtension)
        var installed = false
        defer {
            try? files.removeItem(at: transfer.file)
            if !installed { try? files.removeItem(at: destination) }
        }
        try Task.checkCancellation()
        guard sharingPreparation == token, canPrepareForSharing, isPlaying else { throw CancellationError() }
        try files.moveItem(at: transfer.file, to: destination)
        guard Self.sharedFileIdentity(destination) != nil,
              Self.sharedFileExtension(for: destination) != nil else { throw MobileLibraryError.unsupportedAudio }
        guard let online = onlinePlayer else { throw CancellationError() }
        let native = try AVAudioPlayer(contentsOf: destination)
        guard native.duration.isFinite, native.duration > 0 else { throw MobileLibraryError.unsupportedAudio }
        native.currentTime = min(position, max(0, native.duration - 0.02))
        native.delegate = self
        guard native.prepareToPlay() else { throw MobileLibraryError.unavailableFile }
        online.pause()
        guard native.play() else {
            online.play()
            throw MobileLibraryError.unavailableFile
        }

        // Transfer between players while the same audible audio session stays active.
        onlineStatus = nil
        onlineEnd = nil
        online.replaceCurrentItem(with: nil)
        onlinePlayer = nil
        onlineSource = nil
        onlineTitle = nil
        onlineDownloadURL = nil
        onlineDownloadAttribution = nil
        self.catalogID = nil
        player = native
        audioURL = destination
        duration = native.duration
        track = MobileTrack(id: UUID(), title: title, fileExtension: transfer.fileExtension,
                            attribution: attribution, catalogID: catalogID)
        temporaryShareFile = destination
        installed = true
        didStartPlayback()
    }

    func prepareOnline(title: String) {
        onlineTitle = title
        onlineFailure = nil
        isLoadingOnline = true
    }

    #if MAXMUSIC_PRIVATE_SOURCES
    @discardableResult
    func selectTemporaryYouTube(_ transfer: MobileAudioDownload.Transfer, title: String, creator: String?) throws -> URL {
        let files = FileManager.default
        let audio = transfer.file.appendingPathExtension(transfer.fileExtension)
        var adopted = false
        defer {
            try? files.removeItem(at: transfer.file)
            if !adopted { try? files.removeItem(at: audio) }
        }
        try files.moveItem(at: transfer.file, to: audio)
        let track = MobileTrack(id: UUID(), title: title, fileExtension: transfer.fileExtension,
                                attribution: creator.map { "YouTube · " + $0 } ?? "YouTube")
        try select(track, file: audio)
        temporaryShareFile = audio
        adopted = true
        return audio
    }
    #endif

    func selectOnline(_ url: URL, title: String? = nil, attribution: String? = nil, catalogID: UUID? = nil,
                      downloadURL: URL? = nil, downloadAttribution: String? = nil) throws {
        stop(deactivateAudioSession: false)
        let item = AVPlayerItem(url: url)
        item.preferredForwardBufferDuration = 8
        let online = AVPlayer(playerItem: item)
        #if os(iOS)
        online.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
        #endif
        onlinePlayer = online
        onlineSource = url
        onlineDownloadAttribution = downloadAttribution ?? attribution
        self.catalogID = catalogID
        onlineDownloadURL = downloadURL
        let filename = url.deletingPathExtension().lastPathComponent
        onlineTitle = title ?? (filename.isEmpty ? String(localized: "Online audio") : filename)
        isLoadingOnline = true
        onlineFailure = nil
        onlineStatus = item.observe(\.status, options: [.initial, .new]) { [weak self] observed, _ in
            let identifier = ObjectIdentifier(observed)
            Task { @MainActor [weak self] in self?.updateOnlineStatus(identifier) }
        }
        let identifier = ObjectIdentifier(item)
        onlineEnd = NotificationCenter.default.publisher(for: .AVPlayerItemDidPlayToEndTime, object: item)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, let current = self.onlinePlayer?.currentItem,
                          ObjectIdentifier(current) == identifier else { return }
                    self.pause()
                    let positioned = await self.onlinePlayer?.seek(to: .zero) ?? false
                    guard positioned, let active = self.onlinePlayer?.currentItem,
                          ObjectIdentifier(active) == identifier else { return }
                    self.finishedPlayback &+= 1
                }
            }
        do { try resume() }
        catch {
            stop()
            throw error
        }
    }

    private func updateOnlineStatus(_ identifier: ObjectIdentifier) {
        guard let item = onlinePlayer?.currentItem, ObjectIdentifier(item) == identifier else { return }
        switch item.status {
        case .readyToPlay:
            let seconds = item.duration.seconds
            duration = seconds.isFinite && seconds > 0 ? seconds : 0
            isLoadingOnline = false
            reportPlaybackChange()
            publishNowPlaying()
        case .failed:
            stop()
            onlineFailure = String(localized: "The audio stream is unavailable or uses an unsupported format.")
        default: break
        }
    }

    func resume() throws {
        if let onlinePlayer {
            headphonesLost = false
            try activateAudioSession()
            onlinePlayer.play()
            didStartPlayback()
            return
        }
        guard let player else { return }
        onlineFailure = nil
        headphonesLost = false
        try activateAudioSession()
        guard player.play() else { throw MobileLibraryError.unavailableFile }
        didStartPlayback()
    }

    func pause() {
        player?.pause()
        onlinePlayer?.pause()
        if isPlaying {
            isPlaying = false
            reportPlaybackChange()
        }
        if !sharingPrepared { stopObservingAudioSession() }
        publishNowPlaying()
    }

    func stop(deactivateAudioSession: Bool = true) {
        sharingPreparation = nil
        sharingPrepared = false
        sharingInterrupted = false
        pause()
        player = nil
        audioURL = nil
        if let file = temporaryShareFile {
            temporaryShareFile = nil
            try? FileManager.default.removeItem(at: file)
        }
        onlineStatus = nil
        onlineEnd = nil
        onlinePlayer?.replaceCurrentItem(with: nil)
        onlinePlayer = nil
        onlineDownloadURL = nil
        onlineSource = nil
        onlineDownloadAttribution = nil
        catalogID = nil
        onlineTitle = nil
        isLoadingOnline = false
        onlineFailure = nil
        track = nil
        duration = 0
        reportPlaybackChange()
        #if os(iOS)
        if deactivateAudioSession, remoteTargets != nil, sharedNowPlaying == nil {
            remoteTargets = nil
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            _ = try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        #endif
    }

    func seek(to position: TimeInterval) {
        guard position.isFinite else { return }
        if let onlinePlayer, duration > 0 {
            onlinePlayer.seek(to: CMTime(seconds: min(max(position, 0), duration), preferredTimescale: 600))
        } else if let player {
            player.currentTime = min(max(position, 0), player.duration)
        }
        publishNowPlaying()
    }

    func sharingPlayback() -> MusicSharingPlayback? {
        guard let player, let file = audioURL, let track,
              track.permitsLocalEditing, track.videoID == nil,
              let signature = Self.sharedFileIdentity(file),
              let fileExtension = Self.sharedFileExtension(for: file) else { return nil }
        let selection = ObjectIdentifier(player)
        return MusicSharingPlayback(
            file: file,
            fileExtension: fileExtension,
            prepare: { [weak self] in
                guard let self, let player = self.player,
                      ObjectIdentifier(player) == selection,
                      Self.sharedFileIdentity(file) == signature else {
                    return false
                }
                self.sharingPrepared = player.isPlaying || player.prepareToPlay()
                if self.sharingPrepared { self.observeAudioSession() }
                return self.sharingPrepared
            },
            play: { [weak self] position, delay in
                guard let self, self.sharingPrepared, !self.headphonesLost, !self.sharingInterrupted,
                      position.isFinite, position >= 0, (0.015...3).contains(delay),
                      let player = self.player, ObjectIdentifier(player) == selection else { return false }
                do { try self.activateAudioSession() }
                catch { return false }
                self.pause()
                self.seek(to: min(position, max(0, player.duration - 0.02)))
                guard player.play(atTime: player.deviceCurrentTime + delay) else { return false }
                self.didStartPlayback()
                return true
            },
            pause: { [weak self] position in
                guard let self, let player = self.player, ObjectIdentifier(player) == selection else { return false }
                self.pause()
                if let position { self.seek(to: min(position, max(0, player.duration - 0.02))) }
                return true
            },
            position: { [weak self] in
                guard let player = self?.player, ObjectIdentifier(player) == selection else { return 0 }
                return player.currentTime
            },
            finish: { [weak self] in
                guard let self, let player = self.player, ObjectIdentifier(player) == selection else { return }
                self.sharingPrepared = false
                self.sharingInterrupted = false
                if !self.isPlaying { self.stopObservingAudioSession() }
            },
            resumeExisting: { [weak self] in
                guard let player = self?.player, ObjectIdentifier(player) == selection else { return false }
                return player.isPlaying
            },
            allowResumingAudio: { [weak self] in
                guard let self, let player = self.player, ObjectIdentifier(player) == selection else { return }
                self.headphonesLost = false
                self.sharingInterrupted = false
            }
        )
    }

    private struct SharedFileIdentity: Equatable {
        let device: dev_t
        let inode: ino_t
        let bytes: off_t
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
    }

    private static func sharedFileIdentity(_ file: URL) -> SharedFileIdentity? {
        guard file.isFileURL else { return nil }
        var metadata = stat()
        let result = file.withUnsafeFileSystemRepresentation { path in
            path.map { lstat($0, &metadata) } ?? -1
        }
        guard result == 0, metadata.st_mode & S_IFMT == S_IFREG,
              metadata.st_size > 0, UInt64(metadata.st_size) <= MusicSharingRelayWire.maximumFileLength else { return nil }
        return SharedFileIdentity(device: metadata.st_dev, inode: metadata.st_ino, bytes: metadata.st_size,
                                  modifiedSeconds: metadata.st_mtimespec.tv_sec,
                                  modifiedNanoseconds: metadata.st_mtimespec.tv_nsec)
    }

    private static func sharedFileExtension(for file: URL) -> String? {
        // The relay needs the real container. Imported files can have aliases or no extension.
        var audio: AudioFileID?
        guard AudioFileOpenURL(file as CFURL, .readPermission, 0, &audio) == noErr, let audio else { return nil }
        defer { AudioFileClose(audio) }
        var format: AudioFileTypeID = 0
        var size = UInt32(MemoryLayout<AudioFileTypeID>.size)
        guard AudioFileGetProperty(audio, kAudioFilePropertyFileFormat, &size, &format) == noErr else { return nil }
        switch format {
        case kAudioFileM4AType, kAudioFileM4BType: return "m4a"
        case kAudioFileMPEG4Type: return "mp4"
        case kAudioFileAAC_ADTSType: return "aac"
        case kAudioFileMP3Type: return "mp3"
        case kAudioFileWAVEType: return "wav"
        case kAudioFileCAFType: return "caf"
        case kAudioFileAIFFType, kAudioFileAIFCType: return "aiff"
        case kAudioFileFLACType: return "flac"
        default: return nil
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ source: AVAudioPlayer, error: (any Error)?) {
        let identifier = ObjectIdentifier(source)
        Task { @MainActor [weak self] in self?.handleLocalFailure(identifier) }
    }

    private func handleLocalFailure(_ identifier: ObjectIdentifier) {
        guard let player, ObjectIdentifier(player) == identifier, onlineFailure == nil else { return }
        let shared = sharingPrepared || hasSharedSession?() == true
        pause()
        Self.log.error("Local playback ended early (AVAudioPlayer).")
        onlineFailure = String(localized: "The audio file stopped playing.")
        if shared { sharedOutputInterrupted?() }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ source: AVAudioPlayer, successfully flag: Bool) {
        let identifier = ObjectIdentifier(source)
        Task { @MainActor [weak self] in
            guard let self, let player = self.player, ObjectIdentifier(player) == identifier else { return }
            guard flag else { self.handleLocalFailure(identifier); return }
            let shared = self.sharingPrepared || self.hasSharedSession?() == true
            self.pause()
            if shared {
                guard self.sharedTrackEnded?() == true else { return }
            } else {
                player.currentTime = 0
            }
            self.finishedPlayback &+= 1
        }
    }

    private func didStartPlayback() {
        isPlaying = true
        reportPlaybackChange()
        observeAudioSession()
        #if os(iOS)
        installRemoteCommands()
        #endif
        publishNowPlaying()
    }

    private func reportPlaybackChange() {
        guard !playbackReportScheduled else { return }
        playbackReportScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.playbackReportScheduled = false
            self.playbackChanged?()
        }
    }

    #if os(iOS)
    func setSharedNowPlaying(title: String?, playing: Bool) {
        sharedNowPlaying = title.map { ($0, playing) }
        if title != nil { installRemoteCommands() }
        else if self.title == nil {
            remoteTargets = nil
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        }
        publishNowPlaying()
    }

    private func installRemoteCommands() {
        guard remoteTargets == nil else { return }
        remoteTargets = MobileRemoteTargets { [weak self] action in
            Task { @MainActor in
                guard let self else { return }
                switch action {
                case .pause:
                    if self.sharedPlaybackCommand?(false) != true { self.pause() }
                case .play:
                    if self.sharedPlaybackCommand?(true) != true { try? self.resume() }
                case .toggle:
                    guard self.sharedPlaybackCommand?(nil) != true else { return }
                    if self.isPlaying { self.pause() }
                    else { try? self.resume() }
                case .skip(let offset):
                    self.remoteTrackSkip.send(offset)
                case .seek(let value):
                    if self.hasSharedSession?() != true && !self.sharingPrepared { self.seek(to: value) }
                }
            }
        }
    }
    #endif

    func updateRemoteQueue(hasPrevious: Bool, hasNext: Bool) {
        #if os(iOS)
        let commands = MPRemoteCommandCenter.shared()
        commands.previousTrackCommand.isEnabled = hasPrevious
        commands.nextTrackCommand.isEnabled = hasNext
        #endif
    }

    private func publishNowPlaying() {
        #if os(iOS)
        guard remoteTargets != nil else { return }
        if let sharedNowPlaying {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = [
                MPMediaItemPropertyTitle: sharedNowPlaying.title,
                MPNowPlayingInfoPropertyPlaybackRate: sharedNowPlaying.playing ? 1.0 : 0.0
            ]
            return
        }
        guard let title else { return }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: position,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0
        ]
        #endif
    }

    private func activateAudioSession() throws {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        if session.category != .playback { try session.setCategory(.playback) }
        try session.setActive(true)
        #endif
    }

    private func observeAudioSession() {
        #if os(iOS)
        guard audioObservations == nil else { return }
        audioObservations = IOSAudioEventObserver(onOutputLost: { [weak self] in
            self?.headphonesLost = true
            self?.interruptPlayback()
        }, onInterruption: { [weak self] in
            self?.interruptPlayback()
        })
        #endif
    }

    private func stopObservingAudioSession() {
        #if os(iOS)
        audioObservations = nil
        #endif
    }

    #if os(iOS)
    private func interruptPlayback() {
        let shared = sharingPrepared || hasSharedSession?() == true
        if shared { sharingInterrupted = true }
        pause()
        if shared { sharedOutputInterrupted?() }
    }
    #endif
}


#if os(iOS)
final class IOSAudioEventObserver {
    private let route: NSObjectProtocol
    private let interruption: NSObjectProtocol

    init(onOutputLost: @escaping @MainActor @Sendable () -> Void,
         onInterruption: @escaping @MainActor @Sendable () -> Void) {
        let center = NotificationCenter.default
        route = center.addObserver(forName: AVAudioSession.routeChangeNotification,
                                   object: nil, queue: .main) { event in
            guard event.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt ==
                AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue,
                  let previous = event.userInfo?[AVAudioSessionRouteChangePreviousRouteKey]
                    as? AVAudioSessionRouteDescription else { return }
            MainActor.assumeIsolated {
                let current = AVAudioSession.sharedInstance().currentRoute.outputs
                let removedHeadphones = previous.outputs.contains { port in
                    switch port.portType {
                    case .headphones, .bluetoothA2DP, .bluetoothLE, .bluetoothHFP:
                        !current.contains { $0.uid == port.uid }
                    default:
                        false
                    }
                }
                if removedHeadphones { onOutputLost() }
            }
        }
        if #available(iOS 27, *) {
            interruption = center.addObserver(forName: AVAudioSession.didBecomeInactiveNotification,
                                              object: nil, queue: .main) { event in
                guard let context = event.userInfo?[AVAudioSession.deactivationContextKey]
                    as? AVAudioSession.DeactivationContext,
                    context.source == .system, context.interruptionContext != nil else { return }
                MainActor.assumeIsolated {
                    if context.interruptionContext?.reason == .routeDisconnected { onOutputLost() }
                    else { onInterruption() }
                }
            }
        } else {
            interruption = center.addObserver(forName: AVAudioSession.interruptionNotification,
                                              object: nil, queue: .main) { event in
                guard event.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt ==
                    AVAudioSession.InterruptionType.began.rawValue else { return }
                MainActor.assumeIsolated {
                    if event.userInfo?[AVAudioSessionInterruptionReasonKey] as? UInt ==
                        AVAudioSession.InterruptionReason.routeDisconnected.rawValue { onOutputLost() }
                    else { onInterruption() }
                }
            }
        }
    }

    deinit {
        NotificationCenter.default.removeObserver(route)
        NotificationCenter.default.removeObserver(interruption)
    }
}

private final class MobileRemoteTargets {
    enum Action: Sendable { case pause, play, toggle, skip(Int), seek(Double) }
    private var tokens: [(MPRemoteCommand, Any)] = []

    init(handler: @escaping @Sendable (Action) -> Void) {
        let center = MPRemoteCommandCenter.shared()
        let modes: [(MPRemoteCommand, Action)] = [
            (center.pauseCommand, .pause), (center.playCommand, .play),
            (center.togglePlayPauseCommand, .toggle),
            (center.previousTrackCommand, .skip(-1)), (center.nextTrackCommand, .skip(1))
        ]
        for (command, action) in modes {
            let token = command.addTarget { _ in
                handler(action)
                return .success
            }
            tokens.append((command, token))
        }
        let seek = center.changePlaybackPositionCommand
        let token = seek.addTarget { event in
            guard let position = (event as? MPChangePlaybackPositionCommandEvent)?.positionTime else {
                return .commandFailed
            }
            handler(.seek(position))
            return .success
        }
        tokens.append((seek, token))
    }

    deinit {
        for (command, token) in tokens { command.removeTarget(token) }
    }
}
#endif
