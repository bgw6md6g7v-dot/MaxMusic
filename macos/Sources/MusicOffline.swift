import Combine
import Darwin
import Foundation

struct MusicOfflineProgress: Equatable {
    enum Phase: Equatable {
        case queued
        case downloading
        case completed
        case cancelled
        case failed
    }

    let playlistID: UUID
    let completed: Int
    let total: Int
    let phase: Phase
    let failures: Int
    let message: String?

    var isBusy: Bool { phase == .queued || phase == .downloading }
}

struct MusicSavedAudioEdit: Sendable {
    let duration: Double
    let cuts: [MusicAudioCut]
}

@MainActor
final class MusicOfflineDownloads: ObservableObject {
    typealias Transfer = (
        MusicTrack, URL, Int, @escaping @MainActor (Bool) -> Void
    ) throws -> () -> Void

    @Published private(set) var progress: MusicOfflineProgress?

    private struct Batch {
        let playlistID: UUID
        let tracks: [MusicTrack]
        var next = 0
        var completed = 0
        var failures = 0
        var usage: MusicOfflineStore.Usage?
    }

    private struct Flight {
        let id: UUID
        let trackID: String
        let staging: URL
        let byteLimit: Int
        let deadline: DispatchWorkItem
        var stop: (() -> Void)?
        var timedOut = false
        var suspended = false
    }

    private let cache: MusicOfflineStore
    private var batch: Batch?
    private var flight: Flight?
    private var editingTrackID: String?
    private var isImportingAudio = false

    init(directory: URL, byteQuota: Int = 512 * 1024 * 1024, trackQuota: Int = 1024) {
        cache = MusicOfflineStore(directory: directory, byteQuota: byteQuota, trackQuota: trackQuota)
    }

    var isTransferring: Bool { flight != nil }
    var isEditing: Bool { editingTrackID != nil }

    func enqueue(_ playlist: MusicPlaylist) {
        guard batch == nil, flight == nil, !playlist.tracks.isEmpty else { return }
        let pending = Batch(playlistID: playlist.id, tracks: playlist.tracks)
        batch = pending
        publish(pending, phase: .queued)
    }

    func cancel() {
        guard let pending = batch else { return }
        batch = nil
        publish(pending, phase: .cancelled)
        stopTransfer()
    }

    func suspendTransfer() {
        guard batch != nil, flight?.suspended == false else { return }
        flight?.suspended = true
        stopTransfer()
    }

    func file(for trackID: String) -> URL? {
        cache.file(for: trackID)
    }

    func playbackFile(for trackID: String) -> URL? {
        guard let original = cache.file(for: trackID) else { return nil }
        return cache.edit(for: trackID, original: original)?.file ?? original
    }

    func importAudio(from source: URL) async throws -> MusicTrack {
        guard flight == nil, !isImportingAudio else { throw MusicOfflineStore.Failure.busy }
        isImportingAudio = true
        defer { isImportingAudio = false }
        let store = cache
        return try await Task.detached(priority: .userInitiated) {
            try store.importAudio(from: source)
        }.value
    }

    func removeUnfiledImports(_ tracks: [MusicTrack]) {
        for track in tracks where track.isLocal { _ = try? cache.remove(trackID: track.id) }
    }

    func audioEdit(for trackID: String) async throws -> MusicSavedAudioEdit {
        guard let original = cache.file(for: trackID) else { throw MusicOfflineStore.Failure.missingOriginal }
        let cuts = cache.edit(for: trackID, original: original)?.cuts ?? []
        let duration = try await Task.detached(priority: .userInitiated) {
            try MusicAudioEditor.duration(of: original)
        }.value
        return MusicSavedAudioEdit(duration: duration, cuts: cuts)
    }

