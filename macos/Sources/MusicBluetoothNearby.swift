import CoreBluetooth
import Foundation

/// Discovers peers via GATT and provides a fallback L2CAP link. SoundShare
/// authenticates each link and protects its frames before sending audio.
@MainActor
final class MusicBluetoothNearby: NSObject {
    struct Peer: Equatable {
        let key: Data
        let name: String
        let serviceName: String
        let listening: Bool
        let joinable: Bool

        init(key: Data, name: String, serviceName: String, listening: Bool, joinable: Bool) {
            self.key = key
            self.name = name
            self.serviceName = serviceName
            self.listening = listening
            self.joinable = listening && joinable
        }

        init?(payload: Data) {
            guard (37...162).contains(payload.count) else { return nil }
            let bytes = [UInt8](payload)
            guard bytes[0] == 1, [0, 1, 3].contains(bytes[1]) else { return nil }
            let serviceEnd = 35 + Int(bytes[2])
            guard (36...98).contains(serviceEnd), serviceEnd < bytes.count,
                  let service = String(bytes: bytes[35..<serviceEnd], encoding: .utf8),
                  Self.isServiceName(service),
                  let name = String(bytes: bytes[serviceEnd...], encoding: .utf8),
                  let visibleName = MusicNearbyProfile.nameOnNetwork(name) else { return nil }
            self.init(key: Data(bytes[3..<35]), name: visibleName,
                      serviceName: service, listening: bytes[1] & 1 != 0, joinable: bytes[1] & 2 != 0)
        }

        var payload: Data? {
            guard key.count == 32, Self.isServiceName(serviceName),
                  let name = MusicNearbyProfile.nameOnNetwork(name) else { return nil }
            let flags: UInt8 = joinable ? 3 : (listening ? 1 : 0)
            var data = Data([1, flags, UInt8(serviceName.utf8.count)])
            data.append(key)
            data.append(contentsOf: serviceName.utf8)
            data.append(contentsOf: name.utf8)
            return data
        }

        private static func isServiceName(_ name: String) -> Bool {
            let prefix = "MaxMusic-"
            return name.hasPrefix(prefix) && (prefix.utf8.count + 1...63).contains(name.utf8.count)
                && name.utf8.allSatisfy {
                    (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45
                }
        }
    }

    private struct Observation {
        let peripheral: CBPeripheral
        var lastSeen: ContinuousClock.Instant
        var nextRead: ContinuousClock.Instant
        var deadline: ContinuousClock.Instant?
        var peer: Peer?
    }

    private struct OutgoingChannel {
        let peripheral: CBPeripheral
        let key: Data
        let completion: (MusicBluetoothChannel?) -> Void
        var psm: CBL2CAPPSM?
        var requestedPSM = false
    }

    var onIncomingChannel: ((MusicBluetoothChannel) -> Void)?
    private static let serviceID = CBUUID(string: "8EEFE201-5F0E-4D9A-AD44-26CE5534D5AB")
    private static let identityID = CBUUID(string: "8EEFE202-5F0E-4D9A-AD44-26CE5534D5AB")
    private static let psmID = CBUUID(string: "8EEFE203-5F0E-4D9A-AD44-26CE5534D5AB")
    private static let observationLimit = 16
    private static let connectionLimit = 2
    private let onPeersChanged: ([Peer]) -> Void
    private let clock = ContinuousClock()
    private var central: CBCentralManager?
    private var advertiser: CBPeripheralManager?
    private var service: CBMutableService?
    private var serviceRegistered = false
    private var identity: Peer?
    private var observations: [UUID: Observation] = [:]
    private var known: [Peer] = []
    private var maintenance: Task<Void, Never>?
    private var publishedPSM: CBL2CAPPSM?
    private var outgoing: OutgoingChannel?
    private var outgoingDeadline: Task<Void, Never>?
    private var activeChannel: MusicBluetoothChannel?
    private var activePeripheral: CBPeripheral?
    #if os(iOS)
    private var isInBackground = false
    private var recoveryPeerKey: Data?
    private var recoveryPeripheralID: UUID?
    #endif

    init(onPeersChanged: @escaping ([Peer]) -> Void) {
        self.onPeersChanged = onPeersChanged
        super.init()
    }

