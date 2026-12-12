import Combine
import CryptoKit
import Foundation
import ImageIO
import Network
import Security
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#endif

struct MusicNearbyProfile: Codable, Equatable, Sendable {
    var name: String
    var image: Data?

    static let maximumImageBytes = 12_288

    static func nameOnNetwork(_ value: String) -> String? {
        let name = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.utf8.count <= 64,
              name.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return name
    }

    static func thumbnail(_ url: URL) throws -> Data {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 96,
            kCGImageSourceShouldCache: false
        ]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let result = CFDataCreateMutable(nil, 0),
              let destination = CGImageDestinationCreateWithData(result, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw MusicNearbyError.invalidPhoto }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.70] as CFDictionary)
        guard CGImageDestinationFinalize(destination), CFDataGetLength(result) <= maximumImageBytes else {
            throw MusicNearbyError.invalidPhoto
        }
        return result as Data
    }

    var validated: MusicNearbyProfile? {
        guard let name = Self.nameOnNetwork(name) else { return nil }
        guard let image else { return .init(name: name) }
        guard image.count <= Self.maximumImageBytes,
              let source = CGImageSourceCreateWithData(image as CFData, nil),
              CGImageSourceGetType(source) as String? == UTType.jpeg.identifier,
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int,
              (1...96).contains(width), (1...96).contains(height)
        else { return .init(name: name) }
        return .init(name: name, image: image)
    }
}

struct MusicNearbyPeer: Identifiable, Equatable, Sendable {
    let key: Data
    let name: String
    var isListening = false
    var canJoin = false
    var id: Data { key }
}

struct MusicNearbyFriend: Identifiable, Codable, Sendable {
    let key: Data
    var profile: MusicNearbyProfile
    var id: Data { key }
}

enum MusicNearbyError: Error {
    case keychain, invalidPhoto, invalidEnvelope
}

struct MusicNearbyPayload: Codable, Sendable {
    let id: UUID
    let created: Date
    let profile: MusicNearbyProfile
    let invitation: String
    var requestID: UUID? = nil
    var bluetoothChallenge: Data? = nil
}

enum MusicNearbyEnvelope {
    typealias PrivateKey = Curve25519.KeyAgreement.PrivateKey
    typealias PublicKey = Curve25519.KeyAgreement.PublicKey

    private struct Wire: Codable {
        let sender: Data
        let encapsulation: Data
        let ciphertext: Data
    }

    static let maximumBytes = 24_576
    private static let context = Data("MaxMusic Nearby v1".utf8)
    private static let suite = HPKE.Ciphersuite.Curve25519_SHA256_ChachaPoly

    static func seal(_ payload: MusicNearbyPayload, from key: PrivateKey, to recipient: Data) throws -> Data {
        guard payload.profile.validated != nil, payload.invitation.utf8.count <= 100 else {
            throw MusicNearbyError.invalidEnvelope
        }
        let recipientKey = try PublicKey(rawRepresentation: recipient)
        var sender = try HPKE.Sender(recipientKey: recipientKey, ciphersuite: suite, info: context, authenticatedBy: key)
        let ciphertext = try sender.seal(JSONEncoder().encode(payload))
        let wire = Wire(sender: key.publicKey.rawRepresentation, encapsulation: sender.encapsulatedKey, ciphertext: ciphertext)
        let data = try JSONEncoder().encode(wire)
        guard data.count <= maximumBytes else { throw MusicNearbyError.invalidEnvelope }
        return data
    }

    static func open(_ data: Data, with key: PrivateKey, now: Date = Date()) throws -> (Data, MusicNearbyPayload) {
        guard data.count <= maximumBytes else { throw MusicNearbyError.invalidEnvelope }
        let wire = try JSONDecoder().decode(Wire.self, from: data)
        let sender = try PublicKey(rawRepresentation: wire.sender)
        var recipient = try HPKE.Recipient(privateKey: key, ciphersuite: suite, info: context,
                                           encapsulatedKey: wire.encapsulation, authenticatedBy: sender)
        let raw = try JSONDecoder().decode(MusicNearbyPayload.self, from: recipient.open(wire.ciphertext))
        guard (-15...120).contains(now.timeIntervalSince(raw.created)),
              let profile = raw.profile.validated, raw.invitation.utf8.count <= 100
        else { throw MusicNearbyError.invalidEnvelope }
        guard raw.bluetoothChallenge.map({ $0.count == 16 }) != false else { throw MusicNearbyError.invalidEnvelope }
        return (wire.sender, .init(id: raw.id, created: raw.created, profile: profile, invitation: raw.invitation,
                                  requestID: raw.requestID, bluetoothChallenge: raw.bluetoothChallenge))
    }

