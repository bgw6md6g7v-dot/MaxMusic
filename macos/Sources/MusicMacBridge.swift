import AppKit
import Combine
import CoreImage.CIFilterBuiltins
import Foundation
import Network
import Security
import SwiftUI

@MainActor
final class MusicMacBridge: ObservableObject {
    static let shared = MusicMacBridge()

    @Published private(set) var code: String?
    @Published private(set) var isStarting = false
    @Published private(set) var error: String?
    @Published private(set) var isWorking = false

    private typealias Wire = MusicMacCatalogWire

    private struct Pair {
        let host: IPv4Address
        let key: Data
    }

    private let preferences: UserDefaults
    private let allowLoopback: Bool
    private let useKeychain: Bool
    private var pair: Pair?
    private var listener: NWListener?
    private var connection: NWConnection?
    private var worker: Process?
    private var pendingFolder: URL?
    private var relayPreparation: Task<Void, Never>?
    private var deadline: Task<Void, Never>?
    private var activePlayback: MusicSharingRelay?
    private var activeDownload: MusicSharingRelay?

    init(preferences: UserDefaults = .standard, allowLoopback: Bool = false, useKeychain: Bool = true) {
        self.preferences = preferences
        self.allowLoopback = allowLoopback
        self.useKeychain = useKeychain
    }

    func start() {
        guard listener == nil else { return }
        guard let address = allowLoopback ? IPv4Address("127.0.0.1") : MusicSharingInvite.localAddress() else {
            error = String(localized: "Connect the Mac and iPhone to the same local network.")
            return
        }
        do {
            _ = try MusicTools.path(for: "yt-dlp")
            let key = try pairKey()
            let number = useKeychain ? preferences.integer(forKey: BridgePairKey.portPreference) : 0
            let port = UInt16(exactly: number).flatMap { NWEndpoint.Port(rawValue: $0) } ?? .any
            error = nil
            isStarting = true
            try listen(Pair(host: address, key: key), preferredPort: port)
        } catch { failure(error.localizedDescription) }
    }

    func stop(revoke: Bool) {
        listener?.cancel()
        listener = nil
        pair = nil
        code = nil
        isStarting = false
        closeRequest()
        activePlayback?.stop()
        activePlayback = nil
        activeDownload?.stop()
        activeDownload = nil
        if revoke && useKeychain {
            do {
                try BridgePairKey.revoke()
                error = nil
            } catch {
                self.error = String(localized: "The catalog is closed. Keychain could not revoke the code.")
            }
        }
    }

    private func pairKey() throws -> Data {
        if useKeychain { return try BridgePairKey.loadOrCreate() }
        return try BridgePairKey.randomBytes(32)
    }

    private func listen(_ pair: Pair, preferredPort: NWEndpoint.Port) throws {
        let socket = try MusicSharingSession.networkParameters(key: pair.key)
        socket.requiredLocalEndpoint = .hostPort(host: .ipv4(pair.host), port: preferredPort)
        let listener = try NWListener(using: socket)
        self.listener = listener
        self.pair = pair

        listener.stateUpdateHandler = { [weak self, weak listener] state in
            MainActor.assumeIsolated {
                guard let self, let listener, self.listener === listener else { return }
                switch state {
                case .ready:
                    guard let port = listener.port?.rawValue else { return }
                    if self.useKeychain { self.preferences.set(Int(port), forKey: BridgePairKey.portPreference) }
                    self.code = Wire.Code(host: pair.host, port: port, key: pair.key).text
                    self.isStarting = false
                case .failed, .waiting:
                    self.listener = nil
                    listener.cancel()
                    if preferredPort == .any {
                        self.failure(String(localized: "Could not open the catalog on this network."))
                    } else {
                        do { try self.listen(pair, preferredPort: .any) }
                        catch { self.failure(String(localized: "Could not open the catalog on this network.")) }
                    }
                default: break
                }
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            MainActor.assumeIsolated {
                guard let self, self.connection == nil,
                      case .hostPort(.ipv4(let remote), _) = connection.endpoint,
                      MusicSharingInvite.isLocal(remote, allowLoopback: self.allowLoopback) else {
                    connection.cancel()
                    return
                }
                self.accept(connection)
            }
        }
        listener.start(queue: .main)
    }

    private func accept(_ connection: NWConnection) {
        self.connection = connection
        scheduleDeadline(seconds: 8, for: connection)
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            MainActor.assumeIsolated {
                guard let self, let connection, self.connection === connection else { return }
                switch state {
                case .ready:
                    guard MusicSharingSession.hasPairingCipher(connection) else { self.closeRequest(); return }
                    self.receive(count: 4, connection: connection) { header in
                        guard let size = try? Wire.frameLength(header), size <= 1_024 else {
                            self.closeRequest()
                            return
                        }
                        self.receive(count: size, connection: connection) { body in
                            guard let request = try? JSONDecoder().decode(Wire.Request.self, from: body), request.valid else {
                                self.reply(.init(error: String(localized: "The catalog request is invalid.")), to: connection)
                                return
                            }
                            self.dispatch(request, connection: connection)
                        }
                    }
                case .waiting, .failed, .cancelled: self.closeRequest()
                default: break
                }
            }
        }
        connection.start(queue: .main)
    }

