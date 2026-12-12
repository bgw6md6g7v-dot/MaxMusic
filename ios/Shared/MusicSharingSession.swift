import Combine
import CryptoKit
import Darwin
import Foundation
import Network
import Security

@MainActor
struct MusicSharingPlayback {
    let file: URL?
    let fileExtension: String?
    let prepare: () -> Bool
    let play: (_ position: Double, _ delay: TimeInterval) -> Bool
    let pause: (_ position: Double?) -> Bool
    let position: () -> TimeInterval
    let finish: () -> Void
    let resumeExisting: () -> Bool
    let allowResumingAudio: () -> Void

    init(
        file: URL?, fileExtension: String? = nil, prepare: @escaping () -> Bool,
        play: @escaping (Double, TimeInterval) -> Bool, pause: @escaping (Double?) -> Bool,
        position: @escaping () -> TimeInterval, finish: @escaping () -> Void = {},
        resumeExisting: @escaping () -> Bool = { false },
        allowResumingAudio: @escaping () -> Void = {}
    ) {
        self.file = file
        self.fileExtension = fileExtension
        self.prepare = prepare
        self.play = play
        self.pause = pause
        self.position = position
        self.finish = finish
        self.resumeExisting = resumeExisting
        self.allowResumingAudio = allowResumingAudio
    }
}

struct MusicSharingClock {
    let offset: TimeInterval
    let roundTrip: TimeInterval

    init?(sent: TimeInterval, receivedByPeer: TimeInterval, returnedByPeer: TimeInterval,
          received: TimeInterval, maximumRoundTrip: TimeInterval = 0.5) {
        guard [sent, receivedByPeer, returnedByPeer, received].allSatisfy({ $0.isFinite && $0 >= 0 }),
              received >= sent, returnedByPeer >= receivedByPeer else { return nil }
        let latency = (received - sent) - (returnedByPeer - receivedByPeer)
        guard (-0.002...maximumRoundTrip).contains(latency) else { return nil }
        offset = ((receivedByPeer - sent) + (returnedByPeer - received)) / 2
        roundTrip = max(0, latency)
    }
}

struct MusicSharingInvite {
    let host: NWEndpoint.Host
    let port: NWEndpoint.Port
    let key: Data
    let streamsAudio: Bool

    var text: String {
        switch host {
        case .ipv4(let address):
            let ip = address.rawValue.map(String.init).joined(separator: ".")
            return "\(streamsAudio ? "DD2" : "DD1"):\(ip):\(port.rawValue):\(key.base64EncodedString())"
        case .ipv6(let address):
            return "DD3:\(address.rawValue.base64EncodedString()):\(port.rawValue):\(key.base64EncodedString())"
        case .name:
            return ""
        @unknown default:
            return ""
        }
    }

    /// The discovery connection may use a different local interface than the default invitation.
    func usingLocalAddress(of path: NWPath?) -> Self {
        guard case .hostPort(let address, _) = path?.localEndpoint, Self.isLocal(address) else { return self }
        return .init(host: address, port: port, key: key, streamsAudio: streamsAudio)
    }

    init(host: NWEndpoint.Host, port: NWEndpoint.Port, key: Data, streamsAudio: Bool = false) {
        self.host = host
        self.port = port
        self.key = key
        self.streamsAudio = streamsAudio
    }

    init(host: IPv4Address, port: NWEndpoint.Port, key: Data, streamsAudio: Bool = false) {
        self.init(host: .ipv4(host), port: port, key: key, streamsAudio: streamsAudio)
    }

    init?(_ text: String, allowLoopback: Bool = false) {
        guard text.utf8.count <= 100 else { return nil }
        let fields = text.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":")
        guard fields.count == 4, let number = UInt16(fields[2]), number > 0,
              let port = NWEndpoint.Port(rawValue: number),
              let key = Data(base64Encoded: String(fields[3])), key.count == 32 else { return nil }
        let host: NWEndpoint.Host
        switch fields[0] {
        case "DD1", "DD2":
            guard let address = IPv4Address(String(fields[1])) else { return nil }
            host = .ipv4(address)
        case "DD3":
            guard let bytes = Data(base64Encoded: String(fields[1])), bytes.count == 16,
                  let address = IPv6Address(bytes) else { return nil }
            host = .ipv6(address)
        default:
            return nil
        }
        guard Self.isLocal(host, allowLoopback: allowLoopback) else { return nil }
        self.init(host: host, port: port, key: key, streamsAudio: fields[0] != "DD1")
    }

    func host(on interface: NWInterface?) -> NWEndpoint.Host {
        Self.scoped(host, on: interface)
    }

    /// A link-local endpoint can omit its zone. Recover it from the connected
    /// path's local address, since the advertised zone belongs to the sender.
    static func localInterface(of path: NWPath?) -> NWInterface? {
        guard let path else { return nil }
        if case .hostPort(let host, _) = path.localEndpoint, let scope = host.interface { return scope }
        if case .hostPort(let host, _) = path.remoteEndpoint, let scope = host.interface { return scope }
        if path.availableInterfaces.count == 1 { return path.availableInterfaces.first }
        guard case .hostPort(.ipv6(let local), _) = path.localEndpoint, local.isLinkLocal else { return nil }
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else { return nil }
        defer { freeifaddrs(first) }
        var matching = Set<String>()
        for item in sequence(first: first, next: { $0.pointee.ifa_next }).map(\.pointee) {
            guard let address = item.ifa_addr, address.pointee.sa_family == AF_INET6,
                  Self.numericIPv6(address)?.rawValue == local.rawValue else { continue }
            matching.insert(String(cString: item.ifa_name))
        }
        let candidates = path.availableInterfaces.filter { matching.contains($0.name) }
        return candidates.count == 1 ? candidates.first : nil
    }

    private static func numericIPv6(_ address: UnsafePointer<sockaddr>) -> IPv6Address? {
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(address, socklen_t(MemoryLayout<sockaddr_in6>.size),
                          &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0,
              let unscoped = String(cString: host).split(separator: "%").first else { return nil }
        return IPv6Address(String(unscoped))
    }

    static func scoped(_ host: NWEndpoint.Host, on interface: NWInterface?) -> NWEndpoint.Host {
        guard case .ipv6(let address) = host, address.isLinkLocal, address.interface == nil, let interface,
              let scoped = IPv6Address(address.rawValue, interface) else { return host }
        return .ipv6(scoped)
    }

    static func isLocal(_ host: NWEndpoint.Host, allowLoopback: Bool = false) -> Bool {
        switch host {
        case .ipv4(let address):
            return isLocal(address, allowLoopback: allowLoopback)
        case .ipv6(let address):
            if let mapped = address.asIPv4, address.isIPv4Mapped { return isLocal(mapped, allowLoopback: allowLoopback) }
            return address.isLinkLocal || address.isUniqueLocal || (allowLoopback && address.isLoopback)
        case .name:
            return false
        @unknown default:
            return false
        }
    }

    static func isLocal(_ address: IPv4Address, allowLoopback: Bool = false) -> Bool {
        let bytes = [UInt8](address.rawValue)
        return bytes[0] == 10 || bytes[0] == 172 && (16...31).contains(bytes[1])
            || bytes[0] == 192 && bytes[1] == 168 || bytes[0] == 169 && bytes[1] == 254
            || allowLoopback && bytes[0] == 127
    }

    static func localHost(allowLoopback: Bool) -> NWEndpoint.Host? {
        if allowLoopback { return .ipv4(.loopback) }
        if let address = localAddress() { return .ipv4(address) }
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else { return nil }
        defer { freeifaddrs(first) }
        var addresses: [String: IPv6Address] = [:]
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let item = entry.pointee
            let name = String(cString: item.ifa_name)
            guard (name == "awdl0" || name.hasPrefix("en")),
                  item.ifa_flags & UInt32(IFF_UP | IFF_RUNNING) == UInt32(IFF_UP | IFF_RUNNING),
                  let address = item.ifa_addr, address.pointee.sa_family == AF_INET6 else { continue }
            guard let ip = numericIPv6(address), ip.isLinkLocal else { continue }
            addresses[name] = ip
        }
        let address = addresses["awdl0"] ?? addresses["en0"] ?? addresses.keys.sorted().first.flatMap { addresses[$0] }
        return address.map { .ipv6($0) }
    }

    static func localAddress() -> IPv4Address? {
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else { return nil }
        defer { freeifaddrs(first) }
        var best: (priority: Int, address: IPv4Address)?
        var entry = interfaces
        while let current = entry {
            let item = current.pointee
            entry = item.ifa_next
            let name = String(cString: item.ifa_name)
            guard name.hasPrefix("en"), item.ifa_flags & UInt32(IFF_UP | IFF_RUNNING) == UInt32(IFF_UP | IFF_RUNNING),
                  let address = item.ifa_addr, address.pointee.sa_family == AF_INET else { continue }
            let bytes = UnsafeRawPointer(address).assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr
            let ip = withUnsafeBytes(of: bytes) { IPv4Address(Data($0)) }
            guard let ip, isLocal(ip) else { continue }
            let priority = name == "en0" ? 0 : (name == "en1" ? 1 : 2)
            if let best, best.priority <= priority { continue }
            best = (priority, ip)
        }
        return best?.address
    }
}

