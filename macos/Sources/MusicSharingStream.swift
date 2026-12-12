@preconcurrency import AVFoundation
import CoreMedia
import Foundation
import Network
import UniformTypeIdentifiers

private enum MusicSharingStreamFailure: LocalizedError, Sendable {
    case unavailable
    case bluetoothStalled

    var errorDescription: String? {
        switch self {
        case .unavailable: return String(localized: "Could not play the host’s audio stream.")
        case .bluetoothStalled: return String(localized: "Bluetooth playback could not start or stopped progressing.")
        }
    }
}

@MainActor
final class MusicSharingStream {
    var onFailure: ((Error) -> Void)?
    var onEnd: (() -> Void)?
    var onInterruption: (() -> Void)?
    var onPlaybackConfirmation: ((Bool) -> Void)?
    private(set) var confirmedBluetoothPlayback = false {
        didSet {
            if oldValue != confirmedBluetoothPlayback {
                onPlaybackConfirmation?(confirmedBluetoothPlayback)
            }
        }
    }

    private let loader: MusicSharingStreamLoader
    private let player: AVPlayer
    private let forBluetooth: Bool
    private let configureAudioSession: Bool
    private let preparationSeconds: Int
    var nativePlayer: AVPlayer { player }
    private var stopped = false
    private var preparationDeadline: Task<Void, Never>?
    private var playerObservation: NSKeyValueObservation?
    private var timeControlObservation: NSKeyValueObservation?
    private var endObservation: NSObjectProtocol?
    private var stallObservation: NSObjectProtocol?
    private var bluetoothStart: Task<Void, Never>?
    private var playbackAttempt = 0
    private var bluetoothSeekResult: Bool?
    private var intendsPlayback = false
    #if os(iOS)
    private var audioEvents: IOSAudioEventObserver?
    private var scheduledStart: Task<Void, Never>?
    private var ownsAudioSession = false
    #endif

    convenience init(host: IPv4Address, port: UInt16, key: Data, size: Int64, fileExtension: String,
                     allowLoopback: Bool = false, configureAudioSession: Bool = true) throws {
        try self.init(host: .ipv4(host), port: port, key: key, size: size, fileExtension: fileExtension,
                      allowLoopback: allowLoopback, configureAudioSession: configureAudioSession)
    }

