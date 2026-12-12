import Combine
import Foundation

@MainActor
final class MusicSharingCoordinator: ObservableObject {
    struct Selection {
        let id: String
        let title: String
        let playback: MusicSharingPlayback
    }

    private struct Request {
        let id: UUID
        let peer: MusicNearbyPeer
        var tunnel: MusicBluetoothTunnel? = nil
    }

    let nearby: MusicNearby
    @Published private(set) var activePeer: Data?
    @Published private(set) var pendingPeer: Data?
    @Published private(set) var title: String?
    @Published private(set) var usingBluetooth = false
    @Published private(set) var isPlaying = false
    @Published private(set) var isBuffering = false
    @Published private(set) var isGuest = false
    @Published private(set) var failure: String?

    var hasSession: Bool { activePeer != nil || pendingPeer != nil }
    private var request: Request?
    private var triedBluetoothFallback = false
    private var requestTimeout: Task<Void, Never>?
    private var hostedRequest: Request?
    private var sessionPeer: MusicNearbyPeer?
    private var lastWasGuest = false
    private var lastRouteWasBluetooth = false
    private var reconnection: Task<Void, Never>?
    private var reconnectionAttempt = 0
    private var reconnectPlayback: Bool?
    private var currentSelection: Selection?
    private var sharedSelectionID: String?
    private var localListening = false
    private var canPrepareSelection = false
    private var prepareSelection: (@MainActor () async throws -> Selection?)?
    private var preparation: Task<Void, Never>?
    private var preparationDeadline: Task<Void, Never>?
    private var session: MusicSharingSession?
    private var subscriptions: Set<AnyCancellable> = []

    init(nearby: MusicNearby? = nil) {
        self.nearby = nearby ?? MusicNearby()
    }

    func configure(willJoin: @escaping () -> Void,
                   observeGuestOutput: @escaping (@escaping @MainActor () -> Void) -> () -> Void) {
        guard session == nil else { return }
        let session = MusicSharingSession(playback: nil, willJoin: willJoin, observeGuestOutput: observeGuestOutput)
        self.session = session
        nearby.onJoinRequest = { [weak self] peer, id, tunnel in
            self?.host(for: peer, requestID: id, tunnel: tunnel) ?? false
        }
        nearby.canAcceptBluetoothChannel = { [weak self] in
            guard let self, self.usingBluetooth == false else { return false }
            return self.hostedRequest != nil || self.suspendedHost
        }
        nearby.$offer.sink { [weak self] offer in
            guard let offer else { return }
            Task { @MainActor [weak self] in
                guard let self, self.nearby.offer?.id == offer.id else { return }
                self.receive(offer)
            }
        }.store(in: &subscriptions)
        session.$invitation.sink { [weak self] invitation in
            guard let self, let invitation, let hostedRequest else { return }
            if let tunnel = hostedRequest.tunnel {
                self.nearby.sendBluetoothOffer(invitation, requestID: hostedRequest.id, on: tunnel)
            } else {
                self.nearby.send(invitation, to: hostedRequest.peer, requestID: hostedRequest.id)
            }
        }.store(in: &subscriptions)
        session.$phase.sink { [weak self] phase in
            self?.phaseChanged(phase)
        }.store(in: &subscriptions)
        session.$streamTitle.removeDuplicates().sink { [weak self] title in
            guard let self, title != nil || self.activePeer == nil else { return }
            self.title = title
        }.store(in: &subscriptions)
        session.$failure.sink { [weak self] failure in
            guard let failure else { return }
            self?.failure = failure
        }.store(in: &subscriptions)
        session.$playing.removeDuplicates().combineLatest(session.$playbackConfirmed.removeDuplicates())
            .receive(on: DispatchQueue.main).sink { [weak self, weak session] _, _ in
                guard let self, let session else { return }
                let playing = session.playbackConfirmed
                let buffering = session.awaitingBluetoothPlayback
                if self.isBuffering != buffering { self.isBuffering = buffering }
                let audible = playing || (self.suspendedHost && self.localListening && !session.hasOutputHold)
                if self.isPlaying != audible { self.isPlaying = audible }
                if playing { self.failure = nil }
                self.advertise(sessionPlaying: playing)
        }.store(in: &subscriptions)
    }

