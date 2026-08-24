//
//  CaptureController.swift
//  Recorder
//

import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation
import OSLog
import ScreenCaptureKit

nonisolated enum CaptureError: LocalizedError {
    case screenRecordingDenied
    case microphoneDenied
    case noDisplay

    var errorDescription: String? {
        switch self {
        case .screenRecordingDenied:
            """
            Recorder needs Screen Recording permission to capture the call audio. \
            Approve it in System Settings → Privacy & Security → Screen & System \
            Audio Recording, then quit and reopen this app.
            """
        case .microphoneDenied:
            """
            Recorder needs Microphone permission to capture your side of the \
            conversation. Approve it in System Settings → Privacy & Security → \
            Microphone.
            """
        case .noDisplay:
            "No display was found. ScreenCaptureKit needs one display to attach the audio tap to."
        }
    }
}

/// Everything one finished capture produced, including the counters, which
/// must be read before the writers are released.
nonisolated struct CaptureOutcome: Sendable {
    /// False in System Audio mode, where there was no microphone writer and so
    /// nothing to report about one.
    var capturedMicrophone = false
    var microphoneSegments: [RecordedSegment] = []
    var systemSegments: [RecordedSegment] = []
    var microphoneStats = StreamStats()
    var systemStats = StreamStats()
}

/// Owns the `SCStream` and the two writers hanging off it.
///
/// System audio and the microphone arrive as two separate stream outputs, each
/// on its own queue. They are never merged here — keeping them apart for the
/// whole recording is what gives the transcript its speaker labels later.
@MainActor
final class CaptureController: NSObject, SCStreamDelegate {
    private(set) var microphone: StreamWriter?
    private(set) var system: StreamWriter?

    var onStreamFailure: (@MainActor (any Error) -> Void)?

    private let log = Logger(subsystem: "com.dougproctor.recorder", category: "capture")

    /// `configureWriters` runs after the writers exist but before any audio
    /// flows, which is the only safe window to attach transcription. It is
    /// handed only the writers this mode created.
    func start(
        mode: RecordingMode,
        baseURL: URL,
        timeline: SessionTimeline,
        configureWriters: ([StreamWriter]) async -> Void = { _ in }
    ) async throws {
        try await Self.ensurePermissions(microphone: mode.capturesMicrophone)

        let content = try await SCShareableContent.excludingDesktopWindows(
            false, onScreenWindowsOnly: false
        )
        guard let display = content.displays.first else { throw CaptureError.noDisplay }

        let configuration = SCStreamConfiguration()
        configuration.capturesAudio = true
        configuration.sampleRate = Int(Mixdown.sampleRate)
        configuration.channelCount = 2
        configuration.excludesCurrentProcessAudio = true
        configuration.captureMicrophone = mode.capturesMicrophone
        if mode.capturesMicrophone {
            // Set the device explicitly. Apple documents no behaviour for
            // leaving this nil, and the microphone stream ignores the sample
            // rate and channel count above regardless — it arrives in the
            // device's own format, which is why the writers segment on format
            // change.
            let inputDevice = AVCaptureDevice.default(for: .audio)
            configuration.microphoneCaptureDeviceID = inputDevice?.uniqueID
            log.notice(
                """
                microphone device: \(inputDevice?.localizedName ?? "none found", privacy: .public) \
                id \(inputDevice?.uniqueID ?? "nil", privacy: .public)
                """
            )
        }
        // The video path cannot be switched off, so make it as small and as
        // infrequent as the API allows. No video output is ever added.
        configuration.width = 2
        configuration.height = 2
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        configuration.queueDepth = 6

        let system = StreamWriter(
            kind: .system, outputType: .audio, baseURL: baseURL, timeline: timeline
        )
        let microphone = mode.capturesMicrophone
            ? StreamWriter(kind: .microphone, outputType: .microphone, baseURL: baseURL, timeline: timeline)
            : nil

        await configureWriters([microphone, system].compactMap(\.self))

        let filter = SCContentFilter(display: display, excludingWindows: [])
        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        try stream.addStreamOutput(system, type: .audio, sampleHandlerQueue: system.queue)
        if let microphone {
            try stream.addStreamOutput(microphone, type: .microphone, sampleHandlerQueue: microphone.queue)
        }
        try await stream.startCapture()

        self.stream = stream
        self.system = system
        self.microphone = microphone
    }

    func stop() async -> CaptureOutcome {
        if let stream {
            // If replayd has died, this call may never return. The audio is
            // already on disk, so a stuck daemon must not cost the recording.
            let box = StreamBox(stream: stream)
            let stopped = await withTimeout(.seconds(5)) {
                do {
                    try await box.stop()
                    return true
                } catch {
                    return false
                }
            }
            if stopped == nil {
                log.error("stopCapture did not return within 5s; carrying on without it")
            }
        }
        stream = nil

        // Drain each writer on its own queue rather than blocking the main
        // actor on a dispatch queue that may be mid-write.
        var outcome = CaptureOutcome()
        outcome.capturedMicrophone = microphone != nil
        outcome.microphoneSegments = await drain(microphone)
        outcome.systemSegments = await drain(system)
        // Read the counters before letting the writers go, not after.
        outcome.microphoneStats = microphone?.snapshot ?? StreamStats()
        outcome.systemStats = system?.snapshot ?? StreamStats()
        microphone = nil
        system = nil

        if outcome.capturedMicrophone {
            log.notice("microphone: \(String(describing: outcome.microphoneStats), privacy: .public)")
        }
        log.notice("system audio: \(String(describing: outcome.systemStats), privacy: .public)")
        return outcome
    }

    /// How long ago each stream last delivered a buffer, in seconds.
    func secondsSinceLastBuffer() -> (microphone: Double?, system: Double?) {
        let now = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        func age(_ writer: StreamWriter?) -> Double? {
            guard let last = writer?.snapshot.lastBufferHostSeconds else { return nil }
            return now - last
        }
        return (age(microphone), age(system))
    }

    // MARK: SCStreamDelegate

    nonisolated func stream(_ stream: SCStream, didStopWithError error: any Error) {
        Task { @MainActor in self.onStreamFailure?(error) }
    }

    // MARK: Private

    private var stream: SCStream?

    /// `SCStream` is not `Sendable`. Stopping it from the timeout task is safe
    /// because nothing else touches it once shutdown has begun, and keeping the
    /// call inside the box means the stream itself never crosses actors.
    private nonisolated struct StreamBox: @unchecked Sendable {
        let stream: SCStream
        func stop() async throws { try await stream.stopCapture() }
    }

    private func drain(_ writer: StreamWriter?) async -> [RecordedSegment] {
        guard let writer else { return [] }
        return await withCheckedContinuation { continuation in
            writer.queue.async {
                continuation.resume(returning: writer.finish())
            }
        }
    }

    /// System Audio mode never opens the microphone, so it never asks for it.
    private static func ensurePermissions(microphone: Bool) async throws {
        guard CGPreflightScreenCaptureAccess() else {
            CGRequestScreenCaptureAccess()
            throw CaptureError.screenRecordingDenied
        }
        guard microphone else { return }
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            break
        case .notDetermined:
            guard await AVCaptureDevice.requestAccess(for: .audio) else {
                throw CaptureError.microphoneDenied
            }
        default:
            throw CaptureError.microphoneDenied
        }
    }
}