    static func loadIdentity() throws -> PrivateKey {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "fr.rafael.MaxMusic.nearby",
            kSecAttrAccount as String: "device-key"
        ]
        var find = query
        find[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(find as CFDictionary, &item)
        if status == errSecSuccess, let bytes = item as? Data {
            return try PrivateKey(rawRepresentation: bytes)
        }
        guard status == errSecItemNotFound else { throw MusicNearbyError.keychain }
        let generated = PrivateKey()
        var insert = query
        insert[kSecValueData as String] = generated.rawRepresentation
        #if os(iOS)
        insert[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        #endif
        guard SecItemAdd(insert as CFDictionary, nil) == errSecSuccess else { throw MusicNearbyError.keychain }
        return generated
    }
}

@MainActor
final class MusicNearby: ObservableObject {
    struct Offer: Identifiable {
        let sender: MusicNearbyFriend
        let payload: MusicNearbyPayload
        let route: NWInterface?
        var peerHost: NWEndpoint.Host? = nil
        var tunnel: MusicBluetoothTunnel? = nil
        var id: UUID { payload.id }
    }

    @Published private(set) var peers: [MusicNearbyPeer] = []
    @Published private(set) var friends: [MusicNearbyFriend]
    @Published private(set) var profile: MusicNearbyProfile
    @Published private(set) var visible = false
    @Published private(set) var scanReady = false
    @Published private(set) var offer: Offer?
    @Published private(set) var status: String?
    var onJoinRequest: ((MusicNearbyPeer, UUID, MusicBluetoothTunnel?) -> Bool)?
    var canAcceptBluetoothChannel: (() -> Bool)?

    private struct BluetoothExchange {
        let tunnel: MusicBluetoothTunnel
        var challenge: Data?
        var peer: Data?
        var requestID: UUID?
        let initiatedLocally: Bool
    }

    private static let service = "_maxmusic._tcp"
    private static let profileKey = "maxmusic.nearby.profile"
    private static let friendsKey = "maxmusic.nearby.friends"
    private let preferences: UserDefaults
    private let identityStore: @Sendable () throws -> MusicNearbyEnvelope.PrivateKey
    private let connectBluetooth: ((Data, @escaping ((any MusicBluetoothByteChannel)?) -> Void) -> Bool)?
    private var startTask: Task<Void, Never>?
    private var identity: MusicNearbyEnvelope.PrivateKey?
    private var listener: NWListener?
    private var browser: NWBrowser?
    private var channels: [UUID: NWConnection] = [:]
    private var channelTimeouts: [UUID: Task<Void, Never>] = [:]
    private var outgoingTickets: Set<UUID> = []
    private var peerRoutes: [Data: [NWEndpoint]] = [:]
    private var recentOffers: [(id: UUID, sender: Data)] = []
    private var offerTimeout: Task<Void, Never>?
    private var generation = UUID()
    private var serviceInstance: String?
    private var discoveryActive = true
    private var listening = false
    private var joinable = false
    #if os(iOS)
    private var isInForeground = true
    private var mobileSessionPeer: Data?
    private var mobileLastRoutes: [NWEndpoint]?
    #endif
    private var lanPeers: [Data: MusicNearbyPeer] = [:]
    private var bluetoothPeers: [MusicBluetoothNearby.Peer] = []
    private var bluetoothExchange: BluetoothExchange?
    private var bluetoothAttempt: UUID?
    private lazy var bluetooth: MusicBluetoothNearby = {
        let manager = MusicBluetoothNearby { [weak self] peers in
            self?.bluetoothPeers = peers
            self?.publishPeers()
        }
        manager.onIncomingChannel = { [weak self] channel in
            guard let self else { channel.close(); return }
            self.acceptBluetoothChannel(channel)
        }
        return manager
    }()

    init(preferences: UserDefaults = .standard,
         identityStore: @escaping @Sendable () throws -> MusicNearbyEnvelope.PrivateKey = { try MusicNearbyEnvelope.loadIdentity() },
         connectBluetooth: ((Data, @escaping ((any MusicBluetoothByteChannel)?) -> Void) -> Bool)? = nil) {
        self.preferences = preferences
        self.identityStore = identityStore
        self.connectBluetooth = connectBluetooth
        profile = Self.decode(MusicNearbyProfile.self, from: preferences.data(forKey: Self.profileKey), atMost: 17_000)?.validated
            ?? .init(name: Self.defaultName)
        friends = Array((Self.decode([MusicNearbyFriend].self, from: preferences.data(forKey: Self.friendsKey), atMost: 600_000) ?? [])
            .filter { $0.key.count == 32 && $0.profile.validated != nil }.prefix(32))
    }