    init(host: NWEndpoint.Host, port: UInt16, key: Data, size: Int64, fileExtension: String,
         interface: NWInterface? = nil, allowLoopback: Bool = false, configureAudioSession: Bool = true,
         forBluetooth: Bool = false) throws {
        self.configureAudioSession = configureAudioSession
        self.forBluetooth = forBluetooth
        preparationSeconds = forBluetooth ? 24 : 12
        guard MusicSharingInvite.isLocal(host, allowLoopback: allowLoopback),
              key.count == 32, let port = NWEndpoint.Port(rawValue: port), port.rawValue > 0,
              size > 0, UInt64(size) <= MusicSharingRelayWire.maximumFileLength,
              let type = UTType(filenameExtension: fileExtension),
              type.conforms(to: .audio) || type == .mpeg4Movie,
              let url = URL(string: "maxmusic-relay://audio/" + UUID().uuidString + "." + fileExtension) else {
            throw MusicSharingStreamFailure.unavailable
        }
        let parameters = try MusicSharingSession.networkParameters(key: key, loopbackOnly: host == .ipv4(.loopback))
        parameters.requiredInterface = interface
        let connection = NWConnection(host: host, port: port, using: parameters)
        loader = MusicSharingStreamLoader(connection: connection, contentType: type.identifier, size: size,
                                          maximumRead: forBluetooth ? 16_384 : MusicSharingRelayWire.maximumReadLength,
                                          ioTimeout: forBluetooth ? 18 : 10)
        let asset = AVURLAsset(url: url)
        asset.resourceLoader.setDelegate(loader, queue: loader.queue)
        // AVPlayer can immediately correct a scheduled start against the host
        // clock; the preparation path primes the network-backed item first.
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = forBluetooth ? 5 : 2
        player = AVPlayer()
        #if os(iOS)
        player.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
        #endif
        if forBluetooth {
            // These are custom-scheme files. Let AVFoundation request additional
            // data without applying HTTP's continuous-connection startup heuristic.
            player.automaticallyWaitsToMinimizeStalling = false
            timeControlObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
                guard player.timeControlStatus != .playing else { return }
                Task { @MainActor [weak self] in self?.recoverStall() }
            }
        } else {
            #if os(macOS)
            player.automaticallyWaitsToMinimizeStalling = false
            #endif
        }
        stallObservation = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.playbackStalledNotification, object: item, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.recoverStall()
            }
        }
        loader.setFailureHandler { [weak self] in
            Task { @MainActor [weak self] in self?.fail(.unavailable) }
        }
        playerObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            guard item.status == .failed else { return }
            Task { @MainActor [weak self] in self?.fail(.unavailable) }
        }
        endObservation = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.stopped else { return }
                self.pausePlayback()
                self.onEnd?()
            }
        }
        player.replaceCurrentItem(with: item)
    }

    func makePlayback(initialPosition: Double) async throws -> MusicSharingPlayback {
        guard !stopped, preparationDeadline == nil, (0...172_800).contains(initialPosition) else {
            throw MusicSharingStreamFailure.unavailable
        }
        let preparationSeconds = self.preparationSeconds
        preparationDeadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(preparationSeconds)) }
            catch { return }
            self?.fail(.unavailable)
        }
        defer {
            preparationDeadline?.cancel()
            preparationDeadline = nil
        }
        do {
            try await withTaskCancellationHandler {
                while !stopped, player.status != .failed, player.currentItem?.status != .failed,
                      !isReady {
                    try await Task.sleep(for: .milliseconds(50))
                }
                guard isReady, !stopped else { throw MusicSharingStreamFailure.unavailable }
                #if os(iOS)
                if configureAudioSession { try startAudioSession() }
                #endif
                let positioned = initialPosition == 0 ? true : await player.seek(
                    to: timelineTime(initialPosition), toleranceBefore: .zero, toleranceAfter: .zero
                )
                guard positioned, !stopped, await player.preroll(atRate: 1), !stopped else {
                    throw MusicSharingStreamFailure.unavailable
                }
                try Task.checkCancellation()
            } onCancel: { [weak self] in
                Task { @MainActor [weak self] in self?.stop() }
            }
        } catch {
            stop()
            throw error
        }

        return MusicSharingPlayback(
            file: nil,
            prepare: { !self.stopped && self.isReady },
            play: { position, delay in
                guard !self.stopped, self.isReady,
                      (0...172_800).contains(position), (0...10).contains(delay) else { return false }
                #if os(iOS)
                if self.configureAudioSession, (try? self.activateAudioSession()) == nil { return false }
                #endif
                if self.forBluetooth {
                    self.startBluetoothPlayback(position: position, delay: delay)
                    return true
                }
                #if os(iOS)
                self.scheduledStart?.cancel()
                self.intendsPlayback = true
                // The exact start API requires waiting to be disabled.
                self.player.automaticallyWaitsToMinimizeStalling = false
                #endif
                let clock = CMClockGetTime(CMClockGetHostTimeClock())
                let startAt = CMTimeAdd(clock, CMTime(seconds: delay, preferredTimescale: 1_000_000))
                self.player.setRate(1, time: self.timelineTime(position), atHostTime: startAt)
                #if os(iOS)
                self.restoreBufferingAfterStart(delay)
                #endif
                return true
            },
            pause: { position in
                guard !self.stopped else { return false }
                self.pausePlayback()
                self.player.currentItem?.cancelPendingSeeks()
                if let position, (0...172_800).contains(position),
                   abs(self.player.currentTime().seconds - position) > 0.12 {
                    self.player.seek(to: self.timelineTime(position), toleranceBefore: .zero, toleranceAfter: .zero)
                }
                return true
            },
            position: {
                let position = self.player.currentTime().seconds
                return position.isFinite ? max(position, 0) : 0
            },
            finish: { self.stop() }
        )
    }

    func stop(deactivateAudioSession: Bool = true) {
        guard !stopped else { return }
        stopped = true
        preparationDeadline?.cancel()
        playerObservation?.invalidate()
        playerObservation = nil
        timeControlObservation?.invalidate()
        timeControlObservation = nil
        if let endObservation {
            NotificationCenter.default.removeObserver(endObservation)
            self.endObservation = nil
        }
        pausePlayback()
        player.cancelPendingPrerolls()
        player.currentItem?.cancelPendingSeeks()
        player.replaceCurrentItem(with: nil)
        loader.invalidate()
        if let stallObservation {
            NotificationCenter.default.removeObserver(stallObservation)
            self.stallObservation = nil
        }
        #if os(iOS)
        audioEvents = nil
        if ownsAudioSession && deactivateAudioSession {
            _ = try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        ownsAudioSession = false
        #endif
    }

    private func pausePlayback() {
        intendsPlayback = false
        confirmedBluetoothPlayback = false
        bluetoothStart?.cancel()
        bluetoothStart = nil
        playbackAttempt &+= 1
        #if os(iOS)
        scheduledStart?.cancel()
        scheduledStart = nil
        #endif
        player.pause()
        #if os(iOS)
        player.automaticallyWaitsToMinimizeStalling = true
        #endif
    }

    private func startBluetoothPlayback(position: Double, delay: Double) {
        pausePlayback()
        intendsPlayback = true
        player.automaticallyWaitsToMinimizeStalling = false
        player.currentItem?.cancelPendingSeeks()

        let target = timelineTime(position)
        let current = player.currentTime().seconds
        if !current.isFinite || abs(current - target.seconds) > 0.08 {
            bluetoothSeekResult = nil
            seekBluetooth(to: target, attempt: playbackAttempt, retry: true)
        } else {
            bluetoothSeekResult = true
        }
        monitorBluetoothStart(delay: delay)
    }

    private func seekBluetooth(to target: CMTime, attempt: Int, retry: Bool) {
        let tolerance = CMTime(seconds: retry ? 0.04 : 0.10, preferredTimescale: 60_000)
        player.seek(to: target, toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self] completed in
            Task { @MainActor [weak self] in
                guard let self, self.playbackAttempt == attempt, self.intendsPlayback else { return }
                if !completed && retry {
                    self.seekBluetooth(to: target, attempt: attempt, retry: false)
                } else {
                    self.bluetoothSeekResult = completed
                }
            }
        }
    }

    private func monitorBluetoothStart(delay: Double) {
        let clock = ContinuousClock()
        let start = clock.now + .seconds(delay)
        let deadline = start + .seconds(14)
        let attempt = playbackAttempt
        bluetoothStart = Task { [weak self] in
            do {
                try await clock.sleep(until: start)
                var anchor: TimeInterval?
                var nextResume = clock.now
                while clock.now < deadline, let self,
                      self.playbackAttempt == attempt, self.intendsPlayback {
                    if self.bluetoothSeekResult == false { break }
                    if self.bluetoothSeekResult == true {
                        let position = self.player.currentTime().seconds
                        if let anchor, position.isFinite, position - anchor >= 0.08,
                           self.player.timeControlStatus == .playing {
                            self.bluetoothStart = nil
                            self.confirmedBluetoothPlayback = true
                            return
                        }
                        if anchor == nil, position.isFinite { anchor = position }
                        // Custom resource loaders may stop at the current buffer.
                        // Resume only when media has arrived and while play is still intended.
                        if clock.now >= nextResume, self.canAdvanceBluetoothPlayback {
                            self.player.playImmediately(atRate: 1)
                            nextResume = clock.now + .milliseconds(500)
                        }
                    }
                    try await Task.sleep(for: .milliseconds(150))
                }
                guard let self, self.playbackAttempt == attempt, self.intendsPlayback else { return }
                self.fail(.bluetoothStalled)
            } catch { return }
        }
    }

    private func recoverStall() {
        guard intendsPlayback, player.timeControlStatus != .playing else { return }
        if forBluetooth {
            if bluetoothStart == nil {
                confirmedBluetoothPlayback = false
                monitorBluetoothStart(delay: 0)
            }
        } else {
            #if os(iOS)
            if scheduledStart == nil, player.timeControlStatus == .paused { player.play() }
            #endif
        }
    }

    private var canAdvanceBluetoothPlayback: Bool {
        guard let item = player.currentItem, player.timeControlStatus != .playing else { return false }
        let current = player.currentTime().seconds
        let duration = item.duration.seconds
        guard current.isFinite else { return false }
        return item.loadedTimeRanges.contains { range in
            let range = range.timeRangeValue
            let start = range.start.seconds
            let end = CMTimeRangeGetEnd(range).seconds
            let required = duration.isFinite ? min(0.20, max(0.02, (duration - current) / 2)) : 0.20
            return start <= current + 0.04 && end >= current + required
        } || item.isPlaybackLikelyToKeepUp
    }

    private var isReady: Bool {
        player.status == .readyToPlay && player.currentItem?.status == .readyToPlay
    }

    private func timelineTime(_ position: Double) -> CMTime {
        let duration = player.currentItem?.duration.seconds ?? .nan
        return CMTime(seconds: duration.isFinite ? min(position, duration) : position, preferredTimescale: 60_000)
    }

    private func fail(_ error: MusicSharingStreamFailure) {
        guard !stopped else { return }
        stop()
        onFailure?(error)
    }

    #if os(iOS)
    private func activateAudioSession() throws {
        let session = AVAudioSession.sharedInstance()
        if session.category != .playback { try session.setCategory(.playback) }
        try session.setActive(true)
        ownsAudioSession = true
    }

    private func restoreBufferingAfterStart(_ delay: Double) {
        scheduledStart = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay + 0.12)) }
            catch { return }
            guard let self, self.intendsPlayback else { return }
            self.scheduledStart = nil
            self.player.automaticallyWaitsToMinimizeStalling = true
            // A buffer underrun around the scheduled start may have reset
            // the rate to zero while automatic waiting was disabled.
            if self.player.timeControlStatus == .paused { self.player.play() }
        }
    }

    private func handleInterruption() {
        guard !stopped else { return }
        pausePlayback()
        onInterruption?()
    }

    private func startAudioSession() throws {
        try activateAudioSession()
        audioEvents = IOSAudioEventObserver(
            onOutputLost: { [weak self] in self?.handleInterruption() },
            onInterruption: { [weak self] in self?.handleInterruption() }
        )
    }
    #endif
}

