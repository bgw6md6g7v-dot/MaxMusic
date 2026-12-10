import Foundation
import Network

@MainActor
protocol MusicBluetoothByteChannel: AnyObject {
    var onData: ((Data) -> Void)? { get set }
    var onClose: (() -> Void)? { get set }
    func start()
    func send(_ bytes: Data) -> Bool
    func close()
}

extension MusicBluetoothChannel: MusicBluetoothByteChannel {}

/// Multiplexes the existing TLS control and audio connections over one BLE byte stream.
/// A remote port can reach only a loopback listener explicitly published by SoundShare.
@MainActor
final class MusicBluetoothTunnel: MusicSharingTunnel {
    enum Failure: Error { case disconnected, busy, invalidPort }

    private enum Kind: UInt8 { case signal = 1, open, ready, data, credit, close }
    private static let maximumData = 8_192
    private static let maximumSignal = 24_576
    private static let headerLength = 9
    private static let maxCircuits = 6

    private final class Circuit {
        let connection: NWConnection
        var reading = false
        var waitingForCredit = false
        var receiving = false
        var ready = false

        init(_ connection: NWConnection) { self.connection = connection }
    }

    private final class Forward {
        let listener: NWListener
        let remotePort: UInt16
        var continuation: CheckedContinuation<UInt16, Error>?
        var deadline: Task<Void, Never>?

        init(listener: NWListener, remotePort: UInt16, continuation: CheckedContinuation<UInt16, Error>) {
            self.listener = listener
            self.remotePort = remotePort
            self.continuation = continuation
        }
    }

    var onSignal: ((Data) -> Bool)?
    var onStopped: (() -> Void)?
    private var onTransportLoss: (@MainActor () -> Void)?
    private let channel: any MusicBluetoothByteChannel
    private let openedLocally: Bool
    private var nextCircuit: UInt32
    private var receiveBuffer = Data()
    private var circuits: [UInt32: Circuit] = [:]
    private var forwards: [UUID: Forward] = [:]
    private var publishedPorts: Set<UInt16> = []
    private var authDeadline: Task<Void, Never>?
    private var authorized = false
    private var stopped = false

    init(channel: any MusicBluetoothByteChannel, openedLocally: Bool) {
        self.channel = channel
        self.openedLocally = openedLocally
        nextCircuit = openedLocally ? 1 : 2
    }