    #if os(iOS)
    func updateMobileForeground(_ foreground: Bool) {
        isInForeground = foreground
        applyMobileAvailability()
    }

    func retainMobileSessionPeer(_ peer: Data?) {
        guard mobileSessionPeer != peer else { return }
        mobileSessionPeer = peer
        mobileLastRoutes = peer.flatMap { peerRoutes[$0] }
        applyMobileAvailability()
    }

    private func applyMobileAvailability() {
        let available = isInForeground || joinable || mobileSessionPeer != nil
        if !available { setDiscoveryActive(false) }
        bluetooth.updateBackgroundMode(!isInForeground, recoveryPeer: mobileSessionPeer)
        if available { setDiscoveryActive(true) }
    }
    #endif

    func setDiscoveryActive(_ enabled: Bool) {
        guard discoveryActive != enabled else { return }
        discoveryActive = enabled
        bluetooth.setDiscoveryActive(enabled)
        if let identity, let serviceInstance {
            listener?.service = enabled ? service(name: serviceInstance, identity: identity) : nil
        }
        if enabled {
            if visible, browser == nil { startBrowser(run: generation) }
            if !visible { resumeVisibility() }
        } else {
            browser?.cancel()
            browser = nil
            scanReady = false
            // Keep the last known routes while a connection is being established.
            // No discovery or periodic refresh runs until the app returns to the foreground.
        }
    }

    func resumeVisibility() {
        guard discoveryActive, !visible, startTask == nil else { return }
        let load = identityStore
        let run = generation
        startTask = Task { [weak self] in
            let result = await Task.detached(priority: .utility) { Result { try load() } }.value
            guard let self, self.generation == run, !Task.isCancelled else { return }
            self.startTask = nil
            switch result {
            case .success(let identity): self.start(identity: identity)
            case .failure:
                self.status = String(localized: "SoundShare cannot access its identity in Keychain.")
            }
        }
    }

    func setListening(_ playing: Bool, joinable: Bool) {
        guard listening != playing || self.joinable != joinable else { return }
        listening = playing
        self.joinable = joinable
        #if os(iOS)
        applyMobileAvailability()
        #endif
        guard let identity, let serviceInstance else { return }
        if discoveryActive { listener?.service = service(name: serviceInstance, identity: identity) }
        bluetooth.update(name: profile.name, listening: playing, joinable: joinable)
    }

    private func service(name: String, identity: MusicNearbyEnvelope.PrivateKey) -> NWListener.Service {
        let records = NWTXTRecord([
            "key": identity.publicKey.rawRepresentation.base64EncodedString(),
            "name": profile.name,
            "listening": listening ? "1" : "0",
            "joinable": joinable ? "1" : "0"
        ])
        return .init(name: name, type: Self.service, txtRecord: records)
    }

    func cancelOutgoingInvitation() {
        guard !outgoingTickets.isEmpty else { return }
        for ticket in Array(outgoingTickets) { finish(ticket) }
        status = nil
    }

    private static var defaultName: String {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
        #else
        "Mac"
        #endif
    }

    @discardableResult
    func updateProfile(_ draft: MusicNearbyProfile) -> Bool {
        guard let valid = draft.validated, draft.image == nil || valid.image != nil else { return false }
        guard valid != profile else { return true }
        let nameChanged = valid.name != profile.name
        profile = valid
        persist(valid, key: Self.profileKey)
        if nameChanged, let identity, let serviceInstance {
            if discoveryActive { listener?.service = service(name: serviceInstance, identity: identity) }
            bluetooth.update(name: valid.name, listening: listening, joinable: joinable)
        }
        return true
    }

    func setName(_ name: String) {
        _ = updateProfile(.init(name: name, image: profile.image))
    }

    func saveFriend(_ person: MusicNearbyFriend) {
        let details = friends.first { $0.key == person.key }
        friends.removeAll { $0.key == person.key }
        if friends.count >= 32 { friends.removeLast() }
        friends.insert(.init(key: person.key, profile: .init(name: person.profile.name,
                       image: person.profile.image ?? details?.profile.image)), at: 0)
        persist(friends, key: Self.friendsKey)
    }

    func removeFriend(_ key: Data) {
        friends.removeAll { $0.key == key }
        persist(friends, key: Self.friendsKey)
    }

