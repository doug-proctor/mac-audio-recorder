//
//  StreamWriter.swift
//  Recorder
//

import Accelerate
import AVFoundation
import CoreMedia
import Foundation
import OSLog
import ScreenCaptureKit
import Speech
import Synchronization

/// The loudest sample seen on each channel over some span of time, as a raw
/// amplitude where 1.0 is full scale.
nonisolated enum RecordingError: LocalizedError {
    case unconvertibleFormat(String)

    var errorDescription: String? {
        switch self {
        case .unconvertibleFormat(let format):
            "The audio device delivered a format this app cannot convert: \(format)."
        }
    }
}

nonisolated struct AudioLevels: Sendable {
    var left: Float = 0
    var right: Float = 0

    /// The louder of the two, which is what a single per-stream meter shows.
    var peak: Float { max(left, right) }
}

/// One continuous stretch of recorded audio on disk.
///
/// A stream normally produces exactly one of these. A second appears when the
/// input device changes format mid-recording, which Bluetooth headsets do
/// routinely: opening the microphone flips them into HFP at 16 or 24 kHz.
nonisolated struct RecordedSegment: Sendable, Codable, Equatable {
    let url: URL
    /// Session time of this file's first frame, in seconds.
    let startSeconds: Double
    let sampleRate: Double
    let channelCount: AVAudioChannelCount
}

/// What went right and wrong on one stream, readable from any thread.
nonisolated struct StreamStats: Sendable {
    var buffersReceived: Int = 0
    var framesPadded: AVAudioFramePosition = 0
    var buffersDropped: Int = 0
    var segmentCount: Int = 0
    var lastBufferHostSeconds: Double?
    var failureDescription: String?
    /// The format the first buffer arrived in. The microphone ignores the
    /// configured sample rate and channel count and uses its device's own.
    var arrivalFormat: String?
    /// Why buffers are being discarded, if they are.
    var rejection: String?
    /// Set when the analyser fell far enough behind that audio was dropped on
    /// the way to it. The recording is unaffected; the transcript is not.
    var transcriptionDegraded = false
}

