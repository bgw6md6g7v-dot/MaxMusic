import AVFoundation
import Darwin
import Foundation
import Network

enum MusicSharingRelayWire {
    static let headerLength = 12
    static let maximumReadLength = 65_536
    static let maximumFileLength: UInt64 = 134_217_728

    static func request(offset: UInt64, length: Int) -> Data? {
        guard (1...maximumReadLength).contains(length), offset < maximumFileLength else { return nil }
        var start = offset.bigEndian
        var count = UInt32(length).bigEndian
        var bytes = withUnsafeBytes(of: &start) { Data($0) }
        withUnsafeBytes(of: &count) { bytes.append(contentsOf: $0) }
        return bytes
    }

    static func readRange(_ header: Data, byteCount: UInt64) -> (offset: UInt64, length: Int)? {
        guard header.count == headerLength else { return nil }
        let (offset, length) = header.withUnsafeBytes { bytes in
            (UInt64(bigEndian: bytes.loadUnaligned(as: UInt64.self)),
             Int(UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: 8, as: UInt32.self))))
        }
        guard (1...maximumReadLength).contains(length), offset < byteCount,
              UInt64(length) <= byteCount - offset else { return nil }
        return (offset, length)
    }
}

/// Serves byte ranges from one already-open audio file to an authenticated participant.
@MainActor
final class MusicSharingRelay {
    nonisolated private static let bluetoothTargetBitrate = 64_000
    private let file: AudioFile
    private let listener: NWListener
    private let rangeTimeout: Duration
    private var connection: NWConnection?
    private var ready: CheckedContinuation<UInt16, Error>?
    private var deadline: Task<Void, Never>?
    private(set) var port: UInt16 = 0
    let encodedExtension: String?
    var byteCount: UInt64 { file.byteCount }

    convenience init(file url: URL, address: IPv4Address, key: Data, allowLoopback: Bool) async throws {
        try await self.init(file: url, address: .ipv4(address), key: key, allowLoopback: allowLoopback)
    }

