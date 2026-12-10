import AVFoundation
import Foundation

private enum CheckFailure: Error {
    case lostOriginal
    case invalidLibrary
    case invalidAudioAccepted
    case incompleteTransferAccepted
    case unexpectedOnlineSource
    case missingLicenseAttribution
}

@main
struct AudioStoreChecks {
    static func main() async throws {
        try checkDownloadRanges()
        try checkSources()
        try checkOpenverseAttribution()
        let files = FileManager.default
        let folder = files.temporaryDirectory.appending(path: UUID().uuidString)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: folder) }

        let source = folder.appending(path: "Piste synthétique.caf")
        let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1_600)!
        buffer.frameLength = 1_600
        for index in 0..<1_600 { buffer.floatChannelData?[0][index] = 0 }
        do {
            let sound = try AVAudioFile(forWriting: source, settings: format.settings)
            try sound.write(from: buffer)
        }
        let bytes = try Data(contentsOf: source)
        let destination = folder.appending(path: "bibliothèque")
        let store = MobileAudioStore(folder: destination)
        let entries = try await store.importTracks([source])
        guard entries.count == 1, let track = entries.first,
              try await MobileAudioStore(folder: destination).tracks() == [track],
              try Data(contentsOf: store.audioURL(for: track)) == bytes else {
            throw CheckFailure.invalidLibrary
        }
        let corrupted = folder.appending(path: "Incorrect.caf")
        try Data("audio illisible".utf8).write(to: corrupted)
        do {
            _ = try await store.importTracks([source, corrupted])
            throw CheckFailure.invalidAudioAccepted
        } catch MobileLibraryError.unsupportedAudio {
            let contents = try files.contentsOfDirectory(atPath: destination.path(percentEncoded: false))
            guard contents.count == 2, try await store.tracks() == [track] else {
                throw CheckFailure.invalidLibrary
            }
        }
        guard try await store.remove(track).isEmpty,
              try await MobileAudioStore(folder: destination).tracks().isEmpty,
              !files.fileExists(atPath: store.audioURL(for: track).path(percentEncoded: false)),
              try Data(contentsOf: source) == bytes else {
            throw CheckFailure.lostOriginal
        }
        print("Bibliothèque iOS : import, persistance, annulation et retrait de copie validés.")
    }

    private static func checkDownloadRanges() throws {
        let url = URL(string: "https://example.com/song.m4a")!
        func response(_ code: Int, _ range: String? = nil) -> HTTPURLResponse {
            HTTPURLResponse(url: url, statusCode: code, httpVersion: nil,
                            headerFields: range.map { ["Content-Range": $0] })!
        }
        guard MobileAudioDownload.isComplete(response(200), source: .direct, size: 5),
              !MobileAudioDownload.isComplete(response(206, "bytes 0-4/5"), source: .direct, size: 5) else {
            throw CheckFailure.incompleteTransferAccepted
        }
        #if MAXMUSIC_PRIVATE_SOURCES
        guard MobileAudioDownload.isComplete(response(200), source: .youtube, size: 5),
              MobileAudioDownload.isComplete(response(206, "bytes 0-4/5"), source: .youtube, size: 5),
              !MobileAudioDownload.isComplete(response(206, "bytes 0-4/6"), source: .youtube, size: 5),
              !MobileAudioDownload.isComplete(response(206, "bytes 1-5/6"), source: .youtube, size: 5),
              !MobileAudioDownload.isComplete(response(206, "bytes 0-6/7"), source: .youtube, size: 5),
              !MobileAudioDownload.isComplete(response(206, "bytes 0-4/*"), source: .youtube, size: 5),
              !MobileAudioDownload.isComplete(response(206), source: .youtube, size: 5),
              !MobileAudioDownload.isComplete(response(416), source: .youtube, size: 5) else {
            throw CheckFailure.incompleteTransferAccepted
        }
        print("Transport iOS : réponse entière et plage complète acceptées, fragments et 416 refusés.")
        #else
        print("Transport iOS public : réponse entière acceptée, fragments refusés.")
        #endif
    }

    private static func checkSources() throws {
        let audio = URL(string: "https://example.com/song.m4a")!
        guard try MobileOnlineSource("Morceau de test") == .search("Morceau de test"),
              try MobileOnlineSource(audio.absoluteString) == .audio(audio),
              !MobileAudioDownload.accepts(URL(string: "https://music.youtube.com/song.m4a")!),
              !MobileAudioDownload.accepts(URL(string: "https://r1.googlevideo.com/song.m4a")!) else {
            throw CheckFailure.unexpectedOnlineSource
        }
        #if MAXMUSIC_PRIVATE_SOURCES
        guard try MobileOnlineSource("youtu.be/abcd1234XYZ") == .youtubeVideo("abcd1234XYZ") else {
            throw CheckFailure.unexpectedOnlineSource
        }
        #else
        for input in ["youtu.be/abcd1234XYZ", "https://www.youtube.com/watch?v=abcd1234XYZ"] {
            do {
                _ = try MobileOnlineSource(input)
                throw CheckFailure.unexpectedOnlineSource
            } catch MobileOnlineError.unsupportedLink { }
        }
        #endif
    }

    private static func checkOpenverseAttribution() throws {
        let fixture = Data("""
        {"id":"a16c8ffa-638d-4c8b-9661-f06657ad1b5b", "title":"Signal", "creator":"Artiste",
         "url":"https://audio.example.org/signal.m4a", "license":"by", "license_version":"4.0",
         "source":"Catalogue", "category":"music", "foreign_landing_url":"https://audio.example.org/signal",
         "license_url":"https://creativecommons.org/licenses/by/4.0/"}
        """.utf8)
        let item = try JSONDecoder().decode(MobileCatalogTrack.self, from: fixture)
        guard item.isPlayable, let source = item.sourcePage, let license = item.licensePage,
              item.downloadAttribution.contains(source.absoluteString),
              item.downloadAttribution.contains(license.absoluteString),
              item.downloadAttribution.contains("Artiste · CC BY 4.0") else {
            throw CheckFailure.missingLicenseAttribution
        }
    }
}