    func saveAudioEdit(_ cuts: [MusicAudioCut], for trackID: String) async throws {
        guard editingTrackID == nil else { throw MusicOfflineStore.Failure.editing }
        guard let original = cache.file(for: trackID),
              let version = MusicOfflineStore.fileVersion(original) else {
            throw MusicOfflineStore.Failure.missingOriginal
        }

        let staging = try cache.stageEdit()
        editingTrackID = trackID
        defer {
            MusicOfflineStore.discard(staging)
            editingTrackID = nil
        }

        let output = staging.appendingPathComponent("audio.m4a")
        let render = Task.detached(priority: .userInitiated) {
            try MusicAudioEditor.render(source: original, destination: output, removing: cuts)
        }
        try await withTaskCancellationHandler {
            try await render.value
        } onCancel: {
            render.cancel()
        }
        try Task.checkCancellation()
        guard MusicOfflineStore.fileVersion(original) == version else {
            throw MusicOfflineStore.Failure.missingOriginal
        }
        try cache.commitEdit(output, trackID: trackID, version: version, cuts: cuts)
    }

    func restoreOriginalAudio(for trackID: String) throws {
        guard editingTrackID != trackID else { throw MusicOfflineStore.Failure.editing }
        try cache.removeEdit(trackID: trackID)
    }

    func downloadedCount(in tracks: [MusicTrack]) -> Int {
        cache.downloadedCount(in: tracks)
    }

    func removeDownloadedTracks(_ tracks: [MusicTrack]) throws {
        guard batch == nil, flight == nil else { throw MusicOfflineStore.Failure.busy }
        if let editingTrackID, tracks.contains(where: { $0.id == editingTrackID }) {
            throw MusicOfflineStore.Failure.editing
        }
        defer { progress = nil }
        for track in tracks where !track.isLocal {
            try cache.remove(trackID: track.id)
        }
    }

    func resumeIfPossible(transfer: Transfer, onAvailable: @escaping @MainActor () -> Void) {
        guard flight == nil, !isImportingAudio, var pending = batch else { return }
        while pending.next < pending.tracks.count {
            let track = pending.tracks[pending.next]
            pending.next += 1
            if cache.file(for: track.id) != nil {
                pending.completed += 1
                continue
            }
            guard !track.isLocal, MusicOfflineStore.isTrackID(track.id) else {
                pending.failures += 1
                continue
            }

            do {
                if try cache.remove(trackID: track.id) { pending.usage = nil }
                let usage = try pending.usage ?? cache.usage()
                pending.usage = usage
                let limit = try cache.transferLimit(usage: usage)
                let staging = try cache.stage()
                batch = pending
                begin(track, stagedAt: staging, limit: limit, transfer: transfer, onAvailable: onAvailable)
            } catch {
                finish(pending, phase: .failed, message: error.localizedDescription)
            }
            return
        }

        let failed = pending.failures > 0
        finish(pending, phase: failed ? .failed : .completed,
               message: failed ? String(localized: "Some tracks could not be downloaded.") : nil)
    }

    private func begin(_ track: MusicTrack, stagedAt staging: URL, limit: Int,
                       transfer: Transfer, onAvailable: @escaping @MainActor () -> Void) {
        let id = UUID()
        let deadline = DispatchWorkItem { [weak self] in
            guard let self, self.flight?.id == id else { return }
            self.flight?.timedOut = true
            self.stopTransfer()
        }
        flight = Flight(id: id, trackID: track.id, staging: staging, byteLimit: limit, deadline: deadline)
        do {
            let stop = try transfer(track, cache.target(in: staging), limit) { [weak self] succeeded in
                Task { @MainActor in
                    guard let self else {
                        MusicOfflineStore.discard(staging)
                        return
                    }
                    self.transferFinished(id: id, succeeded: succeeded)
                    onAvailable()
                }
            }
            flight?.stop = stop
            DispatchQueue.main.asyncAfter(deadline: .now() + 150, execute: deadline)
            if let pending = batch { publish(pending, phase: .downloading) }
        } catch {
            deadline.cancel()
            flight = nil
            MusicOfflineStore.discard(staging)
            if var pending = batch {
                pending.failures += 1
                finish(pending, phase: .failed, message: error.localizedDescription)
            }
        }
    }

    private func stopTransfer() {
        flight?.deadline.cancel()
        let stop = flight?.stop
        flight?.stop = nil
        stop?()
    }