    func start(key: Data, name: String, serviceName: String, listening: Bool = false, joinable: Bool = false) {
        guard central == nil else { return }
        let peer = Peer(key: key, name: name, serviceName: serviceName,
                        listening: listening, joinable: joinable)
        guard peer.payload != nil else { return }
        identity = peer
        central = CBCentralManager(delegate: self, queue: .main,
                                   options: [CBCentralManagerOptionShowPowerAlertKey: false])
        advertiser = CBPeripheralManager(delegate: self, queue: .main,
                                         options: [CBPeripheralManagerOptionShowPowerAlertKey: false])
    }

    func update(name: String, listening: Bool, joinable: Bool) {
        guard let identity, let name = MusicNearbyProfile.nameOnNetwork(name) else { return }
        self.identity = .init(key: identity.key, name: name,
                              serviceName: identity.serviceName, listening: listening, joinable: joinable)
    }

    private var discoveryActive = true

    func setDiscoveryActive(_ enabled: Bool) {
        guard discoveryActive != enabled else { return }
        discoveryActive = enabled
        if let central, central.state == .poweredOn {
            if enabled { scan(central) }
            else { central.stopScan() }
        }
        if let advertiser, advertiser.state == .poweredOn {
            if enabled { advertise(advertiser) }
            else { advertiser.stopAdvertising() }
        }
        if !enabled {
            maintenance?.cancel()
            maintenance = nil
            let probes = observations.filter {
                !outgoingTarget($0.value.peripheral) && activePeripheral !== $0.value.peripheral
            }
            for (id, observation) in probes {
                disconnect(observation.peripheral)
                observations.removeValue(forKey: id)
            }
            publish()
        }
    }

    #if os(iOS)
    func updateBackgroundMode(_ background: Bool, recoveryPeer key: Data?) {
        let changedMode = isInBackground != background
        isInBackground = background
        if recoveryPeerKey != key {
            recoveryPeerKey = key
            recoveryPeripheralID = key.flatMap { key in
                observations.values.first { $0.peer?.key == key }?.peripheral.identifier
            }
        }
        updateScanForBackgroundMode(restart: changedMode)
    }

    private func updateScanForBackgroundMode(restart: Bool = false) {
        guard let central, central.state == .poweredOn else { return }
        if central.isScanning, restart || !shouldScanInCurrentMode { central.stopScan() }
        scan(central)
    }

    private var shouldScanInCurrentMode: Bool {
        // iOS coalesces advertisements in the background. Preserve only the
        // authenticated session's peripheral identity instead of relying on
        // repeated discovery callbacks to keep an address alive.
        !isInBackground || (recoveryPeerKey != nil && recoveryPeripheralID == nil)
    }

    private func recoverPeripheral(for key: Data, using central: CBCentralManager) -> CBPeripheral? {
        guard key == recoveryPeerKey, let id = recoveryPeripheralID else { return nil }
        return central.retrievePeripherals(withIdentifiers: [id]).first
    }
    #endif

    private func scan(_ manager: CBCentralManager) {
        guard discoveryActive, !manager.isScanning else { return }
        #if os(iOS)
        guard shouldScanInCurrentMode else { return }
        let allowDuplicates = !isInBackground
        #else
        let allowDuplicates = true
        #endif
        manager.scanForPeripherals(withServices: [Self.serviceID],
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: allowDuplicates])
    }

    private func advertise(_ manager: CBPeripheralManager) {
        guard discoveryActive, serviceRegistered, publishedPSM != nil, !manager.isAdvertising else { return }
        manager.startAdvertising([CBAdvertisementDataServiceUUIDsKey: [Self.serviceID]])
    }

