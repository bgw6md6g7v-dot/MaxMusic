import Accelerate
import AVFoundation
import Foundation

enum MusicAudioWaveform {
    private static let maximumBins = 2_048
    // At most 64 KiB of PCM for normal channel layouts, plus the decoder's buffers.
    private static let bufferSamples = 16_384

    static func load(url: URL, bins: Int = 320) throws -> [Float] {
        try Task.checkCancellation()
        guard url.isFileURL else { throw MusicAudioEditor.Failure.noAudio }

        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let totalFrames = file.length
        let channelCount = Int(file.processingFormat.channelCount)
        guard totalFrames > 0, channelCount > 0 else { throw MusicAudioEditor.Failure.noAudio }

        let count = min(max(bins, 1), maximumBins, Int(clamping: totalFrames))
        let blockFrames = max(1, bufferSamples / channelCount)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                            frameCapacity: AVAudioFrameCount(blockFrames)),
              let channels = buffer.floatChannelData else { throw MusicAudioEditor.Failure.noAudio }

        let framesPerBin = totalFrames / Int64(count)
        let extraFrames = totalFrames % Int64(count)
        var peaks = [Float](repeating: 0, count: count)
        var bin = 0
        var endFrame = framesPerBin
        var blockStart: Int64 = 0
        while blockStart < totalFrames {
            try Task.checkCancellation()
            let frames = AVAudioFrameCount(min(totalFrames - blockStart, Int64(blockFrames)))
            try autoreleasepool {
                try file.read(into: buffer, frameCount: frames)
            }
            let readCount = Int(buffer.frameLength)
            guard readCount > 0 else { throw MusicAudioEditor.Failure.incompleteRead }
            var offset = 0
            while offset < readCount {
                let samplesInBin = min(readCount - offset, Int(endFrame - blockStart) - offset)
                for channel in 0..<channelCount {
                    let samples = channels[channel].advanced(by: offset)
                    peaks[bin] = max(peaks[bin], finitePeak(samples, count: samplesInBin))
                }
                offset += samplesInBin
                if blockStart + Int64(offset) == endFrame {
                    bin += 1
                    // Distribute the remainder evenly so the plot uses the original time axis.
                    let boundary = Int64(bin + 1)
                    endFrame = boundary * framesPerBin + boundary * extraFrames / Int64(count)
                }
            }
            blockStart += Int64(readCount)
        }

        try Task.checkCancellation()
        guard let maximum = peaks.max(), maximum > 0 else { return peaks }
        for bin in peaks.indices { peaks[bin] /= maximum }
        return peaks
    }

    private static func finitePeak(_ samples: UnsafePointer<Float>, count: Int) -> Float {
        var peak: Float = 0
        vDSP_maxmgv(samples, 1, &peak, vDSP_Length(count))
        if peak.isFinite { return peak }
        peak = 0
        for index in 0..<count {
            let amplitude = abs(samples[index])
            if amplitude.isFinite { peak = max(peak, amplitude) }
        }
        return peak
    }
}
