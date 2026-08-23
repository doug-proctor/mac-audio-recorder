//
//  SystemAudioRecorder.swift
//  Recorder
//

import Accelerate
import AVFoundation
import AppKit
import CoreGraphics
import CoreMedia
import Observation
import ScreenCaptureKit
import Synchronization
import UniformTypeIdentifiers

// MARK: - Errors

enum RecorderError: LocalizedError {
    case noDisplay
    case unsupportedFormat(AVAudioFormat)

    var errorDescription: String? {
        switch self {
        case .noDisplay:
            return "No display was found. ScreenCaptureKit needs one display to attach the audio tap to."
        case .unsupportedFormat(let format):
            return "System audio arrived in an unexpected format (\(format)). Expected 32-bit float, non-interleaved."
        }
    }
}

// MARK: - Levels

/// The loudest sample seen on each channel over some span of time, as a raw
/// amplitude where 1.0 is full scale.
nonisolated struct AudioLevels: Sendable {
    var left: Float = 0
    var right: Float = 0
}

// MARK: - Crash safety

/// Keeps a half-finished recording playable.
///
/// `AVAudioFile` writes its header up front with the RIFF and data chunk sizes
/// left at zero, and only fills them in when it closes. If the app crashes or
/// is force quit, both stay at zero and every player reports a file of zero
/// seconds, even though all the audio is on disk.
///
/// This rewrites those two fields periodically from the file's real length on
/// disk, through a second file descriptor. It costs eight bytes per update and
/// never touches the audio. `AVAudioFile` still writes the correct values when
/// it closes normally, so this only matters when that never happens.
nonisolated final class WAVHeaderPatcher {
    private let handle: FileHandle
    private let dataChunkOffset: UInt64
    private let bytesPerFrame: UInt64

    /// Fails if the header is not on disk yet, or is not a WAV this understands.
    init?(url: URL, bytesPerFrame: UInt32) {
        guard bytesPerFrame > 0, let handle = try? FileHandle(forUpdating: url) else { return nil }
        guard let offset = Self.findDataChunk(in: handle) else {
            try? handle.close()
            return nil
        }
        self.handle = handle
        self.dataChunkOffset = offset
        self.bytesPerFrame = UInt64(bytesPerFrame)
    }

    func update() {
        guard let end = try? handle.seekToEnd() else { return }
        let audioStart = dataChunkOffset + 8
        guard end > audioStart else { return }

        // Only claim whole frames. A partly flushed frame would decode as noise.
        let audioBytes = ((end - audioStart) / bytesPerFrame) * bytesPerFrame
        guard audioBytes > 0, audioStart + audioBytes <= UInt64(UInt32.max) else { return }

        write(UInt32(audioBytes), at: dataChunkOffset + 4)
        write(UInt32(audioStart + audioBytes - 8), at: 4)
    }

    func close() {
        try? handle.close()
    }

    // MARK: Private

    /// Walks the chunk list and returns the offset of the "data" chunk header.
    private static func findDataChunk(in handle: FileHandle) -> UInt64? {
        guard let end = try? handle.seekToEnd(), end >= 12 else { return nil }
        try? handle.seek(toOffset: 0)
        guard let riff = try? handle.read(upToCount: 12), riff.count == 12 else { return nil }
        let head = [UInt8](riff)
        guard tag(head, 0) == "RIFF", tag(head, 8) == "WAVE" else { return nil }

        var position: UInt64 = 12
        while position + 8 <= end {
            try? handle.seek(toOffset: position)
            guard let raw = try? handle.read(upToCount: 8), raw.count == 8 else { return nil }
            let bytes = [UInt8](raw)
            if tag(bytes, 0) == "data" { return position }

            let size = UInt32(bytes[4])
                | UInt32(bytes[5]) << 8
                | UInt32(bytes[6]) << 16
                | UInt32(bytes[7]) << 24
            guard size > 0 else { return nil }
            // Chunks are padded to an even length.
            position += 8 + UInt64(size) + UInt64(size & 1)
        }
        return nil
    }

    private static func tag(_ bytes: [UInt8], _ offset: Int) -> String {
        String(decoding: bytes[offset..<(offset + 4)], as: UTF8.self)
    }

    private func write(_ value: UInt32, at offset: UInt64) {
        let little = value.littleEndian
        let bytes = withUnsafeBytes(of: little) { Data($0) }
        try? handle.seek(toOffset: offset)
        try? handle.write(contentsOf: bytes)
    }
}

// MARK: - Audio sink

