//
//  RecordingSession.swift
//  Recorder
//

import AVFoundation
import AppKit
import Foundation
import Observation
import OSLog
import Speech
import UniformTypeIdentifiers

/// Drives one recording from start to finished file.
@Observable
final class RecordingSession {
    enum Phase: Equatable {
        case idle
        case preparing
        case recording
        case finishing(String)
        case failed(String)

        var isRecording: Bool { self == .recording }
        var isBusy: Bool {
            switch self {
            case .preparing, .finishing: true
            case .idle, .recording, .failed: false
            }
        }
    }

    /// How often the meters are redrawn.
    private static let meterInterval = Duration.milliseconds(33)
    /// How much of a bar drains per redraw when a stream goes quiet.
    private static let meterDecay: Double = 0.05
    /// Amplitudes below this are drawn as an empty bar.
    private static let meterFloorInDecibels: Double = -60
    /// A stream silent for this long is reported, because silence the user does
    /// not know about is the worst outcome this app can produce.
    private static let deadStreamWarning: Double = 5
    /// Peak disk use is about 1.7 GB per hour across the temporary files and
    /// the finished one, so refuse to start without real headroom.
    private static let requiredFreeBytes: Int64 = 3_000_000_000

    /// Nil until the user picks a mode, which is the first thing the app asks.
    private(set) var mode: RecordingMode?
    private(set) var phase: Phase = .idle
    private(set) var elapsed: TimeInterval = 0
    /// The two meters, named for the channels they end up in. In Conversation
    /// mode that is your microphone and the call; in System Audio mode it is
    /// the left and right of what is playing.
    private(set) var meterLeft: Double = 0
    private(set) var meterRight: Double = 0
    private(set) var lastOutputURL: URL?
    private(set) var notice: String?
    var errorMessage: String?

    let assets = SpeechAssets()
    let transcript = Transcript()
    let coverage = CoverageMonitor()
    let offline = OfflineTranscription()
    /// Recordings that never got as far as being mixed.
    private(set) var pendingRecoveries: [RecoveryOffer] = []
    private(set) var lastTranscriptURL: URL?

    @ObservationIgnored private let capture = CaptureController()
    @ObservationIgnored private let log = Logger(subsystem: "com.dougproctor.recorder", category: "session")
    @ObservationIgnored private var timeline = SessionTimeline()
    @ObservationIgnored private var meterTask: Task<Void, Never>?
    @ObservationIgnored private var activity: (any NSObjectProtocol)?
    @ObservationIgnored private var startedAt: Date?
    @ObservationIgnored private var outputURL: URL?
    @ObservationIgnored private var transcribers: [StreamTranscriber] = []
    @ObservationIgnored private var manifest: SessionManifest?
    /// Warnings raised during a recording that stay on screen until it ends.
    /// The meter loop rewrites `notice` 30 times a second for the dead-stream
    /// check, and used to wipe these the moment they were set.
    @ObservationIgnored private var standingNotices: [String] = []

    init() {
        capture.onStreamFailure = { [weak self] error in
            guard let self else { return }
            self.errorMessage = error.localizedDescription
            Task { await self.stop() }
        }
    }

    /// Run once at launch, before a mode has been picked.
    func prepareLaunch() {
        refreshRecoveries()
    }

    /// Picks the mode and, for Conversation, starts fetching the speech model.
    /// Downloading it must never be something the user waits for at Record, and
    /// System Audio mode never needs it at all.
    func choose(_ mode: RecordingMode) {
        guard !phase.isRecording, !phase.isBusy else { return }
        self.mode = mode
        errorMessage = nil
        notice = nil
        guard mode.transcribes else { return }
        Task { await assets.prepare() }
    }

    /// Back to the mode picker. Only offered when nothing is in flight.
    func clearMode() {
        guard !phase.isRecording, !phase.isBusy else { return }
        mode = nil
        errorMessage = nil
        notice = nil
    }

    // MARK: Interrupted sessions

    func refreshRecoveries() {
        pendingRecoveries = SessionRegistry.pending().map {
            RecoveryOffer(manifest: $0, duration: $0.duration)
        }
    }

