import Foundation

@main
struct YouTubeSearchTests {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    private static let playlistID = "PLDashDocsSyntheticSearch01"
    private static let otherPlaylistID = "PLDashDocsSyntheticSearch02"
    private static let firstTrackID = "track000001"
    private static let secondTrackID = "track000002"

    @MainActor
    static func main() throws {
        try checkLinks()
        try checkSummaries()
        try checkPublicPage()
        try checkScriptChunks()
        let preview = try checkPreview()
        try checkPreviewCache(preview)
        try checkBound()
        try checkExtractorCutoff()
        try checkImport(preview)
        print("Recherche YouTube : liens, résultats de playlists, aperçu ordonné, limites et import sans doublon vérifiés.")
    }

    private static func checkLinks() throws {
        let direct = "https://www.youtube.com/playlist?list=\(playlistID)"
        let music = "https://music.youtube.com/playlist?list=\(playlistID)"
        let watch = "https://www.youtube.com/watch?v=\(firstTrackID)&list=\(playlistID)"
        try check([direct, music, watch].allSatisfy {
            MusicYouTubeSearch.playlistID(from: $0) == playlistID
        }, "Reconnaître les liens de playlist YouTube et YouTube Music")

        let rejected = [
            "https://www.youtube.com.example.org/playlist?list=\(playlistID)",
            "https://user@www.youtube.com/playlist?list=\(playlistID)",
            "https://www.youtube.com:8443/playlist?list=\(playlistID)",
            "https://www.youtube.com/playlist?list=\(playlistID)&list=\(otherPlaylistID)",
            "https://www.youtube.com/playlist?list=PL%2Fsynthetic",
            "https://www.youtube.com/watch?v=\(firstTrackID)"
        ]
        try check(rejected.allSatisfy { MusicYouTubeSearch.playlistID(from: $0) == nil },
                  "Écarter les hôtes imités, identifiants ambigus et simples liens vidéo")

        let query = "Électro + cordes & list=faux"
        guard let url = URLComponents(string: MusicYouTubeSearch.searchURL(for: query)) else {
            throw Failure(description: "Construire une URL de recherche")
        }
        let items = url.queryItems ?? []
        try check(url.scheme == "https" && url.host == "www.youtube.com" && url.path == "/results"
            && items.first(where: { $0.name == "search_query" })?.value == query
            && items.first(where: { $0.name == "sp" })?.value?.removingPercentEncoding == "EgIQAw=="
            && items.count == 2 && !(url.percentEncodedQuery ?? "").contains("+"),
                  "Encoder l’Unicode, le signe plus et les séparateurs dans un seul terme de recherche")
    }

    private static func checkSummaries() throws {
        let first = summary(id: playlistID, title: "Baroque", author: "Chaîne", count: nil)
        let second = summary(id: otherPlaylistID, title: "Jazz", author: "Artiste", count: 52)
        let video = ["id": firstTrackID, "title": "Titre vidéo", "ie_key": "Youtube"]
        let channel = ["id": "UCNoPlaylistSynthetic01", "title": "Nom de chaîne", "ie_key": "YoutubeTab",
                       "url": "https://www.youtube.com/channel/UCNoPlaylistSynthetic01"]
        let foreign = ["id": "PLForeignSynthetic", "title": "URL externe", "ie_key": "YoutubeTab",
                       "url": "https://example.org/playlist?list=PLForeignSynthetic"]
        let malformed = Data("ligne invalide\n".utf8)
        let data = try malformed + lines([first, video, channel, second, first, foreign])
        let results = MusicYouTubeSearch.summaries(from: data)
        try check(results.map(\.id) == [playlistID, otherPlaylistID], "Garder uniquement les playlists distinctes dans l’ordre")
        try check(results[0].title == "Baroque" && results[0].author == "Chaîne"
            && results[0].trackCount == nil && results[1].trackCount == 52,
                  "Utiliser le nombre propre à la playlist et ignorer la taille de la recherche")
    }