    func connectChannel(to key: Data, completion: @escaping (MusicBluetoothChannel?) -> Void) -> Bool {
        guard let central, central.state == .poweredOn, outgoing == nil, activeChannel == nil else { return false }
        let observation = observations.values.first { $0.peer?.key == key }
        #if os(iOS)
        let target = observation?.peripheral ?? recoverPeripheral(for: key, using: central)
        #else
        let target = observation?.peripheral
        #endif
        guard let peripheral = target else { return false }
        outgoing = .init(peripheral: peripheral, key: key, completion: completion)
        outgoingDeadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            self?.cancelChannelConnection()
        }
        peripheral.delegate = self
        switch peripheral.state {
        case .disconnected:
            central.connect(peripheral)
        case .connected:
            // A GATT discovery probe can already be reading this peer.
            if observation?.deadline == nil { peripheral.discoverServices([Self.serviceID]) }
        case .connecting, .disconnecting:
            break
        @unknown default:
            cancelChannelConnection()
        }
        return true
    }

    func cancelChannelConnection() {
        guard let outgoing else { return }
        resetOutgoing()
        observations[outgoing.peripheral.identifier]?.deadline = nil
        disconnect(outgoing.peripheral)
        outgoing.completion(nil)
    }

    func stop() {
        cancelChannelConnection()
        activeChannel?.close()
        clearObservations()
        if let central, central.state == .poweredOn { central.stopScan() }
        if let advertiser, advertiser.state == .poweredOn {
            if let publishedPSM { advertiser.unpublishL2CAPChannel(publishedPSM) }
            advertiser.stopAdvertising()
            advertiser.removeAllServices()
        }
        central?.delegate = nil
        advertiser?.delegate = nil
        central = nil
        advertiser = nil
        service = nil
        serviceRegistered = false
        identity = nil
        publishedPSM = nil
        #if os(iOS)
        recoveryPeripheralID = nil
        #endif
    }

    private func outgoingTarget(_ peripheral: CBPeripheral) -> Bool {
        outgoing?.peripheral === peripheral
    }

    private func resetOutgoing() {
        outgoingDeadline?.cancel()
        outgoingDeadline = nil
        outgoing = nil
    }

    private func accept(_ link: CBL2CAPChannel, through peripheral: CBPeripheral? = nil) -> MusicBluetoothChannel? {
        guard let channel = MusicBluetoothChannel(link) else { return nil }
        guard activeChannel == nil else { channel.close(); return nil }
        activeChannel = channel
        activePeripheral = peripheral
        channel.onTransportClose = { [weak self, weak channel] in
            guard let self, self.activeChannel === channel else { return }
            let peripheral = self.activePeripheral
            self.activeChannel = nil
            self.activePeripheral = nil
            if let peripheral { self.disconnect(peripheral) }
        }
        return channel
    }

    private func clearObservations() {
        maintenance?.cancel()
        maintenance = nil
        for observation in observations.values {
            disconnect(observation.peripheral)
        }
        observations.removeAll(keepingCapacity: true)
        publish()
    }

    private func disconnect(_ peripheral: CBPeripheral) {
        peripheral.delegate = nil
        if let central, central.state == .poweredOn, peripheral.state != .disconnected {
            central.cancelPeripheralConnection(peripheral)
        }
    }

    private func readIfNeeded(_ id: UUID, at now: ContinuousClock.Instant) {
        guard let central, var observation = observations[id],
              !outgoingTarget(observation.peripheral), activePeripheral !== observation.peripheral,
              observation.deadline == nil, observation.nextRead <= now,
              observation.peripheral.state == .disconnected,
              observations.values.lazy.filter({ $0.deadline != nil }).count < Self.connectionLimit
        else { return }
        observation.nextRead = now + .seconds(12)
        observation.deadline = now + .seconds(5)
        observations[id] = observation
        observation.peripheral.delegate = self
        central.connect(observation.peripheral)
    }

    private func finish(_ peripheral: CBPeripheral, peer: Peer? = nil) {
        guard var observation = observations[peripheral.identifier],
              observation.peripheral === peripheral, observation.deadline != nil else { return }
        observation.deadline = nil
        if let peer {
            observation.peer = peer.key == identity?.key ? nil : peer
            #if os(iOS)
            if peer.key == recoveryPeerKey {
                recoveryPeripheralID = peripheral.identifier
                updateScanForBackgroundMode()
            }
            #endif
        }
        observations[peripheral.identifier] = observation
        disconnect(peripheral)
        publish()
    }

    private func scheduleMaintenance() {
        guard maintenance == nil else { return }
        maintenance = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(4)) }
                catch { return }
                guard let self else { return }
                let now = self.clock.now
                for (id, observation) in self.observations {
                    guard !self.outgoingTarget(observation.peripheral),
                          self.activePeripheral !== observation.peripheral else { continue }
                    if observation.lastSeen + .seconds(20) <= now {
                        self.disconnect(observation.peripheral)
                        self.observations.removeValue(forKey: id)
                    } else if let deadline = observation.deadline, deadline <= now {
                        self.finish(observation.peripheral)
                    }
                }
                self.publish()
                if self.observations.isEmpty {
                    self.maintenance = nil
                    return
                }
            }
        }
    }

    private func publish() {
        var peers: [Data: Peer] = [:]
        for observation in observations.values {
            if let peer = observation.peer { peers[peer.key] = peer }
        }
        let sorted = peers.values.sorted { $0.key.lexicographicallyPrecedes($1.key) }
        guard sorted != known else { return }
        known = sorted
        onPeersChanged(sorted)
    }
}

