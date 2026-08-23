//
//  StreamTranscriber.swift
//  Recorder
//

import AVFoundation
import CoreMedia
import Foundation
import OSLog
import Speech

/// Transcribes one capture stream.
///
/// There is one of these per stream, and neither knows about the other. The
/// speaker label comes entirely from which stream the audio arrived on, which
/// is why the two are never merged before this point.
actor StreamTranscriber {
    /// Roughly how much audio may queue up waiting for the analyser. At about
    /// 100 buffers a second this is on the order of half a minute.
    static let queueDepth = 3_000

    let kind: AudioStreamKind

    private let transcriber: SpeechTranscriber
    private let analyzer: SpeechAnalyzer
    private let log = Logger(subsystem: "com.dougproctor.recorder", category: "transcribe")

    private var continuation: AsyncStream<AnalyzerInput>.Continuation?
    private var consumer: Task<Void, Never>?

    init(kind: AudioStreamKind, locale: Locale) {
        self.kind = kind
        self.transcriber = SpeechAssets.makeTranscriber(locale: locale)
        self.analyzer = SpeechAnalyzer(modules: [transcriber])
    }

    /// The audio format the analyser wants. Both streams must be converted to
    /// it; the analyser does no conversion of its own.
    static func analyzerFormat(locale: Locale) async -> AVAudioFormat? {
        let probe = SpeechAssets.makeTranscriber(locale: locale)
        return await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [probe])
    }

    /// Starts analysis and hands back the continuation the writer feeds.
    func start(onUpdate: @escaping @Sendable (TranscriptUpdate) -> Void) async throws
        -> AsyncStream<AnalyzerInput>.Continuation {
        let (stream, continuation) = AsyncStream.makeStream(
            of: AnalyzerInput.self,
            bufferingPolicy: .bufferingOldest(Self.queueDepth)
        )
        self.continuation = continuation

        let transcriber = self.transcriber
        let kind = self.kind
        let log = self.log
        consumer = Task {
            do {
                for try await result in transcriber.results {
                    onUpdate(
                        TranscriptUpdate(
                            speaker: kind,
                            text: String(result.text.characters),
                            start: result.range.start.seconds,
                            end: result.range.end.seconds,
                            isFinal: result.isFinal
                        )
                    )
                }
            } catch {
                log.error("\(kind.rawValue, privacy: .public) results ended: \(error.localizedDescription, privacy: .public)")
            }
        }

        try await analyzer.start(inputSequence: stream)
        return continuation
    }

    /// Closes the input and waits for the trailing results.
    ///
    /// The order matters. Finishing the continuation first tells the analyser
    /// no more audio is coming; finalising then flushes whatever it was still
    /// holding. Skipping the wait truncates the last utterance of the call,
    /// which is usually the part worth having.
    func finish() async {
        continuation?.finish()
        continuation = nil
        try? await analyzer.finalizeAndFinishThroughEndOfInput()
        await consumer?.value
        consumer = nil
    }
}