/// A single, authenticated peer transport for the session's local TLS sockets.
@MainActor
protocol MusicSharingTunnel: AnyObject {
    func publish(localPort: UInt16)
    func withdraw(localPort: UInt16)
    func forward(remotePort: UInt16) async throws -> UInt16
    func observeTransportLoss(_ handler: @escaping @MainActor () -> Void)
    func stop()
}

extension MusicSharingTunnel {
    func observeTransportLoss(_ handler: @escaping @MainActor () -> Void) {}
}

@MainActor
final class MusicSharingSession: ObservableObject {
    enum Phase: Equatable { case idle, verifying, waiting, connecting, ready }
    enum Role { case host, guest }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var invitation: String?
    @Published private(set) var streamTitle: String?
    @Published private(set) var failure: String?
    @Published private(set) var roundTripMilliseconds: Int?
    @Published private(set) var playing = false
    @Published private(set) var playbackConfirmed = false
    @Published private(set) var pending = false
    @Published private(set) var atEnd = false
    private(set) var closedByPeer = false
    private(set) var canRecoverClosedConnection = false
    private var startWhenReady: Bool?
    private var peerStartWhenReady: Bool?

    private struct Signal: Codable {
        enum Kind: String, Codable {
            case file, stream, ready, ping, pong, clock, propose, arm, commit, adjust, select, change
            case requestPlayback, routeHold, park, leave
        }
        let kind: Kind
        var fingerprint: String?
        var stream: StreamDescriptor?
        var sent: Double?
        var peerReceived: Double?
        var peerReturned: Double?
        var peerPosition: Double?
        var offset: Double?
        var latency: Double?
        var action: Action?
        var number: Int?
        var supportsTrackChange: Bool?
        var supportsSharedControls: Bool?
        var supportsBluetoothTiming: Bool?
        var wantsPlayback: Bool?
        var outputHeld: Bool?
        var ended: Bool?
        var generation: UUID?
        var trackChange: TrackChange?
    }

    private struct TrackChange: Codable {
        let id: UUID
        let guestBecomesLead: Bool
    }

    private struct SelectedTrack {
        let id: UUID
        let playback: MusicSharingPlayback
        let title: String
    }
    private struct StreamDescriptor: Codable {
        let port: UInt16
        let size: Int64
        let fileExtension: String
        let title: String
        let position: Double

        var valid: Bool {
            port > 0 && (1...134_217_728).contains(size)
                && ["m4a", "aac", "mp3", "wav", "caf", "aiff", "flac", "mp4"].contains(fileExtension)
                && !title.isEmpty && title.utf8.count <= 160
                && title.rangeOfCharacter(from: .controlCharacters) == nil
                && position.isFinite && (0...172_800).contains(position)
        }
    }

    private struct Action: Codable {
        let number: Int
        let nowPlaying: Bool
        let seeks: Bool
        let position: Double
        let hostTime: Double
        var preserveHost: Bool? = nil

        var valid: Bool {
            number > 0 && position.isFinite && (0...172_800).contains(position) && hostTime.isFinite
        }
    }

    private let localPlayback: MusicSharingPlayback?
    private var playback: MusicSharingPlayback?
    private let initialTitle: String?
    private var requestedTitle: String?
    private let willJoin: (() -> Void)?
    private let observeGuestOutput: ((@escaping @MainActor () -> Void) -> () -> Void)?
    private var cancelGuestObservation: (() -> Void)?
    private var streamedInvite: MusicSharingInvite?
    private var tunnel: (any MusicSharingTunnel)?
    private var controlTask: Task<Void, Never>?
    private var publishedControlPort: UInt16?
    private var controlInterface: NWInterface?
    private var usesLoopback: Bool { allowLoopback || tunnel != nil }
    private var controlHost = false
    private var remoteSupportsTrackChange = false
    private var remoteSupportsSharedControls = false
    private var remoteSupportsBluetoothTiming = false
    private var usesBluetoothTiming: Bool { tunnel != nil && remoteSupportsBluetoothTiming }
    private var maximumSchedulingLead: TimeInterval { usesBluetoothTiming ? 6 : 3 }
    private var maximumRoundTrip: TimeInterval { usesBluetoothTiming ? 1.5 : 0.5 }
    private static let bluetoothRelayPreparation: TimeInterval = 28
    private static let bluetoothGuestPreparation: TimeInterval = 36
    private var localOutputHeld = false
    private var remoteOutputHeld = false
    private var trackGeneration: UUID?
    private var selectedTrack: SelectedTrack?
    private var selectionTimeout: Task<Void, Never>?
    private var relay: MusicSharingRelay?
    private var retiringRelay: MusicSharingRelay?
    private var stream: MusicSharingStream?
    private var streamTask: Task<Void, Never>?
    private let allowLoopback: Bool
    private let monitorInterval: TimeInterval
    // Test harness only: private initializer entry point can delay delivered
    // control packets without replacing the real TLS, relay or AVPlayer.
    private let loopbackControlDelay: Duration?
    private var role: Role?
    private var listener: NWListener?
    private var connection: NWConnection?
    private var hashTask: Task<Void, Never>?
    private var timeout: Task<Void, Never>?
    private var leaveTask: Task<Void, Never>?
    private var applyTask: Task<Void, Never>?
    private var monitorTask: Task<Void, Never>?
    private var driftSamples = 0
    private var fingerprint: String?
    private var prepared = false
    private var remoteReady = false
    private var authenticated = false
    private var clock: MusicSharingClock?
    private var guestOffset: Double?
    private var sentPing: Double?
    private var samples = 0
    private var pendingAction: Action?
    private var lastNumber = 0
    private var currentConnectionID = UUID()

    // IANA TLS_PSK_WITH_AES_128_GCM_SHA256. The ready check verifies the
    // negotiated suite on both ends before exchanging any application data.
    nonisolated private static let pairingCipher: UInt16 = 0x00A8
    private static let messageLimit = 1024

