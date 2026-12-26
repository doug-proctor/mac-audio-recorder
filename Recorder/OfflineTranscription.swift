//
//  OfflineTranscription.swift
//  Recorder
//

import AVFoundation
import AppKit
import CoreMedia
import Foundation
import Observation
import OSLog
import Speech
import UniformTypeIdentifiers

nonisolated enum OfflineTranscriptionError: LocalizedError {
    case notStereo(AVAudioChannelCount)
    case modelUnavailable
    case noFormat
    case nothingRecognised
    case channelStopped(String)

    var errorDescription: String? {
        switch self {
        case .notStereo(let channels):
            """
            That file has \(channels) channel(s). Speaker labels come from the \
            two channels of a recording this app made, where your microphone is \
            on the left and the call is on the right.
            """
        case .modelUnavailable:
            "The speech model is not ready yet."
        case .noFormat:
            "The speech model reported no usable audio format."
        case .nothingRecognised:
            "No speech was recognised in that file."
        case .channelStopped(let reason):
            "\(reason)."
        }
    }
}

/// Transcribes a finished recording.
///
/// Live transcription can be absent for several reasons that leave the audio
/// perfectly intact: the speech model had not downloaded yet, a second analyser
/// could not start, or the analyser fell behind and was cut off. This is the
/// way back from all of them, and it is more accurate than live because there
/// is no realtime deadline and nothing gets dropped.
@Observable
final class OfflineTranscription {
    enum State: Equatable {
        case idle
        case running(Double)
        case done(URL, Int)
        case failed(String)
    }

    private(set) var state: State = .idle

    var isRunning: Bool { if case .running = state { true } else { false } }

    @ObservationIgnored private let log = Logger(subsystem: "com.dougproctor.recorder", category: "offline")

