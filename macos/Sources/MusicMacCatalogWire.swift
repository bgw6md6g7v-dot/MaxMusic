import CryptoKit
import Foundation
import Network

enum MusicMacCatalogWire {
    static let maximumFrameSize = 256 * 1_024

    enum Failure: LocalizedError {
        case pairCode, pairingUnavailable, network, invalidResponse, remote(String)

        var errorDescription: String? {
            switch self {
            case .pairCode: String(localized: "This MaxMusic connection code is invalid.")
            case .pairingUnavailable: String(localized: "Keychain is unavailable.")
            case .network: String(localized: "Make sure the catalog is open on the Mac and both devices are on the same network.")
            case .invalidResponse: String(localized: "The Mac sent an unreadable response.")
            case .remote(let message): message
            }
        }
    }

    struct Code: Sendable {
        let host: IPv4Address
        let port: UInt16
        let key: Data

        var text: String { "MMC1:\(host):\(port):\(key.base64EncodedString())" }

        init(host: IPv4Address, port: UInt16, key: Data) {
            self.host = host
            self.port = port
            self.key = key
        }

        init?(_ text: String, allowLoopback: Bool = false) {
            guard text.utf8.count <= 100 else { return nil }
            let fields = text.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":", omittingEmptySubsequences: false)
            guard fields.count == 4, fields[0] == "MMC1", let host = IPv4Address(String(fields[1])),
                  MusicSharingInvite.isLocal(host, allowLoopback: allowLoopback),
                  let port = UInt16(fields[2]), port > 0, let key = Data(base64Encoded: String(fields[3])),
                  key.count == 32 else { return nil }
            self.init(host: host, port: port, key: key)
        }
    }

    struct Request: Codable, Sendable {
        enum Kind: String, Codable, Sendable { case ping, searchTracks, searchPlaylists, playlist, prepare }

        let kind: Kind
        var query: String?
        var videoID: String?
        var playlistID: String?
        var download: Bool?

        var valid: Bool {
            switch kind {
            case .ping: return query == nil && videoID == nil && playlistID == nil && download == nil
            case .searchTracks, .searchPlaylists:
                guard let query, videoID == nil, playlistID == nil, download == nil else { return false }
                let normalized = query.trimmingCharacters(in: .whitespacesAndNewlines)
                return !normalized.isEmpty && normalized.utf8.count <= 200
                    && normalized.rangeOfCharacter(from: .controlCharacters) == nil
            case .playlist:
                guard let playlistID, query == nil, videoID == nil, download == nil else { return false }
                return MusicMacCatalogWire.validPlaylistID(playlistID)
            case .prepare:
                guard let videoID, query == nil, playlistID == nil else { return false }
                return MusicMacCatalogWire.validVideoID(videoID)
            }
        }
    }

    struct Track: Identifiable, Codable, Equatable, Sendable {
        let id: String
        let title: String
        var artist: String?
        var duration: Double?

        var valid: Bool {
            MusicMacCatalogWire.validVideoID(id) && MusicMacCatalogWire.validTitle(title)
                && artist.map(MusicMacCatalogWire.validTitle) != false
                && duration.map { $0.isFinite && (0...172_800).contains($0) } != false
        }
    }

    struct Playlist: Identifiable, Codable, Equatable, Sendable {
        let id: String
        let title: String
        var author: String?
        var itemCount: Int?

        var valid: Bool {
            MusicMacCatalogWire.validPlaylistID(id) && MusicMacCatalogWire.validTitle(title)
                && author.map(MusicMacCatalogWire.validTitle) != false
                && itemCount.map { (0...1_000_000).contains($0) } != false
        }
    }

    struct Stream: Codable, Equatable, Sendable {
        let port: UInt16
        let size: Int64
        let fileExtension: String
        let title: String
        let nonce: Data

        var valid: Bool {
            port > 0 && size > 0 && UInt64(size) <= MusicSharingRelayWire.maximumFileLength
                && fileExtension == "m4a"
                && nonce.count == 16 && MusicMacCatalogWire.validTitle(title)
        }
    }

    struct Response: Codable, Sendable {
        var tracks: [Track]?
        var playlists: [Playlist]?
        var stream: Stream?
        var error: String?
    }

    static func validVideoID(_ id: String) -> Bool { id.utf8.count == 11 && identifierBytes(id) }
    static func validPlaylistID(_ id: String) -> Bool { (2...100).contains(id.utf8.count) && identifierBytes(id) }

    private static func identifierBytes(_ value: String) -> Bool {
        value.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }
    }

    static func title(_ text: String) -> String {
        String(decoding: text.utf8.prefix(300), as: UTF8.self)
            .components(separatedBy: .controlCharacters).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func validTitle(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.count <= 307 && text.rangeOfCharacter(from: .controlCharacters) == nil
    }

    static func relayKey(pairKey: Data, nonce: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data("MaxMusic Mac audio v1".utf8) + nonce, using: SymmetricKey(data: pairKey)))
    }

    static func frame(_ value: some Encodable) throws -> Data {
        let body = try JSONEncoder().encode(value)
        guard (1...maximumFrameSize).contains(body.count) else { throw Failure.invalidResponse }
        var length = UInt32(body.count).bigEndian
        return withUnsafeBytes(of: &length) { Data($0) } + body
    }

    static func frameLength(_ header: Data) throws -> Int {
        guard header.count == 4 else { throw Failure.invalidResponse }
        let count = header.withUnsafeBytes { Int(UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self))) }
        guard (1...maximumFrameSize).contains(count) else { throw Failure.invalidResponse }
        return count
    }
}
