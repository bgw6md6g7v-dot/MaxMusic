import AVFoundation
import Foundation
import Network

private struct RelayTestFailure: Error {
    let description: String
}

@main
struct RelayTests {
    @MainActor static func main() async throws {
        let local = IPv4Address("127.0.0.1")!
        let key = Data(repeating: 173, count: 32)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let payload = Data((0..<150_000).map { UInt8($0 % 251) })
        try payload.write(to: url, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: url) }

        let canonical = Data([0, 0, 0, 0, 0, 0, 1, 2, 0, 0, 0, 3])
        try require(MusicSharingRelayWire.request(offset: 258, length: 3) == canonical, "Entête réseau 64/32 bits")
        try require(MusicSharingRelayWire.readRange(canonical, byteCount: 261)?.length == 3, "Dernier octet inclus")
        try require(MusicSharingRelayWire.readRange(canonical, byteCount: 260) == nil, "Dépassement du fichier refusé")
        try require(MusicSharingRelayWire.request(offset: 0, length: 65_537) == nil, "Segment trop grand refusé")
        try require(MusicSharingRelayWire.readRange(Data(repeating: 255, count: 12), byteCount: 261) == nil, "Débordement refusé")
        let externalLoopback = try? await MusicSharingRelay(file: url, address: local, key: key, allowLoopback: false)
        externalLoopback?.stop()
        try require(externalLoopback == nil, "Adresse de boucle refusée hors test")

        let relay = try await MusicSharingRelay(file: url, address: local, key: key, allowLoopback: true)
        defer { relay.stop() }
        try require(relay.byteCount == payload.count, "Taille du descripteur hébergé")

        let rejected = await connect(local, relay.port, key: Data(repeating: 0, count: 32))
        try require(rejected == nil, "Clé de lecture incorrecte refusée")
        try await Task.sleep(for: .milliseconds(100))
        let connection = try await getConnection(local, relay.port, key: key)
        defer { connection.cancel() }
        for (start, length) in [(0, 23), (80_000, 65_536), (1, 1), (149_999, 1)] {
            let frame = MusicSharingRelayWire.request(offset: UInt64(start), length: length)!
            if start == 0 {
                try await send(Data(frame.prefix(5)), to: connection)
                try await Task.sleep(for: .milliseconds(20))
                try await send(Data(frame.dropFirst(5)), to: connection)
            } else {
                try await send(frame, to: connection)
            }
            let received = await receive(length, from: connection)
            try require(received == payload.subdata(in: start..<start + length), "Octets exacts après saut")
        }

        let unbounded = MusicSharingRelayWire.request(offset: 149_999, length: 2)!
        try await send(unbounded, to: connection)
        let invalid = await receive(1, from: connection)
        try require(invalid == nil, "Requête hors périmètre fermée sans octet")
        relay.stop()
        let afterStop = await connect(local, relay.port, key: key)
        try require(afterStop == nil, "Relais fermé par la sortie de session")
        try await checkBluetoothMedia(address: local, key: key)
        print("Relais audio vérifié : TLS, clé invalide, fragmentation, accès aléatoire, limites et fermeture.")
    }

    @MainActor private static func checkBluetoothMedia(address: IPv4Address, key: Data) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        try stereoAAC(at: url)
        let original = try Data(contentsOf: url)
        let relay = try await MusicSharingRelay(file: url, address: .ipv4(address), key: key,
                                                allowLoopback: true, forBluetooth: true)
        defer { relay.stop() }
        try require(relay.encodedExtension == "m4a" && relay.byteCount < original.count,
                    "Réduire le débit d’un AAC 128 kbit/s pour Bluetooth")
        let connection = try await getConnection(address, relay.port, key: key)
        defer { connection.cancel() }
        let length = Int(min(relay.byteCount, 16_384))
        let request = MusicSharingRelayWire.request(offset: 0, length: length)!
        try await send(request, to: connection)
        guard let header = await receive(length, from: connection) else {
            throw RelayTestFailure(description: "Première plage Bluetooth indisponible")
        }
        try require(header.dropFirst(4).prefix(4).elementsEqual("ftyp".utf8) &&
                    header.dropFirst(28).prefix(128).range(of: Data("moov".utf8)) != nil,
                    "Index du conteneur disponible dans la première plage Bluetooth")
        let preserved = try Data(contentsOf: url)
        try require(original == preserved, "Conserver les octets du fichier original")
        print("Relais Bluetooth : AAC à débit réduit, index lisible dès la première plage, original préservé.")
    }

    private static func stereoAAC(at url: URL) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2)!
        let audio = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: format.sampleRate,
            AVNumberOfChannelsKey: format.channelCount, AVEncoderBitRateKey: 128_000
        ])
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_410)!
        buffer.frameLength = buffer.frameCapacity
        for channel in 0..<2 {
            for frame in 0..<Int(buffer.frameLength) {
                buffer.floatChannelData![channel][frame] = sin(Float(frame) * 0.062689) * 0.25
            }
        }
        for _ in 0..<100 { try audio.write(from: buffer) }
    }

    private static func require(_ condition: Bool, _ description: String) throws {
        guard condition else { throw RelayTestFailure(description: description) }
    }

    @MainActor private static func getConnection(_ address: IPv4Address, _ port: UInt16,
                                                key: Data) async throws -> NWConnection {
        guard let connection = await connect(address, port, key: key) else {
            throw RelayTestFailure(description: "Le flux n’est pas joignable.")
        }
        return connection
    }

    @MainActor private static func connect(_ address: IPv4Address, _ port: UInt16, key: Data) async -> NWConnection? {
        guard let endpoint = NWEndpoint.Port(rawValue: port),
              let parameters = try? MusicSharingSession.networkParameters(key: key) else { return nil }
        let connection = NWConnection(host: .ipv4(address), port: endpoint, using: parameters)
        return await withCheckedContinuation { pending in
            connection.stateUpdateHandler = { [weak connection] state in
                guard let connection else { return }
                if case .setup = state { return }
                if case .preparing = state { return }
                connection.stateUpdateHandler = nil
                if case .ready = state, MusicSharingSession.hasPairingCipher(connection) {
                    pending.resume(returning: connection)
                } else {
                    pending.resume(returning: nil)
                    connection.cancel()
                }
            }
            connection.start(queue: .main)
        }
    }

    private static func send(_ frame: Data, to connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (reply: CheckedContinuation<Void, Error>) in
            connection.send(content: frame, completion: .contentProcessed { failure in
                if let failure { reply.resume(throwing: failure) }
                else { reply.resume() }
            })
        }
    }

    private static func receive(_ length: Int, from connection: NWConnection) async -> Data? {
        await withCheckedContinuation { reply in
            connection.receive(minimumIncompleteLength: length, maximumLength: length) { data, _, _, _ in
                reply.resume(returning: data)
            }
        }
    }
}