    func chooseFile(locale: Locale?) {
        guard !isRunning else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.wav]
        panel.allowsMultipleSelection = false
        panel.title = "Transcribe a Recording"
        panel.message = "Choose a WAV recorded by this app. Your microphone is on the left channel and the call on the right."
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await run(url: url, locale: locale) }
    }

    func run(url: URL, locale: Locale?) async {
        guard let locale else {
            state = .failed(OfflineTranscriptionError.modelUnavailable.localizedDescription)
            return
        }
        state = .running(0)
        do {
            let transcript = Transcript()
            let destination = url.deletingPathExtension().appendingPathExtension("txt")
            let failures = try await Self.transcribe(url: url, locale: locale, into: transcript) { [weak self] fraction in
                self?.state = .running(fraction)
            }
            guard !transcript.segments.isEmpty else {
                if let first = failures.first { throw OfflineTranscriptionError.channelStopped(first) }
                throw OfflineTranscriptionError.nothingRecognised
            }
            try transcript.write(to: destination)
            if failures.isEmpty {
                state = .done(destination, transcript.segments.count)
            } else {
                // Keep what was transcribed, but do not report it as complete.
                state = .failed(
                    "Wrote \(destination.lastPathComponent), but it is incomplete. "
                    + failures.joined(separator: ". ") + "."
                )
            }
            log.notice("offline transcript written: \(destination.lastPathComponent, privacy: .public)")
        } catch {
            state = .failed(error.localizedDescription)
            log.error("offline transcription failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: The work

    private static let blockFrames: AVAudioFrameCount = 16_384

    private static func transcribe(
        url: URL,
        locale: Locale,
        into transcript: Transcript,
        progress: @escaping @MainActor (Double) -> Void
    ) async throws -> [String] {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        guard format.channelCount == 2 else {
            throw OfflineTranscriptionError.notStereo(format.channelCount)
        }
        guard let analyzerFormat = await StreamTranscriber.analyzerFormat(locale: locale) else {
            throw OfflineTranscriptionError.noFormat
        }

        // One transcriber per channel, exactly as during a live recording, so
        // the left channel stays "You" and the right stays "Them".
        var continuations: [AudioStreamKind: AsyncStream<AnalyzerInput>.Continuation] = [:]
        var transcribers: [StreamTranscriber] = []
        for kind in [AudioStreamKind.microphone, .system] {
            let transcriber = StreamTranscriber(kind: kind, locale: locale)
            continuations[kind] = try await transcriber.start { update in
                Task { @MainActor in transcript.apply(update) }
            }
            transcribers.append(transcriber)
        }
        defer { for continuation in continuations.values { continuation.finish() } }

        guard let mono = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: format.sampleRate,
            channels: 1, interleaved: false
        ) else { throw OfflineTranscriptionError.noFormat }

        let converters = [AudioStreamKind.microphone, .system].reduce(
            into: [AudioStreamKind: AVAudioConverter]()
        ) { result, kind in
            result[kind] = AVAudioConverter(from: mono, to: analyzerFormat)
        }

        // Each channel's analyser input is stamped from a running count of the
        // frames already sent to it, for the same reason as in StreamWriter:
        // 16384 frames at 48 kHz is 5461.33 frames at 16 kHz, so stamping each
        // block with its file position makes consecutive blocks overlap, and
        // the analyser ends its results on the first overlap.
        var nextFrame: [AudioStreamKind: AVAudioFramePosition] = [:]

        let readBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: blockFrames)!
        let channelBuffer = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: blockFrames)!
        let ratio = analyzerFormat.sampleRate / mono.sampleRate

        while file.framePosition < file.length {
            let want = AVAudioFrameCount(min(AVAudioFramePosition(blockFrames), file.length - file.framePosition))
            let startFrame = file.framePosition
            try file.read(into: readBuffer, frameCount: want)
            let frames = Int(readBuffer.frameLength)
            guard frames > 0, let source = readBuffer.floatChannelData else { break }

            let seconds = Double(startFrame) / format.sampleRate
            let capturedFrame = AVAudioFramePosition((seconds * analyzerFormat.sampleRate).rounded())

            for (index, kind) in [AudioStreamKind.microphone, AudioStreamKind.system].enumerated() {
                channelBuffer.frameLength = readBuffer.frameLength
                channelBuffer.floatChannelData![0].update(from: source[index], count: frames)

                guard let converter = converters[kind],
                      let converted = AVAudioPCMBuffer(
                        pcmFormat: analyzerFormat,
                        frameCapacity: AVAudioFrameCount(Double(frames) * ratio) + 1_024
                      )
                else { continue }

                let feed = SingleBufferFeed(channelBuffer)
                var conversionError: NSError?
                _ = converter.convert(to: converted, error: &conversionError) { _, status in
                    feed.next(status)
                }
                guard conversionError == nil, converted.frameLength > 0 else { continue }

                let inputFrame = nextFrame[kind] ?? capturedFrame
                nextFrame[kind] = inputFrame + AVAudioFramePosition(converted.frameLength)
                let input = AnalyzerInput(
                    buffer: converted,
                    bufferStartTime: CMTime(
                        value: CMTimeValue(inputFrame),
                        timescale: CMTimeScale(analyzerFormat.sampleRate)
                    )
                )
                // The analyser has a bounded queue and yielding never blocks, so
                // feeding a whole file flat out would overrun it and silently
                // drop audio. Back off when the queue starts filling.
                if case .enqueued(let remaining) = continuations[kind]?.yield(input),
                   remaining < 400 {
                    try await Task.sleep(for: .milliseconds(40))
                }
            }

            let fraction = Double(file.framePosition) / Double(max(file.length, 1))
            await MainActor.run { progress(fraction) }
        }

        for continuation in continuations.values { continuation.finish() }
        continuations = [:]
        var failures: [String] = []
        for transcriber in transcribers {
            _ = await withTimeout(.seconds(30), operation: { await transcriber.finish() })
            if let failure = await transcriber.failure {
                failures.append("The \(transcriber.kind.speakerLabel) channel stopped transcribing: \(failure)")
            }
        }
        return failures
    }
}