/// Writes one capture stream to disk, placing every buffer by its timestamp.
///
/// ScreenCaptureKit calls this on the queue passed to
/// `addStreamOutput(_:type:sampleHandlerQueue:)`, so the type is `nonisolated`
/// and each instance gets its own serial queue. Sharing one queue between the
/// two streams would let a slow disk write on one block the other.
///
/// Writes are driven by presentation timestamp, not by arrival order.
/// ScreenCaptureKit does not guarantee contiguous audio: it drops buffers under
/// load and the microphone stalls on route changes. Appending blindly would
/// shorten the file by every dropped buffer and shift everything after it
/// earlier, permanently and silently. Padding the gap with silence keeps the
/// file indexed by time, which also absorbs clock drift between the two
/// devices as a side effect.
nonisolated final class StreamWriter: NSObject, SCStreamOutput, @unchecked Sendable {
    /// How much audio goes by between header updates. A crash costs at most
    /// this much playable time.
    private static let headerUpdateInterval: TimeInterval = 5
    /// Buffers arriving further behind the write head than this are dropped as
    /// overlap rather than rewinding the file.
    private static let overlapTolerance: TimeInterval = 0.010
    /// A gap larger than this is treated as a clock glitch, not real silence.
    /// Padding it would write hundreds of megabytes of zeroes.
    private static let maximumPad: TimeInterval = 30
    /// How far a buffer's capture timestamp may run ahead of the analyser's
    /// running clock before it is treated as a real gap. Anything smaller is
    /// timestamp jitter and resampler rounding.
    private static let analyzerGapTolerance: TimeInterval = 0.050

    let kind: AudioStreamKind
    let queue: DispatchQueue

    private let outputType: SCStreamOutputType
    private let baseURL: URL
    private let timeline: SessionTimeline
    private let peaks = Mutex(AudioLevels())
    private let stats = Mutex(StreamStats())
    /// Mirrored outside the queue so the session manifest can be kept current
    /// while recording, which is what makes recovery after a hard kill exact.
    private let segmentLog = Mutex<[RecordedSegment]>([])
    private let log = Logger(subsystem: "com.dougproctor.recorder", category: "capture")

    // Everything below is confined to `queue`.
    private var file: AVAudioFile?
    private var patcher: WAVHeaderPatcher?
    private var silence: AVAudioPCMBuffer?
    private var converter: AVAudioConverter?
    private var scratch: AVAudioPCMBuffer?
    private var currentInputFormat: AVAudioFormat?

    private var analyzerFormat: AVAudioFormat?
    private var analyzerConverter: AVAudioConverter?
    private var analyzerConverterInput: AVAudioFormat?
    private var analyzerContinuation: AsyncStream<AnalyzerInput>.Continuation?
    /// Session time at which the next buffer handed to the analyser starts,
    /// counted in frames at the analyser's sample rate.
    private var analyzerNextFrame: AVAudioFramePosition?
    private var analyzerStopped = false
    private var segments: [RecordedSegment] = []
    private var currentFormat: AVAudioFormat?
    private var segmentStartSeconds: Double = 0
    private var framesWritten: AVAudioFramePosition = 0
    private var framesUntilHeaderUpdate: AVAudioFramePosition = 0
    private var framesPerHeaderUpdate: AVAudioFramePosition = 0
    private var hasFailed = false

    init(kind: AudioStreamKind, outputType: SCStreamOutputType, baseURL: URL, timeline: SessionTimeline) {
        self.kind = kind
        self.outputType = outputType
        self.baseURL = baseURL
        self.timeline = timeline
        self.queue = DispatchQueue(
            label: "com.dougproctor.recorder.write.\(kind.rawValue)",
            qos: .userInitiated
        )
    }

    /// Routes a copy of every buffer to a transcriber as well as to disk.
    /// Call on `queue`, before capture starts.
    func attachTranscription(
        format: AVAudioFormat,
        continuation: AsyncStream<AnalyzerInput>.Continuation
    ) {
        analyzerFormat = format
        analyzerContinuation = continuation
        analyzerNextFrame = nil
        analyzerStopped = false
    }

    // MARK: Reading from other threads

    /// The loudest sample on each channel since the last call, then resets.
    func takeLevels() -> AudioLevels {
        peaks.withLock { current in
            defer { current = AudioLevels() }
            return current
        }
    }

    var snapshot: StreamStats {
        stats.withLock { $0 }
    }

    var recordedSegments: [RecordedSegment] {
        segmentLog.withLock { $0 }
    }

    // MARK: SCStreamOutput

    func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        handle(sampleBuffer, of: type)
    }

    /// The delegate method's body, split out so it can be driven directly by a
    /// test with synthesised sample buffers. Call on `queue`.
    func handle(_ sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == outputType, !hasFailed else { return }
        guard sampleBuffer.isValid, sampleBuffer.numSamples > 0 else {
            reject("sample buffer was empty or not ready")
            return
        }
        guard let description = sampleBuffer.formatDescription, description.mediaType == .audio else {
            reject("sample buffer did not contain audio")
            return
        }
        // Whatever PCM layout the device uses is accepted here. Only system
        // audio honours the configured format; the microphone arrives in its
        // own, which may be interleaved, 16-bit, or any sample rate.
        guard var asbd = description.audioStreamBasicDescription,
              let inputFormat = AVAudioFormat(streamDescription: &asbd)
        else {
            reject("could not read the audio format")
            return
        }

        stats.withLock { stats in
            stats.buffersReceived += 1
            if stats.arrivalFormat == nil {
                stats.arrivalFormat = Self.describe(inputFormat)
                self.log.info(
                    "\(self.kind.rawValue, privacy: .public) first buffer: \(Self.describe(inputFormat), privacy: .public)"
                )
            }
        }

        let host = CMClockGetTime(CMClockGetHostTimeClock())
        stats.withLock { $0.lastBufferHostSeconds = host.seconds }

        let sessionSeconds = timeline.sessionSeconds(
            pts: sampleBuffer.presentationTimeStamp,
            hostTime: host,
            kind: kind
        )

        do {
            try openSegmentIfNeeded(matching: inputFormat, startingAt: sessionSeconds)
            guard let file else { return }

            let rate = file.processingFormat.sampleRate
            let expected = AVAudioFramePosition(((sessionSeconds - segmentStartSeconds) * rate).rounded())

            if expected > framesWritten {
                try pad(frames: expected - framesWritten, rate: rate, into: file)
            } else if expected < framesWritten - AVAudioFramePosition(Self.overlapTolerance * rate) {
                stats.withLock { $0.buffersDropped += 1 }
                return
            }

            try sampleBuffer.withAudioBufferList { list, _ in
                guard let arrived = AVAudioPCMBuffer(
                    pcmFormat: inputFormat,
                    bufferListNoCopy: list.unsafePointer
                ) else {
                    reject("could not wrap the incoming buffer list")
                    return
                }
                // `arrived` borrows memory owned by the sample buffer, so it
                // must not outlive this closure. Converting produces a buffer
                // we own; both paths finish writing before returning.
                let buffer: AVAudioPCMBuffer
                if let converter, let scratch {
                    try converter.convert(to: scratch, from: arrived)
                    buffer = scratch
                } else {
                    buffer = arrived
                }
                recordPeaks(of: buffer)
                // Disk first. The recording is the deliverable; the transcript
                // is a bonus and must never delay or displace it.
                try file.write(from: buffer)
                advance(by: buffer.frameLength)
                feedAnalyzer(buffer, at: sessionSeconds)
            }
        } catch {
            fail(with: error)
        }
    }

    /// Closes the current file and returns everything written. Call on `queue`.
    func finish() -> [RecordedSegment] {
        closeSegment()
        return segments
    }

    // MARK: Private

    private func reject(_ reason: String) {
        stats.withLock { stats in
            guard stats.rejection == nil else { return }
            stats.rejection = reason
            self.log.error("\(self.kind.rawValue, privacy: .public) dropping buffers: \(reason, privacy: .public)")
        }
    }

    private static func describe(_ format: AVAudioFormat) -> String {
        let layout = format.isInterleaved ? "interleaved" : "deinterleaved"
        return "\(Int(format.sampleRate)) Hz, \(format.channelCount) ch, "
            + "\(format.commonFormat.rawValue == 0 ? "other" : "common \(format.commonFormat.rawValue)"), \(layout)"
    }

    private func fail(with error: Error) {
        hasFailed = true
        stats.withLock { $0.failureDescription = error.localizedDescription }
        closeSegment()
    }

    private func closeSegment() {
        // Releasing the file writes the real header. Only then is the patcher
        // no longer needed.
        file = nil
        patcher?.close()
        patcher = nil
        silence = nil
        converter = nil
        scratch = nil
        currentInputFormat = nil
    }

    /// Stops feeding the analyser without touching the file.
    func detachTranscription() {
        analyzerContinuation = nil
        analyzerConverter = nil
        analyzerConverterInput = nil
        analyzerNextFrame = nil
        analyzerStopped = true
    }

    private func openSegmentIfNeeded(matching format: AVAudioFormat, startingAt sessionSeconds: Double) throws {
        if let current = currentFormat,
           current.sampleRate == format.sampleRate,
           current.channelCount == format.channelCount,
           let file {
            // Same file will do. The layout can still have changed underneath
            // us, in which case only the converter needs rebuilding.
            if currentInputFormat != format {
                try buildConverter(from: format, to: file.processingFormat)
            }
            return
        }
        closeSegment()

        let url = baseURL
            .deletingPathExtension()
            .appendingPathExtension("\(kind.fileTag).\(segments.count)")
            .appendingPathExtension("wav")
        try? FileManager.default.removeItem(at: url)

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: format.sampleRate,
            AVNumberOfChannelsKey: format.channelCount,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        // The processing format matches what ScreenCaptureKit hands over, so
        // AVAudioFile does the float-to-16-bit conversion on every write.
        let opened = try AVAudioFile(
            forWriting: url,
            settings: settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )

        file = opened
        currentFormat = format
        try buildConverter(from: format, to: opened.processingFormat)
        segmentStartSeconds = sessionSeconds
        framesWritten = 0
        framesPerHeaderUpdate = AVAudioFramePosition(format.sampleRate * Self.headerUpdateInterval)
        framesUntilHeaderUpdate = framesPerHeaderUpdate
        silence = makeSilence(matching: opened.processingFormat)
        segments.append(
            RecordedSegment(
                url: url,
                startSeconds: sessionSeconds,
                sampleRate: format.sampleRate,
                channelCount: format.channelCount
            )
        )
        stats.withLock { $0.segmentCount = segments.count }
        segmentLog.withLock { [segments] log in log = segments }
    }

    /// The file is always written as float32 deinterleaved. When the device
    /// hands over anything else, this converts it. There is no sample rate
    /// change involved, so the conversion is a cheap repack.
    private func buildConverter(from input: AVAudioFormat, to output: AVAudioFormat) throws {
        currentInputFormat = input
        guard input != output else {
            converter = nil
            scratch = nil
            return
        }
        guard let built = AVAudioConverter(from: input, to: output),
              let buffer = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: 65_536)
        else {
            reject("no converter from \(Self.describe(input)) to \(Self.describe(output))")
            throw RecordingError.unconvertibleFormat(Self.describe(input))
        }
        converter = built
        scratch = buffer
        log.info(
            "\(self.kind.rawValue, privacy: .public) converting \(Self.describe(input), privacy: .public) to the file format"
        )
    }

    private func makeSilence(matching format: AVAudioFormat) -> AVAudioPCMBuffer? {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192) else { return nil }
        buffer.frameLength = buffer.frameCapacity
        guard let channels = buffer.floatChannelData else { return nil }
        for channel in 0..<Int(format.channelCount) {
            vDSP_vclr(channels[channel], 1, vDSP_Length(buffer.frameCapacity))
        }
        return buffer
    }

    private func pad(frames: AVAudioFramePosition, rate: Double, into file: AVAudioFile) throws {
        guard let silence else { return }
        let capped = min(frames, AVAudioFramePosition(Self.maximumPad * rate))
        var remaining = capped
        while remaining > 0 {
            let chunk = AVAudioFrameCount(min(remaining, AVAudioFramePosition(silence.frameCapacity)))
            silence.frameLength = chunk
            try file.write(from: silence)
            advance(by: chunk)
            remaining -= AVAudioFramePosition(chunk)
        }
        silence.frameLength = silence.frameCapacity
        stats.withLock { $0.framesPadded += capped }
    }

    private func advance(by frames: AVAudioFrameCount) {
        framesWritten += AVAudioFramePosition(frames)
        guard framesPerHeaderUpdate > 0 else { return }
        framesUntilHeaderUpdate -= AVAudioFramePosition(frames)
        guard framesUntilHeaderUpdate <= 0 else { return }
        framesUntilHeaderUpdate = framesPerHeaderUpdate

        // The header only reaches disk once writing starts, so the patcher
        // cannot be built until now. Keep trying if it is not ready yet.
        if patcher == nil, let file {
            patcher = WAVHeaderPatcher(
                url: file.url,
                bytesPerFrame: file.fileFormat.streamDescription.pointee.mBytesPerFrame
            )
        }
        patcher?.update()
    }

    /// Resamples to the analyser's format and hands the buffer over.
    ///
    /// The output buffer is allocated fresh every time rather than reused. The
    /// analyser consumes it asynchronously, so a shared scratch buffer would be
    /// overwritten underneath it.
    ///
    /// The start time given to the analyser comes from a running count of the
    /// frames already sent, not from the capture timestamp. When the sample
    /// rate changes, the converter's output length does not match the time to
    /// the next capture timestamp: 980 frames at 48 kHz is 326.67 frames at
    /// 16 kHz, and the converter holds samples back between calls. Stamping
    /// each buffer with its capture time then makes one buffer end after the
    /// next one starts, and the analyser ends its results on the first such
    /// overlap. The capture timestamp is only used to skip forward over a real
    /// gap.
    private func feedAnalyzer(_ buffer: AVAudioPCMBuffer, at seconds: Double) {
        guard !analyzerStopped,
              let continuation = analyzerContinuation,
              let target = analyzerFormat,
              buffer.frameLength > 0
        else { return }

        if analyzerConverter == nil || analyzerConverterInput != buffer.format {
            analyzerConverter = AVAudioConverter(from: buffer.format, to: target)
            // Call audio arrives in stereo. Without this the converter keeps
            // only the left channel when going to mono.
            analyzerConverter?.downmix = true
            analyzerConverterInput = buffer.format
        }
        guard let converter = analyzerConverter else {
            analyzerStopped = true
            return
        }

        let ratio = target.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 1_024
        guard let converted = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }

        let source = SingleBufferFeed(buffer)
        var conversionError: NSError?
        _ = converter.convert(to: converted, error: &conversionError) { _, status in
            source.next(status)
        }
        guard conversionError == nil, converted.frameLength > 0 else { return }

        let rate = target.sampleRate
        let captured = AVAudioFramePosition((seconds * rate).rounded())
        var startFrame = analyzerNextFrame ?? captured
        if captured - startFrame > AVAudioFramePosition(Self.analyzerGapTolerance * rate) {
            startFrame = captured
        }
        analyzerNextFrame = startFrame + AVAudioFramePosition(converted.frameLength)

        let start = CMTime(value: CMTimeValue(startFrame), timescale: CMTimeScale(rate))
        let outcome = continuation.yield(AnalyzerInput(buffer: converted, bufferStartTime: start))
        if case .dropped = outcome {
            // Falling behind is not a routine drop to swallow. A silent hole in
            // the transcript is worse than an honest stop, because the coverage
            // checker downstream would keep judging on incomplete evidence.
            analyzerStopped = true
            stats.withLock { $0.transcriptionDegraded = true }
            log.error("\(self.kind.rawValue, privacy: .public) transcription fell behind; stopped feeding it")
        }
    }


    private func recordPeaks(of buffer: AVAudioPCMBuffer) {
        guard let channels = buffer.floatChannelData, buffer.frameLength > 0 else { return }
        let frames = vDSP_Length(buffer.frameLength)

        var left: Float = 0
        vDSP_maxmgv(channels[0], 1, &left, frames)

        var right = left
        if buffer.format.channelCount > 1 {
            vDSP_maxmgv(channels[1], 1, &right, frames)
        }

        peaks.withLock { current in
            current.left = max(current.left, left)
            current.right = max(current.right, right)
        }
    }
}
