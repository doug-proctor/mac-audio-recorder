//
//  Transcript.swift
//  Recorder
//

import Foundation
import Observation

/// One settled utterance, placed on the session clock.
nonisolated struct TranscriptSegment: Sendable, Identifiable, Equatable {
    let id: UUID
    let speaker: AudioStreamKind
    let text: String
    let start: Double
    let end: Double

    init(id: UUID = UUID(), speaker: AudioStreamKind, text: String, start: Double, end: Double) {
        self.id = id
        self.speaker = speaker
        self.text = text
        self.start = start
        self.end = end
    }
}

/// What a transcriber reports, before it is decided whether to keep it.
nonisolated struct TranscriptUpdate: Sendable {
    let speaker: AudioStreamKind
    let text: String
    let start: Double
    let end: Double
    let isFinal: Bool
}

/// The merged transcript of both streams.
///
/// Only settled results go into `segments`. Volatile results are revised many
/// times a second and their ranges move, so each speaker gets a single slot for
/// the phrase currently in flight. Appending those to the array instead would
/// invalidate the whole view thirty times a second.
@Observable
final class Transcript {
    private(set) var segments: [TranscriptSegment] = []
    private(set) var inFlight: [AudioStreamKind: String] = [:]
    private(set) var persistError: String?

    /// Where settled text is mirrored to as it arrives.
    @ObservationIgnored private var destination: URL?

    var isEmpty: Bool { segments.isEmpty && inFlight.values.allSatisfy(\.isEmpty) }

    func clear() {
        segments = []
        inFlight = [:]
        persistError = nil
    }

    /// Starts mirroring settled text to disk as it arrives.
    ///
    /// Until this existed the transcript lived only in memory until Stop, so
    /// anything that killed the app took the whole transcript with it while
    /// leaving the audio intact. The more valuable artifact was the more
    /// fragile one.
    func beginPersisting(to url: URL) {
        destination = url
        persist()
    }

    func endPersisting() {
        destination = nil
    }

    /// Rewrites the whole file rather than appending.
    ///
    /// Settled results from the two streams arrive out of order relative to
    /// each other and are inserted by start time, so appending would put lines
    /// in the wrong order. The file is a few tens of kilobytes even after an
    /// hour, so rewriting it every couple of seconds costs nothing.
    private func persist() {
        guard let destination, !segments.isEmpty else { return }
        do {
            try (plainText + "\n").write(to: destination, atomically: true, encoding: .utf8)
            persistError = nil
        } catch {
            persistError = error.localizedDescription
        }
    }

    func apply(_ update: TranscriptUpdate) {
        let text = update.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard update.isFinal else {
            // Volatile results arrive many times a second and often repeat.
            // Only republishing real changes keeps SwiftUI from redrawing the
            // whole transcript on every one.
            if inFlight[update.speaker] != text { inFlight[update.speaker] = text }
            return
        }
        inFlight[update.speaker] = ""
        guard !text.isEmpty else { return }
        insert(
            TranscriptSegment(
                speaker: update.speaker, text: text, start: update.start, end: update.end
            )
        )
        persist()
    }

    /// Settled results from the two streams arrive interleaved and out of order
    /// relative to each other, so this inserts by start time rather than
    /// appending. Overlaps are normal — two people do talk at once.
    private func insert(_ segment: TranscriptSegment) {
        var index = segments.count
        while index > 0, segments[index - 1].start > segment.start {
            index -= 1
        }
        segments.insert(segment, at: index)
    }

    /// Everything settled at or after `seconds`, formatted for a prompt.
    func text(from seconds: Double) -> String {
        segments
            .filter { $0.end >= seconds }
            .map { "\($0.speaker.speakerLabel): \($0.text)" }
            .joined(separator: "\n")
    }

    var plainText: String {
        segments.map { segment in
            "[\(Self.timestamp(segment.start))] \(segment.speaker.speakerLabel): \(segment.text)"
        }
        .joined(separator: "\n")
    }

    func write(to url: URL) throws {
        guard !segments.isEmpty else { return }
        try (plainText + "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    static func timestamp(_ seconds: Double) -> String {
        let total = Int(seconds.rounded(.down))
        return String(format: "%02d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
    }
}