/// Writes system-audio sample buffers to a 16-bit WAV file and tracks peak levels.
///
/// ScreenCaptureKit delivers buffers on the queue passed to
/// `addStreamOutput(_:type:sampleHandlerQueue:)`, so this type is `nonisolated`.
/// That queue is serial, which is what keeps `AVAudioFile` access safe without
/// any extra locking. The peak levels are the one thing read from another
/// thread, so those sit behind a mutex.
nonisolated final class AudioSink: NSObject, SCStreamOutput, @unchecked Sendable {
    /// How much audio goes by between header updates. A crash costs at most
    /// this much playable time.
    private static let headerUpdateInterval: TimeInterval = 5

    private let url: URL
    private var file: AVAudioFile?
    private var failure: Error?
    private let peaks = Mutex(AudioLevels())

    private var patcher: WAVHeaderPatcher?
    private var framesUntilHeaderUpdate: AVAudioFramePosition = 0
    private var framesPerHeaderUpdate: AVAudioFramePosition = 0

    init(url: URL) {
        self.url = url
    }

    func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        guard type == .audio, failure == nil else { return }
        guard sampleBuffer.isValid, sampleBuffer.numSamples > 0 else { return }
        guard let description = sampleBuffer.formatDescription,
              description.mediaType == .audio,
              var asbd = description.audioStreamBasicDescription,
              let inputFormat = AVAudioFormat(streamDescription: &asbd)
        else { return }

        do {
            let file = try file ?? makeFile(matching: inputFormat)
            self.file = file
            try sampleBuffer.withAudioBufferList { list, _ in
                guard let buffer = AVAudioPCMBuffer(
                    pcmFormat: file.processingFormat,
                    bufferListNoCopy: list.unsafePointer
                ) else { return }
                recordPeaks(of: buffer)
                try file.write(from: buffer)
                countTowardsHeaderUpdate(buffer.frameLength)
            }
        } catch {
            failure = error
            // Release the file so the WAV header is finalised with what we got.
            closeFile()
        }
    }

    /// Returns the loudest sample seen on each channel since the last call, and
    /// resets the running peaks. Safe to call from any thread.
    func takeLevels() -> AudioLevels {
        peaks.withLock { current in
            defer { current = AudioLevels() }
            return current
        }
    }

    /// Closes the file and reports the first write error, if there was one.
    ///
    /// Call this on the sample handler queue.
    func finish() throws {
        closeFile()
        if let failure {
            self.failure = nil
            throw failure
        }
    }

    // MARK: Private

    private func closeFile() {
        // Releasing the file writes the real header. Only then is the patcher
        // no longer needed.
        file = nil
        patcher?.close()
        patcher = nil
    }

    private func countTowardsHeaderUpdate(_ frames: AVAudioFrameCount) {
        guard framesPerHeaderUpdate > 0 else { return }
        framesUntilHeaderUpdate -= AVAudioFramePosition(frames)
        guard framesUntilHeaderUpdate <= 0 else { return }
        framesUntilHeaderUpdate = framesPerHeaderUpdate

        // The header only reaches disk once writing starts, so the patcher
        // cannot be built until now. Keep trying if it is not ready yet.
        if patcher == nil, let file {
            patcher = WAVHeaderPatcher(
                url: url,
                bytesPerFrame: file.fileFormat.streamDescription.pointee.mBytesPerFrame
            )
        }
        patcher?.update()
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

    private func makeFile(matching inputFormat: AVAudioFormat) throws -> AVAudioFile {
        guard inputFormat.commonFormat == .pcmFormatFloat32, !inputFormat.isInterleaved else {
            throw RecorderError.unsupportedFormat(inputFormat)
        }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: inputFormat.sampleRate,
            AVNumberOfChannelsKey: inputFormat.channelCount,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        // The processing format matches what ScreenCaptureKit hands over, so
        // AVAudioFile does the float-to-16-bit conversion on every write.
        let file = try AVAudioFile(
            forWriting: url,
            settings: settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        framesPerHeaderUpdate = AVAudioFramePosition(
            inputFormat.sampleRate * Self.headerUpdateInterval
        )
        framesUntilHeaderUpdate = framesPerHeaderUpdate
        return file
    }
}

// MARK: - Recorder

@Observable
final class SystemAudioRecorder: NSObject, SCStreamDelegate {
    private static let sampleRate = 48_000
    private static let channelCount = 2

    /// How often the meter is redrawn.
    private static let meterInterval: TimeInterval = 1.0 / 30.0
    /// How much of the bar drains per redraw when the audio goes quiet. At 30
    /// redraws a second this empties a full bar in about two thirds of a second.
    private static let meterDecay: Double = 0.05
    /// Amplitudes below this are drawn as an empty bar.
    private static let meterFloorInDecibels: Double = -60

    private(set) var isRecording = false
    private(set) var elapsed: TimeInterval = 0
    private(set) var lastSavedURL: URL?
    /// Left and right meter fill, 0 to 1, already smoothed for display.
    private(set) var meterLeft: Double = 0
    private(set) var meterRight: Double = 0
    var errorMessage: String?

    @ObservationIgnored private var stream: SCStream?
    @ObservationIgnored private var sink: AudioSink?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var startedAt: Date?
    @ObservationIgnored private let sampleQueue = DispatchQueue(
        label: "com.dougproctor.recorder.samples",
        qos: .userInitiated
    )

    func toggle() async {
        if isRecording {
            await stop()
        } else {
            await start()
        }
    }

    func start() async {
        guard !isRecording else { return }
        errorMessage = nil

        guard CGPreflightScreenCaptureAccess() else {
            CGRequestScreenCaptureAccess()
            errorMessage = """
                Recorder needs Screen Recording permission to capture system audio. \
                Approve it in System Settings → Privacy & Security → Screen & System \
                Audio Recording, then quit and reopen this app.
                """
            return
        }

        guard let url = askWhereToSave() else { return }

        do {
            try await beginCapture(to: url)
        } catch {
            errorMessage = error.localizedDescription
            stream = nil
            sink = nil
        }
    }

    func stop() async {
        guard isRecording else { return }
        isRecording = false
        stopTimer()
        meterLeft = 0
        meterRight = 0

        if let stream {
            try? await stream.stopCapture()
        }
        stream = nil

        if let sink {
            do {
                try sampleQueue.sync { try sink.finish() }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
        sink = nil
    }

    // MARK: SCStreamDelegate

    nonisolated func stream(_ stream: SCStream, didStopWithError error: any Error) {
        Task { @MainActor in
            self.errorMessage = error.localizedDescription
            await self.stop()
        }
    }

    // MARK: Private

    private func beginCapture(to url: URL) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(
            false,
            onScreenWindowsOnly: false
        )
        guard let display = content.displays.first else { throw RecorderError.noDisplay }

        let configuration = SCStreamConfiguration()
        configuration.capturesAudio = true
        configuration.sampleRate = Self.sampleRate
        configuration.channelCount = Self.channelCount
        configuration.excludesCurrentProcessAudio = true
        // The video path cannot be switched off, so make it as small and as
        // infrequent as the API allows. No video output is ever added.
        configuration.width = 2
        configuration.height = 2
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        configuration.queueDepth = 6

        let filter = SCContentFilter(display: display, excludingWindows: [])
        let sink = AudioSink(url: url)
        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        try stream.addStreamOutput(sink, type: .audio, sampleHandlerQueue: sampleQueue)
        try await stream.startCapture()

        self.sink = sink
        self.stream = stream
        lastSavedURL = url
        startedAt = Date()
        elapsed = 0
        meterLeft = 0
        meterRight = 0
        isRecording = true
        startTimer()
    }

    private func askWhereToSave() -> URL? {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.wav]
        panel.canCreateDirectories = true
        panel.title = "Save Recording"
        panel.message = "Choose where to write the WAV file."
        panel.prompt = "Record"
        panel.nameFieldStringValue = Self.suggestedFileName()
        NSApp.activate(ignoringOtherApps: true)
        return panel.runModal() == .OK ? panel.url : nil
    }

    private static func suggestedFileName() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return "System Audio \(formatter.string(from: Date())).wav"
    }

    /// Turns a raw amplitude into a 0-to-1 bar fill on a decibel scale. A linear
    /// scale would leave normal listening levels sitting near the left end.
    private static func meterFill(for peak: Float) -> Double {
        guard peak > 0 else { return 0 }
        let decibels = 20 * log10(Double(peak))
        return min(1, max(0, (decibels - meterFloorInDecibels) / -meterFloorInDecibels))
    }

    private func startTimer() {
        timer = Timer.scheduledTimer(withTimeInterval: Self.meterInterval, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in self.tick() }
        }
    }

    private func tick() {
        guard let startedAt else { return }

        // Only publish whole seconds, so the clock does not redraw 30 times a second.
        let now = Date().timeIntervalSince(startedAt)
        if Int(now) != Int(elapsed) { elapsed = now }

        let peaks = sink?.takeLevels() ?? AudioLevels()
        meterLeft = max(Self.meterFill(for: peaks.left), meterLeft - Self.meterDecay)
        meterRight = max(Self.meterFill(for: peaks.right), meterRight - Self.meterDecay)
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }
}
