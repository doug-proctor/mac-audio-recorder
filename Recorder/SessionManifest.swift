//
//  SessionManifest.swift
//  Recorder
//

import AVFoundation
import Foundation

/// A record of a recording in progress, written to disk beside the output.
///
/// The per-stream files are kept when a session does not finish, but on their
/// own they are not enough to rebuild the output: the segment start times and
/// formats live only in memory. This writes them down as they happen, so a
/// session interrupted by a force quit or a power cut can still be completed
/// exactly rather than approximately.
nonisolated struct SessionManifest: Codable, Sendable, Identifiable, Equatable {
    let outputPath: String
    let startedAt: Date
    var microphone: [RecordedSegment] = []
    var system: [RecordedSegment] = []
    /// Absent in manifests written before there were two modes. Those were all
    /// conversations, which is what an unreadable value falls back to.
    private var modeName: String?

    init(outputPath: String, startedAt: Date, mode: RecordingMode) {
        self.outputPath = outputPath
        self.startedAt = startedAt
        self.modeName = mode.rawValue
    }

    /// Which mixdown finishes this recording.
    var mode: RecordingMode {
        modeName.flatMap(RecordingMode.init(rawValue:)) ?? .conversation
    }

    var id: String { outputPath }
    var outputURL: URL { URL(fileURLWithPath: outputPath) }
    var name: String { outputURL.lastPathComponent }
    var allSegments: [RecordedSegment] { microphone + system }

    static func url(for output: URL) -> URL {
        output.deletingPathExtension().appendingPathExtension("session.json")
    }

    var manifestURL: URL { Self.url(for: outputURL) }

    /// True when the files this manifest points at are still on disk.
    var isRecoverable: Bool {
        !allSegments.isEmpty
            && allSegments.allSatisfy { FileManager.default.fileExists(atPath: $0.url.path) }
    }

    /// Length of the longest stream, for showing the user what they would get.
    var duration: TimeInterval {
        allSegments.reduce(0) { longest, segment in
            guard let file = try? AVAudioFile(forReading: segment.url), file.length > 0 else {
                return longest
            }
            return max(longest, segment.startSeconds + Double(file.length) / file.fileFormat.sampleRate)
        }
    }

    func save() {
        guard let data = try? JSONEncoder().encode(self) else { return }
        try? data.write(to: manifestURL, options: .atomic)
    }

    func removeFiles() {
        for segment in allSegments {
            try? FileManager.default.removeItem(at: segment.url)
        }
        try? FileManager.default.removeItem(at: manifestURL)
    }

    static func load(_ url: URL) -> SessionManifest? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(SessionManifest.self, from: data)
    }
}

/// A pending recovery, with its length worked out once. Reading the length
/// means opening the audio files, which must not happen on every redraw.
nonisolated struct RecoveryOffer: Sendable, Identifiable, Equatable {
    let manifest: SessionManifest
    let duration: TimeInterval

    var id: String { manifest.id }
    var name: String { manifest.name }
    var startedAt: Date { manifest.startedAt }
}

/// Remembers where unfinished sessions live, so they can be found at launch.
///
/// The entry is written when recording starts, before anything can go wrong,
/// and removed only once the output has been written.
nonisolated enum SessionRegistry {
    private static let key = "unfinishedSessionManifests"

    static func register(_ manifest: SessionManifest) {
        var paths = stored()
        let path = manifest.manifestURL.path
        if !paths.contains(path) { paths.append(path) }
        UserDefaults.standard.set(paths, forKey: key)
    }

    static func unregister(_ manifest: SessionManifest) {
        let path = manifest.manifestURL.path
        UserDefaults.standard.set(stored().filter { $0 != path }, forKey: key)
    }

    /// Sessions that did not finish and whose files are still present.
    /// Entries whose files have gone are forgotten rather than reported.
    static func pending() -> [SessionManifest] {
        var keep: [String] = []
        var found: [SessionManifest] = []
        for path in stored() {
            guard let manifest = SessionManifest.load(URL(fileURLWithPath: path)),
                  manifest.isRecoverable
            else {
                try? FileManager.default.removeItem(at: URL(fileURLWithPath: path))
                continue
            }
            keep.append(path)
            found.append(manifest)
        }
        UserDefaults.standard.set(keep, forKey: key)
        return found
    }

    private static func stored() -> [String] {
        UserDefaults.standard.stringArray(forKey: key) ?? []
    }
}