    init(file url: URL, address: NWEndpoint.Host, interface: NWInterface? = nil,
         key: Data, allowLoopback: Bool, forBluetooth: Bool = false) async throws {
        guard key.count == 32, MusicSharingInvite.isLocal(address, allowLoopback: allowLoopback) else {
            throw RelayFailure.localNetworkUnavailable
        }
        rangeTimeout = .seconds(forBluetooth ? 18 : 10)
        if forBluetooth {
            let worker = Task.detached(priority: .utility) { try await Self.prepareBluetoothAudio(url) }
            let prepared = try await withTaskCancellationHandler {
                try await worker.value
            } onCancel: { worker.cancel() }
            file = prepared.file
            encodedExtension = prepared.encodedExtension
        } else {
            file = try AudioFile(url)
            encodedExtension = nil
        }
        let parameters = try MusicSharingSession.networkParameters(key: key, loopbackOnly: address == .ipv4(.loopback))
        parameters.requiredInterface = interface
        parameters.requiredLocalEndpoint = .hostPort(host: address, port: .any)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] incoming in
            MainActor.assumeIsolated {
                guard let self, self.connection == nil,
                      case .hostPort(let remote, _) = incoming.endpoint,
                      MusicSharingInvite.isLocal(remote, allowLoopback: allowLoopback) else {
                    incoming.cancel()
                    return
                }
                self.accept(incoming)
            }
        }
        listener.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                guard let self else { return }
                switch state {
                case .ready:
                    guard let continuation = self.ready, let port = self.listener.port else { return }
                    self.ready = nil
                    self.deadline?.cancel()
                    continuation.resume(returning: port.rawValue)
                case .waiting(let error):
                    if case .tls = error { self.stop() }
                case .failed, .cancelled: self.stop()
                default: break
                }
            }
        }
        port = try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                ready = continuation
                scheduleTimeout { [weak self] in self?.stop() }
                listener.start(queue: .main)
            }
        } onCancel: { [weak self] in
            Task { @MainActor in self?.stop() }
        }
        try Task.checkCancellation()
    }

    func stop() {
        listener.newConnectionHandler = nil
        listener.stateUpdateHandler = nil
        listener.cancel()
        closeConnection()
        let continuation = ready
        ready = nil
        continuation?.resume(throwing: RelayFailure.localNetworkUnavailable)
    }

    deinit {
        deadline?.cancel()
        connection?.cancel()
        listener.cancel()
    }

    private func accept(_ incoming: NWConnection) {
        connection = incoming
        scheduleTimeout { [weak self] in self?.closeConnection() }
        incoming.stateUpdateHandler = { [weak self, weak incoming] state in
            MainActor.assumeIsolated {
                guard let self, let incoming, self.connection === incoming else { return }
                switch state {
                case .ready:
                    guard MusicSharingSession.hasPairingCipher(incoming) else {
                        self.closeConnection()
                        return
                    }
                    self.deadline?.cancel()
                    self.receiveHeader(from: incoming)
                case .waiting(let error):
                    if case .tls = error { self.closeConnection() }
                case .failed, .cancelled: self.closeConnection()
                default: break
                }
            }
        }
        incoming.start(queue: .main)
    }

    private func receiveHeader(from incoming: NWConnection, prefix: Data = Data()) {
        // An authenticated listener may keep its connection open while playback is paused.
        let remaining = MusicSharingRelayWire.headerLength - prefix.count
        incoming.receive(minimumIncompleteLength: 1, maximumLength: remaining) {
            [weak self, weak incoming] bytes, _, ended, error in
            MainActor.assumeIsolated {
                guard let self, let incoming, self.connection === incoming else { return }
                guard error == nil, !ended, let bytes, !bytes.isEmpty else {
                    self.closeConnection()
                    return
                }
                if prefix.isEmpty {
                    self.scheduleTimeout(after: self.rangeTimeout) { [weak self] in self?.closeConnection() }
                }
                let header = prefix + bytes
                if header.count < MusicSharingRelayWire.headerLength {
                    self.receiveHeader(from: incoming, prefix: header)
                    return
                }
                guard let range = MusicSharingRelayWire.readRange(header, byteCount: self.byteCount) else {
                    self.closeConnection()
                    return
                }
                self.sendRange(offset: range.offset, length: range.length, to: incoming)
            }
        }
    }

    private func sendRange(offset: UInt64, length: Int, to incoming: NWConnection) {
        let file = self.file
        Task { [weak self, weak incoming] in
            let data = await Task.detached(priority: .utility) {
                try? file.read(offset: offset, length: length)
            }.value
            guard let self, let incoming, self.connection === incoming else { return }
            guard let data else { self.closeConnection(); return }
            incoming.send(content: data, completion: .contentProcessed { [weak self, weak incoming] error in
                MainActor.assumeIsolated {
                    guard let self, let incoming, self.connection === incoming else { return }
                    guard error == nil else { self.closeConnection(); return }
                    self.deadline?.cancel()
                    self.receiveHeader(from: incoming)
                }
            })
        }
    }

    private func scheduleTimeout(after delay: Duration = .seconds(8), _ action: @escaping @MainActor () -> Void) {
        deadline?.cancel()
        deadline = Task {
            do { try await Task.sleep(for: delay) }
            catch { return }
            action()
        }
    }

    private func closeConnection() {
        deadline?.cancel()
        deadline = nil
        if let connection {
            connection.stateUpdateHandler = nil
            connection.cancel()
            self.connection = nil
        }
    }

    private enum RelayFailure: Error {
        case localNetworkUnavailable, fileUnavailable, bluetoothFormat
    }

    private struct BluetoothAudio: Sendable {
        let file: AudioFile
        let encodedExtension: String?
    }

    /// The receiver reads the same timeline regardless of the encoding used on
    /// the wire. Retain the original AAC when its rate already fits the link.
    private nonisolated static func prepareBluetoothAudio(_ url: URL) async throws -> BluetoothAudio {
        let original = try AudioFile(url)
        let source = try AVAudioFile(forReading: url)
        let format = source.processingFormat
        let frames = source.length
        let duration = Double(frames) / format.sampleRate
        guard frames > 0, (0.01...5_400).contains(duration),
              (8_000...96_000).contains(format.sampleRate), (1...2).contains(format.channelCount) else {
            throw RelayFailure.bluetoothFormat
        }
        let codec = source.fileFormat.settings[AVFormatIDKey] as? UInt32
        let canKeepEncoding = codec == kAudioFormatMPEG4AAC &&
            Double(original.byteCount) * 8 / duration <= Double(bluetoothTargetBitrate)
        if canKeepEncoding && original.hasMovieHeaderBeforeMedia() {
            return BluetoothAudio(file: original, encodedExtension: nil)
        }

        // The temporary path is private and is removed before the relay starts.
        // Its open descriptor supplies bounded byte ranges for the active session.
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent("SoundShare-" + UUID().uuidString)
        try manager.createDirectory(at: directory, withIntermediateDirectories: false,
                                    attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: directory) }
        let output = directory.appendingPathComponent("audio.m4a")
        if canKeepEncoding {
            if let indexed = try await positionIndex(in: url, directory: directory) {
                return BluetoothAudio(file: indexed, encodedExtension: "m4a")
            }
            return BluetoothAudio(file: original, encodedExtension: nil)
        }
        let bitrate = format.sampleRate <= 12_000 ? 32_000
            : (format.sampleRate < 32_000 ? 48_000 : bluetoothTargetBitrate)
        let deadline = ContinuousClock.now + .seconds(22)
        do {
            let encoder = try AVAudioFile(forWriting: output, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: format.sampleRate,
                AVNumberOfChannelsKey: format.channelCount,
                AVEncoderBitRateKey: bitrate
            ], commonFormat: format.commonFormat, interleaved: format.isInterleaved)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8_192) else {
                throw RelayFailure.bluetoothFormat
            }
            while source.framePosition < frames {
                try Task.checkCancellation()
                guard ContinuousClock.now < deadline else { throw RelayFailure.bluetoothFormat }
                try autoreleasepool {
                    try source.read(into: buffer)
                    guard buffer.frameLength > 0 else { throw RelayFailure.bluetoothFormat }
                    try encoder.write(from: buffer)
                }
            }
        }
        let encoded = try AVAudioFile(forReading: output)
        let encodedDuration = Double(encoded.length) / encoded.processingFormat.sampleRate
        guard abs(encodedDuration - duration) < 0.1 else { throw RelayFailure.bluetoothFormat }
        let prepared = try AudioFile(output)
        let indexed = prepared.hasMovieHeaderBeforeMedia() ? nil : try await positionIndex(in: output, directory: directory)
        return BluetoothAudio(file: indexed ?? prepared, encodedExtension: "m4a")
    }

    private nonisolated static func positionIndex(in source: URL, directory: URL) async throws -> AudioFile? {
        guard #available(macOS 15, iOS 18, *) else { return nil }
        let asset = AVURLAsset(url: source)
        guard let exporter = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough),
              exporter.supportedFileTypes.contains(.m4a) else { return nil }
        let output = directory.appendingPathComponent("indexed.m4a")
        exporter.shouldOptimizeForNetworkUse = true
        do {
            try await exporter.export(to: output, as: .m4a)
            try Task.checkCancellation()
        } catch {
            try Task.checkCancellation()
            return nil
        }
        guard let indexed = try? AudioFile(output), indexed.hasMovieHeaderBeforeMedia() else { return nil }
        return indexed
    }

    /// The descriptor stays open until the relay and any in-flight read both finish.
    private final class AudioFile: Sendable {
        private let descriptor: Int32
        let byteCount: UInt64

        init(_ url: URL) throws {
            guard url.isFileURL else { throw RelayFailure.fileUnavailable }
            let fd = url.withUnsafeFileSystemRepresentation { path in
                path.map { Darwin.open($0, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK) } ?? -1
            }
            guard fd >= 0 else { throw RelayFailure.fileUnavailable }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_size > 0, UInt64(info.st_size) <= MusicSharingRelayWire.maximumFileLength else {
                Darwin.close(fd)
                throw RelayFailure.fileUnavailable
            }
            descriptor = fd
            byteCount = UInt64(info.st_size)
        }

        deinit { Darwin.close(descriptor) }

        /// Walk the top-level ISO BMFF boxes using their lengths, without reading the media payload.
        func hasMovieHeaderBeforeMedia() -> Bool {
            var offset: UInt64 = 0
            var foundMovieHeader = false
            for _ in 0..<32 {
                guard byteCount - offset >= 8,
                      let header = try? read(offset: offset, length: 8) else { return false }
                let type = header.suffix(4)
                let length = header.withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self)) }
                let boxSize: UInt64
                let headerSize: UInt64
                if length == 1 {
                    guard byteCount - offset >= 16,
                          let extended = try? read(offset: offset + 8, length: 8) else { return false }
                    boxSize = extended.withUnsafeBytes { UInt64(bigEndian: $0.loadUnaligned(as: UInt64.self)) }
                    headerSize = 16
                } else {
                    boxSize = length == 0 ? byteCount - offset : UInt64(length)
                    headerSize = 8
                }
                guard boxSize >= headerSize, boxSize <= byteCount - offset else { return false }
                if type.elementsEqual("mdat".utf8) { return foundMovieHeader && boxSize > headerSize }
                if type.elementsEqual("moov".utf8) {
                    guard boxSize > headerSize else { return false }
                    foundMovieHeader = true
                }
                offset += boxSize
            }
            return false
        }

        func read(offset: UInt64, length: Int) throws -> Data {
            var bytes = Data(count: length)
            try bytes.withUnsafeMutableBytes { region in
                guard let base = region.baseAddress else { throw RelayFailure.fileUnavailable }
                var copied = 0
                while copied < length {
                    let result = pread(descriptor, base.advanced(by: copied), length - copied, off_t(offset) + off_t(copied))
                    if result < 0 && errno == EINTR { continue }
                    guard result > 0 else { throw RelayFailure.fileUnavailable }
                    copied += result
                }
            }
            return bytes
        }
    }
}