    private func receive(count: Int, connection: NWConnection, action: @escaping @MainActor (Data) -> Void) {
        connection.receive(minimumIncompleteLength: count, maximumLength: count) { [weak self, weak connection] data, _, _, error in
            MainActor.assumeIsolated {
                guard let self, let connection, self.connection === connection else { return }
                guard error == nil, let data, data.count == count else { self.closeRequest(); return }
                action(data)
            }
        }
    }

    private func dispatch(_ request: Wire.Request, connection: NWConnection) {
        if request.kind == .ping {
            reply(.init(), to: connection)
            return
        }
        isWorking = true
        scheduleDeadline(seconds: request.kind == .prepare ? 110 : 40, for: connection)
        do {
            switch request.kind {
            case .ping: return
            case .searchTracks, .searchPlaylists:
                guard let query = request.query?.trimmingCharacters(in: .whitespacesAndNewlines) else {
                    reply(.init(error: String(localized: "Enter a title, artist, or playlist.")), to: connection)
                    return
                }
                let target = request.kind == .searchTracks
                    ? "ytsearch\(MusicYouTubeSearch.resultLimit):\(query)" : MusicYouTubeSearch.searchURL(for: query)
                try extract(target: target, count: MusicYouTubeSearch.resultLimit, connection: connection) { data in
                    if request.kind == .searchTracks {
                        return .init(tracks: MusicYouTubeSearch.tracks(from: data).compactMap(Self.track))
                    }
                    return .init(playlists: MusicYouTubeSearch.summaries(from: data).compactMap { item in
                        let output = Wire.Playlist(id: item.id, title: Wire.title(item.title),
                            author: item.author.flatMap(Self.optionalTitle), itemCount: item.trackCount)
                        return output.valid ? output : nil
                    })
                }
            case .playlist:
                guard let id = request.playlistID, let target = MusicYouTubeSearch.playlistURL(for: id) else {
                    reply(.init(error: String(localized: "The playlist ID is invalid.")), to: connection)
                    return
                }
                // A fixed result ceiling keeps the wire response under 256 KiB.
                try extract(target: target, count: 300, connection: connection) { data in
                    let tracks = MusicYouTubeSearch.preview(from: data, id: id, fallbackTitle: "Playlist")?.tracks ?? []
                    return .init(tracks: tracks.compactMap(Self.track))
                }
            case .prepare:
                guard let id = request.videoID, let url = MusicTrack.canonicalURL(for: id) else {
                    reply(.init(error: String(localized: "The track ID is invalid.")), to: connection)
                    return
                }
                try prepareAudio(url: url, download: request.download == true, connection: connection)
            }
        } catch {
            reply(.init(error: String(localized: "The Mac could not prepare this request.")), to: connection)
        }
    }

