import AVFoundation
import Foundation

private struct BluetoothCheckError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// A real bounded stream pair with deliberately short writes and one missed
/// writable edge after the initial buffer. No device or radio is used.
private final class StutteringOutput: OutputStream, @unchecked Sendable {
    private let wrapped: OutputStream
    private var closesAtByte: Int? = 80 * 1_024
    private var pauseUntil: ContinuousClock.Instant?
    private let clock = ContinuousClock()
    private(set) var wrote = 0
    private(set) var pauses = 0
    private weak var receiver: (any StreamDelegate)?
    override var delegate: (any StreamDelegate)? {
        get { receiver }
        set { receiver = newValue }
    }

    init(_ wrapped: OutputStream) {
        self.wrapped = wrapped
        super.init(toMemory: ())
    }

    override init(toMemory: ()) {
        fatalError("A bound output stream is required")
    }

    override var streamStatus: Stream.Status { wrapped.streamStatus }
    override var hasSpaceAvailable: Bool { wrapped.hasSpaceAvailable }
    override func open() { wrapped.open() }
    override func close() { wrapped.close() }
    override func schedule(in aRunLoop: RunLoop, forMode mode: RunLoop.Mode) {}
    override func remove(from aRunLoop: RunLoop, forMode mode: RunLoop.Mode) {}

    override func write(_ buffer: UnsafePointer<UInt8>, maxLength len: Int) -> Int {
        if let position = closesAtByte, wrote >= position {
            closesAtByte = nil
            pauseUntil = clock.now + .milliseconds(350)
            pauses += 1
        }
        if let pauseUntil, clock.now < pauseUntil { return 0 }
        let count = wrapped.write(buffer, maxLength: min(len, 512))
        if count > 0 { wrote += count }
        return count
    }
}

@main
struct BluetoothTunnelTests {
    @MainActor static func main() async throws {
        let (hostChannel, guestChannel, constrainedOutput) = try channels()
        let hostLink = MusicBluetoothTunnel(channel: hostChannel, openedLocally: false)
        let guestLink = MusicBluetoothTunnel(channel: guestChannel, openedLocally: true)
        hostLink.start()
        guestLink.start()
        hostLink.authorize()
        guestLink.authorize()
        let host = MusicSharingSession(playback: nil, allowLoopback: true)
        let guest = MusicSharingSession(playback: nil, allowLoopback: true)
        defer { hostLink.stop(); guestLink.stop() }

        let source = FileManager.default.temporaryDirectory
            .appendingPathComponent("SoundShareBluetooth-" + UUID().uuidString + ".caf")
        defer { try? FileManager.default.removeItem(at: source) }
        try tone(at: source)
        let local = try AVAudioPlayer(contentsOf: source)
        local.volume = 0
        guard local.prepareToPlay(), local.play() else { throw BluetoothCheckError("Démarrage de l’hôte") }
        let playback = MusicSharingPlayback(
            file: source, fileExtension: "caf", prepare: { local.isPlaying },
            play: { position, delay in
                local.currentTime = position
                return local.play(atTime: local.deviceCurrentTime + delay)
            }, pause: { position in
                local.pause()
                if let position { local.currentTime = position }
                return true
            }, position: { local.currentTime }, resumeExisting: { local.isPlaying }
        )
        host.host(playback: playback, title: "Test Bluetooth", tunnel: hostLink)
        try await wait("Invitation Bluetooth indisponible") { host.invitation != nil }
        guard let invitation = host.invitation else { throw BluetoothCheckError("Invitation absente") }
        guest.join(invitation, tunnel: guestLink)
        try await wait("Démarrage : \(host.failure ?? "—") / \(guest.failure ?? "—")") {
            host.playing && guest.playing
        }
        let initialPosition = guest.position
        try await wait("Le lecteur n’a pas dépassé dix secondes après la jonction : \(guest.position - initialPosition) s") {
            guest.position > initialPosition + 10
        }
        try require(constrainedOutput.pauses == 1 && constrainedOutput.wrote > 100 * 1_024,
                    "Une interruption d’écriture doit survenir au milieu des octets audio")
        try require(abs(host.position - guest.position) < 0.6 && guest.failure == nil && host.failure == nil,
                    "Lecture et synchronisation après l’interruption")
        print("Bluetooth simulé : tunnel réel à fragments de 512 octets, blocage après 80 Kio, audio lu au-delà de dix secondes.")

        // A delivery error must notify the active session immediately. A
        // voluntary close on the other side must not report a local fault.
        var losses = 0
        guestLink.observeTransportLoss { losses += 1 }
        guestChannel.close()
        guestChannel.close()
        try require(losses == 1, "La perte du transport doit être signalée une fois")
    }

    @MainActor
    private static func channels() throws -> (MusicBluetoothChannel, MusicBluetoothChannel, StutteringOutput) {
        var hostInput: InputStream?
        var guestInput: InputStream?
        var hostOutput: OutputStream?
        var guestOutput: OutputStream?
        // The larger than 512-byte pipe keeps capacity realistic without
        // requiring a writable-delegate bridge in the wrapper.
        Stream.getBoundStreams(withBufferSize: 64 * 1_024, inputStream: &guestInput, outputStream: &hostOutput)
        Stream.getBoundStreams(withBufferSize: 64 * 1_024, inputStream: &hostInput, outputStream: &guestOutput)
        guard let hostInput, let guestInput, let hostOutput, let guestOutput else {
            throw BluetoothCheckError("Créer les canaux du banc Bluetooth")
        }
        let constrained = StutteringOutput(hostOutput)
        return (.init(input: hostInput, output: constrained),
                .init(input: guestInput, output: guestOutput), constrained)
    }

    @MainActor
    private static func wait(_ problem: @autoclosure () -> String, condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(25)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        try require(condition(), problem())
    }

    private static func require(_ value: Bool, _ description: String) throws {
        guard value else { throw BluetoothCheckError(description) }
    }

    private static func tone(at url: URL) throws {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1),
              let samples = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8_000),
              let values = samples.floatChannelData?[0] else { throw BluetoothCheckError("Générer le son synthétique") }
        samples.frameLength = 8_000
        for index in 0..<8_000 {
            values[index] = sin(Float(index) * 2 * .pi / 40) * 0.02
        }
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        for _ in 0..<80 { try file.write(from: samples) }
    }
}