    func takeOffer() -> String? {
        defer { rejectOffer() }
        guard let offer, Date().timeIntervalSince(offer.payload.created) <= 120 else { return nil }
        return offer.payload.invitation
    }

    func rejectOffer() {
        offerTimeout?.cancel()
        offerTimeout = nil
        offer = nil
    }

    private static let joinRequest = "soundshare-join"

    func requestJoin(_ person: MusicNearbyPeer, id: UUID) {
        if peerRoutes[person.key]?.isEmpty != false, requestBluetoothJoin(person, id: id) { return }
        sendMessage(Self.joinRequest, requestID: id, to: person)
    }

    @discardableResult
    func requestBluetoothJoin(_ person: MusicNearbyPeer, id: UUID) -> Bool {
        startBluetooth(to: person, requestID: id)
    }

    private func startBluetooth(to person: MusicNearbyPeer, requestID: UUID) -> Bool {
        guard visible, identity != nil, bluetoothAttempt == nil, bluetoothExchange == nil else { return false }
        bluetoothAttempt = requestID
        status = String(localized: "Connecting to \(person.name) over Bluetooth…")
        let completion: ((any MusicBluetoothByteChannel)?) -> Void = { [weak self] channel in
            guard let self, self.bluetoothAttempt == requestID else {
                channel?.close()
                return
            }
            self.bluetoothAttempt = nil
            guard let channel else {
                self.status = String(localized: "Could not open the Bluetooth connection.")
                if let route = self.routes(for: person.key)?.first,
                   self.peerRoutes[person.key]?.isEmpty != false, let identity = self.identity {
                    self.send(Self.joinRequest, requestID: requestID, identifiedBy: UUID(), to: person,
                              using: [route][...], from: identity, allowBluetoothFallback: false)
                }
                return
            }
            self.establishBluetooth(channel, peer: person.key, requestID: requestID)
        }
        let started = connectBluetooth?(person.key, completion)
            ?? bluetooth.connectChannel(to: person.key) { completion($0) }
        if !started { bluetoothAttempt = nil }
        return started
    }

    func acceptBluetoothChannel(_ channel: any MusicBluetoothByteChannel) {
        guard joinable || canAcceptBluetoothChannel?() == true,
              bluetoothExchange == nil, bluetoothAttempt == nil else { channel.close(); return }
        establishBluetooth(channel, peer: nil, requestID: nil)
    }

    private func establishBluetooth(_ channel: any MusicBluetoothByteChannel, peer: Data?, requestID: UUID?) {
        let outbound = peer != nil
        let tunnel = MusicBluetoothTunnel(channel: channel, openedLocally: outbound)
        var challenge: Data?
        if !outbound {
            var random = Data(count: 16)
            let result = random.withUnsafeMutableBytes { bytes in
                SecRandomCopyBytes(kSecRandomDefault, bytes.count, bytes.baseAddress!)
            }
            guard result == errSecSuccess else { channel.close(); return }
            challenge = random
        }
        bluetoothExchange = .init(tunnel: tunnel, challenge: challenge, peer: peer,
                                  requestID: requestID, initiatedLocally: outbound)
        tunnel.onSignal = { [weak self, weak tunnel] data in
            guard let self, let tunnel else { return false }
            return self.receiveBluetooth(data, on: tunnel)
        }
        tunnel.onStopped = { [weak self, weak tunnel] in
            guard let self, self.bluetoothExchange?.tunnel === tunnel else { return }
            self.bluetoothExchange = nil
        }
        tunnel.start()
        if let challenge { tunnel.signal(challenge) }
    }

    func cancelBluetoothRequest() {
        bluetoothAttempt = nil
        bluetooth.cancelChannelConnection()
        bluetoothExchange?.tunnel.stop()
    }

    func sendBluetoothOffer(_ invitation: String, requestID: UUID, on tunnel: MusicBluetoothTunnel) {
        guard let exchange = bluetoothExchange, exchange.tunnel === tunnel, !exchange.initiatedLocally,
              exchange.requestID == requestID, let peer = exchange.peer, let challenge = exchange.challenge,
              sendBluetooth(invitation, requestID: requestID, challenge: challenge, to: peer, through: tunnel) else {
            tunnel.stop()
            return
        }
    }

    private func sendBluetooth(_ invitation: String, requestID: UUID, challenge: Data,
                               to key: Data, through tunnel: MusicBluetoothTunnel) -> Bool {
        guard let identity else { return false }
        let payload = MusicNearbyPayload(id: UUID(), created: Date(), profile: .init(name: profile.name),
                                         invitation: invitation, requestID: requestID, bluetoothChallenge: challenge)
        guard let sealed = try? MusicNearbyEnvelope.seal(payload, from: identity, to: key) else { return false }
        return tunnel.signal(sealed)
    }

