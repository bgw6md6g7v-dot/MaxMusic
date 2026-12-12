import Foundation

@main
struct MusicWidgetTests {
    static func main() throws {
        let domain = "fr.rafael.MaxMusic.widget.tests." + UUID().uuidString
        defer { UserDefaults.standard.removePersistentDomain(forName: domain) }
        let store = MusicWidgetSnapshotStore(domain: domain)
        let playing = MusicWidgetSnapshot(phase: .playing, title: " Synthetic\n music ", canAdvance: true)
        try store.write(playing)
        let reopened = store.read()
        assert(reopened == playing && reopened?.title == "Synthetic music")
        assert(MusicWidgetAction.parse(URL(string: "maxmusic://music/open")!) == .open)
        assert(MusicWidgetAction.parse(URL(string: "dashdocs://music/open")!) == nil)
        assert(MusicWidgetAction.parse(URL(string: "maxmusic://music/open?title=bad")!) == nil)
        assert(MusicWidgetAction.pause.applies(to: playing) && MusicWidgetAction.next.applies(to: playing))
        assert(!MusicWidgetAction.resume.applies(to: playing))
        let idle = MusicWidgetSnapshot(phase: .idle)
        try store.write(idle)
        assert(store.read() == idle && !MusicWidgetAction.next.applies(to: idle))
        print("Widget MaxMusic : stockage, validation des URL et commandes bornées vérifiés.")
    }
}