    /// Runs the mixdown that never happened, from the manifest written while
    /// the recording was still going.
    func recover(_ manifest: SessionManifest) async {
        guard !phase.isRecording, !phase.isBusy else { return }
        phase = .finishing("Finishing the interrupted recording")
        let report: @Sendable (String) -> Void = { [weak self] message in
            Task { @MainActor in self?.phase = .finishing(message) }
        }
        do {
            let result: MixdownResult
            switch manifest.mode {
            case .systemAudio:
                result = try await Mixdown.runStereo(
                    system: manifest.system, to: manifest.outputURL, progress: report
                )
            case .conversation:
                result = try await Mixdown.run(
                    microphone: manifest.microphone,
                    system: manifest.system,
                    to: manifest.outputURL,
                    progress: report
                )
            }
            manifest.removeFiles()
            SessionRegistry.unregister(manifest)
            lastOutputURL = result.url
            elapsed = result.duration
            phase = .idle
        } catch {
            errorMessage = error.localizedDescription
            phase = .failed("Could not finish that recording")
        }
        refreshRecoveries()
    }

    func discard(_ manifest: SessionManifest) {
        manifest.removeFiles()
        SessionRegistry.unregister(manifest)
        refreshRecoveries()
    }

    /// Called when the app is asked to quit while a recording is in progress.
    /// Runs the normal stop so the mixed file and transcript still get written.
    func finishBeforeTerminating() async {
        if phase.isRecording {
            await stop()
        }
    }

    func toggle() async {
        if phase.isRecording {
            await stop()
        } else if !phase.isBusy {
            await start()
        }
    }

    // MARK: Start

    private func start() async {
        guard let mode else { return }
        errorMessage = nil
        notice = nil
        phase = .preparing

        guard let url = askWhereToSave(for: mode) else {
            phase = .idle
            return
        }
        guard hasRoom(near: url) else {
            phase = .idle
            errorMessage = "Less than 3 GB free on that volume. An hour of recording needs about 1.7 GB."
            return
        }

        timeline = SessionTimeline()
        outputURL = url
        standingNotices = []
        transcript.clear()
        transcribers = []
        // Cleared so a transcript from an earlier conversation is not shown
        // beside a System Audio recording that never produced one.
        lastTranscriptURL = nil

        // Written before anything can go wrong, so a force quit or a power cut
        // still leaves enough on disk to finish the job later.
        let session = SessionManifest(outputPath: url.path, startedAt: Date(), mode: mode)
        manifest = session
        session.save()
        SessionRegistry.register(session)

        // Only set up if the mode asks for a transcript and the model is
        // already in place. A missing model means no transcript, never a
        // failed recording.
        var format: AVAudioFormat?
        if mode.transcribes {
            transcript.beginPersisting(to: url.deletingPathExtension().appendingPathExtension("txt"))
            if assets.readiness.isReady, let locale = assets.locale {
                format = await StreamTranscriber.analyzerFormat(locale: locale)
                if format == nil {
                    addStandingNotice("The speech model reported no usable audio format. Recording without a transcript.")
                }
            }
        }

        do {
            try await capture.start(mode: mode, baseURL: url, timeline: timeline) { [weak self] writers in
                guard let self, let format, let locale = self.assets.locale else { return }
                for writer in writers {
                    let transcriber = StreamTranscriber(kind: writer.kind, locale: locale)
                    do {
                        let label = writer.kind.speakerLabel
                        let continuation = try await transcriber.start { update in
                            Task { @MainActor in self.transcript.apply(update) }
                        } onFailure: { reason in
                            Task { @MainActor in
                                self.addStandingNotice(
                                    "Transcription of \(label) stopped: \(reason). The audio is still being recorded; use Transcribe a file… afterwards"
                                )
                            }
                        }
                        writer.queue.sync {
                            writer.attachTranscription(format: format, continuation: continuation)
                        }
                        self.transcribers.append(transcriber)
                    } catch {
                        // A second analyser can exceed the system limit. Losing
                        // one stream's transcript must not lose the recording.
                        self.addStandingNotice("Live transcription unavailable for \(writer.kind.speakerLabel): \(error.localizedDescription)")
                        self.log.error("transcriber \(writer.kind.rawValue, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
                    }
                }
            }
        } catch {
            phase = .idle
            errorMessage = error.localizedDescription
            return
        }

        // A 60-minute recording with no keyboard input would otherwise be cut
        // short by idle sleep or App Nap.
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled],
            reason: "Recording audio"
        )