    init(playback: MusicSharingPlayback?, streamTitle: String? = nil, willJoin: (() -> Void)? = nil,
         observeGuestOutput: ((@escaping @MainActor () -> Void) -> () -> Void)? = nil,
         allowLoopback: Bool = false, monitorInterval: TimeInterval = 15, loopbackControlDelay: Duration? = nil) {
        self.localPlayback = playback
        self.playback = playback
        initialTitle = streamTitle
        requestedTitle = streamTitle
        self.willJoin = willJoin
        self.observeGuestOutput = observeGuestOutput
        self.allowLoopback = allowLoopback
        self.monitorInterval = monitorInterval
        self.loopbackControlDelay = allowLoopback ? loopbackControlDelay : nil
    }

    var isHost: Bool { role == .host }
    var awaitingBluetoothPlayback: Bool { tunnel != nil && !isHost && playing && !playbackConfirmed }
    var canControl: Bool { phase == .ready && isHost && !pending }
    var position: TimeInterval { playback?.position() ?? 0 }

    func host(playback: MusicSharingPlayback, title: String, tunnel: (any MusicSharingTunnel)? = nil) {
        guard phase == .idle else { return }
        self.tunnel = tunnel
        if let tunnel { watchTransport(tunnel) }
        self.playback = playback
        requestedTitle = title
        host()
    }

    func host() {
        guard phase == .idle else { return }
        guard playback?.file != nil else {
            failure = String(localized: "Play a compatible track to start sharing.")
            return
        }
        if requestedTitle != nil {
            guard let address = MusicSharingInvite.localHost(allowLoopback: usesLoopback) else {
                failure = String(localized: "The nearby network is unavailable.")
                return
            }
            startStreaming(role: .host) { try self.listen(at: address, streaming: true) }
        } else {
            let address = allowLoopback ? IPv4Address.loopback : MusicSharingInvite.localAddress()
            guard let address else {
                failure = String(localized: "The local network is unavailable.")
                return
            }
            start(role: .host) { try self.listen(at: .ipv4(address), streaming: false) }
        }
    }

    func join(_ code: String, on interface: NWInterface? = nil, peerHost: NWEndpoint.Host? = nil,
              tunnel: (any MusicSharingTunnel)? = nil, startPlaying: Bool? = nil) {
        guard phase == .idle else { return }
        guard let value = MusicSharingInvite(code, allowLoopback: allowLoopback || tunnel != nil),
              tunnel == nil || (value.streamsAudio && value.host == .ipv4(.loopback)) else {
            failure = String(localized: "Could not join this session.")
            return
        }
        startWhenReady = startPlaying
        if let tunnel {
            self.tunnel = tunnel
            watchTransport(tunnel)
            streamedInvite = value
            startStreaming(role: .guest) { self.connectThroughTunnel(tunnel, to: value) }
            return
        }
        let observedHost = peerHost.flatMap { MusicSharingInvite.isLocal($0, allowLoopback: allowLoopback) ? $0 : nil }
        let host = MusicSharingInvite.scoped((value.streamsAudio ? observedHost : nil) ?? value.host, on: interface)
        let connect: @MainActor () throws -> Void = {
            let parameters = try Self.networkParameters(key: value.key)
            parameters.requiredInterface = interface
            self.controlInterface = interface
            self.attach(NWConnection(host: host, port: value.port, using: parameters))
        }
        if value.streamsAudio {
            streamedInvite = value
            startStreaming(role: .guest, connect: connect)
        } else {
            guard playback?.file != nil else {
                failure = String(localized: "This older invitation requires the same file. Ask the host to update MaxMusic.")
                return
            }
            start(role: .guest, connect: connect)
        }
    }

    private func watchTransport(_ tunnel: any MusicSharingTunnel) {
        tunnel.observeTransportLoss { [weak self, weak tunnel] in
            guard let self, let tunnel, self.tunnel === tunnel else { return }
            self.close(message: self.leaveTask == nil ? String(localized: "The Bluetooth connection was interrupted.") : nil)
        }
    }

    private func connectThroughTunnel(_ tunnel: any MusicSharingTunnel, to invite: MusicSharingInvite) {
        let run = currentConnectionID
        setTimeout(seconds: 18, message: String(localized: "The Bluetooth connection failed."))
        controlTask = Task { [weak self] in
            do {
                let forwarded = try await tunnel.forward(remotePort: invite.port.rawValue)
                guard let self, self.currentConnectionID == run, !Task.isCancelled else { return }
                self.controlTask = nil
                guard let port = NWEndpoint.Port(rawValue: forwarded), forwarded != 0 else {
                    throw CocoaError(.fileReadUnknown)
                }
                let parameters = try Self.networkParameters(key: invite.key, loopbackOnly: true)
                self.attach(NWConnection(host: .ipv4(.loopback), port: port, using: parameters))
            } catch {
                guard let self, self.currentConnectionID == run, !Task.isCancelled else { return }
                self.close(message: String(localized: "Could not join the session over Bluetooth."))
            }
        }
    }