/// The AVFoundation delegate, NWConnection state, and request queue use the
/// same serial queue.
private final class MusicSharingStreamLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label: "fr.rafael.MaxMusic.relay.receiver", qos: .userInitiated)
    private var onFailure: (@Sendable () -> Void)?
    private let connection: NWConnection
    private let contentType: String
    private let size: Int64
    private let maximumRead: Int
    private let ioTimeout: Int
    private let timer: DispatchSourceTimer
    private var pending: [AVAssetResourceLoadingRequest] = []
    private var started = false
    private var ready = false
    private var reading = false
    private var closed = false

    init(connection: NWConnection, contentType: String, size: Int64, maximumRead: Int, ioTimeout: Int) {
        self.connection = connection
        self.contentType = contentType
        self.size = size
        self.maximumRead = maximumRead
        self.ioTimeout = ioTimeout
        timer = DispatchSource.makeTimerSource(queue: queue)
        super.init()
        timer.setEventHandler { [weak self] in self?.close(reportFailure: true) }
        timer.schedule(deadline: .distantFuture)
        timer.activate()
    }

    deinit {
        timer.cancel()
        connection.cancel()
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest
    ) -> Bool {
        guard !closed, pending.count < 24 else {
            request.finishLoading(with: MusicSharingStreamFailure.unavailable)
            return true
        }
        if let info = request.contentInformationRequest {
            info.contentLength = size
            info.contentType = contentType
            info.isByteRangeAccessSupported = true
        }
        guard request.dataRequest != nil else {
            request.finishLoading()
            return true
        }
        pending.append(request)
        if !started { start() }
        readNext()
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, didCancel request: AVAssetResourceLoadingRequest) {
        pending.removeAll { $0 === request }
    }

    func setFailureHandler(_ action: @escaping @Sendable () -> Void) {
        queue.sync { onFailure = action }
    }

    func invalidate() {
        queue.async { self.close(reportFailure: false) }
    }

    private func start() {
        started = true
        timer.schedule(deadline: .now() + .seconds(ioTimeout))
        connection.stateUpdateHandler = { [weak self] state in
            guard let self, !self.closed else { return }
            switch state {
            case .ready where MusicSharingSession.hasPairingCipher(self.connection):
                self.ready = true
                if !self.reading { self.timer.schedule(deadline: .distantFuture) }
                self.readNext()
            case .ready, .failed, .cancelled:
                self.close(reportFailure: true)
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func readNext() {
        guard ready, !reading, !closed else { return }
        while let request = pending.first {
            guard let dataRequest = request.dataRequest,
                  dataRequest.requestedOffset >= 0, dataRequest.requestedLength >= 0 else {
                request.finishLoading(with: MusicSharingStreamFailure.unavailable)
                pending.removeFirst()
                continue
            }
            let start = max(dataRequest.requestedOffset, dataRequest.currentOffset)
            let (requestedEnd, overflow) = dataRequest.requestedOffset.addingReportingOverflow(
                Int64(dataRequest.requestedLength)
            )
            let end = dataRequest.requestsAllDataToEndOfResource || overflow ? size : min(size, requestedEnd)
            guard start < end else {
                request.finishLoading()
                pending.removeFirst()
                continue
            }
            let length = Int(min(end - start, Int64(maximumRead)))
            guard let frame = MusicSharingRelayWire.request(offset: UInt64(start), length: length) else {
                close(reportFailure: true)
                return
            }
            send(frame, length: length, to: ObjectIdentifier(request))
            return
        }
    }

    private func send(_ frame: Data, length: Int, to requestID: ObjectIdentifier) {
        reading = true
        timer.schedule(deadline: .now() + .seconds(ioTimeout))
        connection.send(content: frame, completion: .contentProcessed { [weak self] error in
            guard let self, !self.closed else { return }
            guard error == nil else { self.close(reportFailure: true); return }
            self.connection.receive(minimumIncompleteLength: length, maximumLength: length) {
                [weak self] data, _, _, error in
                guard let self, !self.closed else { return }
                guard error == nil, let data, data.count == length else {
                    self.close(reportFailure: true)
                    return
                }
                self.timer.schedule(deadline: .distantFuture)
                self.reading = false
                if let request = self.pending.first, ObjectIdentifier(request) == requestID {
                    request.dataRequest?.respond(with: data)
                    if self.pending.count > 1 {
                        self.pending.append(self.pending.removeFirst())
                    }
                }
                self.readNext()
            }
        })
    }

    private func close(reportFailure: Bool) {
        guard !closed else { return }
        closed = true
        timer.cancel()
        connection.stateUpdateHandler = nil
        connection.cancel()
        let outstanding = pending
        pending.removeAll()
        for request in outstanding { request.finishLoading(with: MusicSharingStreamFailure.unavailable) }
        if reportFailure { onFailure?() }
    }
}
