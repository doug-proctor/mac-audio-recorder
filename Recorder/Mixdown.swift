//
//  Mixdown.swift
//  Recorder
//

import Accelerate
import AVFoundation
import Foundation

nonisolated struct MixdownResult: Sendable {
    let url: URL
    let duration: TimeInterval
}

nonisolated enum MixdownError: LocalizedError {
    case nothingRecorded
    case converterUnavailable(from: AVAudioFormat, to: AVAudioFormat)

    var errorDescription: String? {
        switch self {
        case .nothingRecorded:
            "No audio was captured, so there is nothing to write."
        case .converterUnavailable(let from, let to):
            "Could not resample from \(from) to \(to)."
        }
    }
}

/// Combines the two captured streams into one stereo WAV.
///
/// The microphone goes hard left and the call goes hard right, so the two
/// voices stay separable afterwards and can never clip each other by summing.
///
/// This runs after recording stops rather than live. Mixing live would need a
/// ring buffer, a latency budget, and a drift-correcting resampler running for
/// an hour without oscillating, and one throw at minute 47 would leave nothing
/// to recover from. Offline it is a deterministic pass over two finished files.
nonisolated enum Mixdown {
    static let sampleRate: Double = 48_000
    private static let blockFrames: AVAudioFrameCount = 32_768

    /// `@concurrent` is required, not decoration. The project sets
    /// `SWIFT_APPROACHABLE_CONCURRENCY`, under which a plain `nonisolated func
    /// … async` runs on the *caller's* actor — which would put this whole pass
    /// on the main thread and freeze the window for the length of the mix.
    @concurrent
    static func run(
        microphone: [RecordedSegment],
        system: [RecordedSegment],
        to output: URL,
        progress: @Sendable (String) -> Void = { _ in }
    ) async throws -> MixdownResult {
        let totalFrames = try totalFrameCount(microphone + system)
        guard totalFrames > 0 else { throw MixdownError.nothingRecorded }

        let workingDirectory = output.deletingLastPathComponent()
        let stem = output.deletingPathExtension().lastPathComponent
        let leftURL = workingDirectory.appendingPathComponent("\(stem).stem-left.wav")
        let rightURL = workingDirectory.appendingPathComponent("\(stem).stem-right.wav")
        defer {
            try? FileManager.default.removeItem(at: leftURL)
            try? FileManager.default.removeItem(at: rightURL)
        }

        // Each side is flattened to one 48 kHz mono file first. That turns the
        // final step into a plain interleave of two files that are guaranteed
        // to share a rate and a length.
        progress("Resampling your microphone")
        try renderStem(microphone, to: leftURL, totalFrames: totalFrames)
        progress("Resampling the call audio")
        try renderStem(system, to: rightURL, totalFrames: totalFrames)

        progress("Writing the stereo file")
        try interleave(left: leftURL, right: rightURL, to: output)

        return MixdownResult(url: output, duration: Double(totalFrames) / sampleRate)
    }

    // MARK: Private

    private static func totalFrameCount(_ segments: [RecordedSegment]) throws -> AVAudioFramePosition {
        var total: AVAudioFramePosition = 0
        for segment in segments {
            guard let file = try? AVAudioFile(forReading: segment.url), file.length > 0 else { continue }
            let seconds = segment.startSeconds + Double(file.length) / file.fileFormat.sampleRate
            total = max(total, AVAudioFramePosition((seconds * sampleRate).rounded()))
        }
        return total
    }

    /// Writes one side as 48 kHz mono float32, silence-padded to `totalFrames`.
    private static func renderStem(
        _ segments: [RecordedSegment],
        to url: URL,
        totalFrames: AVAudioFramePosition
    ) throws {
        try? FileManager.default.removeItem(at: url)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let out = try AVAudioFile(
            forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false
        )
        guard let silence = AVAudioPCMBuffer(pcmFormat: out.processingFormat, frameCapacity: blockFrames) else {
            throw MixdownError.nothingRecorded
        }
        silence.frameLength = blockFrames
        vDSP_vclr(silence.floatChannelData![0], 1, vDSP_Length(blockFrames))

        var written: AVAudioFramePosition = 0
        for segment in segments.sorted(by: { $0.startSeconds < $1.startSeconds }) {
            guard let file = try? AVAudioFile(forReading: segment.url), file.length > 0 else { continue }
            let start = AVAudioFramePosition((segment.startSeconds * sampleRate).rounded())
            if start > written {
                try write(silence: silence, frames: start - written, to: out)
                written = start
            }
            written += try appendResampled(file, to: out)
        }
        if totalFrames > written {
            try write(silence: silence, frames: totalFrames - written, to: out)
        }
    }

    private static func write(
        silence: AVAudioPCMBuffer, frames: AVAudioFramePosition, to file: AVAudioFile
    ) throws {
        var remaining = frames
        while remaining > 0 {
            silence.frameLength = AVAudioFrameCount(min(remaining, AVAudioFramePosition(blockFrames)))
            try file.write(from: silence)
            remaining -= AVAudioFramePosition(silence.frameLength)
        }
        silence.frameLength = blockFrames
    }

    /// Resamples one segment to 48 kHz, averages it down to mono, appends it.
    ///
    /// Sample rate conversion and channel downmix are done as two separate
    /// steps on purpose. `AVAudioConverter` will do both at once, but its
    /// stereo-to-mono behaviour depends on channel layouts we do not control
    /// here — the microphone's layout comes from whatever device is plugged in.
    /// Averaging by hand is predictable.
    private static func appendResampled(_ file: AVAudioFile, to out: AVAudioFile) throws -> AVAudioFramePosition {
        let input = file.processingFormat
        guard let staged = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: input.channelCount,
            interleaved: false
        ), let converter = AVAudioConverter(from: input, to: staged) else {
            throw MixdownError.converterUnavailable(from: input, to: out.processingFormat)
        }

        guard let readBuffer = AVAudioPCMBuffer(pcmFormat: input, frameCapacity: blockFrames),
              let stagedBuffer = AVAudioPCMBuffer(pcmFormat: staged, frameCapacity: blockFrames * 2),
              let monoBuffer = AVAudioPCMBuffer(pcmFormat: out.processingFormat, frameCapacity: blockFrames * 2)
        else {
            throw MixdownError.converterUnavailable(from: input, to: out.processingFormat)
        }

        let pull = SegmentPull(file: file, buffer: readBuffer)
        var produced: AVAudioFramePosition = 0

        while true {
            var conversionError: NSError?
            let status = converter.convert(to: stagedBuffer, error: &conversionError) { _, outStatus in
                pull.next(outStatus)
            }
            if let conversionError { throw conversionError }

            if stagedBuffer.frameLength > 0 {
                downmix(stagedBuffer, into: monoBuffer)
                try out.write(from: monoBuffer)
                produced += AVAudioFramePosition(monoBuffer.frameLength)
            }

            if status == .endOfStream || status == .error { break }
            // `inputRanDry` with nothing produced and nothing left to read would
            // otherwise spin forever.
            if status == .inputRanDry && stagedBuffer.frameLength == 0 && pull.exhausted { break }
        }
        return produced
    }

    /// Feeds one file into `AVAudioConverter`'s pull block.
    ///
    /// The block is typed `@Sendable` but the converter calls it synchronously
    /// on the calling thread, so the file, the scratch buffer and the
    /// end-of-file flag are safe to hold here.
    private final class SegmentPull: @unchecked Sendable {
        let file: AVAudioFile
        let buffer: AVAudioPCMBuffer
        private(set) var exhausted = false

        init(file: AVAudioFile, buffer: AVAudioPCMBuffer) {
            self.file = file
            self.buffer = buffer
        }

        func next(_ outStatus: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioBuffer? {
            if exhausted || file.framePosition >= file.length {
                exhausted = true
                outStatus.pointee = .endOfStream
                return nil
            }
            do {
                try file.read(into: buffer)
            } catch {
                exhausted = true
                outStatus.pointee = .endOfStream
                return nil
            }
            if buffer.frameLength == 0 {
                exhausted = true
                outStatus.pointee = .endOfStream
                return nil
            }
            outStatus.pointee = .haveData
            return buffer
        }
    }

    private static func downmix(_ source: AVAudioPCMBuffer, into destination: AVAudioPCMBuffer) {
        let frames = vDSP_Length(source.frameLength)
        destination.frameLength = source.frameLength
        guard let src = source.floatChannelData, let dst = destination.floatChannelData else { return }

        let channels = Int(source.format.channelCount)
        if channels == 1 {
            dst[0].update(from: src[0], count: Int(source.frameLength))
            return
        }
        vDSP_vclr(dst[0], 1, frames)
        for channel in 0..<channels {
            vDSP_vadd(dst[0], 1, src[channel], 1, dst[0], 1, frames)
        }
        var scale = 1 / Float(channels)
        vDSP_vsmul(dst[0], 1, &scale, dst[0], 1, frames)
    }

    /// Two equal-length mono files become one stereo file: left, then right.
    private static func interleave(left leftURL: URL, right rightURL: URL, to output: URL) throws {
        let left = try AVAudioFile(forReading: leftURL)
        let right = try AVAudioFile(forReading: rightURL)

        try? FileManager.default.removeItem(at: output)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let out = try AVAudioFile(
            forWriting: output, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false
        )

        guard let leftBuffer = AVAudioPCMBuffer(pcmFormat: left.processingFormat, frameCapacity: blockFrames),
              let rightBuffer = AVAudioPCMBuffer(pcmFormat: right.processingFormat, frameCapacity: blockFrames),
              let outBuffer = AVAudioPCMBuffer(pcmFormat: out.processingFormat, frameCapacity: blockFrames)
        else {
            throw MixdownError.nothingRecorded
        }

        // `AVAudioFile.read(into:)` throws once the read head is at the end of
        // the file rather than returning zero frames, so the loop is bounded by
        // length and never reads past it.
        let totalFrames = max(left.length, right.length)
        var position: AVAudioFramePosition = 0

        while position < totalFrames {
            let frames = AVAudioFrameCount(min(AVAudioFramePosition(blockFrames), totalFrames - position))
            leftBuffer.frameLength = 0
            rightBuffer.frameLength = 0
            if left.framePosition < left.length {
                try left.read(into: leftBuffer, frameCount: frames)
            }
            if right.framePosition < right.length {
                try right.read(into: rightBuffer, frameCount: frames)
            }

            outBuffer.frameLength = frames
            guard let destination = outBuffer.floatChannelData else { break }
            vDSP_vclr(destination[0], 1, vDSP_Length(frames))
            vDSP_vclr(destination[1], 1, vDSP_Length(frames))
            if let source = leftBuffer.floatChannelData, leftBuffer.frameLength > 0 {
                destination[0].update(from: source[0], count: Int(leftBuffer.frameLength))
            }
            if let source = rightBuffer.floatChannelData, rightBuffer.frameLength > 0 {
                destination[1].update(from: source[0], count: Int(rightBuffer.frameLength))
            }
            try out.write(from: outBuffer)
            position += AVAudioFramePosition(frames)
        }
    }
}