    private func transferFinished(id: UUID, succeeded: Bool) {
        guard let current = flight, current.id == id else { return }
        current.deadline.cancel()
        flight = nil
        defer { MusicOfflineStore.discard(current.staging) }
        guard var pending = batch else { return }
        if current.suspended {
            pending.next -= 1
        } else if succeeded && !current.timedOut {
            do {
                let size = try cache.commit(staging: current.staging, trackID: current.trackID,
                                            byteLimit: current.byteLimit)
                pending.completed += 1
                if size > 0 {
                    pending.usage?.bytes += size
                    pending.usage?.tracks += 1
                }
            } catch {
                pending.failures += 1
            }
        } else {
            pending.failures += 1
        }
        batch = pending
        publish(pending, phase: .queued)
    }

    private func finish(_ pending: Batch, phase: MusicOfflineProgress.Phase, message: String? = nil) {
        batch = nil
        publish(pending, phase: phase, message: message)
    }

    private func publish(_ pending: Batch, phase: MusicOfflineProgress.Phase, message: String? = nil) {
        progress = MusicOfflineProgress(playlistID: pending.playlistID, completed: pending.completed,
            total: pending.tracks.count, phase: phase, failures: pending.failures, message: message)
    }
}

struct MusicOfflineStore: Sendable {
    static let maxTrackBytes = 64 * 1024 * 1024
    let directory: URL
    let byteQuota: Int
    let trackQuota: Int

    struct Usage {
        var bytes = 0
        var tracks = 0
    }

    enum Failure: LocalizedError {
        case busy, unsafeDirectory, invalidAudio, quota, missingOriginal, editing

        var errorDescription: String? {
            switch self {
            case .busy: String(localized: "Cancel the download before removing tracks.")
            case .unsafeDirectory: String(localized: "The offline audio folder contains an unexpected item.")
            case .invalidAudio: String(localized: "The downloaded audio file is incomplete or unreadable.")
            case .quota: String(localized: "Offline storage is full. Remove tracks before resuming.")
            case .missingOriginal: String(localized: "The original file is no longer available offline.")
            case .editing: String(localized: "An audio edit is already in progress.")
            }
        }
    }

    private struct Entry {
        let file: URL
        let actualBytes: Int
    }

    private struct EditMetadata: Codable {
        let version: String
        let bytes: Int
        let cuts: [MusicAudioCut]
    }

    // The edit recipe travels with its rendered file. One rename publishes both.
    private static let editAttribute = "fr.rafael.Dashdocs.audioEdit"
    private static let maxEditMetadataBytes = 8192
    private var editsDirectory: URL { directory.appendingPathComponent(".montages", isDirectory: true) }

    var exists: Bool { Self.isDirectory(directory) }

    static func isTrackID(_ id: String) -> Bool {
        MusicTrack.canonicalURL(for: id) != nil || MusicTrack.isLocalID(id)
    }

    func file(for trackID: String) -> URL? {
        guard exists else { return nil }
        return verifiedFile(for: trackID)
    }

    func downloadedCount(in tracks: [MusicTrack]) -> Int {
        guard exists else { return 0 }
        return tracks.reduce(into: 0) { count, track in
            if verifiedFile(for: track.id) != nil { count += 1 }
        }
    }

    private func verifiedFile(for trackID: String) -> URL? {
        guard Self.isTrackID(trackID),
              let stored = entry(in: trackDirectory(for: trackID), verifyAudio: true,
                                 acceptsLocalFormats: MusicTrack.isLocalID(trackID)) else { return nil }
        return stored.file
    }