    func leave() {
        guard remoteSupportsSharedControls, authenticated else { close(message: nil); return }
        guard leaveTask == nil else { return }
        if !isHost {
            parkLocally(number: pendingAction?.number ?? lastNumber, at: nil, ended: atEnd)
        }
        send(Signal(kind: .leave))
        let connectionID = currentConnectionID
        // Let the peer consume the authenticated departure before cancelling
        // a Bluetooth tunnel carrying the TCP socket.
        leaveTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(700)) }
            catch { return }
            guard let self, self.currentConnectionID == connectionID else { return }
            self.close(message: nil)
        }
    }

    func fileChanged() {
        if phase != .idle { close(message: String(localized: "The selected track changed.")) }
    }

    /// The audio lead schedules playback for both devices. A safety hold can
    /// be released only by an explicit resume on the device whose output changed.
    @discardableResult
    func requestPlayback(_ nextPlaying: Bool, allowSafetyRelease: Bool = true) -> Bool {
        guard phase != .idle else { return false }
        guard leaveTask == nil else { return true }
        if nextPlaying && localOutputHeld {
            guard allowSafetyRelease else { return true }
            playback?.allowResumingAudio()
            localOutputHeld = false
            if remoteSupportsSharedControls { send(Signal(kind: .routeHold, outputHeld: false)) }
        }
        guard phase == .ready else {
            startWhenReady = nextPlaying
            if !nextPlaying { _ = playback?.pause(nil) }
            if !isHost && prepared && remoteSupportsSharedControls {
                send(Signal(kind: .requestPlayback, wantsPlayback: nextPlaying))
            }
            return true
        }
        startWhenReady = nil
        guard !nextPlaying || (!remoteOutputHeld && !pending) else { return true }
        if isHost {
            if nextPlaying {
                if !playing { propose(playing: true, position: atEnd ? 0 : position, seeks: atEnd) }
            } else if remoteSupportsSharedControls {
                parkBoth(ended: false)
            } else if !pending, playing {
                propose(playing: false, position: position)
            }
        } else if remoteSupportsSharedControls {
            if !nextPlaying {
                // Be responsive locally. The lead supplies the common position.
                parkLocally(number: pendingAction?.number ?? lastNumber, at: nil, ended: atEnd)
            }
            send(Signal(kind: .requestPlayback, wantsPlayback: nextPlaying))
        }
        return true
    }

    // A manually started session with a different peer has its own output policy.
    func clearAudioInterruptionForNewSession() {
        guard phase == .idle else { return }
        localOutputHeld = false
    }

    var hasOutputHold: Bool { localOutputHeld || remoteOutputHeld }

    func pauseForAudioInterruption() {
        guard !localOutputHeld else { return }
        localOutputHeld = true
        guard phase != .idle else { return }
        _ = playback?.pause(nil)
        applyTask?.cancel()
        applyTask = nil
        playing = false
        playbackConfirmed = false
        updateMonitor()
        guard remoteSupportsSharedControls else {
            if isHost && phase == .ready && !pending { propose(playing: false, position: position) }
            return
        }
        send(Signal(kind: .routeHold, outputHeld: true))
        if isHost && phase == .ready { parkBoth(ended: false) }
    }

    func trackEnded() {
        guard phase == .ready, !atEnd else { return }
        if isHost {
            if remoteSupportsSharedControls { parkBoth(ended: true) }
            else { parkLocally(number: lastNumber, at: nil, ended: true) }
        } else {
            // The lead will acknowledge its own EOF and may advance its queue.
            // A slightly earlier EOF on the guest must not stop that transition.
            parkLocally(number: pendingAction?.number ?? lastNumber, at: nil, ended: true)
        }
    }

    private func parkBoth(ended: Bool) {
        guard isHost, phase == .ready, lastNumber < 1_000_000 else { return }
        let number = max(lastNumber, pendingAction?.number ?? lastNumber) + 1
        let endpoint = ended ? 0 : position
        let resumeAt = endpoint.isFinite && (0...172_800).contains(endpoint) ? endpoint : 0
        send(Signal(kind: .park, peerPosition: resumeAt, number: number, ended: ended || atEnd))
        parkLocally(number: number, at: ended ? nil : resumeAt, ended: ended || atEnd)
    }

    private func parkLocally(number: Int, at position: TimeInterval?, ended: Bool) {
        timeout?.cancel()
        timeout = nil
        applyTask?.cancel()
        applyTask = nil
        pendingAction = nil
        lastNumber = max(number, lastNumber)
        _ = playback?.pause(position)
        atEnd = ended
        playing = false
        playbackConfirmed = false
        pending = false
        updateMonitor()
    }

    func propose(playing nextPlaying: Bool, position: TimeInterval, seeks: Bool = false) {
        propose(playing: nextPlaying, position: position, seeks: seeks, preserveHost: false)
    }

    var hasPendingTrackSelection: Bool { selectedTrack != nil }

    var canReplaceTrack: Bool {
        phase == .ready && remoteSupportsTrackChange && streamedInvite != nil && selectedTrack == nil && leaveTask == nil
    }

    var canAdvanceSharedTrack: Bool { canReplaceTrack && !localOutputHeld && !remoteOutputHeld }

    /// The original connection host serializes changes. The device that selects a
    /// title becomes the audio lead, while the established TLS connection stays open.
    @discardableResult
    func replaceTrack(_ playback: MusicSharingPlayback, title: String) -> Bool {
        guard canReplaceTrack, playback.file != nil else { return false }
        let selection = SelectedTrack(id: UUID(), playback: playback, title: title)
        if controlHost {
            announceTrackChange(.init(id: selection.id, guestBecomesLead: false), local: selection)
        } else {
            selectedTrack = selection
            send(Signal(kind: .select, trackChange: .init(id: selection.id, guestBecomesLead: true)))
            selectionTimeout = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(5)) }
                catch { return }
                guard let self, self.selectedTrack?.id == selection.id else { return }
                self.close(message: String(localized: "The track change was not confirmed."))
            }
        }
        return true
    }

    private func announceTrackChange(_ change: TrackChange, local: SelectedTrack? = nil) {
        send(Signal(kind: .change, trackChange: change))
        useTrack(change, local: local)
    }

    private func useTrack(_ change: TrackChange, local: SelectedTrack?) {
        guard let invite = streamedInvite else { rejectProtocol(); return }
        let becomesLead = controlHost != change.guestBecomesLead
        guard !becomesLead || local?.id == change.id else { rejectProtocol(); return }

        selectionTimeout?.cancel()
        selectionTimeout = nil
        selectedTrack = nil
        streamTask?.cancel()
        streamTask = nil
        cancelGuestObservation?()
        cancelGuestObservation = nil
        stream?.onEnd = nil
        stream?.onFailure = nil
        stream?.onInterruption = nil
        stream?.onPlaybackConfirmation = nil
        stream?.stop(deactivateAudioSession: !becomesLead)
        stream = nil
        if let relay {
            // The other device releases the old stream after it receives change.
            // Keep the old socket alive until it acknowledges the new stream.
            stopRelay(retiringRelay)
            retiringRelay = relay
            self.relay = nil
        }
        if prepared { playback?.finish() }
        applyTask?.cancel()
        applyTask = nil
        monitorTask?.cancel()
        monitorTask = nil
        driftSamples = 0

        role = becomesLead ? .host : .guest
        startWhenReady = nil
        peerStartWhenReady = nil
        trackGeneration = change.id
        streamTitle = local?.title
        requestedTitle = local?.title
        playback = local?.playback
        remoteReady = false
        prepared = false
        playing = false
        playbackConfirmed = false
        pending = false
        atEnd = false
        clock = nil
        guestOffset = nil
        roundTripMilliseconds = nil
        samples = 0
        sentPing = nil
        pendingAction = nil
        lastNumber = 0
        phase = .connecting
        if !becomesLead {
            setTimeout(seconds: tunnel == nil ? 30 : Self.bluetoothRelayPreparation,
                       message: String(localized: "The host did not announce the next track."))
        }
        if becomesLead { beginRelay(invite: invite, token: currentConnectionID) }
    }

    private func propose(playing nextPlaying: Bool, position: TimeInterval, seeks: Bool, preserveHost: Bool) {
        guard canControl, let clock, lastNumber < 1_000_000,
              !nextPlaying || (!localOutputHeld && !remoteOutputHeld) else { return }
        let lead = usesBluetoothTiming
            ? max(1.9, 0.8 + 3.4 * clock.roundTrip)
            : max(tunnel == nil ? 1.2 : 1.9, 0.6 + 3 * clock.roundTrip)
        let targetPosition = position + (preserveHost ? lead : 0)
        guard (0...172_800).contains(targetPosition) else { return }
        let target = Self.now + lead
        let action = Action(number: lastNumber + 1, nowPlaying: nextPlaying, seeks: seeks,
                            position: targetPosition, hostTime: target, preserveHost: preserveHost ? true : nil)
        pending = true
        pendingAction = action
        send(Signal(kind: .propose, action: action))
        setActionTimeout(action.number, seconds: max(0.55, target - Self.now - 0.15))
    }

    private static var now: Double { ProcessInfo.processInfo.systemUptime }

    private func startStreaming(role newRole: Role, connect: @MainActor () throws -> Void) {
        guard phase == .idle else { return }
        closedByPeer = false
        canRecoverClosedConnection = false
        failure = nil
        phase = .verifying
        role = newRole
        controlHost = newRole == .host
        do {
            try connect()
        } catch {
            close(message: String(localized: "Could not open the local connection."))
        }
    }

    private func start(role newRole: Role, connect: @escaping @MainActor () throws -> Void) {
        guard phase == .idle, let file = playback?.file else { return }
        closedByPeer = false
        canRecoverClosedConnection = false
        failure = nil
        phase = .verifying
        role = newRole
        controlHost = newRole == .host
        let worker = Task.detached(priority: .utility) { try Self.fileHash(file) }
        hashTask = Task { [weak self] in
            defer { worker.cancel() }
            do {
                let digest = try await withTaskCancellationHandler {
                    try await worker.value
                } onCancel: { worker.cancel() }
                try Task.checkCancellation()
                guard let self else { return }
                self.fingerprint = digest
                try connect()
                self.hashTask = nil
            } catch is CancellationError {
                return
            } catch {
                self?.close(message: String(localized: "Could not prepare the file or open the local connection."))
            }
        }
    }

    nonisolated private static func fileHash(_ file: URL) throws -> String {
        let info = try file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard info.isRegularFile == true, let size = info.fileSize, (1...134_217_728).contains(size) else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var sum = SHA256()
        var bytes = 0
        while let block = try handle.read(upToCount: 65_536), !block.isEmpty {
            try Task.checkCancellation()
            bytes += block.count
            guard bytes <= size else { throw CocoaError(.fileReadUnknown) }
            sum.update(data: block)
        }
        guard bytes == size else { throw CocoaError(.fileReadUnknown) }
        return Data(sum.finalize()).base64EncodedString()
    }

    private func listen(at address: NWEndpoint.Host, streaming: Bool) throws {
        var key = Data(count: 32)
        let result = key.withUnsafeMutableBytes { raw in
            SecRandomCopyBytes(kSecRandomDefault, raw.count, raw.baseAddress!)
        }
        guard result == errSecSuccess else { throw CocoaError(.fileReadUnknown) }
        let sessionKey = key
        let parameters = try Self.networkParameters(key: sessionKey, loopbackOnly: usesLoopback)
        if !streaming || usesLoopback {
            parameters.requiredLocalEndpoint = .hostPort(host: address, port: .any)
        }
        let listener = try NWListener(using: parameters)
        self.listener = listener
        phase = .waiting
        setTimeout(seconds: 120, message: String(localized: "The invitation expired. Try again from SoundShare."))
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            MainActor.assumeIsolated {
                guard let self, let listener, self.listener === listener else { return }
                switch state {
                case .ready:
                    guard let port = listener.port else { return }
                    let invite = MusicSharingInvite(host: address, port: port, key: sessionKey, streamsAudio: streaming)
                    if streaming { self.streamedInvite = invite }
                    if let tunnel = self.tunnel {
                        tunnel.publish(localPort: port.rawValue)
                        self.publishedControlPort = port.rawValue
                    }
                    self.invitation = invite.text
                case .failed:
                    self.close(message: String(localized: "The local network is unavailable on this device."))
                default: break
                }
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            MainActor.assumeIsolated {
                guard let self, self.connection == nil, self.phase == .waiting,
                      case .hostPort(let host, _) = connection.endpoint,
                      self.tunnel == nil
                        ? MusicSharingInvite.isLocal(host, allowLoopback: self.allowLoopback)
                        : host == .ipv4(.loopback) else {
                    connection.cancel()
                    return
                }
                self.attach(connection)
            }
        }
        listener.start(queue: .main)
    }

    nonisolated static func hasPairingCipher(_ connection: NWConnection) -> Bool {
        guard let tls = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata else { return false }
        return sec_protocol_metadata_get_negotiated_tls_ciphersuite(tls.securityProtocolMetadata).rawValue == pairingCipher
    }

    nonisolated static func networkParameters(key: Data, loopbackOnly: Bool = false) throws -> NWParameters {
        guard let cipher = tls_ciphersuite_t(rawValue: pairingCipher) else {
            throw CocoaError(.featureUnsupported)
        }
        let options = NWProtocolTLS.Options()
        let tls = options.securityProtocolOptions
        let secret = key.withUnsafeBytes { DispatchData(bytes: $0) }
        // This stable TLS identity keeps previously installed SoundShare clients compatible.
        let identity = Data("DashDocs Music v1".utf8).withUnsafeBytes { DispatchData(bytes: $0) }
        sec_protocol_options_add_pre_shared_key(tls, secret as __DispatchData, identity as __DispatchData)
        sec_protocol_options_set_min_tls_protocol_version(tls, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(tls, .TLSv12)
        sec_protocol_options_append_tls_ciphersuite(tls, cipher)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: options, tcp: tcp)
        parameters.includePeerToPeer = !loopbackOnly
        parameters.prohibitedInterfaceTypes = [.cellular]
        if loopbackOnly { parameters.requiredInterfaceType = .loopback }
        return parameters
    }

    private func attach(_ connection: NWConnection) {
        self.connection = connection
        phase = .connecting
        let token = UUID()
        currentConnectionID = token
        setTimeout(seconds: streamedInvite == nil || tunnel != nil ? 12 : 30,
                   message: String(localized: "The secure connection timed out."))
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            MainActor.assumeIsolated {
                guard let self, let connection, self.currentConnectionID == token else { return }
                switch state {
                case .ready:
                    guard Self.hasPairingCipher(connection) else {
                        self.close(message: String(localized: "The secure connection was refused."))
                        return
                    }
                    guard !self.authenticated else { return }
                    self.authenticated = true
                    self.listener?.cancel()
                    self.listener = nil
                    if let port = self.publishedControlPort {
                        self.tunnel?.withdraw(localPort: port)
                        self.publishedControlPort = nil
                    }
                    self.invitation = nil
                    if let invite = self.streamedInvite {
                        if self.isHost {
                            self.beginRelay(invite: invite, token: token)
                        } else if self.tunnel != nil {
                            self.setTimeout(seconds: Self.bluetoothRelayPreparation,
                                            message: String(localized: "The host did not announce the Bluetooth stream in time."))
                        }
                    } else {
                        self.send(Signal(kind: .file, fingerprint: self.fingerprint))
                    }
                    self.receiveHeader(token: token)
                case .waiting(let error):
                    if case .tls = error {
                        self.close(message: String(localized: "The secure connection was refused."))
                    }
                    // A route may be temporarily unavailable while Network.framework
                    // waits for a new path. Keep the authenticated session on that path.
                case .failed, .cancelled:
                    self.close(message: self.leaveTask == nil ? String(localized: "The connection was interrupted. Try again from SoundShare.") : nil)
                default: break
                }
            }
        }
        connection.start(queue: .main)
    }

    private func relayKey(for invite: MusicSharingInvite, generation: UUID?) -> Data {
        let domain = generation.map { "MaxMusic relay v1/" + $0.uuidString } ?? "MaxMusic relay v1"
        return Data(HMAC<SHA256>.authenticationCode(for: Data(domain.utf8), using: SymmetricKey(data: invite.key)))
    }

    private var connectedLocalAddress: NWEndpoint.Host? {
        guard case .hostPort(let host, _) = connection?.currentPath?.localEndpoint,
              MusicSharingInvite.isLocal(host, allowLoopback: allowLoopback) else { return nil }
        return host
    }

    private var connectedPeerAddress: NWEndpoint.Host? {
        let endpoint = connection?.currentPath?.remoteEndpoint ?? connection?.endpoint
        guard case .hostPort(let host, _) = endpoint,
              MusicSharingInvite.isLocal(host, allowLoopback: allowLoopback) else { return nil }
        return host
    }

    private var streamInterface: NWInterface? {
        MusicSharingInvite.localInterface(of: connection?.currentPath) ?? controlInterface
    }

    private func beginRelay(invite: MusicSharingInvite, token: UUID) {
        guard let playback, let file = playback.file, let requestedTitle else { rejectProtocol(); return }
        setTimeout(seconds: tunnel == nil ? 30 : Self.bluetoothRelayPreparation,
                   message: String(localized: "The host took too long to prepare the stream."))
        let fileExtension = (playback.fileExtension ?? file.pathExtension).lowercased()
        let title = String(decoding: requestedTitle.utf8.prefix(150), as: UTF8.self)
            .components(separatedBy: .controlCharacters).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let generation = trackGeneration
        let tunnel = self.tunnel
        let interface = tunnel == nil ? streamInterface : nil
        let address = tunnel == nil
            ? MusicSharingInvite.scoped(connectedLocalAddress ?? invite.host, on: interface)
            : .ipv4(.loopback)
        streamTask = Task { [weak self] in
            do {
                guard let self else { return }
                let relay = try await MusicSharingRelay(file: file, address: address, interface: interface,
                    key: self.relayKey(for: invite, generation: generation), allowLoopback: self.usesLoopback,
                    forBluetooth: tunnel != nil)
                guard self.currentConnectionID == token, self.trackGeneration == generation, !Task.isCancelled else {
                    relay.stop()
                    return
                }
                self.relay = relay
                tunnel?.publish(localPort: relay.port)
                let media = StreamDescriptor(port: relay.port, size: Int64(relay.byteCount), fileExtension: relay.encodedExtension ?? fileExtension,
                    title: title.isEmpty ? String(localized: "Shared track") : title, position: playback.position())
                guard media.valid, playback.prepare() else {
                    self.close(message: String(localized: "This track cannot be played in the session."))
                    return
                }
                self.prepared = true
                self.streamTitle = media.title
                if tunnel != nil {
                    self.setTimeout(seconds: Self.bluetoothGuestPreparation,
                                    message: String(localized: "The other device could not prepare Bluetooth playback."))
                }
                self.send(Signal(kind: .stream, stream: media))
                self.send(Signal(kind: .ready, supportsTrackChange: true, supportsSharedControls: true,
                                 supportsBluetoothTiming: tunnel != nil ? true : nil,
                                 wantsPlayback: self.startWhenReady, outputHeld: self.localOutputHeld))
            } catch {
                guard let self, self.currentConnectionID == token, self.trackGeneration == generation,
                      !Task.isCancelled else { return }
                self.close(message: String(localized: "The local audio stream could not start."))
            }
        }
    }

    private func openStream(_ media: StreamDescriptor, invite: MusicSharingInvite) {
        let token = currentConnectionID
        let generation = trackGeneration
        let tunnel = self.tunnel
        if tunnel != nil {
            setTimeout(seconds: Self.bluetoothGuestPreparation,
                       message: String(localized: "Preparing the Bluetooth player timed out."))
        }
        let interface = tunnel == nil ? streamInterface : nil
        let host = tunnel == nil
            ? MusicSharingInvite.scoped(connectedPeerAddress ?? invite.host, on: interface)
            : .ipv4(.loopback)
        streamTask = Task { [weak self] in
            do {
                guard let self else { return }
                let port: UInt16
                if let tunnel {
                    port = try await tunnel.forward(remotePort: media.port)
                    guard self.currentConnectionID == token, self.trackGeneration == generation, !Task.isCancelled else { return }
                } else {
                    port = media.port
                }
                let stream = try MusicSharingStream(host: host, port: port,
                    key: self.relayKey(for: invite, generation: generation), size: media.size,
                    fileExtension: media.fileExtension, interface: interface, allowLoopback: self.usesLoopback,
                    forBluetooth: tunnel != nil)
                self.stream = stream
                stream.onFailure = { [weak self] error in
                    guard let self, self.currentConnectionID == token, self.trackGeneration == generation else { return }
                    self.close(message: error.localizedDescription)
                }
                stream.onEnd = { [weak self] in
                    guard let self, self.currentConnectionID == token, self.trackGeneration == generation else { return }
                    self.trackEnded()
                }
                stream.onInterruption = { [weak self] in
                    guard let self, self.currentConnectionID == token, self.trackGeneration == generation else { return }
                    self.pauseForAudioInterruption()
                }
                if tunnel != nil {
                    stream.onPlaybackConfirmation = { [weak self] confirmed in
                        guard let self, self.currentConnectionID == token, self.trackGeneration == generation else { return }
                        self.playbackConfirmed = confirmed && self.playing
                    }
                }
                self.willJoin?()
                self.cancelGuestObservation = self.observeGuestOutput? { [weak self] in
                    guard let self, self.currentConnectionID == token, self.trackGeneration == generation else { return }
                    self.pauseForAudioInterruption()
                }
                let playback = try await stream.makePlayback(initialPosition: media.position)
                guard self.currentConnectionID == token, self.trackGeneration == generation, !Task.isCancelled else {
                    playback.finish()
                    return
                }
                guard playback.prepare() else { throw CocoaError(.fileReadUnknown) }
                self.playback = playback
                self.prepared = true
                if tunnel != nil {
                    self.setTimeout(seconds: 16, message: String(localized: "Synchronizing the Bluetooth clocks timed out."))
                }
                self.send(Signal(kind: .ready, supportsTrackChange: true, supportsSharedControls: true,
                                 supportsBluetoothTiming: tunnel != nil ? true : nil,
                                 wantsPlayback: self.startWhenReady, outputHeld: self.localOutputHeld))
            } catch {
                guard let self, self.currentConnectionID == token, self.trackGeneration == generation,
                      !Task.isCancelled else { return }
                if let failure = error as? LocalizedError, let description = failure.errorDescription {
                    self.close(message: description)
                    return
                }
                self.close(message: String(localized: "Could not play this stream. Make sure the other device still has the track open."))
            }
        }
    }

    private func send(_ signal: Signal) {
        var signal = signal
        signal.generation = trackGeneration
        guard authenticated, let connection, let bytes = try? JSONEncoder().encode(signal),
              (1...Self.messageLimit).contains(bytes.count) else { return }
        var length = UInt32(bytes.count).bigEndian
        var packet = withUnsafeBytes(of: &length) { Data($0) }
        packet.append(bytes)
        let token = currentConnectionID
        connection.send(content: packet, completion: .contentProcessed { [weak self] error in
            MainActor.assumeIsolated {
                guard error != nil, let self, self.currentConnectionID == token else { return }
                self.close(message: self.leaveTask == nil ? String(localized: "Could not send the command.") : nil)
            }
        })
    }

    private func receiveHeader(token: UUID) {
        receive(count: 4, token: token) { [weak self] header in
            let count = header.reduce(0) { ($0 << 8) | Int($1) }
            guard let self else { return }
            guard (1...Self.messageLimit).contains(count) else { self.rejectProtocol(); return }
            self.receive(count: count, token: token) { [weak self] bytes in
                guard let self, self.currentConnectionID == token else { return }
                if let delay = self.loopbackControlDelay {
                    Task { @MainActor [weak self] in
                        do { try await Task.sleep(for: delay) } catch { return }
                        self?.receiveSignal(bytes, token: token)
                    }
                } else {
                    self.receiveSignal(bytes, token: token)
                }
            }
        }
    }

    private func receiveSignal(_ bytes: Data, token: UUID) {
        guard currentConnectionID == token else { return }
        let arrived = Self.now
        guard let signal = try? JSONDecoder().decode(Signal.self, from: bytes) else { rejectProtocol(); return }
        handle(signal, arrived: arrived)
        if currentConnectionID == token { receiveHeader(token: token) }
    }

    private func receive(count: Int, token: UUID, _ received: @escaping @MainActor @Sendable (Data) -> Void) {
        connection?.receive(minimumIncompleteLength: count, maximumLength: count) { [weak self] bytes, _, _, error in
            MainActor.assumeIsolated {
                guard let self, self.currentConnectionID == token else { return }
                guard error == nil, let bytes, bytes.count == count else {
                    self.close(message: self.leaveTask == nil ? String(localized: "The connection was interrupted. Try again from SoundShare.") : nil)
                    return
                }
                received(bytes)
            }
        }
    }

    private func handle(_ signal: Signal, arrived: TimeInterval) {
        // Messages from the superseded playback can still be queued on the
        // old generation while the two endpoints advance to the next track.
        guard signal.generation == trackGeneration || signal.kind == .leave else { return }
        guard leaveTask == nil || signal.kind == .leave else { return }
        switch signal.kind {
        case .leave:
            guard authenticated, remoteSupportsSharedControls else { return }
            closedByPeer = true
            close(message: nil)
        case .select:
            guard controlHost, phase == .ready, remoteSupportsTrackChange, streamedInvite != nil,
                  let change = signal.trackChange, change.guestBecomesLead else { rejectProtocol(); return }
            announceTrackChange(change)
        case .change:
            guard !controlHost, phase == .ready, remoteSupportsTrackChange, streamedInvite != nil,
                  let change = signal.trackChange else { rejectProtocol(); return }
            useTrack(change, local: change.guestBecomesLead ? selectedTrack : nil)
        case .file:
            guard authenticated, streamedInvite == nil, !prepared,
                  let digest = signal.fingerprint, digest == fingerprint else {
                close(message: String(localized: "Both devices must select the same audio file."))
                return
            }
            guard playback?.prepare() == true else {
                close(message: String(localized: "The player could not prepare this file for shared listening."))
                return
            }
            prepared = true
            send(Signal(kind: .ready))
        case .stream:
            guard role == .guest, !prepared, streamTask == nil, let invite = streamedInvite,
                  let media = signal.stream, media.valid else { rejectProtocol(); return }
            streamTitle = media.title
            openStream(media, invite: invite)
        case .ready:
            guard !remoteReady, prepared || (role == .guest && streamTask != nil) else { rejectProtocol(); return }
            remoteReady = true
            if streamedInvite != nil {
                remoteSupportsTrackChange = signal.supportsTrackChange == true
                remoteSupportsSharedControls = signal.supportsSharedControls == true
                remoteSupportsBluetoothTiming = signal.supportsBluetoothTiming == true
                if let held = signal.outputHeld { remoteOutputHeld = held }
                peerStartWhenReady = signal.wantsPlayback
                if localOutputHeld && remoteSupportsSharedControls {
                    send(Signal(kind: .routeHold, outputHeld: true))
                }
            }
            stopRelay(retiringRelay)
            retiringRelay = nil
            if isHost {
                if tunnel != nil {
                    setTimeout(seconds: 16, message: String(localized: "Synchronizing the Bluetooth clocks timed out."))
                }
                ping()
            }
        case .ping:
            guard role == .guest, remoteReady, let sent = signal.sent, sent.isFinite else { rejectProtocol(); return }
            let position = playing && !pending ? playback?.position() : nil
            send(Signal(kind: .pong, sent: sent, peerReceived: arrived, peerReturned: Self.now, peerPosition: position))
        case .pong:
            guard isHost, let sent = signal.sent, let peerIn = signal.peerReceived,
                  let peerOut = signal.peerReturned else { rejectProtocol(); return }
            guard sent == sentPing else {
                if phase != .ready { rejectProtocol() }
                return
            }
            sentPing = nil
            let sample = MusicSharingClock(sent: sent, receivedByPeer: peerIn, returnedByPeer: peerOut,
                                          received: arrived, maximumRoundTrip: maximumRoundTrip)
            if phase == .ready {
                comparePosition(sample: sample, reported: signal.peerPosition, at: peerOut, arrived: arrived)
                return
            }
            if let sample, clock.map({ sample.roundTrip < $0.roundTrip }) ?? true { clock = sample }
            samples += 1
            if samples < (usesBluetoothTiming && clock != nil ? 3 : 5) { ping(); return }
            guard let clock else { close(message: String(localized: "Network latency varies too much to synchronize playback.")); return }
            send(Signal(kind: .clock, offset: clock.offset, latency: clock.roundTrip))
            markReady(roundTrip: clock.roundTrip)
        case .clock:
            guard role == .guest, remoteReady, phase == .connecting, let offset = signal.offset, offset.isFinite,
                  let latency = signal.latency, (0...maximumRoundTrip).contains(latency) else { rejectProtocol(); return }
            guestOffset = offset
            markReady(roundTrip: latency)
        case .requestPlayback:
            guard remoteSupportsSharedControls, isHost, let wants = signal.wantsPlayback else { return }
            if phase == .connecting {
                peerStartWhenReady = wants
                return
            }
            guard phase == .ready else { return }
            if wants {
                if !playing && !pending { propose(playing: true, position: atEnd ? 0 : position, seeks: atEnd) }
            } else {
                parkBoth(ended: false)
            }
        case .routeHold:
            guard remoteSupportsSharedControls, let held = signal.outputHeld else { return }
            remoteOutputHeld = held
            if held, phase == .ready {
                if isHost { parkBoth(ended: false) }
                else {
                    _ = playback?.pause(nil)
                    applyTask?.cancel()
                    applyTask = nil
                    playing = false
                    playbackConfirmed = false
                }
            }
        case .park:
            guard remoteSupportsSharedControls, !isHost, phase == .ready, let number = signal.number,
                  (lastNumber...1_000_000).contains(number), let point = signal.peerPosition,
                  (0...172_800).contains(point) else { return }
            parkLocally(number: number, at: signal.ended == true ? nil : point, ended: signal.ended == true)
        case .propose:
            if let number = signal.action?.number, number <= lastNumber { return }
            guard role == .guest, phase == .ready, !pending, let action = signal.action, action.valid,
                  action.number == lastNumber + 1, let guestOffset else { rejectProtocol(); return }
            let start = action.hostTime + guestOffset
            guard (0.25...maximumSchedulingLead).contains(start - arrived) else { recoverAction(action.number); return }
            pendingAction = action
            pending = true
            send(Signal(kind: .arm, number: action.number))
            setActionTimeout(action.number, seconds: max(0.05, start - Self.now - 0.04))
        case .arm:
            if let number = signal.number, number <= lastNumber { return }
            guard isHost, phase == .ready, let action = pendingAction,
                  signal.number == action.number else { rejectProtocol(); return }
            guard (0.13...maximumSchedulingLead).contains(action.hostTime - arrived) else { recoverAction(action.number); return }
            send(Signal(kind: .commit, number: action.number))
            apply(action, localTime: action.hostTime)
        case .commit:
            if let number = signal.number, number <= lastNumber { return }
            guard role == .guest, phase == .ready, let action = pendingAction, signal.number == action.number,
                  let guestOffset else { rejectProtocol(); return }
            let start = action.hostTime + guestOffset
            guard (0.05...maximumSchedulingLead).contains(start - arrived) else { recoverAction(action.number); return }
            apply(action, localTime: start)
        case .adjust:
            if let number = signal.action?.number, number <= lastNumber { return }
            guard role == .guest, phase == .ready, let action = signal.action,
                  action.valid, action.nowPlaying, action.seeks, action.number == lastNumber + 1,
                  let guestOffset else { rejectProtocol(); return }
            let offset = signal.offset.flatMap { $0.isFinite ? $0 : nil } ?? guestOffset
            let start = action.hostTime + offset
            lastNumber = action.number
            guard playing, !pending, (0.10...3).contains(start - arrived) else { return }
            self.guestOffset = offset
            pending = true
            apply(action, localTime: start, correctingDrift: true)
        }
    }

    private func ping() {
        let mark = Self.now
        sentPing = mark
        send(Signal(kind: .ping, sent: mark))
    }

    private func markReady(roundTrip: TimeInterval) {
        timeout?.cancel()
        timeout = nil
        roundTripMilliseconds = Int((roundTrip * 1000).rounded())
        let localIntent = startWhenReady
        let peerIntent = peerStartWhenReady
        startWhenReady = nil
        peerStartWhenReady = nil
        phase = .ready
        if isHost, streamedInvite != nil, let playback {
            if localOutputHeld || remoteOutputHeld {
                if remoteSupportsSharedControls { parkBoth(ended: false) }
                else { parkLocally(number: lastNumber, at: nil, ended: false) }
                return
            }
            if localIntent == false || peerIntent == false {
                if remoteSupportsSharedControls { parkBoth(ended: false) }
                else { parkLocally(number: lastNumber, at: nil, ended: false) }
                return
            }
            let preserveCurrentTrack = trackGeneration == nil && playback.resumeExisting()
            if preserveCurrentTrack || trackGeneration != nil || localIntent == true || peerIntent == true {
                propose(playing: true, position: playback.position(), seeks: false, preserveHost: preserveCurrentTrack)
            }
        }
    }

    private func apply(_ action: Action, localTime: TimeInterval, correctingDrift: Bool = false) {
        timeout?.cancel()
        timeout = nil
        pendingAction = nil
        lastNumber = action.number
        guard let playback else { rejectProtocol(); return }
        let starts = action.nowPlaying
        if starts && (localOutputHeld || remoteOutputHeld) {
            parkLocally(number: action.number, at: nil, ended: atEnd)
            return
        }
        let wasPlaying = playing
        let keepHostPlaying = isHost && action.preserveHost == true
        if starts && !wasPlaying && !keepHostPlaying && !playback.play(action.position, localTime - Self.now) {
            recoverAction(action.number)
            return
        }
        applyTask = Task { [weak self] in
            // A seek during playback keeps the old position playing until shortly
            // before the new scheduled start, rather than pausing for a network round trip.
            if starts && wasPlaying && !keepHostPlaying {
                do { try await Task.sleep(for: .seconds(max(0, localTime - Self.now - 0.065))) }
                catch { return }
                guard let self else { return }
                let remaining = localTime - Self.now
                if correctingDrift && remaining < 0.02 {
                    // A late maintenance seek must not interrupt a still-playing title.
                    self.pending = false
                    self.applyTask = nil
                    return
                }
                guard self.playback?.play(action.position, remaining) == true else {
                    self.recoverAction(action.number)
                    return
                }
            }
            do { try await Task.sleep(for: .seconds(max(0, localTime - Self.now))) }
            catch { return }
            guard let self else { return }
            if !action.nowPlaying && self.playback?.pause(action.seeks ? action.position : nil) != true {
                self.recoverAction(action.number)
                return
            }
            self.playing = action.nowPlaying
            self.playbackConfirmed = self.playing
                && (self.isHost || self.tunnel == nil || self.stream?.confirmedBluetoothPlayback == true)
            if self.playing { self.atEnd = false }
            self.updateMonitor()
            self.pending = false
            self.applyTask = nil
        }
    }

    private func updateMonitor() {
        guard playing, isHost else {
            monitorTask?.cancel()
            monitorTask = nil
            driftSamples = 0
            return
        }
        guard monitorTask == nil else { return }
        let interval = monitorInterval
        monitorTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(interval)) }
                catch { return }
                guard let self, self.phase == .ready, self.playing else { return }
                if let sent = self.sentPing {
                    // A suspended phone or busy Bluetooth link can miss a
                    // timing sample without losing its authenticated session.
                    if Self.now - sent > 12 { self.sentPing = nil }
                } else if !self.pending {
                    self.ping()
                }
            }
        }
    }

    private func comparePosition(sample: MusicSharingClock?, reported: Double?, at peerTime: Double, arrived: Double) {
        let usableRoundTrip = tunnel == nil ? 0.10 : 0.24
        guard playing, !pending, let sample, sample.roundTrip < usableRoundTrip, let reported,
              (0...172_800).contains(reported), let clock, let playback, lastNumber < 1_000_000 else {
            driftSamples = 0
            return
        }
        let nowPosition = playback.position()
        let projected = reported + max(0, arrived - (peerTime - sample.offset))
        let threshold = tunnel == nil ? 0.18 : 0.35
        if abs(nowPosition - projected) > max(threshold, sample.roundTrip * 3) {
            driftSamples += 1
        } else {
            driftSamples = 0
        }
        guard driftSamples >= 2 else { return }
        driftSamples = 0

        // Re-anchor only after two observations so brief network jitter never
        // changes playback. The host continues without an audible restart.
        let leadTime = max(tunnel == nil ? 0.35 : 0.85, 3 * clock.roundTrip)
        let position = playback.position() + leadTime
        guard (0...172_800).contains(position) else { return }
        let action = Action(number: lastNumber + 1, nowPlaying: true, seeks: true,
                            position: position, hostTime: Self.now + leadTime)
        lastNumber = action.number
        pending = true
        send(Signal(kind: .adjust, offset: sample.offset, action: action))
        applyTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(leadTime)) }
            catch { return }
            self?.pending = false
            self?.applyTask = nil
        }
    }

    private func setActionTimeout(_ number: Int, seconds: TimeInterval) {
        timeout?.cancel()
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) }
            catch { return }
            guard let self, self.pendingAction?.number == number else { return }
            self.recoverAction(number)
        }
    }

    private func recoverAction(_ number: Int) {
        guard remoteSupportsSharedControls, phase == .ready else {
            close(message: String(localized: "Could not synchronize the playback command."))
            return
        }
        if isHost {
            parkBoth(ended: false)
        } else {
            parkLocally(number: number, at: nil, ended: atEnd)
            send(Signal(kind: .requestPlayback, wantsPlayback: false))
        }
        failure = tunnel == nil
            ? String(localized: "The playback command arrived too late. You can resume listening.")
            : String(localized: "Bluetooth could not start playback in time. You can resume listening.")
    }

    private func rejectProtocol() {
        close(message: String(localized: "Could not synchronize this session. Try again from SoundShare."))
    }

    private func setTimeout(seconds: TimeInterval, message: String) {
        timeout?.cancel()
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) }
            catch { return }
            self?.close(message: message)
        }
    }

    private func stopRelay(_ relay: MusicSharingRelay?) {
        guard let relay else { return }
        tunnel?.withdraw(localPort: relay.port)
        relay.stop()
    }

    private func close(message: String?) {
        canRecoverClosedConnection = remoteSupportsSharedControls && message != nil && leaveTask == nil
        let keepAudibleLead = canRecoverClosedConnection && isHost && playing && !hasOutputHold
            && playback?.resumeExisting() == true
        currentConnectionID = UUID()
        leaveTask?.cancel()
        leaveTask = nil
        controlTask?.cancel()
        controlTask = nil
        publishedControlPort = nil
        timeout?.cancel()
        timeout = nil
        hashTask?.cancel()
        hashTask = nil
        streamTask?.cancel()
        streamTask = nil
        stopRelay(relay)
        relay = nil
        stopRelay(retiringRelay)
        retiringRelay = nil
        selectionTimeout?.cancel()
        selectionTimeout = nil
        selectedTrack = nil
        cancelGuestObservation?()
        cancelGuestObservation = nil
        applyTask?.cancel()
        applyTask = nil
        monitorTask?.cancel()
        monitorTask = nil
        driftSamples = 0
        listener?.cancel()
        listener = nil
        connection?.cancel()
        connection = nil
        if prepared, let playback {
            if streamedInvite == nil || !isHost || (message != nil && phase == .ready && !keepAudibleLead) {
                _ = playback.pause(nil)
            }
            playback.finish()
        }
        stream?.onPlaybackConfirmation = nil
        stream?.stop()
        stream = nil
        let previousTunnel = tunnel
        tunnel = nil
        previousTunnel?.stop()
        streamedInvite = nil
        controlInterface = nil
        controlHost = false
        trackGeneration = nil
        remoteSupportsTrackChange = false
        remoteSupportsSharedControls = false
        remoteSupportsBluetoothTiming = false
        // A network failure must not undo the local AirPods safety hold.
        if message == nil { localOutputHeld = false }
        remoteOutputHeld = false
        startWhenReady = nil
        peerStartWhenReady = nil
        atEnd = false
        streamTitle = nil
        requestedTitle = initialTitle
        playback = localPlayback
        fingerprint = nil
        remoteReady = false
        authenticated = false
        prepared = false
        phase = .idle
        role = nil
        playing = false
        playbackConfirmed = false
        pending = false
        invitation = nil
        failure = message
        clock = nil
        guestOffset = nil
        roundTripMilliseconds = nil
        samples = 0
        sentPing = nil
        pendingAction = nil
        lastNumber = 0
    }
}