    func join(_ peer: MusicNearbyPeer) {
        guard peer.canJoin, !hasSession else { return }
        session?.clearAudioInterruptionForNewSession()
        requestConnection(to: peer)
    }

    private func requestConnection(to peer: MusicNearbyPeer, preferBluetooth: Bool = false) {
        guard session?.phase == .idle, request == nil, hostedRequest == nil else { return }
        let request = Request(id: UUID(), peer: peer)
        self.request = request
        triedBluetoothFallback = false
        pendingPeer = peer.key
        failure = nil
        advertise()
        if !preferBluetooth || !nearby.requestBluetoothJoin(peer, id: request.id) {
            nearby.requestJoin(peer, id: request.id)
        }
        scheduleRequestTimeout(for: request)
    }

    private func scheduleRequestTimeout(for request: Request) {
        requestTimeout?.cancel()
        let timeout = triedBluetoothFallback ? 25 : 36
        requestTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(timeout)) } catch { return }
            guard let self, self.request?.id == request.id else { return }
            if self.retryBluetooth(after: request) { return }
            self.finishAttempt(message: self.activePeer == nil
                ? String(localized: "Could not join \(request.peer.name).")
                : String(localized: "The connection is unavailable. SoundShare is still paused."))
        }
    }

    private func retryBluetooth(after previous: Request) -> Bool {
        guard !triedBluetoothFallback, !usingBluetooth else { return false }
        let retry = Request(id: UUID(), peer: previous.peer)
        guard nearby.requestBluetoothJoin(retry.peer, id: retry.id) else { return false }
        request = retry
        triedBluetoothFallback = true
        pendingPeer = retry.peer.key
        failure = nil
        scheduleRequestTimeout(for: retry)
        return true
    }

    @discardableResult
    func requestPlaying(_ playing: Bool, allowSafetyRelease: Bool = true) -> Bool {
        guard hasSession, let session else { return false }
        if session.phase == .idle {
            guard activePeer != nil else { return false }
            if lastWasGuest {
                reconnectPlayback = playing ? (allowSafetyRelease ? true : nil) : false
                retryConnectionIfNeeded()
                return true
            }
            if playing && session.hasOutputHold { return true }
            // The lead owns the local controls until a new connection is negotiated.
            return false
        }
        return session.requestPlayback(playing, allowSafetyRelease: allowSafetyRelease)
    }

    func interruptOutput() {
        guard hasSession else { return }
        session?.pauseForAudioInterruption()
    }

    @discardableResult
    func trackEnded() -> Bool {
        guard hasSession, let session else { return false }
        if session.phase == .idle { return suspendedHost && !session.hasOutputHold }
        session.trackEnded()
        return session.isHost && session.canAdvanceSharedTrack
    }

    func setSelectionPreparation(_ prepare: @escaping @MainActor () async throws -> Selection?) {
        prepareSelection = prepare
        advertise()
    }

    func updatePlayback(_ selection: Selection?, listening: Bool, canPrepare: Bool = false) {
        currentSelection = selection
        localListening = listening
        canPrepareSelection = canPrepare
        if activePeer != nil, !lastWasGuest, session?.phase == .idle { isPlaying = listening }
        if preparation != nil && (!listening || (selection == nil && !canPrepare)) {
            finishAttempt(message: nil)
        }
        if listening, selection == nil, activePeer != nil {
            _ = session?.requestPlayback(false)
            failure = String(localized: "This track is for individual listening. Your SoundShare session is still open.")
            return
        }
        if let selection, let session, let sharedSelectionID, selection.id != sharedSelectionID, listening {
            if session.replaceTrack(selection.playback, title: selection.title) {
                self.sharedSelectionID = selection.id
            } else if session.phase == .ready, !session.hasPendingTrackSelection {
                failure = String(localized: "Could not share this track with the other device.")
            }
        }
        advertise()
    }

    private var suspendedHost: Bool {
        activePeer != nil && session?.phase == .idle && !lastWasGuest && currentSelection != nil
    }

    func retryConnectionIfNeeded() {
        guard let peer = sessionPeer, activePeer != nil, lastWasGuest,
              session?.phase == .idle, request == nil, reconnection == nil else { return }
        // Let the same authenticated pair recover even when the screen stays locked.
        // Retry only while the logical session is open and cap background radio work.
        let delay = min(60, 2 << reconnectionAttempt)
        reconnectionAttempt = min(reconnectionAttempt + 1, 5)
        reconnection = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self else { return }
            self.reconnection = nil
            let refreshedPeer = self.nearby.peers.first { $0.key == peer.key } ?? peer
            self.requestConnection(to: refreshedPeer, preferBluetooth: self.lastRouteWasBluetooth)
        }
    }

    private func finishAttempt(message: String?) {
        cancelSelectionPreparation()
        requestTimeout?.cancel()
        requestTimeout = nil
        request = nil
        hostedRequest = nil
        pendingPeer = nil
        usingBluetooth = false
        nearby.cancelOutgoingInvitation()
        nearby.cancelBluetoothRequest()
        failure = message
        advertise()
        retryConnectionIfNeeded()
    }

    private func clearReconnection() {
        reconnection?.cancel()
        reconnection = nil
        reconnectionAttempt = 0
        reconnectPlayback = nil
    }

    func leave() {
        cancelSelectionPreparation()
        clearReconnection()
        sessionPeer = nil
        lastWasGuest = false
        lastRouteWasBluetooth = false
        title = nil
        isGuest = false
        let sessionOwnsBluetooth = usingBluetooth && activePeer != nil
        requestTimeout?.cancel()
        requestTimeout = nil
        request = nil
        hostedRequest = nil
        pendingPeer = nil
        activePeer = nil
        sharedSelectionID = nil
        nearby.cancelOutgoingInvitation()
        session?.leave()
        if !sessionOwnsBluetooth { nearby.cancelBluetoothRequest() }
        usingBluetooth = false
        advertise()
    }

    private func host(for peer: MusicNearbyPeer, requestID: UUID, tunnel: MusicBluetoothTunnel?) -> Bool {
        guard let session, request == nil,
              activePeer == nil ? localListening : suspendedHost && activePeer == peer.key else { return false }
        let incoming = Request(id: requestID, peer: peer, tunnel: tunnel)
        if let pending = hostedRequest {
            guard tunnel != nil, pending.tunnel == nil, pending.peer.key == peer.key, session.phase != .ready else { return false }
            if preparation != nil {
                // Both transports authenticated the same peer. Keep one preparation and reply
                // only to the latest request so the fallback receives the matching offer.
                hostedRequest = incoming
                usingBluetooth = true
                return true
            }
            nearby.cancelOutgoingInvitation()
            session.leave()
        }
        guard session.phase == .idle, canHostSelection else { return false }
        if activePeer == nil { session.clearAudioInterruptionForNewSession() }
        hostedRequest = incoming
        usingBluetooth = tunnel != nil
        pendingPeer = peer.key
        failure = nil
        advertise()
        if let currentSelection { return startHosting(currentSelection) }
        guard let prepareSelection else {
            finishAttempt(message: nil)
            return false
        }
        beginSelectionPreparation(prepareSelection)
        return true
    }

    private func startHosting(_ selection: Selection) -> Bool {
        guard let session, session.phase == .idle, let hostedRequest else { return false }
        sharedSelectionID = selection.id
        session.host(playback: selection.playback, title: selection.title, tunnel: hostedRequest.tunnel)
        if session.phase == .idle {
            finishAttempt(message: failure)
            return false
        }
        return true
    }

    private func beginSelectionPreparation(_ prepare: @escaping @MainActor () async throws -> Selection?) {
        preparation = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let selection = try? await prepare()
            guard let self, !Task.isCancelled else { return }
            self.cancelSelectionPreparation()
            guard let selection, self.localListening else {
                self.finishAttempt(message: String(localized: "Could not prepare this track for SoundShare."))
                return
            }
            self.currentSelection = selection
            _ = self.startHosting(selection)
        }
        preparationDeadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(20)) } catch { return }
            self?.finishAttempt(message: String(localized: "Preparing the track for SoundShare timed out."))
        }
    }

    private func cancelSelectionPreparation() {
        preparation?.cancel()
        preparation = nil
        preparationDeadline?.cancel()
        preparationDeadline = nil
    }

    private func receive(_ offer: MusicNearby.Offer) {
        guard let session, let request, offer.sender.key == request.peer.key,
              offer.payload.requestID == request.id, session.phase == .idle else {
            // Offers are actionable only as replies to this device’s explicit Join.
            nearby.rejectOffer()
            return
        }
        requestTimeout?.cancel()
        requestTimeout = nil
        sharedSelectionID = currentSelection?.id ?? ""
        nearby.rejectOffer()
        usingBluetooth = offer.tunnel != nil
        session.join(offer.payload.invitation, on: offer.route, peerHost: offer.peerHost,
                     tunnel: offer.tunnel, startPlaying: reconnectPlayback)
        if session.phase == .idle { finishAttempt(message: failure) }
    }

    private func phaseChanged(_ phase: MusicSharingSession.Phase) {
        switch phase {
        case .ready:
            clearReconnection()
            lastWasGuest = session?.isHost == false
            lastRouteWasBluetooth = usingBluetooth
            isGuest = lastWasGuest
            if let peer = pendingPeer { activePeer = peer }
            sessionPeer = request?.peer ?? hostedRequest?.peer ?? sessionPeer
            pendingPeer = nil
            request = nil
            hostedRequest = nil
            failure = nil
            Task { @MainActor [weak self] in
                guard let self, self.session?.phase == .ready, self.activePeer != nil else { return }
                self.updatePlayback(self.currentSelection, listening: self.localListening,
                                    canPrepare: self.canPrepareSelection)
            }
        case .idle:
            // An older peer can signal a departure only by closing its socket.
            if session?.closedByPeer == true || (request == nil && hostedRequest == nil
                && session?.canRecoverClosedConnection != true && activePeer != nil) {
                clearReconnection()
                sessionPeer = nil
                activePeer = nil
                lastWasGuest = false
                lastRouteWasBluetooth = false
                title = nil
            }
            if activePeer == nil { isGuest = false }
            if requestTimeout != nil { break }
            let needsReconnect = activePeer != nil
            if let request, !triedBluetoothFallback, !usingBluetooth {
                Task { @MainActor [weak self] in
                    guard let self, self.request?.id == request.id, self.session?.phase == .idle else { return }
                    if !self.retryBluetooth(after: request) { self.finishAttempt(message: self.failure) }
                }
                break
            }
            pendingPeer = nil
            request = nil
            hostedRequest = nil
            sharedSelectionID = nil
            usingBluetooth = false
            if needsReconnect {
                Task { @MainActor [weak self] in self?.retryConnectionIfNeeded() }
            }
        case .waiting, .verifying, .connecting:
            break
        }
        advertise()
    }

    private var canHostSelection: Bool {
        currentSelection != nil || (canPrepareSelection && prepareSelection != nil)
    }

    private func advertise(sessionPlaying: Bool? = nil) {
        let busy = request != nil || hostedRequest != nil || activePeer != nil || pendingPeer != nil
        #if os(iOS)
        nearby.retainMobileSessionPeer(activePeer ?? pendingPeer)
        #endif
        nearby.setListening(localListening || (sessionPlaying ?? session?.playing ?? false),
                            joinable: !busy && localListening && canHostSelection)
    }
}