    private func receiveBluetooth(_ data: Data, on tunnel: MusicBluetoothTunnel) -> Bool {
        guard var exchange = bluetoothExchange, exchange.tunnel === tunnel, let identity else { return false }
        if exchange.initiatedLocally, exchange.challenge == nil, data.count == 16,
           let peer = exchange.peer, let requestID = exchange.requestID {
            exchange.challenge = data
            bluetoothExchange = exchange
            return sendBluetooth(Self.joinRequest, requestID: requestID, challenge: data, to: peer, through: tunnel)
        }
        guard let (sender, payload) = try? MusicNearbyEnvelope.open(data, with: identity),
              sender != identity.publicKey.rawRepresentation, let requestID = payload.requestID,
              let expected = exchange.challenge, expected == payload.bluetoothChallenge else { return false }
        if exchange.initiatedLocally {
            guard exchange.peer == sender, exchange.requestID == requestID, offer == nil,
                  let invite = MusicSharingInvite(payload.invitation, allowLoopback: true),
                  invite.streamsAudio, invite.host == .ipv4(.loopback) else { return false }
            tunnel.authorize()
            presentOffer(payload, sender: sender, route: nil, peerHost: nil, tunnel: tunnel)
            status = nil
            return true
        }
        guard exchange.peer == nil, payload.invitation == Self.joinRequest else { return false }
        exchange.peer = sender
        exchange.requestID = requestID
        bluetoothExchange = exchange
        tunnel.authorize()
        let peer = peers.first(where: { $0.key == sender }) ?? .init(key: sender, name: payload.profile.name)
        return onJoinRequest?(peer, requestID, tunnel) == true
    }

    func send(_ invitation: String, to person: MusicNearbyPeer, requestID: UUID? = nil) {
        sendMessage(invitation, requestID: requestID, to: person)
    }

    private func sendMessage(_ message: String, requestID: UUID?, to person: MusicNearbyPeer) {
        guard visible, let identity, let routes = routes(for: person.key), !routes.isEmpty else {
            status = String(localized: "This person is no longer available nearby.")
            return
        }
        cancelOutgoingInvitation()
        guard channels.count < 4 else {
            status = String(localized: "The connection is busy. Try again in a moment.")
            return
        }
        status = String(localized: "Connecting to \(person.name)…")
        send(message, requestID: requestID, identifiedBy: UUID(), to: person, using: routes[...], from: identity)
    }

    private func routes(for key: Data) -> [NWEndpoint]? {
        if let routes = peerRoutes[key], !routes.isEmpty { return routes }
        #if os(iOS)
        if key == mobileSessionPeer, let mobileLastRoutes, !mobileLastRoutes.isEmpty {
            return mobileLastRoutes
        }
        #endif
        guard let peer = bluetoothPeers.first(where: { $0.key == key }) else { return nil }
        return [.service(name: peer.serviceName, type: Self.service, domain: "local.", interface: nil)]
    }