    private static func checkPublicPage() throws {
        let valid: [String: Any] = ["videoId": firstTrackID, "title": ["runs": [["text": "Étude { \"bleue\" }"]]],
                                    "ownerText": ["simpleText": "Artiste"], "lengthText": ["simpleText": "1:03"]]
        var upcoming = valid
        upcoming["videoId"] = secondTrackID
        upcoming["thumbnailOverlays"] = [["thumbnailOverlayTimeStatusRenderer": ["style": "UPCOMING"]]]
        let playlist: [String: Any] = [
            "contentId": playlistID, "contentType": "LOCKUP_CONTENT_TYPE_PLAYLIST",
            "metadata": ["lockupMetadataViewModel": ["title": ["content": "Baroque"]]]
        ]
        let rows = [["videoRenderer": valid], ["videoRenderer": upcoming], ["videoRenderer": valid],
                    ["lockupViewModel": playlist]]
        let tracks = try MusicYouTubePage.searchResults(searchPage(rows), kind: .video)
        try check(tracks.count == 1 && tracks[0].id == firstTrackID && tracks[0].title == "Étude { \"bleue\" }"
            && tracks[0].duration == 63 && tracks[0].creator == "Artiste",
                  "Lire les métadonnées publiques, ignorer doublons et prochains directs")
        let playlists = try MusicYouTubePage.searchResults(searchPage(rows), kind: .playlist)
        try check(playlists.map(\.id) == [playlistID] && playlists.first?.title == "Baroque",
                  "Interpréter une playlist de la page publique")
        let incomplete = try searchPage(rows, hasContinuation: true)
        try check((try? MusicYouTubePage.searchResults(incomplete, kind: .video)) == nil,
                  "Basculer vers yt-dlp lorsque la page ne contient pas tous les résultats")
        let many = (0..<25).map { index in
            var video = valid
            video["videoId"] = String(format: "track%06d", index)
            return ["videoRenderer": video]
        }
        let complete = try MusicYouTubePage.searchPageResults(searchPage(many, hasContinuation: true), kind: .video)
        try check(complete.items.map(\.id) == (0..<20).map { String(format: "track%06d", $0) } && !complete.hasMore,
                  "Limiter les résultats en conservant l’ordre sans demander de pagination superflue")
        let withInvalidTail = try searchPage(many + [["videoRenderer": ["videoId": "invalide"]]])
        try check((try? MusicYouTubePage.searchPageResults(withInvalidTail, kind: .video)) == nil,
                  "Conserver le repli si une ligne est malformée après la limite des résultats")
        let detail: [String: Any] = ["videoId": firstTrackID, "title": "Nom public", "isPrivate": false,
                                     "author": "Artiste", "lengthSeconds": "63"]
        let video = try html(marker: "ytInitialPlayerResponse",
                             json: ["playabilityStatus": ["status": "OK"], "videoDetails": detail])
        let track = try MusicYouTubePage.videoResult(video, id: firstTrackID)
        try check(track.id == firstTrackID && track.title == "Nom public" && track.duration == 63,
                  "Lire le titre du lien sans résoudre son flux")
        try check((try? MusicYouTubePage.videoResult(video, id: secondTrackID)) == nil,
                  "Écarter une page qui ne correspond pas au lien demandé")
        let restricted = try html(marker: "ytInitialPlayerResponse",
                                  json: ["playabilityStatus": ["status": "LOGIN_REQUIRED"], "videoDetails": detail])
        try check((try? MusicYouTubePage.videoResult(restricted, id: firstTrackID)) == nil,
                  "Écarter une vidéo dont la lecture requiert une connexion")
    }

    private static func searchPage(_ rows: [[String: [String: Any]]], hasContinuation: Bool = false) throws -> Data {
        var contents: [[String: Any]] = [["itemSectionRenderer": ["contents": rows]]]
        if hasContinuation { contents.append(["continuationItemRenderer": ["placeholder": true]]) }
        return try html(marker: "ytInitialData", json: ["contents": ["twoColumnSearchResultsRenderer":
            ["primaryContents": ["sectionListRenderer": ["contents": contents]]]]])
    }