extension MusicBluetoothNearby: @preconcurrency CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard self.central === central else { return }
        if central.state == .poweredOn {
            scan(central)
        } else {
            cancelChannelConnection()
            activeChannel?.close()
            clearObservations()
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard self.central === central, discoveryActive,
              advertisementData[CBAdvertisementDataIsConnectable] as? Bool != false else { return }
        let now = clock.now
        let id = peripheral.identifier
        if let current = observations[id], current.peripheral === peripheral {
            observations[id]?.lastSeen = now
        } else if observations.count < Self.observationLimit {
            observations[id] = Observation(peripheral: peripheral, lastSeen: now, nextRead: now)
        } else {
            return
        }
        scheduleMaintenance()
        readIfNeeded(id, at: now)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard self.central === central else { return }
        guard outgoingTarget(peripheral) || observations[peripheral.identifier]?.deadline != nil else {
            central.cancelPeripheralConnection(peripheral)
            return
        }
        peripheral.discoverServices([Self.serviceID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard self.central === central else { return }
        if outgoingTarget(peripheral) { cancelChannelConnection() }
        else { finish(peripheral) }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard self.central === central else { return }
        if outgoingTarget(peripheral) {
            if error == nil, outgoing?.psm == nil, peripheral.state == .disconnected {
                // Starting a session can overlap the teardown of its discovery probe.
                peripheral.delegate = self
                central.connect(peripheral)
            } else {
                cancelChannelConnection()
            }
        } else if activePeripheral === peripheral {
            activeChannel?.close()
        } else {
            finish(peripheral)
        }
    }
}

extension MusicBluetoothNearby: @preconcurrency CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard error == nil, let service = peripheral.services?.first(where: { $0.uuid == Self.serviceID }) else {
            failedDiscovery(peripheral)
            return
        }
        let needsPSM = outgoingTarget(peripheral)
        if needsPSM { outgoing?.requestedPSM = true }
        peripheral.discoverCharacteristics(needsPSM ? [Self.psmID] : [Self.identityID], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard error == nil else { failedDiscovery(peripheral); return }
        if outgoingTarget(peripheral), outgoing?.requestedPSM == true {
            guard let psm = service.characteristics?.first(where: { $0.uuid == Self.psmID }) else {
                // A discovery-only characteristics callback may precede the
                // response to our own PSM request on an already-connected peer.
                if observations[peripheral.identifier]?.deadline != nil,
                   service.characteristics?.contains(where: { $0.uuid == Self.identityID }) == true {
                    return
                }
                cancelChannelConnection()
                return
            }
            peripheral.readValue(for: psm)
        } else if let identity = service.characteristics?.first(where: { $0.uuid == Self.identityID }) {
            peripheral.readValue(for: identity)
        } else {
            failedDiscovery(peripheral)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        if outgoingTarget(peripheral) {
            readConnectionInfo(from: peripheral, characteristic: characteristic, error: error)
        } else if characteristic.uuid == Self.identityID {
            let peer = error == nil ? characteristic.value.flatMap(Peer.init(payload:)) : nil
            finish(peripheral, peer: peer)
        }
    }

    private func readConnectionInfo(from peripheral: CBPeripheral, characteristic: CBCharacteristic, error: Error?) {
        guard let request = outgoing, request.psm == nil else { return }
        guard error == nil, let data = characteristic.value else { cancelChannelConnection(); return }
        if characteristic.uuid == Self.identityID, let peer = Peer(payload: data), peer.key == request.key,
           let service = peripheral.services?.first(where: { $0.uuid == Self.serviceID }) {
            // The discovery-only path may have fetched this identity before the user tapped Join.
            outgoing?.requestedPSM = true
            peripheral.discoverCharacteristics([Self.psmID], for: service)
        } else if characteristic.uuid == Self.psmID, data.count == 34, data.prefix(32) == request.key {
            let psm = data.suffix(2).reduce(UInt16(0)) { ($0 << 8) | UInt16($1) }
            guard psm != 0 else { cancelChannelConnection(); return }
            outgoing?.psm = psm
            peripheral.openL2CAPChannel(psm)
        } else {
            cancelChannelConnection()
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didOpen channel: CBL2CAPChannel?, error: Error?) {
        guard let request = outgoing, request.peripheral === peripheral, let psm = request.psm,
              error == nil, let channel, channel.psm == psm,
              let transport = accept(channel, through: peripheral) else {
            if let channel { MusicBluetoothChannel(channel)?.close() }
            if outgoingTarget(peripheral) { cancelChannelConnection() }
            return
        }
        resetOutgoing()
        observations[peripheral.identifier]?.deadline = nil
        request.completion(transport)
    }

    private func failedDiscovery(_ peripheral: CBPeripheral) {
        if outgoingTarget(peripheral) { cancelChannelConnection() }
        else { finish(peripheral) }
    }
}

extension MusicBluetoothNearby: @preconcurrency CBPeripheralManagerDelegate {
    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        guard advertiser === peripheral else { return }
        guard peripheral.state == .poweredOn else {
            service = nil
            serviceRegistered = false
            publishedPSM = nil
            if activePeripheral == nil { activeChannel?.close() }
            return
        }
        guard service == nil else { return }
        let characteristic = CBMutableCharacteristic(type: Self.identityID, properties: [.read],
                                                      value: nil, permissions: [.readable])
        let service = CBMutableService(type: Self.serviceID, primary: true)
        let psm = CBMutableCharacteristic(type: Self.psmID, properties: [.read],
                                           value: nil, permissions: [.readable])
        service.characteristics = [characteristic, psm]
        self.service = service
        peripheral.add(service)
        peripheral.publishL2CAPChannel(withEncryption: true)
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        guard advertiser === peripheral, self.service?.uuid == service.uuid,
              peripheral.state == .poweredOn, error == nil else { return }
        serviceRegistered = true
        advertise(peripheral)
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveRead request: CBATTRequest) {
        guard advertiser === peripheral, let identity else {
            peripheral.respond(to: request, withResult: .requestNotSupported)
            return
        }
        let data: Data
        if request.characteristic.uuid == Self.identityID, let payload = identity.payload {
            data = payload
        } else if request.characteristic.uuid == Self.psmID, let publishedPSM {
            data = identity.key + Data([UInt8(publishedPSM >> 8), UInt8(truncatingIfNeeded: publishedPSM)])
        } else {
            peripheral.respond(to: request, withResult: .requestNotSupported)
            return
        }
        guard (0...data.count).contains(request.offset) else {
            peripheral.respond(to: request, withResult: .invalidOffset)
            return
        }
        request.value = data.dropFirst(request.offset)
        peripheral.respond(to: request, withResult: .success)
    }
}


extension MusicBluetoothNearby {
    func peripheralManager(_ peripheral: CBPeripheralManager, didPublishL2CAPChannel psm: CBL2CAPPSM, error: Error?) {
        guard advertiser === peripheral, peripheral.state == .poweredOn, service != nil,
              error == nil, psm != 0 else { return }
        publishedPSM = psm
        advertise(peripheral)
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didUnpublishL2CAPChannel psm: CBL2CAPPSM, error: Error?) {
        guard advertiser === peripheral, publishedPSM == psm else { return }
        publishedPSM = nil
        if peripheral.state == .poweredOn { peripheral.stopAdvertising() }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didOpen channel: CBL2CAPChannel?, error: Error?) {
        guard let channel else { return }
        guard advertiser === peripheral, error == nil, channel.psm == publishedPSM,
              outgoing == nil, let onIncomingChannel else {
            MusicBluetoothChannel(channel)?.close()
            return
        }
        guard let transport = accept(channel) else { return }
        onIncomingChannel(transport)
    }
}

/// Drives bounded byte queues from CoreBluetooth stream events. Framing,
/// peer authentication and encryption are performed by SoundShare above it.
@MainActor
final class MusicBluetoothChannel: NSObject {
    private static let maximumQueuedBytes = 256 * 1024
    private static let chunkSize = 8 * 1024
    private static let drainBudget = 8
    private static let writeStallLimit: Duration = .seconds(12)

    var onData: ((Data) -> Void)?
    var onClose: (() -> Void)?
    fileprivate var onTransportClose: (() -> Void)?
    private let link: CBL2CAPChannel?
    private let input: InputStream
    private let output: OutputStream
    private let clock = ContinuousClock()
    private var pending = Data()
    private var readBuffer = [UInt8](repeating: 0, count: chunkSize)
    private var written = 0
    private var started = false
    private var closed = false
    private var readScheduled = false
    private var writeScheduled = false
    private var lastWriteProgress: ContinuousClock.Instant?
    private var writeCheck: Task<Void, Never>?

    fileprivate convenience init?(_ link: CBL2CAPChannel) {
        guard let input = link.inputStream, let output = link.outputStream else { return nil }
        self.init(input: input, output: output, link: link)
    }

    init(input: InputStream, output: OutputStream, link: CBL2CAPChannel? = nil) {
        self.link = link
        self.input = input
        self.output = output
        super.init()
    }

    func start() {
        guard !started, !closed else { return }
        started = true
        input.delegate = self
        output.delegate = self
        input.schedule(in: .main, forMode: .common)
        output.schedule(in: .main, forMode: .common)
        input.open()
        output.open()
    }

    @discardableResult
    func send(_ bytes: Data) -> Bool {
        guard !closed, bytes.count <= Self.maximumQueuedBytes - (pending.count - written) else { return false }
        if bytes.isEmpty { return true }
        if pending.count == written { lastWriteProgress = clock.now }
        if written > 0, pending.count + bytes.count > Self.maximumQueuedBytes {
            pending.removeFirst(written)
            written = 0
        }
        pending.append(bytes)
        flush()
        return !closed
    }

    func close() {
        guard !closed else { return }
        closed = true
        writeCheck?.cancel()
        writeCheck = nil
        lastWriteProgress = nil
        input.delegate = nil
        output.delegate = nil
        if started {
            input.remove(from: .main, forMode: .common)
            output.remove(from: .main, forMode: .common)
        }
        input.close()
        output.close()
        pending = Data()
        readBuffer = []
        let notify = onClose
        let release = onTransportClose
        onData = nil
        onClose = nil
        onTransportClose = nil
        release?()
        notify?()
    }

    private func read() {
        guard started, !closed else { return }
        for _ in 0..<Self.drainBudget {
            guard !closed, input.hasBytesAvailable else { return }
            let count = readBuffer.withUnsafeMutableBufferPointer { bytes in
                input.read(bytes.baseAddress!, maxLength: bytes.count)
            }
            guard count >= 0 else { close(); return }
            if count == 0 {
                if input.streamStatus == .atEnd || input.streamStatus == .closed { close() }
                return
            }
            let bytes = Data(readBuffer.prefix(count))
            onData?(bytes)
        }
        if !closed, input.hasBytesAvailable, !readScheduled {
            readScheduled = true
            Task { [weak self] in
                guard let self else { return }
                self.readScheduled = false
                self.read()
            }
        }
    }

    private func flush() {
        guard started, !closed, written < pending.count, let lastWriteProgress else { return }
        guard clock.now - lastWriteProgress < Self.writeStallLimit else { close(); return }
        defer { if !closed, written < pending.count { scheduleWriteCheck() } }
        for _ in 0..<Self.drainBudget {
            guard written < pending.count, output.hasSpaceAvailable else { return }
            let count = pending.withUnsafeBytes { bytes in
                output.write(bytes.bindMemory(to: UInt8.self).baseAddress! + written,
                             maxLength: min(Self.chunkSize, bytes.count - written))
            }
            guard count >= 0 else { close(); return }
            if count == 0 { return }
            written += count
            self.lastWriteProgress = clock.now
            if written == pending.count {
                pending.removeAll(keepingCapacity: pending.count <= 32 * 1024)
                written = 0
                self.lastWriteProgress = nil
                writeCheck?.cancel()
                writeCheck = nil
                return
            }
        }
        if written < pending.count, output.hasSpaceAvailable, !writeScheduled {
            writeScheduled = true
            Task { [weak self] in
                guard let self else { return }
                self.writeScheduled = false
                self.flush()
            }
        }
    }

    private func scheduleWriteCheck() {
        guard writeCheck == nil else { return }
        writeCheck = Task { [weak self] in
            // Some L2CAP streams do not emit another writable event after a zero write.
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            guard let self else { return }
            self.writeCheck = nil
            self.flush()
        }
    }
}

extension MusicBluetoothChannel: @preconcurrency StreamDelegate {
    func stream(_ stream: Stream, handle eventCode: Stream.Event) {
        guard !closed else { return }
        if eventCode.contains(.errorOccurred) || eventCode.contains(.endEncountered) {
            close()
            return
        }
        if stream === input, eventCode.contains(.hasBytesAvailable) { read() }
        if stream === output, eventCode.contains(.hasSpaceAvailable) || eventCode.contains(.openCompleted) { flush() }
    }
}