    private func extract(target: String, count: Int, connection: NWConnection,
                         decode: @escaping @MainActor (Data) -> Wire.Response) throws {
        let arguments = MusicTools.ytOptions + [
            "--flat-playlist", "--playlist-end", String(count), "--skip-download", "--print",
            "%(.{id,title,url,ie_key,channel,uploader,duration,live_status,availability,playlist_count,playlist_title})j",
            "--", target,
        ]
        worker = try MusicTools.startExtractor(arguments, maxBytes: 380_000) { [weak self, weak connection] result in
            guard let self, let connection, self.connection === connection else { return }
            self.worker = nil
            self.reply(result.ok ? decode(result.data) : .init(error: String(localized: "The search on the Mac failed.")), to: connection)
        }
    }

    private func prepareAudio(url: String, download: Bool, connection: NWConnection) throws {
        let limit = 64 * 1024 * 1024
        let folder = try MusicTools.privateFolder()
        pendingFolder = folder
        let audio = folder.appendingPathComponent("audio.m4a")
        let arguments = MusicTools.ytOptions + [
            "--no-playlist", "--match-filter", "!is_live", "--max-filesize", String(limit),
            "--format", "bestaudio[protocol=https][ext=m4a]", "--output", "-", "--", url,
        ]
        worker = try MusicTools.startExtractor(arguments, to: audio, maxBytes: limit) { [weak self, weak connection] result in
            guard let self, let connection, self.connection === connection else { return }
            self.worker = nil
            guard result.ok, result.bytes > 0, MusicTools.isMPEG4(audio), let pair = self.pair else {
                self.reply(.init(error: String(localized: "This track is unavailable in a compatible audio format.")), to: connection)
                return
            }
            self.makeRelay(folder: folder, audio: audio, pair: pair, download: download, connection: connection)
        }
    }

    private func makeRelay(folder: URL, audio: URL, pair: Pair, download: Bool, connection: NWConnection) {
        relayPreparation = Task { [weak self, weak connection] in
            guard let self, let connection else { return }
            do {
                let nonce = try BridgePairKey.randomBytes(16)
                let relay = try await MusicSharingRelay(
                    file: audio, address: pair.host, key: Wire.relayKey(pairKey: pair.key, nonce: nonce),
                    allowLoopback: self.allowLoopback
                )
                guard !Task.isCancelled, self.connection === connection else { relay.stop(); return }
                let stream = Wire.Stream(port: relay.port, size: Int64(relay.byteCount), fileExtension: "m4a",
                    title: String(localized: "Audio from Mac"), nonce: nonce)
                // The relay owns an opened descriptor. Unlinking the finished temporary
                // file frees the disk allocation when the relay closes, even after a crash.
                MusicTools.discard(folder)
                self.pendingFolder = nil
                self.relayPreparation = nil
                if download {
                    self.activeDownload?.stop()
                    self.activeDownload = relay
                } else {
                    self.activePlayback?.stop()
                    self.activePlayback = relay
                }
                self.reply(.init(stream: stream), to: connection)
            } catch {
                guard self.connection === connection else { return }
                self.reply(.init(error: String(localized: "The stream cannot be opened on this network.")), to: connection)
            }
        }
    }

    private func reply(_ response: Wire.Response, to connection: NWConnection) {
        guard let frame = (try? Wire.frame(response))
            ?? (try? Wire.frame(Wire.Response(error: String(localized: "The catalog response is too large.")))) else {
            closeRequest()
            return
        }
        scheduleDeadline(seconds: 6, for: connection)
        connection.send(content: frame, completion: .contentProcessed { [weak self, weak connection] _ in
            MainActor.assumeIsolated {
                guard let self, let connection, self.connection === connection else { return }
                self.closeRequest()
            }
        })
    }

    private func scheduleDeadline(seconds: Int, for connection: NWConnection) {
        deadline?.cancel()
        deadline = Task { [weak self, weak connection] in
            do { try await Task.sleep(for: .seconds(seconds)) }
            catch { return }
            guard let self, let connection, self.connection === connection else { return }
            self.closeRequest()
        }
    }

    private func closeRequest() {
        deadline?.cancel()
        deadline = nil
        connection?.cancel()
        connection = nil
        if let worker, worker.isRunning { worker.terminate() }
        worker = nil
        relayPreparation?.cancel()
        relayPreparation = nil
        if let pendingFolder { MusicTools.discard(pendingFolder) }
        pendingFolder = nil
        isWorking = false
    }

