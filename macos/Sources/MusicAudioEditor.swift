import AVFoundation
import Foundation

struct MusicAudioCut: Equatable, Codable, Sendable {
    let start: Double
    let end: Double
}

enum MusicAudioEditor {
    enum Failure: LocalizedError {
        case noAudio, noCut, invalidRange, overlappingRanges, entireTrack, occupiedDestination, incompleteRead
        case missingConverter, incompatibleContainer

        var errorDescription: String? {
            switch self {
            case .noAudio: return String(localized: "This file contains no playable audio track.")
            case .noCut: return String(localized: "Add at least one section to remove.")
            case .invalidRange: return String(localized: "Each section must start and end within the track.")
            case .overlappingRanges: return String(localized: "Two sections to remove overlap.")
            case .entireTrack: return String(localized: "Keep at least part of the track.")
            case .occupiedDestination: return String(localized: "The destination file already exists.")
            case .incompleteRead: return String(localized: "Playback stopped before the end of a section.")
            case .missingConverter: return String(localized: "Editing this format requires FFmpeg.")
            case .incompatibleContainer: return String(localized: "This downloaded format cannot be edited.")
            }
        }
    }

    private static let blockFrames: AVAudioFrameCount = 8_192

    static func duration(of source: URL) throws -> Double {
        try Task.checkCancellation()
        #if os(macOS)
        do {
            return try duration(of: AVAudioFile(forReading: source))
        } catch {
            guard isAlternateContainer(source) else { throw error }
        }
        let output = Pipe()
        try runTool("ffprobe", [
            "-v", "error", "-protocol_whitelist", "file",
            "-select_streams", "a:0", "-show_entries", "stream=duration:format=duration",
            "-of", "default=noprint_wrappers=1:nokey=1", "-i", source.path,
        ], output: output)
        let data = try output.fileHandleForReading.readToEnd() ?? Data()
        guard let duration = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline)
            .compactMap({ Double($0) }).first(where: { $0.isFinite && $0 > 0 }) else {
            throw Failure.noAudio
        }
        return duration
        #else
        return try duration(of: AVAudioFile(forReading: source))
        #endif
    }

    static func validate(_ cuts: [MusicAudioCut], duration: Double) throws {
        _ = try orderedCuts(cuts, duration: duration)
    }

    static func render(source: URL, destination: URL, removing cuts: [MusicAudioCut]) throws {
        let files = FileManager.default
        guard source.standardizedFileURL.resolvingSymlinksInPath() != destination.standardizedFileURL.resolvingSymlinksInPath(),
              !files.fileExists(atPath: destination.path) else {
            throw Failure.occupiedDestination
        }

        try Task.checkCancellation()
        #if os(macOS)
        let nativeInput: AVAudioFile?
        do {
            let file = try AVAudioFile(forReading: source)
            _ = try duration(of: file)
            nativeInput = file
        } catch {
            guard isAlternateContainer(source) else { throw error }
            nativeInput = nil
        }

        if let nativeInput {
            try render(input: nativeInput, destination: destination, removing: cuts)
            return
        }

        // AVAudioFile does not open every WebM/Ogg file. Use a short-lived,
        // lossless file inside the edit staging folder to retain exact frames.
        let intermediate = destination.deletingLastPathComponent()
            .appendingPathComponent("decode-" + UUID().uuidString + ".flac")
        defer { try? files.removeItem(at: intermediate) }
        try runTool("ffmpeg", [
            "-v", "error", "-nostdin", "-n", "-threads", "1",
            "-protocol_whitelist", "file", "-i", source.path, "-map", "0:a:0",
            "-c:a", "flac", "-sample_fmt", "s32", "-compression_level", "1", "-threads", "1", intermediate.path,
        ])
        let decoded = try AVAudioFile(forReading: intermediate)
        let decodedDuration = try duration(of: decoded)
        let adjusted = cuts.map { cut in
            // Container timestamps may include a few milliseconds of encoder padding.
            guard cut.end > decodedDuration, cut.end - decodedDuration <= 0.050 else { return cut }
            return MusicAudioCut(start: cut.start, end: decodedDuration)
        }
        try render(input: decoded, destination: destination, removing: adjusted)
        #else
        try render(input: AVAudioFile(forReading: source), destination: destination, removing: cuts)
        #endif
    }

    private static func render(input: AVAudioFile, destination: URL, removing cuts: [MusicAudioCut]) throws {
        let sampleRate = input.processingFormat.sampleRate
        let duration = try duration(of: input)
        let sorted = try orderedCuts(cuts, duration: duration)
        let ranges = try keptFrames(sorted, total: input.length, sampleRate: sampleRate)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: blockFrames) else {
            throw Failure.noAudio
        }

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: input.processingFormat.channelCount,
            AVEncoderBitRateKey: input.processingFormat.channelCount == 1 ? 96_000 : 160_000,
        ]
        var complete = false
        defer {
            if !complete { try? FileManager.default.removeItem(at: destination) }
        }

        // Releasing the writer also finalizes the M4A header on macOS 14.
        try autoreleasepool {
            let output = try AVAudioFile(
                forWriting: destination, settings: settings,
                commonFormat: input.processingFormat.commonFormat, interleaved: input.processingFormat.isInterleaved
            )
            for range in ranges {
                input.framePosition = range.lowerBound
                var remaining = range.count
                while remaining > 0 {
                    try Task.checkCancellation()
                    try autoreleasepool {
                        try input.read(into: buffer, frameCount: AVAudioFrameCount(min(remaining, Int(blockFrames))))
                        guard buffer.frameLength > 0 else { throw Failure.incompleteRead }
                        try output.write(from: buffer)
                        remaining -= Int(buffer.frameLength)
                    }
                }
            }
        }
        try Task.checkCancellation()
        complete = true
    }

    private static func duration(of file: AVAudioFile) throws -> Double {
        let sampleRate = file.processingFormat.sampleRate
        guard file.length > 0, sampleRate.isFinite, sampleRate > 0 else { throw Failure.noAudio }
        return Double(file.length) / sampleRate
    }

    private static func orderedCuts(_ cuts: [MusicAudioCut], duration: Double) throws -> [MusicAudioCut] {
        guard duration.isFinite, duration > 0 else { throw Failure.noAudio }
        guard !cuts.isEmpty else { throw Failure.noCut }
        guard cuts.allSatisfy({ $0.start.isFinite && $0.end.isFinite &&
            $0.start >= 0 && $0.start < $0.end && $0.end <= duration }) else { throw Failure.invalidRange }

        let sorted = cuts.sorted { $0.start < $1.start }
        var previousEnd = 0.0
        var keepsAudio = false
        for cut in sorted {
            guard cut.start >= previousEnd else { throw Failure.overlappingRanges }
            if cut.start > previousEnd { keepsAudio = true }
            previousEnd = cut.end
        }
        guard keepsAudio || previousEnd < duration else { throw Failure.entireTrack }
        return sorted
    }

    private static func keptFrames(
        _ cuts: [MusicAudioCut], total: AVAudioFramePosition, sampleRate: Double
    ) throws -> [Range<AVAudioFramePosition>] {
        func frame(at seconds: Double) -> AVAudioFramePosition {
            let frame = (seconds * sampleRate).rounded()
            return frame >= Double(total) ? total : AVAudioFramePosition(frame)
        }
        var ranges: [Range<AVAudioFramePosition>] = []
        var cursor: AVAudioFramePosition = 0
        for cut in cuts {
            let start = frame(at: cut.start)
            let end = frame(at: cut.end)
            guard end > start else { throw Failure.invalidRange }
            if cursor < start { ranges.append(cursor..<start) }
            cursor = end
        }
        if cursor < total { ranges.append(cursor..<total) }
        guard !ranges.isEmpty else { throw Failure.entireTrack }
        return ranges
    }

    #if os(macOS)
    private static func isAlternateContainer(_ source: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: source) else { return false }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 4) else { return false }
        return header.elementsEqual("OggS".utf8) || header.elementsEqual([0x1A, 0x45, 0xDF, 0xA3])
    }

    private static func runTool(_ tool: String, _ arguments: [String], output: Pipe? = nil) throws {
        let locations = ["/opt/homebrew/bin", "/usr/local/bin"]
        guard let path = locations.map({ $0 + "/" + tool }).first(where: {
            FileManager.default.isExecutableFile(atPath: $0)
        }) else { throw Failure.missingConverter }

        try Task.checkCancellation()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        if let output {
            process.standardOutput = output
        } else {
            process.standardOutput = FileHandle.nullDevice
        }
        try process.run()
        while process.isRunning {
            if Task.isCancelled {
                process.terminate()
                process.waitUntilExit()
                throw CancellationError()
            }
            Thread.sleep(forTimeInterval: 0.025)
        }
        try Task.checkCancellation()
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            throw Failure.incompatibleContainer
        }
    }
    #endif
}