    func edit(for trackID: String, original: URL) -> (file: URL, cuts: [MusicAudioCut])? {
        let output = editURL(for: trackID)
        guard Self.isDirectory(editsDirectory), let bytes = Self.regularFileBytes(output),
              let version = Self.fileVersion(original) else { return nil }
        let descriptor = open(output.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        let count = fgetxattr(descriptor, Self.editAttribute, nil, 0, 0, 0)
        guard (1...Self.maxEditMetadataBytes).contains(count) else { return nil }
        var data = Data(count: count)
        let read = data.withUnsafeMutableBytes {
            fgetxattr(descriptor, Self.editAttribute, $0.baseAddress, count, 0, 0)
        }
        guard read == count, let metadata = try? JSONDecoder().decode(EditMetadata.self, from: data),
              metadata.version == version, metadata.bytes == bytes, !metadata.cuts.isEmpty else { return nil }
        return (output, metadata.cuts)
    }

    /// Audio edit recipes identify their original by inode. An APFS clone gets a new inode.
    /// Rebind verified source recipes to their copied originals before publishing the directory.
    static func rebindCopiedEdits(from sourceDirectory: URL, to copiedDirectory: URL) throws {
        let source = Self(directory: sourceDirectory, byteQuota: .max, trackQuota: .max)
        let copy = Self(directory: copiedDirectory, byteQuota: .max, trackQuota: .max)
        guard isDirectory(source.editsDirectory) else { return }
        let files = try FileManager.default.contentsOfDirectory(at: source.editsDirectory, includingPropertiesForKeys: nil)
        for file in files where file.pathExtension == "m4a" {
            let trackID = file.deletingPathExtension().lastPathComponent
            guard let sourceOriginal = source.file(for: trackID),
                  let edit = source.edit(for: trackID, original: sourceOriginal),
                  let copiedOriginal = copy.file(for: trackID),
                  let copiedVersion = fileVersion(copiedOriginal) else { continue }
            try copy.commitEdit(copy.editURL(for: trackID), trackID: trackID, version: copiedVersion, cuts: edit.cuts)
        }
    }

    func stageEdit() throws -> URL {
        do {
            try FileManager.default.createDirectory(at: editsDirectory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            guard Self.isDirectory(editsDirectory) else { throw error }
        }
        guard Self.isDirectory(editsDirectory) else { throw Failure.unsafeDirectory }
        discardAbandonedEdits()
        let staging = editsDirectory.appendingPathComponent(".edit-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return staging
    }

    private func discardAbandonedEdits() {
        guard let entries = FileManager.default.enumerator(at: editsDirectory, includingPropertiesForKeys: nil,
                options: [.skipsSubdirectoryDescendants]) else { return }
        let cutoff = Date().addingTimeInterval(-86400)
        for case let folder as URL in entries where folder.lastPathComponent.hasPrefix(".edit-") {
            guard UUID(uuidString: String(folder.lastPathComponent.dropFirst(6))) != nil,
                  Self.isDirectory(folder),
                  let modified = try? folder.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  modified < cutoff,
                  let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            else { continue }
            let recognized = files.allSatisfy { file in
                guard Self.regularFileBytes(file) != nil else { return false }
                let name = file.lastPathComponent
                return name == "audio.m4a" ||
                    (name.hasPrefix("decode-") && file.pathExtension == "flac" &&
                     UUID(uuidString: String(file.deletingPathExtension().lastPathComponent.dropFirst(7))) != nil)
            }
            if recognized { Self.discard(folder) }
        }
    }

    func commitEdit(_ file: URL, trackID: String, version: String, cuts: [MusicAudioCut]) throws {
        guard let bytes = Self.regularFileBytes(file), Self.hasAudioHeader(file) else { throw Failure.invalidAudio }
        let metadata = try JSONEncoder().encode(EditMetadata(version: version, bytes: bytes, cuts: cuts))
        guard metadata.count <= Self.maxEditMetadataBytes else { throw Failure.invalidAudio }
        let written = metadata.withUnsafeBytes {
            setxattr(file.path, Self.editAttribute, $0.baseAddress, metadata.count, 0, XATTR_NOFOLLOW)
        }
        if written != 0 { throw Self.fileError() }
        let target = editURL(for: trackID)
        if rename(file.path, target.path) != 0 { throw Self.fileError() }
    }

    func removeEdit(trackID: String) throws {
        guard Self.isTrackID(trackID), Self.isDirectory(editsDirectory) else { return }
        let file = editURL(for: trackID)
        guard Self.regularFileBytes(file) != nil else { return }
        try FileManager.default.removeItem(at: file)
    }

    static func fileVersion(_ file: URL) -> String? {
        var info = stat()
        guard lstat(file.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        let modified = info.st_mtimespec
        return "\(info.st_ino):\(info.st_size):\(modified.tv_sec):\(modified.tv_nsec)"
    }

    private func editURL(for trackID: String) -> URL {
        editsDirectory.appendingPathComponent(trackID + ".m4a")
    }

    private static func fileError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    func usage() throws -> Usage {
        if !exists {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
        guard exists, let items = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil,
            options: [.skipsSubdirectoryDescendants]) else {
            throw Failure.unsafeDirectory
        }
        var usage = Usage()
        for case let folder as URL in items {
            let name = folder.lastPathComponent
            if name.hasPrefix(".stage-") {
                Self.discardAbandonedStaging(folder)
                continue
            }
            guard Self.isTrackID(name) else { continue }
            guard let stored = entry(in: folder) else { continue }
            usage.bytes += min(byteQuota - usage.bytes, stored.actualBytes)
            usage.tracks += 1
            if usage.bytes >= byteQuota || usage.tracks >= trackQuota { break }
        }
        return usage
    }

    func transferLimit(usage: Usage) throws -> Int {
        let remaining = byteQuota - usage.bytes
        guard remaining >= 12, usage.tracks < trackQuota else { throw Failure.quota }
        return min(remaining, Self.maxTrackBytes)
    }

    func stage() throws -> URL {
        guard exists else { throw Failure.unsafeDirectory }
        let staging = directory.appendingPathComponent(".stage-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return staging
    }

    func target(in staging: URL) -> URL {
        staging.appendingPathComponent("audio")
    }

    func importAudio(from source: URL) throws -> MusicTrack {
        guard source.isFileURL, ["m4a", "aac", "mp3"].contains(source.pathExtension.lowercased())
        else { throw Failure.invalidAudio }
        let hasAccess = source.startAccessingSecurityScopedResource()
        defer { if hasAccess { source.stopAccessingSecurityScopedResource() } }
        let limit = try transferLimit(usage: usage())
        guard let bytes = Self.regularFileBytes(source), (12...limit).contains(bytes)
        else { throw Failure.invalidAudio }
        let staging = try stage()
        defer { Self.discard(staging) }
        let audio = target(in: staging)
        try FileManager.default.copyItem(at: source, to: audio)
        let duration = try MusicAudioEditor.duration(of: audio)
        let id = "local-" + UUID().uuidString.lowercased()
        _ = try commit(staging: staging, trackID: id, byteLimit: limit)
        let name = source.deletingPathExtension().lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        return .init(id: id, title: name.isEmpty ? String(localized: "Imported Track") : String(name.prefix(300)),
                     artist: nil, duration: duration)
    }

    func commit(staging: URL, trackID: String, byteLimit: Int) throws -> Int {
        let audio = target(in: staging)
        guard let bytes = Self.regularFileBytes(audio), bytes <= byteLimit,
              Self.hasAudioHeader(audio, acceptsLocalFormats: MusicTrack.isLocalID(trackID))
        else { throw Failure.invalidAudio }
        try FileManager.default.moveItem(at: audio, to: staging.appendingPathComponent("\(bytes).audio"))
        do {
            try FileManager.default.moveItem(at: staging, to: trackDirectory(for: trackID))
        } catch {
            if file(for: trackID) != nil { return 0 }
            throw error
        }
        return bytes
    }

    @discardableResult
    func remove(trackID: String) throws -> Bool {
        guard exists, Self.isTrackID(trackID) else { return false }
        let folder = trackDirectory(for: trackID)
        guard let stored = entry(in: folder) else { return false }
        try FileManager.default.removeItem(at: stored.file)
        try removeEdit(trackID: trackID)
        _ = rmdir(folder.path)
        return true
    }

    static func discard(_ staging: URL) {
        try? FileManager.default.removeItem(at: staging)
    }

    private static func discardAbandonedStaging(_ folder: URL) {
        guard UUID(uuidString: String(folder.lastPathComponent.dropFirst(".stage-".count))) != nil,
              isDirectory(folder),
              let modified = try? folder.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
              Date().timeIntervalSince(modified) > 24 * 3600,
              let contents = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil,
                                                             options: [.skipsSubdirectoryDescendants]) else { return }
        if let partial = contents.nextObject() as? URL {
            guard contents.nextObject() == nil, regularFileBytes(partial) != nil,
                  partial.lastPathComponent == "audio" || partial.pathExtension == "audio" else { return }
            try? FileManager.default.removeItem(at: partial)
        }
        _ = rmdir(folder.path)
    }

    private func trackDirectory(for id: String) -> URL {
        directory.appendingPathComponent(id, isDirectory: true)
    }

    // Each directory is published atomically. The filename records the byte count
    // so a truncated file is rejected without reopening or hashing the whole audio.
    private func entry(in folder: URL, verifyAudio: Bool = false, acceptsLocalFormats: Bool = false) -> Entry? {
        let descriptor = folder.withUnsafeFileSystemRepresentation { path in
            path.map { open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) } ?? -1
        }
        guard descriptor >= 0 else { return nil }
        guard let files = fdopendir(descriptor) else { close(descriptor); return nil }
        defer { closedir(files) }
        var filename: String?
        while true {
            errno = 0
            guard let entry = readdir(files) else {
                guard errno == 0 else { return nil }
                break
            }
            let capacity = Int(entry.pointee.d_namlen) + 1
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: capacity) { String(validatingUTF8: $0) }
            }
            if name == "." || name == ".." { continue }
            guard filename == nil, let name else { return nil }
            filename = name
        }
        guard let filename, filename.hasSuffix(".audio") else { return nil }
        let number = filename.dropLast(".audio".count)
        guard let expected = Int(number), String(expected) == number,
              (12...Self.maxTrackBytes).contains(expected) else { return nil }
        var metadata = stat()
        if verifyAudio {
            let audio = openat(descriptor, filename, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
            guard audio >= 0 else { return nil }
            defer { close(audio) }
            guard fstat(audio, &metadata) == 0, (metadata.st_mode & S_IFMT) == S_IFREG,
                  metadata.st_size == expected,
                  Self.hasAudioHeader(audio, acceptsLocalFormats: acceptsLocalFormats) else { return nil }
        } else {
            guard fstatat(descriptor, filename, &metadata, AT_SYMLINK_NOFOLLOW) == 0 else { return nil }
        }
        guard (metadata.st_mode & S_IFMT) == S_IFREG,
              let actual = Int(exactly: metadata.st_size) else { return nil }
        return Entry(file: folder.appendingPathComponent(filename), actualBytes: actual)
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
    }

    private static func regularFileBytes(_ url: URL) -> Int? {
        var info = stat()
        guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        return Int(exactly: info.st_size)
    }

    private static func hasAudioHeader(_ url: URL, acceptsLocalFormats: Bool = false) -> Bool {
        let descriptor = url.withUnsafeFileSystemRepresentation { path in
            path.map { open($0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC) } ?? -1
        }
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        return hasAudioHeader(descriptor, acceptsLocalFormats: acceptsLocalFormats)
    }

    private static func hasAudioHeader(_ descriptor: Int32, acceptsLocalFormats: Bool) -> Bool {
        return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 12) { header in
            guard Darwin.read(descriptor, header.baseAddress, header.count) == header.count else { return false }
            return header[4..<8].elementsEqual("ftyp".utf8) ||
                header.prefix(4).elementsEqual("OggS".utf8) ||
                (acceptsLocalFormats && ((header[0] == 0xFF && header[1] & 0xE0 == 0xE0) ||
                                         header.prefix(3).elementsEqual("ID3".utf8))) ||
                header[0] == 0x1A && header[1] == 0x45 && header[2] == 0xDF && header[3] == 0xA3
        }
    }
}