    private static func checkScriptChunks() throws {
        let json = Data(#"{"value":"guillemet \" et accolade {","object":{"number":1}}"#.utf8)
        let html = Data("préfixe window[\"ytInitialData\"] = \t".utf8) + json
            + Data(";var ytInitialData = {}; </script> fin".utf8)
        for size in [1, 2, 5, 16, 43, 8192] {
            var reader = MusicYouTubePage.ScriptReader(marker: "ytInitialData")
            for start in stride(from: 0, to: html.count, by: size) {
                try reader.append(html[start..<min(start + size, html.count)])
            }
            try check(try reader.payload() == json, "Repérer la première affectation et la fermeture sur plusieurs blocs")
        }

        var incomplete = MusicYouTubePage.ScriptReader(marker: "ytInitialData")
        try incomplete.append(Data("var ytInitialData = {}".utf8))
        try check((try? incomplete.payload()) == nil, "Refuser un script sans balise de fermeture")
        var bounded = MusicYouTubePage.ScriptReader(marker: "ytInitialData")
        try bounded.append(html)
        let maximumBytes = 3 * 1_024 * 1_024
        try bounded.append(Data(count: maximumBytes - html.count))
        try check(try bounded.payload() == json, "Accepter une page à la borne exacte")
        try check((try? bounded.append(Data([0]))) == nil, "Borner aussi les octets reçus après le script")
    }

    private static func html(marker: String, json: [String: Any]) throws -> Data {
        let data = try JSONSerialization.data(withJSONObject: json)
        return Data("<script>var \(marker) = ".utf8) + data + Data(";otherJavaScript();</script>".utf8)
    }

    private static func checkPreview() throws -> MusicYouTubePlaylistPreview {
        let first = track(id: secondTrackID, title: "Ouverture", listTitle: "Playlist réelle")
        let second = track(id: firstTrackID, title: "Final", listTitle: "Playlist réelle")
        var live = track(id: "track000003", title: "Direct")
        live["live_status"] = "is_live"
        var hidden = track(id: "track000004", title: "Contenu privé")
        hidden["availability"] = "private"
        let invalid = track(id: "invalid!", title: "Identifiant incorrect")
        let data = try lines([first, live, second, first, hidden, invalid])
        guard let preview = MusicYouTubeSearch.preview(from: data, id: playlistID, fallbackTitle: "Titre provisoire") else {
            throw Failure(description: "Lire les titres d’une playlist publique")
        }
        try check(preview.id == playlistID && preview.title == "Playlist réelle"
            && preview.tracks.map(\.id) == [secondTrackID, firstTrackID]
            && preview.tracks.first?.duration == 67.5 && !preview.isTruncated,
                  "Préserver l’ordre et la durée, exclure doublon, direct et contenu privé")

        let fallbackData = try lines([track(id: firstTrackID, title: "Titre")])
        let fallback = MusicYouTubeSearch.preview(from: fallbackData, id: otherPlaylistID, fallbackTitle: "Nom recherché")
        try check(fallback?.title == "Nom recherché", "Garder le nom affiché au départ si YouTube omet le titre de la liste")
        let invalidData = try lines([live, hidden, invalid])
        try check(MusicYouTubeSearch.preview(from: invalidData, id: playlistID, fallbackTitle: "Vide") == nil,
                  "Signaler un aperçu sans titre exploitable")
        return preview
    }

    private static func checkPreviewCache(_ preview: MusicYouTubePlaylistPreview) throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DashDocsYouTubeCache-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("LastYouTubePlaylist.json")
        let cache = MusicYouTubePlaylistCache(file: file)
        cache.save(preview)
        try check(cache.load(preview.id)?.tracks == preview.tracks && cache.load(otherPlaylistID) == nil,
                  "Restaurer une seule playlist récente dans son ordre d’origine")
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -301)], ofItemAtPath: file.path)
        try check(cache.load(preview.id) == nil, "Recharger une playlist dès que son cache expire")
    }

    private static func checkBound() throws {
        let limit = MusicYouTubeSearch.trackLimit
        try check(limit == MusicPlaylistTransfer.maximumTracks, "Aligner la limite sur celle de l’import DashDocs")
        let items = (0...limit).map { index -> [String: Any] in
            var item = track(id: String(format: "track%06d", index), title: "Piste \(index)")
            item["playlist_count"] = limit + 1
            return item
        }
        let data = try lines(items)
        let limited = MusicYouTubeSearch.preview(from: data, id: playlistID, fallbackTitle: "Longue playlist")
        try check(limited?.tracks.count == limit && limited?.tracks.last?.id == String(format: "track%06d", limit - 1)
            && limited?.isTruncated == true, "Arrêter à la limite annoncée sans réordonner les titres")

        let exactItems = items.prefix(limit).map { item in
            var value = item
            value.removeValue(forKey: "playlist_count")
            return value
        }
        let trailingNewlines = try lines(exactItems) + Data("\n\n".utf8)
        let exact = MusicYouTubeSearch.preview(from: trailingNewlines, id: playlistID, fallbackTitle: "Intitulé")
        try check(exact?.tracks.count == limit && exact?.isTruncated == false,
                  "Ignorer les lignes vides après le dernier titre valide")
    }

    private static func checkExtractorCutoff() throws {
        let invalid = Data(String(repeating: "malformed\n\n", count: MusicYouTubeSearch.resultLimit).utf8)
        let video = try lines([track(id: firstTrackID, title: "Après la limite")])
        let list = try lines([summary(id: playlistID, title: "Après la limite", author: "Artiste", count: 10)])
        try check(MusicYouTubeSearch.tracks(from: invalid + video).isEmpty
            && MusicYouTubeSearch.summaries(from: invalid + list).isEmpty,
            "Limiter le nombre de lignes réellement parcourues, même avec des lignes invalides ou vides")
    }

    @MainActor
    private static func checkImport(_ preview: MusicYouTubePlaylistPreview) throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DashDocsYouTubeSearch-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("Playlists.json")
        let music = MusicLibrary(playlistFile: file)
        let personalID = music.createPlaylist(named: preview.title)
        guard let importedID = music.importYouTubePlaylist(preview), personalID != importedID else {
            throw Failure(description: "Importer dans une playlist locale distincte")
        }
        let reopened = MusicLibrary(playlistFile: file)
        let before = try Data(contentsOf: file)
        let repeated = reopened.importYouTubePlaylist(preview)
        let after = try Data(contentsOf: file)
        try check(repeated == importedID && reopened.playlists.count == 2 && before == after,
                  "Retrouver l’import après relance sans modifier ni dupliquer la bibliothèque")
        let imported = reopened.playlists.first { $0.id == importedID }
        try check(imported?.tracks.map(\.id) == preview.tracks.map(\.id),
                  "Conserver l’ordre des titres pendant l’import")
    }

    private static func summary(id: String, title: String, author: String, count: Int?) -> [String: Any] {
        var item: [String: Any] = [
            "id": id, "title": title, "channel": author, "n_entries": 20,
            "_type": "url", "ie_key": "YoutubeTab", "url": "https://www.youtube.com/playlist?list=" + id
        ]
        if let count { item["playlist_count"] = count }
        return item
    }

    private static func track(id: String, title: String, listTitle: String? = nil) -> [String: Any] {
        var item: [String: Any] = [
            "id": id, "title": title, "ie_key": "Youtube", "uploader": "Artiste", "duration": 67.5
        ]
        if let listTitle { item["playlist_title"] = listTitle }
        return item
    }

    private static func lines(_ entries: [[String: Any]]) throws -> Data {
        var data = Data()
        for entry in entries {
            data.append(try JSONSerialization.data(withJSONObject: entry))
            data.append(10)
        }
        return data
    }

    private static func check(_ condition: Bool, _ message: String) throws {
        guard condition else { throw Failure(description: message) }
    }
}
