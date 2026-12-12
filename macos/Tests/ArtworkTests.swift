import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

@main
struct ArtworkTests {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    @MainActor
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("DashDocsArtworkTest-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }

        let playlistFile = root.appendingPathComponent("Playlists.json")
        let source = root.appendingPathComponent("original.jpg")
        let corrupt = root.appendingPathComponent("invalid.jpg")
        let playlist = UUID()
        let other = UUID()
        let track = "abc123DEF-_"
        let legacy = """
        [{"id":"\(playlist)","name":"Playlist A","tracks":[{"id":"\(track)","title":"Titre d’origine","artist":"Artiste","duration":180}]},
         {"id":"\(other)","name":"Playlist B","tracks":[{"id":"\(track)","title":"Titre d’origine","artist":"Artiste","duration":180}]}]
        """
        try Data(legacy.utf8).write(to: playlistFile)
        try makeSource(at: source)
        try Data("not an image".utf8).write(to: corrupt)
        let sourceContent = try Data(contentsOf: source)

        let music = MusicLibrary(playlistFile: playlistFile)
        try require(music.playlists.count == 2 && music.playlists.allSatisfy { $0.artworkID == nil },
                    "Anciennes playlists lisibles sans référence de pochette")
        try require(music.renamePlaylist(id: playlist, to: "  Playlist modifiée "), "Renommer la playlist")
        try require(music.renameTrack(id: track, in: playlist, to: "  Titre local "), "Renommer une piste")
        try require(!music.renameTrack(id: track, in: playlist, to: " "), "Refuser un titre vide")
        try require(music.playlists[1].tracks[0].title == "Titre d’origine", "Renommage limité à la playlist")

        let playlistTarget = MusicArtworkTarget.playlist(playlist)
        let trackTarget = MusicArtworkTarget.track(playlistID: playlist, trackID: track)
        try require(await music.setArtwork(from: source, for: playlistTarget), "Importer la pochette de playlist")
        try require(await music.setArtwork(from: source, for: trackTarget), "Importer la pochette de titre")
        let playlistCover = try unwrap(music.playlists[0].artworkID)
        let trackCover = try unwrap(music.playlists[0].tracks[0].artworkID)
        try require(playlistCover != trackCover, "Pochettes indépendantes")

        let directory = root.appendingPathComponent("Pochettes", isDirectory: true)
        let playlistImage = directory.appendingPathComponent(playlistCover.uuidString + ".jpg")
        let trackImage = directory.appendingPathComponent(trackCover.uuidString + ".jpg")
        try validateThumbnail(playlistImage, maximumPixels: 128, maximumBytes: 16 * 1024)
        try validateThumbnail(trackImage, maximumPixels: 96, maximumBytes: 8 * 1024)
        try require(try Data(contentsOf: source) == sourceContent, "Fichier d’origine préservé")
        try require(await music.artworkImage(for: trackCover)?.height == 96, "Décoder la vignette locale")
        try require(await music.artworkImage(for: UUID()) == nil, "Référence manquante sans crash")
        let displayStore = MusicArtworkStore(directory: directory)
        let full = try unwrap(await displayStore.image(for: playlistCover))
        let compact = try unwrap(await displayStore.image(for: playlistCover, minimumSidePixels: 32))
        let retina = try unwrap(await displayStore.image(for: playlistCover, minimumSidePixels: 64))
        try require(compact.width >= 32 && compact.width < 48 && compact.height < full.height,
                    "Réduire l’image décodée sans perdre de détail après recadrage en carré")
        try require(retina.width >= 64 && retina.height < full.height,
                    "Garder les détails requis à l’échelle Retina")
        try require(await displayStore.image(for: playlistCover, minimumSidePixels: 31) === compact,
                    "Réutiliser le décodage de la même taille d’affichage")
        print("Pochette décodée \(full.bytesPerRow * full.height) o en entier, \(compact.bytesPerRow * compact.height) o à 32 pixels utiles, \(retina.bytesPerRow * retina.height) o à 64 pixels utiles.")
        try require(!(await music.setArtwork(from: corrupt, for: playlistTarget)), "Refuser un fichier image invalide")
        try require(music.playlists[0].artworkID == playlistCover, "Conserver l’ancienne pochette à l’échec")

        let reopened = MusicLibrary(playlistFile: playlistFile)
        try require(reopened.playlists[0].name == "Playlist modifiée"
                    && reopened.playlists[0].tracks[0].title == "Titre local"
                    && reopened.playlists[0].tracks[0].id == track
                    && reopened.playlists[0].artworkID == playlistCover
                    && reopened.playlists[0].tracks[0].artworkID == trackCover,
                    "Persister noms et pochettes sans changer l’identité du titre")
        let failedFile = root.appendingPathComponent("InvalidDestination.json")
        try Data(legacy.utf8).write(to: failedFile)
        let failedModel = MusicLibrary(playlistFile: failedFile)
        try FileManager.default.removeItem(at: failedFile)
        try FileManager.default.createDirectory(at: failedFile, withIntermediateDirectories: false)
        let before = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
        try require(!(await failedModel.setArtwork(from: source, for: playlistTarget)),
                    "Refuser une destination de bibliothèque non inscriptible")
        let after = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
        try require(before == after && failedModel.playlists[0].artworkID == nil,
                    "En cas d’échec, supprimer la dérivation non référencée et garder l’état ancien")
        try require(music.removeArtwork(for: playlistTarget), "Retirer la pochette de playlist")
        music.remove(trackID: track, from: playlist)
        for _ in 0..<50 {
            if ![playlistImage, trackImage].contains(where: { FileManager.default.fileExists(atPath: $0.path) }) { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        try require(!(FileManager.default.fileExists(atPath: playlistImage.path)
                      || FileManager.default.fileExists(atPath: trackImage.path)), "Nettoyer les pochettes orphelines")
        await displayStore.remove([playlistCover])
        let removedFull = await displayStore.image(for: playlistCover)
        let removedCompact = await displayStore.image(for: playlistCover, minimumSidePixels: 32)
        try require(removedFull == nil && removedCompact == nil,
                    "Invalider toutes les tailles lors du retrait d’une pochette")
        print("Pochettes et playlists vérifiées (migration, tailles, confidentialité, annulation d’écriture et relecture).")
    }

    private static func makeSource(at url: URL) throws {
        let width = 512, height = 320
        let color = try unwrap(CGColorSpace(name: CGColorSpace.sRGB))
        var state: UInt32 = 721
        var data = Data(count: width * height * 4)
        data.withUnsafeMutableBytes { raw in
            for index in 0..<raw.count {
                state = 1_664_525 &* state &+ 1_013_904_223
                raw[index] = UInt8(truncatingIfNeeded: state >> 24)
            }
        }
        let provider = try unwrap(CGDataProvider(data: data as CFData))
        let image = try unwrap(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                       bytesPerRow: width * 4, space: color,
                                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let writer = try unwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(writer, image, [
            kCGImagePropertyOrientation: 6,
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 48.5, kCGImagePropertyGPSLatitudeRef: "N"],
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2026:11:27 12:00:00"]
        ] as CFDictionary)
        try require(CGImageDestinationFinalize(writer), "Créer le JPEG synthétique")
        let source = try unwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        let properties = try unwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any]
        try require(properties[kCGImagePropertyGPSDictionary] != nil
                    && exif?[kCGImagePropertyExifDateTimeOriginal] != nil, "Le JPEG de test contient EXIF et GPS")
    }

    private static func validateThumbnail(_ url: URL, maximumPixels: Int, maximumBytes: Int) throws {
        let bytes = try unwrap(url.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        try require(bytes > 0 && bytes <= maximumBytes, "Respecter le budget JPEG")
        let source = try unwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        try require(CGImageSourceGetType(source) as String? == UTType.jpeg.identifier, "Encoder du JPEG")
        let properties = try unwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        let width = try unwrap(properties[kCGImagePropertyPixelWidth] as? Int)
        let height = try unwrap(properties[kCGImagePropertyPixelHeight] as? Int)
        try require(width < height && height == maximumPixels, "Appliquer l’orientation et le cadrage limité")
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any]
        try require(properties[kCGImagePropertyGPSDictionary] == nil
                    && exif?[kCGImagePropertyExifDateTimeOriginal] == nil, "Éliminer les métadonnées EXIF et GPS d’origine")
    }

    private static func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw Failure(description: message) }
    }

    private static func unwrap<T>(_ value: T?) throws -> T {
        guard let value else { throw Failure(description: "Valeur obligatoire absente") }
        return value
    }
}