        startedAt = Date()
        elapsed = 0
        meterLeft = 0
        meterRight = 0
        phase = .recording
        startMeters()
        if mode.transcribes {
            coverage.start(watching: transcript)
        }
    }

    // MARK: Stop

    private func stop() async {
        guard phase.isRecording else { return }
        phase = .finishing("Stopping capture")
        coverage.stop()
        meterTask?.cancel()
        meterTask = nil
        meterLeft = 0
        meterRight = 0

        let outcome = await capture.stop()

        if !transcribers.isEmpty {
            phase = .finishing("Finishing the transcript")
            // Every transcriber must flush before mixing, or the last utterance
            // of the conversation is lost. Bounded, because an analyser whose
            // daemon has died will never finish.
            for transcriber in transcribers {
                if await withTimeout(.seconds(10), operation: { await transcriber.finish() }) == nil {
                    log.error("a transcriber did not finish within 10s; carrying on")
                    appendNotice("The transcript may be missing its last few seconds")
                }
            }
            transcribers = []
        }

        if let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        }

        if var current = manifest {
            current.microphone = outcome.microphoneSegments
            current.system = outcome.systemSegments
            manifest = current
            current.save()
        }

        for line in timeline.diagnosticReport { log.notice("timeline: \(line, privacy: .public)") }
        reportWriteProblems(outcome)

        guard let output = outputURL else {
            phase = .idle
            return
        }

        if mode?.transcribes == true {
            let transcriptURL = output.deletingPathExtension().appendingPathExtension("txt")
            transcript.endPersisting()
            do {
                try transcript.write(to: transcriptURL)
                lastTranscriptURL = transcript.segments.isEmpty ? nil : transcriptURL
            } catch {
                appendNotice("Could not write the transcript: \(error.localizedDescription)")
            }
        }

        let report: @Sendable (String) -> Void = { [weak self] message in
            Task { @MainActor in self?.phase = .finishing(message) }
        }
        do {
            let result: MixdownResult
            switch mode ?? .conversation {
            case .systemAudio:
                result = try await Mixdown.runStereo(
                    system: outcome.systemSegments, to: output, progress: report
                )
            case .conversation:
                result = try await Mixdown.run(
                    microphone: outcome.microphoneSegments,
                    system: outcome.systemSegments,
                    to: output,
                    progress: report
                )
            }
            // Only now are the per-stream files and the manifest disposable.
            // If anything above threw they stay on disk, and the app offers to
            // finish the job on next launch.
            manifest?.removeFiles()
            if let manifest { SessionRegistry.unregister(manifest) }
            manifest = nil
            lastOutputURL = result.url
            elapsed = result.duration
            phase = .idle
        } catch {
            errorMessage = "\(error.localizedDescription) The per-stream files were kept next to the output."
            phase = .failed("Mixdown failed")
        }
    }

    private func reportWriteProblems(_ outcome: CaptureOutcome) {
        var problems: [String] = []
        var streams = [
            (outcome.capturedMicrophone ? "Call audio" : "System audio",
             outcome.systemStats, outcome.systemSegments),
        ]
        if outcome.capturedMicrophone {
            streams.insert(
                ("Microphone", outcome.microphoneStats, outcome.microphoneSegments), at: 0
            )
        }
        for (label, stats, segments) in streams {
            if stats.buffersReceived == 0 {
                problems.append("\(label): ScreenCaptureKit delivered nothing at all")
            } else if segments.isEmpty {
                problems.append(
                    "\(label): \(stats.buffersReceived) buffers arrived but none were written"
                    + (stats.rejection.map { " (\($0))" } ?? "")
                )
            }
            if let failure = stats.failureDescription {
                problems.append("\(label): \(failure)")
            }
            if let rejection = stats.rejection, !segments.isEmpty {
                problems.append("\(label): some buffers discarded (\(rejection))")
            }
            if stats.buffersDropped > 0 {
                problems.append("\(label): dropped \(stats.buffersDropped) overlapping buffers")
            }
            if stats.transcriptionDegraded {
                problems.append("\(label): transcription fell behind and stopped. The audio is complete")
            }
            log.notice(
                """
                \(label, privacy: .public): \(stats.buffersReceived) buffers, \
                format \(stats.arrivalFormat ?? "unknown", privacy: .public), \
                \(segments.count) segments, \(stats.framesPadded) frames padded
                """
            )
        }
        if !problems.isEmpty {
            appendNotice(problems.joined(separator: ". "))
            log.warning("capture problems: \(self.notice ?? "", privacy: .public)")
        }
    }

    // MARK: Meters and the dead-stream watchdog

    private func startMeters() {
        meterTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.meterInterval)
                guard let self, self.phase.isRecording else { return }
                self.tick()
            }
        }
    }

    private func tick() {
        if let startedAt {
            // Only publish whole seconds, so the clock does not redraw 30 times
            // a second and invalidate the view with it.
            let now = Date().timeIntervalSince(startedAt)
            if Int(now) != Int(elapsed) { elapsed = now }
        }

        // In Conversation mode the two bars are the two capture streams. In
        // System Audio mode there is only one stream, so they are its own two
        // channels instead.
        let system = capture.system?.takeLevels() ?? AudioLevels()
        let left: Float
        let right: Float
        if mode?.capturesMicrophone == true {
            left = (capture.microphone?.takeLevels() ?? AudioLevels()).peak
            right = system.peak
        } else {
            left = system.left
            right = system.right
        }
        meterLeft = max(Self.meterFill(for: left), meterLeft - Self.meterDecay)
        meterRight = max(Self.meterFill(for: right), meterRight - Self.meterDecay)

        updateManifest()

        let age = capture.secondsSinceLastBuffer()
        var dead: [String] = []
        if let micAge = age.microphone, micAge > Self.deadStreamWarning { dead.append("microphone") }
        if let systemAge = age.system, systemAge > Self.deadStreamWarning {
            dead.append(mode?.capturesMicrophone == true ? "call audio" : "system audio")
        }
        var lines = standingNotices
        if !dead.isEmpty { lines.append("No \(dead.joined(separator: " or ")) for over 5 seconds") }
        let next = lines.isEmpty ? nil : lines.joined(separator: ". ") + "."
        // Only publish real changes, so the view is not invalidated every tick.
        if notice != next { notice = next }
    }

    /// Keeps a warning on screen for the rest of the recording.
    private func addStandingNotice(_ message: String) {
        standingNotices.append(message)
        appendNotice(message)
    }

    /// Adds to whatever is already showing instead of replacing it.
    private func appendNotice(_ message: String) {
        let trimmed = message.hasSuffix(".") ? String(message.dropLast()) : message
        let existing = notice.map { $0.hasSuffix(".") ? String($0.dropLast()) : $0 }
        notice = [existing, trimmed].compactMap(\.self).joined(separator: ". ") + "."
    }

    /// Keeps the on-disk manifest in step with the segments actually open.
    /// Only writes when something has changed, which is rare.
    private func updateManifest() {
        guard var current = manifest else { return }
        let microphone = capture.microphone?.recordedSegments ?? []
        let system = capture.system?.recordedSegments ?? []
        guard microphone != current.microphone || system != current.system else { return }
        current.microphone = microphone
        current.system = system
        manifest = current
        current.save()
    }

    /// Turns a raw amplitude into a 0-to-1 bar fill on a decibel scale. A linear
    /// scale would leave normal speech sitting near the left end.
    private static func meterFill(for peak: Float) -> Double {
        guard peak > 0 else { return 0 }
        let decibels = 20 * log10(Double(peak))
        return min(1, max(0, (decibels - meterFloorInDecibels) / -meterFloorInDecibels))
    }

    // MARK: Files

    private func askWhereToSave(for mode: RecordingMode) -> URL? {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.wav]
        panel.canCreateDirectories = true
        panel.title = "Save Recording"
        panel.message = mode.savePanelMessage
        panel.prompt = "Record"
        panel.nameFieldStringValue = Self.suggestedFileName(for: mode)
        NSApp.activate(ignoringOtherApps: true)
        return panel.runModal() == .OK ? panel.url : nil
    }

    private static func suggestedFileName(for mode: RecordingMode) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return "\(mode.fileNamePrefix) \(formatter.string(from: Date())).wav"
    }

    private func hasRoom(near url: URL) -> Bool {
        let directory = url.deletingLastPathComponent()
        let values = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        guard let available = values?.volumeAvailableCapacityForImportantUsage else { return true }
        return available > Self.requiredFreeBytes
    }
}
