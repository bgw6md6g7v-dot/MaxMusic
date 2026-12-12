import AppKit
import AudioToolbox
import UniformTypeIdentifiers

@MainActor
func exportMusicSharingFile(_ source: URL, title: String) {
    Task {
        let suffix = await Task.detached(priority: .userInitiated) { sharingAudioSuffix(source) }.value
        guard let suffix else {
            showMusicSharingExportError("Le format de cette copie audio n’a pas pu être identifié.")
            return
        }

        let panel = NSSavePanel()
        panel.title = "Enregistrer le fichier audio"
        panel.isExtensionHidden = false
        if let contentType = UTType(filenameExtension: suffix) {
            panel.allowedContentTypes = [contentType]
        }
        let separators = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/:"))
        let cleanName = title.components(separatedBy: separators).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let base = cleanName.isEmpty || cleanName.hasPrefix(".") ? "Titre" : String(cleanName.prefix(80))
        panel.nameFieldStringValue = base + "." + suffix
        guard await panel.begin() == .OK, let destination = panel.url else { return }

        do {
            try await Task.detached(priority: .userInitiated) {
                let manager = FileManager.default
                let staging = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                              appropriateFor: destination, create: true)
                defer { try? manager.removeItem(at: staging) }
                let temporaryCopy = staging.appendingPathComponent("audio")
                try manager.copyItem(at: source, to: temporaryCopy)
                try manager.moveItem(at: temporaryCopy, to: destination)
            }.value
        } catch {
            showMusicSharingExportError("La copie n’a pas abouti. Vérifiez le dossier de destination ou choisissez un autre nom.")
        }
    }
}

private func sharingAudioSuffix(_ source: URL) -> String? {
    var file: AudioFileID?
    guard AudioFileOpenURL(source as CFURL, .readPermission, 0, &file) == noErr, let file else { return nil }
    defer { AudioFileClose(file) }

    var format: AudioFileTypeID = 0
    var size = UInt32(MemoryLayout.size(ofValue: format))
    guard AudioFileGetProperty(file, kAudioFilePropertyFileFormat, &size, &format) == noErr else { return nil }
    switch format {
    case kAudioFileM4AType, kAudioFileMPEG4Type: return "m4a"
    case kAudioFileMP3Type: return "mp3"
    case kAudioFileWAVEType: return "wav"
    case kAudioFileAIFFType: return "aiff"
    case kAudioFileAIFCType: return "aifc"
    case kAudioFileCAFType: return "caf"
    case kAudioFileFLACType: return "flac"
    case kAudioFileAAC_ADTSType: return "aac"
    default: return nil
    }
}

@MainActor
private func showMusicSharingExportError(_ message: String) {
    let alert = NSAlert()
    alert.messageText = "Enregistrement du fichier audio"
    alert.informativeText = message
    alert.alertStyle = .warning
    alert.addButton(withTitle: "OK")
    if let window = NSApp.keyWindow {
        alert.beginSheetModal(for: window)
    } else {
        alert.runModal()
    }
}