    private func send(_ message: String, requestID: UUID?, identifiedBy id: UUID, to person: MusicNearbyPeer,
                      using routes: ArraySlice<NWEndpoint>, from identity: MusicNearbyEnvelope.PrivateKey,
                      allowBluetoothFallback: Bool = true) {
        guard let route = routes.first else {
            if allowBluetoothFallback, message == Self.joinRequest, let requestID,
               startBluetooth(to: person, requestID: requestID) { return }
            status = String(localized: "Could not reach \(person.name) on the network or over Bluetooth.")
            return
        }
        let parameters = Self.localTCP()
        if case .service(_, _, _, let interface) = route { parameters.requiredInterface = interface }
        let connection = NWConnection(to: route, using: parameters)
        guard let ticket = register(connection, seconds: routes.count == 1 ? 8 : 3) else {
            status = String(localized: "The connection is busy. Try again in a moment.")
            return
        }
        outgoingTickets.insert(ticket)
        let retry: @MainActor @Sendable () -> Void = { [weak self] in
            guard let self, self.channels[ticket] != nil else { return }
            self.finish(ticket)
            self.send(message, requestID: requestID, identifiedBy: id, to: person, using: routes.dropFirst(), from: identity,
                      allowBluetoothFallback: allowBluetoothFallback)
        }
        setDeadline(ticket, seconds: routes.count == 1 ? 8 : 3, onExpire: retry)
        connection.stateUpdateHandler = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self, let channel = self.channels[ticket] else { return }
                switch state {
                case .ready:
                    do {
                        let addressed = MusicSharingInvite(message)?.usingLocalAddress(of: channel.currentPath).text ?? message
                        let item = MusicNearbyPayload(id: id, created: Date(), profile: self.profile,
                                                      invitation: addressed, requestID: requestID)
                        let data = try MusicNearbyEnvelope.seal(item, from: identity, to: person.key)
                        self.sendFrame(data, receipt: Self.receipt(for: id), ticket: ticket, to: person, retry: retry)
                    } catch {
                        self.finish(ticket)
                        self.status = String(localized: "Could not prepare the invitation.")
                    }
                case .failed, .cancelled:
                    retry()
                default:
                    break
                }
            }
        }
        connection.start(queue: .main)
    }

    private static func localTCP() -> NWParameters {
        let options = NWProtocolTCP.Options()
        options.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: options)
        parameters.includePeerToPeer = true
        parameters.prohibitedInterfaceTypes = [.cellular]
        return parameters
    }

    func stop() {
        generation = UUID()
        startTask?.cancel()
        startTask = nil
        cancelBluetoothRequest()
        bluetooth.stop()
        bluetoothPeers = []
        lanPeers = [:]
        serviceInstance = nil
        browser?.cancel()
        listener?.cancel()
        for connection in channels.values { connection.cancel() }
        for timeout in channelTimeouts.values { timeout.cancel() }
        channels.removeAll()
        channelTimeouts.removeAll()
        outgoingTickets.removeAll()
        browser = nil
        listener = nil
        identity = nil
        rejectOffer()
        peers = []
        peerRoutes = [:]
        #if os(iOS)
        mobileSessionPeer = nil
        mobileLastRoutes = nil
        #endif
        scanReady = false
        visible = false
        status = nil
    }

    private func start(identity: MusicNearbyEnvelope.PrivateKey) {
        let run = generation
        do {
            let listener = try NWListener(using: Self.localTCP())
            let instance = "MaxMusic-" + UUID().uuidString.prefix(12)
            serviceInstance = instance
            if discoveryActive { listener.service = service(name: instance, identity: identity) }
            listener.newConnectionHandler = { [weak self] connection in
                Task { @MainActor [weak self] in
                    guard let self, self.generation == run else { connection.cancel(); return }
                    self.receive(connection)
                }
            }
            listener.stateUpdateHandler = { [weak self] state in
                Task { @MainActor [weak self] in
                    guard let self, self.generation == run, case .failed = state else { return }
                    self.status = String(localized: "Could not advertise MaxMusic on the local network.")
                }
            }
            self.identity = identity
            self.listener = listener
            status = nil
            visible = true
            listener.start(queue: .main)
            if discoveryActive { startBrowser(run: run) }
            bluetooth.start(key: identity.publicKey.rawRepresentation, name: profile.name, serviceName: instance,
                            listening: listening, joinable: joinable)
        } catch {
            stop()
            status = String(localized: "Could not enable nearby discovery. Check the local network and Keychain access.")
        }
    }

    private func startBrowser(run: UUID) {
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: Self.service, domain: nil), using: Self.localTCP())
        browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
            Task { @MainActor [weak self, weak browser] in
                guard let self, let browser, self.generation == run, self.browser === browser else { return }
                self.updateResults(results)
            }
        }
        browser.stateUpdateHandler = { [weak self, weak browser] state in
            Task { @MainActor [weak self, weak browser] in
                guard let self, let browser, self.generation == run, self.browser === browser else { return }
                switch state {
                case .failed:
                    self.scanReady = false
                    self.updateResults([])
                    self.status = String(localized: "Allow local network access in Settings to join a session.")
                case .waiting(let error):
                    self.scanReady = false
                    self.updateResults([])
                    if case .dns(-65570) = error {
                        self.status = String(localized: "Allow MaxMusic to access the local network in Settings.")
                    } else {
                        self.status = String(localized: "Local network unavailable.")
                    }
                case .ready:
                    self.scanReady = true
                    self.status = nil
                    if let browser = self.browser { self.updateResults(browser.browseResults) }
                default: break
                }
            }
        }
        self.browser = browser
        browser.start(queue: .main)
    }

    private func updateResults(_ results: Set<NWBrowser.Result>) {
        var found: [Data: MusicNearbyPeer] = [:]
        var routes: [Data: Set<NWEndpoint>] = [:]
        let own = identity?.publicKey.rawRepresentation
        for result in results {
            guard case .service(let service, let type, let domain, let endpointInterface) = result.endpoint,
                  case .bonjour(let info) = result.metadata,
                  let keyText = info["key"], keyText.utf8.count == 44,
                  let key = Data(base64Encoded: keyText), key.count == 32, key != own,
                  let rawName = info["name"], let name = MusicNearbyProfile.nameOnNetwork(rawName),
                  found[key] != nil || found.count < 40
            else { continue }
            let interfaces = Set(result.interfaces + (endpointInterface.map { [$0] } ?? []))
            let scoped = interfaces.filter { $0.type != .cellular }.map {
                NWEndpoint.service(name: service, type: type, domain: domain, interface: $0)
            }
            routes[key, default: []].formUnion(scoped)
            if endpointInterface?.type != .cellular { routes[key, default: []].insert(result.endpoint) }
            guard routes[key]?.isEmpty == false else { continue }
            if let current = found[key], current.name <= name { continue }
            found[key] = .init(key: key, name: name, isListening: info["listening"] == "1",
                               canJoin: info["joinable"] == "1")
        }
        peerRoutes = routes.mapValues { endpoints in
            Array(endpoints.sorted {
                let a = Self.routePriority($0), b = Self.routePriority($1)
                return a == b ? $0.debugDescription < $1.debugDescription : a < b
            }.prefix(3))
        }
        #if os(iOS)
        if let mobileSessionPeer, let routes = peerRoutes[mobileSessionPeer], !routes.isEmpty {
            mobileLastRoutes = routes
        }
        #endif
        lanPeers = found
        publishPeers()
    }

    private func publishPeers() {
        var found = lanPeers
        for peer in bluetoothPeers where found[peer.key] == nil {
            found[peer.key] = .init(key: peer.key, name: peer.name,
                                    isListening: peer.listening, canJoin: peer.joinable)
        }
        let sorted = found.values.sorted { first, second in
            let order = first.name.localizedStandardCompare(second.name)
            if order != .orderedSame { return order == .orderedAscending }
            return first.key.lexicographicallyPrecedes(second.key)
        }
        if peers != sorted { peers = sorted }
    }

    private static func routePriority(_ endpoint: NWEndpoint) -> Int {
        guard case .service(_, _, _, let interface) = endpoint, let interface else { return 2 }
        switch interface.type {
        case .wifi: return 0
        case .wiredEthernet: return 1
        case .loopback: return 3
        default: return 4
        }
    }

    private func register(_ connection: NWConnection, seconds: Int = 8) -> UUID? {
        guard channels.count < 4 else { connection.cancel(); return nil }
        let ticket = UUID()
        channels[ticket] = connection
        setDeadline(ticket, seconds: seconds) { [weak self] in self?.finish(ticket) }
        return ticket
    }

    private func setDeadline(_ ticket: UUID, seconds: Int, onExpire: @escaping @MainActor @Sendable () -> Void) {
        channelTimeouts[ticket]?.cancel()
        channelTimeouts[ticket] = Task {
            do { try await Task.sleep(for: .seconds(seconds)) }
            catch { return }
            onExpire()
        }
    }

    private func receive(_ connection: NWConnection) {
        guard let ticket = register(connection) else { return }
        connection.start(queue: .main)
        connection.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] header, _, _, _ in
            Task { @MainActor [weak self] in
                guard let self, let channel = self.channels[ticket], let header, header.count == 4 else {
                    self?.finish(ticket); return
                }
                let length = header.reduce(0) { ($0 << 8) | Int($1) }
                guard (1...MusicNearbyEnvelope.maximumBytes).contains(length) else { self.finish(ticket); return }
                channel.receive(minimumIncompleteLength: length, maximumLength: length) { [weak self] body, _, _, _ in
                    Task { @MainActor [weak self] in
                        guard let self, let channel = self.channels[ticket] else { return }
                        let route = MusicSharingInvite.localInterface(of: channel.currentPath)
                        let endpoint = channel.currentPath?.remoteEndpoint ?? channel.endpoint
                        let host: NWEndpoint.Host?
                        if case let .hostPort(address, _) = endpoint { host = address }
                        else { host = nil }
                        guard let body, body.count == length,
                              let id = await self.receiveOffer(body, route: route, peerHost: host, ticket: ticket),
                              self.channels[ticket] != nil else {
                            self.finish(ticket)
                            return
                        }
                        channel.send(content: Self.receipt(for: id), completion: .contentProcessed { [weak self] _ in
                            Task { @MainActor [weak self] in self?.finish(ticket) }
                        })
                    }
                }
            }
        }
    }

    private func receiveOffer(_ data: Data, route: NWInterface?, peerHost: NWEndpoint.Host?, ticket: UUID) async -> UUID? {
        guard let identity,
              let (sender, payload) = try? MusicNearbyEnvelope.open(data, with: identity),
              sender != identity.publicKey.rawRepresentation else { return nil }
        let isJoinRequest = payload.invitation == Self.joinRequest
        guard payload.bluetoothChallenge == nil,
              isJoinRequest ? payload.requestID != nil : MusicSharingInvite(payload.invitation) != nil else { return nil }
        if let seen = recentOffers.first(where: { $0.id == payload.id }) { return seen.sender == sender ? payload.id : nil }
        // The sender may discover the recipient shortly before the reciprocal TXT record arrives.
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(2)
        while !peerIsKnown(sender), clock.now < deadline, channels[ticket] != nil {
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return nil }
        }
        guard channels[ticket] != nil, peerIsKnown(sender) else { return nil }
        if let seen = recentOffers.first(where: { $0.id == payload.id }) { return seen.sender == sender ? payload.id : nil }
        if isJoinRequest {
            var person = peers.first { $0.key == sender }
            #if os(iOS)
            if person == nil, sender == mobileSessionPeer {
                person = .init(key: sender, name: payload.profile.name)
            }
            #endif
            guard let request = payload.requestID, let person,
                  onJoinRequest?(person, request, nil) == true else { return nil }
            remember(payload.id, sender: sender)
            return payload.id
        }
        guard offer == nil else { return nil }
        remember(payload.id, sender: sender)
        presentOffer(payload, sender: sender, route: route, peerHost: peerHost, tunnel: nil)
        return payload.id
    }

    private func presentOffer(_ payload: MusicNearbyPayload, sender: Data, route: NWInterface?,
                              peerHost: NWEndpoint.Host?, tunnel: MusicBluetoothTunnel?) {
        offer = .init(sender: .init(key: sender, profile: payload.profile), payload: payload, route: route,
                      peerHost: peerHost, tunnel: tunnel)
        offerTimeout = Task { @MainActor [weak self] in
            let remaining = 120 - Date().timeIntervalSince(payload.created)
            do { try await Task.sleep(for: .seconds(max(0, remaining))) }
            catch { return }
            if self?.offer?.id == payload.id { self?.rejectOffer() }
        }
    }

    private func remember(_ id: UUID, sender: Data) {
        recentOffers.append((id, sender))
        if recentOffers.count > 32 { recentOffers.removeFirst() }
    }

    private func peerIsKnown(_ key: Data) -> Bool {
        routes(for: key)?.isEmpty == false || friends.contains(where: { $0.key == key })
    }

    private static func receipt(for id: UUID) -> Data {
        withUnsafeBytes(of: id.uuid) { Data($0) }
    }

    private func sendFrame(_ data: Data, receipt: Data, ticket: UUID, to person: MusicNearbyPeer,
                           retry: @escaping @MainActor @Sendable () -> Void) {
        guard let channel = channels[ticket] else { return }
        channel.stateUpdateHandler = nil
        let length = UInt32(data.count).bigEndian
        let header = withUnsafeBytes(of: length) { Data($0) }
        channel.send(content: header + data, completion: .contentProcessed { [weak self] error in
            Task { @MainActor [weak self] in
                guard let self, let channel = self.channels[ticket] else { return }
                guard error == nil else { retry(); return }
                channel.receive(minimumIncompleteLength: receipt.count, maximumLength: receipt.count) { [weak self] bytes, _, _, error in
                    Task { @MainActor [weak self] in
                        guard let self, self.channels[ticket] != nil else { return }
                        if error == nil, bytes == receipt {
                            self.finish(ticket)
                            self.status = nil
                        } else {
                            retry()
                        }
                    }
                }
            }
        })
    }

    private func finish(_ ticket: UUID) {
        guard let channel = channels.removeValue(forKey: ticket) else { return }
        channelTimeouts.removeValue(forKey: ticket)?.cancel()
        outgoingTickets.remove(ticket)
        channel.cancel()
    }

    private func persist<Value: Encodable>(_ value: Value, key: String) {
        if let data = try? JSONEncoder().encode(value) { preferences.set(data, forKey: key) }
    }

    private static func decode<Value: Decodable>(_ type: Value.Type, from data: Data?, atMost limit: Int) -> Value? {
        guard let data, data.count <= limit else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
}