    private func failure(_ text: String) {
        stop(revoke: false)
        error = text
    }

    private static func optionalTitle(_ text: String) -> String? {
        let title = Wire.title(text)
        return title.isEmpty ? nil : title
    }

    private static func track(_ item: MusicTrack) -> Wire.Track? {
        let duration = item.duration.flatMap { $0.isFinite && (0...172_800).contains($0) ? $0 : nil }
        let output = Wire.Track(id: item.id, title: Wire.title(item.title),
            artist: item.artist.flatMap(Self.optionalTitle), duration: duration)
        return output.valid ? output : nil
    }
}

private enum BridgePairKey {
    static let portPreference = "music.mobileBridge.port"
    private static let service = "fr.rafael.MaxMusic.mac-bridge"
    private static let account = "local-pairing"

    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    static func randomBytes(_ count: Int) throws -> Data {
        var bytes = Data(count: count)
        let status = bytes.withUnsafeMutableBytes { region in
            SecRandomCopyBytes(kSecRandomDefault, count, region.baseAddress!)
        }
        guard status == errSecSuccess else { throw MusicMacCatalogWire.Failure.pairingUnavailable }
        return bytes
    }

    static func loadOrCreate() throws -> Data {
        var search = query
        search[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(search as CFDictionary, &item)
        if status == errSecSuccess, let bytes = item as? Data, bytes.count == 32 { return bytes }
        guard status == errSecItemNotFound else { throw MusicMacCatalogWire.Failure.pairingUnavailable }
        let key = try randomBytes(32)
        var insert = query
        insert[kSecValueData as String] = key
        guard SecItemAdd(insert as CFDictionary, nil) == errSecSuccess else {
            throw MusicMacCatalogWire.Failure.pairingUnavailable
        }
        return key
    }

    static func revoke() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw MusicMacCatalogWire.Failure.pairingUnavailable
        }
    }
}

struct MusicMacBridgeSheet: View {
    @ObservedObject var bridge: MusicMacBridge
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(String(localized: "Search on iPhone"), systemImage: "iphone")
                .font(.title3.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            if let code = bridge.code {
                Label(bridge.isWorking ? String(localized: "Mobile Request in Progress") : String(localized: "Catalog Available"), systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Text(String(localized: "On your iPhone or iPad, open MaxMusic → Mac Catalog. Connect both devices to the same network."))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 16) {
                    if let image = Self.qr(for: code) {
                        Image(nsImage: image).interpolation(.none).resizable().frame(width: 105, height: 105)
                            .padding(6).background(.white, in: .rect(cornerRadius: 4))
                            .accessibilityLabel(String(localized: "MaxMusic Connection QR Code"))
                    }
                    VStack(alignment: .leading, spacing: 9) {
                        Button(String(localized: "Copy Code"), systemImage: "doc.on.doc") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(code, forType: .string)
                        }
                        .buttonStyle(.borderedProminent)
                        Text(String(localized: "This code allows access to the relay until you revoke it."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            } else if bridge.isStarting {
                ProgressView(String(localized: "Opening catalog…")).controlSize(.small)
            } else {
                Text(String(localized: "The Mac prepares the requested tracks and sends them to MaxMusic over the local network."))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button(String(localized: "Enable Catalog"), systemImage: "dot.radiowaves.left.and.right", action: bridge.start)
                    .buttonStyle(.borderedProminent)
            }
            if let error = bridge.error { Label(error, systemImage: "exclamationmark.triangle").font(.callout) }
            HStack {
                if bridge.code != nil || bridge.isStarting {
                    Button(String(localized: "Disable and Revoke"), role: .destructive) { bridge.stop(revoke: true) }
                }
                Spacer()
                Button(String(localized: "Close")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(23)
        .frame(width: 440)
    }

    private static func qr(for code: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(code.utf8)
        filter.correctionLevel = "M"
        guard let image = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 4, y: 4)) else { return nil }
        let context = CIContext(options: [.cacheIntermediates: false])
        guard let graphic = context.createCGImage(image, from: image.extent) else { return nil }
        return NSImage(cgImage: graphic, size: .zero)
    }
}