    func start() {
        guard !stopped, authDeadline == nil, !authorized else { return }
        channel.onData = { [weak self] bytes in self?.receive(bytes) }
        channel.onClose = { [weak self] in self?.transportFailed() }
        authDeadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            self?.transportFailed()
        }
        channel.start()
    }

    @discardableResult
    func signal(_ data: Data) -> Bool {
        guard !data.isEmpty, data.count <= Self.maximumSignal else { return false }
        return send(.signal, id: 0, payload: data)
    }

    func authorize() {
        guard !stopped else { return }
        authorized = true
        authDeadline?.cancel()
        authDeadline = nil
    }

    func publish(localPort: UInt16) {
        guard !stopped, localPort > 0, publishedPorts.count < Self.maxCircuits else { return }
        publishedPorts.insert(localPort)
    }

    func withdraw(localPort: UInt16) {
        publishedPorts.remove(localPort)
    }

    func forward(remotePort: UInt16) async throws -> UInt16 {
        guard authorized, !stopped else { throw Failure.disconnected }
        guard remotePort > 0 else { throw Failure.invalidPort }
        guard forwards.count < Self.maxCircuits else { throw Failure.busy }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        let token = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt16, Error>) in
                guard !Task.isCancelled, !stopped else {
                    continuation.resume(throwing: Failure.disconnected)
                    return
                }
                let forward = Forward(listener: listener, remotePort: remotePort, continuation: continuation)
                forwards[token] = forward
                forward.deadline = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(10)) } catch { return }
                    self?.finishForward(token)
                }
                listener.stateUpdateHandler = { [weak self] state in
                    MainActor.assumeIsolated {
                        guard let self, let forward = self.forwards[token] else { return }
                        switch state {
                        case .ready:
                            guard let port = forward.listener.port, let continuation = forward.continuation else { return }
                            forward.continuation = nil
                            continuation.resume(returning: port.rawValue)
                        case .failed, .cancelled: self.finishForward(token)
                        default: break
                        }
                    }
                }
                listener.newConnectionHandler = { [weak self] connection in
                    MainActor.assumeIsolated {
                        guard let self, let forward = self.forwards[token],
                              case .hostPort(.ipv4(.loopback), _) = connection.endpoint else {
                            connection.cancel()
                            return
                        }
                        self.finishForward(token)
                        self.openCircuit(connection, remotePort: forward.remotePort)
                    }
                }
                listener.start(queue: .main)
            }
        } onCancel: { [weak self] in
            Task { @MainActor in self?.finishForward(token) }
        }
    }

    func observeTransportLoss(_ handler: @escaping @MainActor () -> Void) {
        onTransportLoss = handler
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        onTransportLoss = nil
        authDeadline?.cancel()
        authDeadline = nil
        for token in Array(forwards.keys) { finishForward(token) }
        for id in Array(circuits.keys) { closeCircuit(id, tellPeer: false) }
        publishedPorts.removeAll()
        receiveBuffer = Data()
        channel.onData = nil
        channel.onClose = nil
        channel.close()
        let callback = onStopped
        onStopped = nil
        callback?()
    }

    private func transportFailed() {
        guard !stopped else { return }
        let notify = onTransportLoss
        stop()
        notify?()
    }

    private func finishForward(_ token: UUID) {
        guard let forward = forwards.removeValue(forKey: token) else { return }
        forward.deadline?.cancel()
        forward.listener.cancel()
        forward.continuation?.resume(throwing: Failure.disconnected)
        forward.continuation = nil
    }

    private func openCircuit(_ connection: NWConnection, remotePort: UInt16) {
        guard !stopped, circuits.count < Self.maxCircuits, nextCircuit < UInt32.max - 2 else {
            connection.cancel()
            return
        }
        let id = nextCircuit
        nextCircuit += 2
        attach(connection, id: id, locallyOpened: true)
        var port = remotePort.bigEndian
        _ = send(.open, id: id, payload: withUnsafeBytes(of: &port) { Data($0) })
    }

    private func attach(_ connection: NWConnection, id: UInt32, locallyOpened: Bool) {
        circuits[id] = Circuit(connection)
        connection.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                guard let self, let circuit = self.circuits[id] else { return }
                switch state {
                case .ready:
                    if !locallyOpened {
                        circuit.ready = true
                        if self.send(.ready, id: id) { self.readCircuit(id) }
                    }
                case .failed, .cancelled: self.closeCircuit(id)
                default: break
                }
            }
        }
        connection.start(queue: .main)
    }

    private func readCircuit(_ id: UInt32) {
        guard let circuit = circuits[id], circuit.ready, !circuit.reading, !circuit.waitingForCredit else { return }
        circuit.reading = true
        circuit.connection.receive(minimumIncompleteLength: 1, maximumLength: Self.maximumData) {
            [weak self] bytes, _, ended, error in
            MainActor.assumeIsolated {
                guard let self, let circuit = self.circuits[id] else { return }
                circuit.reading = false
                guard error == nil, let bytes, !bytes.isEmpty else {
                    if ended || error != nil { self.closeCircuit(id) }
                    else { self.readCircuit(id) }
                    return
                }
                circuit.waitingForCredit = true
                _ = self.send(.data, id: id, payload: bytes)
            }
        }
    }

    private func closeCircuit(_ id: UInt32, tellPeer: Bool = true) {
        guard let circuit = circuits.removeValue(forKey: id) else { return }
        circuit.connection.stateUpdateHandler = nil
        circuit.connection.cancel()
        if tellPeer { _ = send(.close, id: id) }
    }

    private func send(_ kind: Kind, id: UInt32, payload: Data = Data()) -> Bool {
        guard !stopped else { return false }
        var packet = Data([kind.rawValue])
        var number = id.bigEndian
        var size = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &number) { packet.append(contentsOf: $0) }
        withUnsafeBytes(of: &size) { packet.append(contentsOf: $0) }
        packet.append(payload)
        guard channel.send(packet) else { transportFailed(); return false }
        return true
    }

    private func receive(_ bytes: Data) {
        guard !stopped, !bytes.isEmpty else { return }
        guard receiveBuffer.count + bytes.count <= Self.maximumSignal * 2 else { transportFailed(); return }
        receiveBuffer.append(bytes)
        while !stopped, receiveBuffer.count >= Self.headerLength {
            let (kind, id, size) = receiveBuffer.withUnsafeBytes { bytes in
                (Kind(rawValue: bytes[0]),
                 UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: 1, as: UInt32.self)),
                 Int(UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: 5, as: UInt32.self))))
            }
            guard let kind, valid(kind, id: id, size: size) else { transportFailed(); return }
            let length = Self.headerLength + size
            guard receiveBuffer.count >= length else { return }
            let body = Data(receiveBuffer.prefix(length).dropFirst(Self.headerLength))
            receiveBuffer.removeFirst(length)
            handle(kind, id: id, payload: body)
        }
    }

    private func valid(_ kind: Kind, id: UInt32, size: Int) -> Bool {
        if kind == .signal { return id == 0 && (1...Self.maximumSignal).contains(size) }
        guard authorized, id > 0 else { return false }
        switch kind {
        case .signal: return false
        case .open: return size == 2 && (id % 2 == (openedLocally ? 0 : 1))
        case .data: return (1...Self.maximumData).contains(size)
        case .ready, .credit, .close: return size == 0
        }
    }

    private func handle(_ kind: Kind, id: UInt32, payload: Data) {
        switch kind {
        case .signal:
            if onSignal?(payload) != true { transportFailed() }
        case .open:
            let number = payload.withUnsafeBytes { UInt16(bigEndian: $0.loadUnaligned(as: UInt16.self)) }
            guard circuits[id] == nil, circuits.count < Self.maxCircuits,
                  publishedPorts.contains(number), let port = NWEndpoint.Port(rawValue: number) else {
                _ = send(.close, id: id)
                return
            }
            attach(NWConnection(host: .ipv4(.loopback), port: port, using: .tcp), id: id, locallyOpened: false)
        case .ready:
            guard let circuit = circuits[id], !circuit.ready else { return }
            circuit.ready = true
            readCircuit(id)
        case .data:
            guard let circuit = circuits[id], circuit.ready, !circuit.receiving else { return }
            circuit.receiving = true
            circuit.connection.send(content: payload, completion: .contentProcessed { [weak self] error in
                MainActor.assumeIsolated {
                    guard let self, let circuit = self.circuits[id] else { return }
                    circuit.receiving = false
                    if error == nil { _ = self.send(.credit, id: id) }
                    else { self.closeCircuit(id) }
                }
            })
        case .credit:
            guard let circuit = circuits[id], circuit.waitingForCredit else { return }
            circuit.waitingForCredit = false
            readCircuit(id)
        case .close:
            closeCircuit(id, tellPeer: false)
        }
    }
}
