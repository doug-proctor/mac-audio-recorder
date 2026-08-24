//
//  ContentView.swift
//  Recorder
//

import AppKit
import SwiftUI

struct ContentView: View {
    let session: RecordingSession

    var body: some View {
        VStack(spacing: 0) {
            // Shown on the picker as well, so an interrupted recording is
            // offered back before anything else is decided.
            if !session.pendingRecoveries.isEmpty {
                recoveryBanner
                Divider()
            }
            if let mode = session.mode {
                recorder(mode)
            } else {
                ModePicker(session: session)
            }
        }
        .frame(minWidth: session.mode == .conversation ? 760 : 420, minHeight: 480)
        .task { session.prepareLaunch() }
    }

    /// The recording screen. The guide and transcript only exist in
    /// Conversation mode, so in System Audio mode the controls are all there is.
    private func recorder(_ mode: RecordingMode) -> some View {
        VStack(spacing: 0) {
            if mode.transcribes {
                HStack(spacing: 0) {
                    leftColumn(mode).frame(width: 280)
                    Divider()
                    VStack(spacing: 0) {
                        GuidePanel(session: session)
                        Divider()
                        TranscriptPanel(session: session)
                    }
                }
            } else {
                leftColumn(mode)
                    .frame(maxWidth: 420)
                    .frame(maxWidth: .infinity)
            }
        }
    }

    private func leftColumn(_ mode: RecordingMode) -> some View {
        VStack(spacing: 0) {
            modeHeader(mode)
            Divider()
            controls(mode)
                .padding(20)
        }
    }

    private func modeHeader(_ mode: RecordingMode) -> some View {
        HStack(spacing: 6) {
            Image(systemName: mode.symbol).font(.caption).foregroundStyle(.secondary)
            Text(mode.title).font(.callout.weight(.medium))
            Spacer(minLength: 8)
            Button("Change") { session.clearMode() }
                .buttonStyle(.link).font(.caption)
                .disabled(session.phase.isRecording || session.phase.isBusy)
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
    }

    /// Recordings whose mixdown never ran. The audio is on disk and complete;
    /// only the last step is missing.
    private var recoveryBanner: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(session.pendingRecoveries) { offer in
                HStack(spacing: 10) {
                    Image(systemName: "arrow.uturn.backward.circle.fill")
                        .foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Unfinished recording: \(offer.name)")
                            .font(.callout)
                        Text("\(Self.minutes(offer.duration)) captured on \(offer.startedAt.formatted(date: .abbreviated, time: .shortened)). The audio is complete; it was never combined.")
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    Button("Finish") { Task { await session.recover(offer.manifest) } }
                        .disabled(session.phase.isBusy || session.phase.isRecording)
                    Button("Discard") { session.discard(offer.manifest) }
                        .disabled(session.phase.isBusy || session.phase.isRecording)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.10))
    }

    static func minutes(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        if total < 60 { return "\(total) seconds" }
        return "\(total / 60) min \(total % 60) sec"
    }

    // MARK: Left column

    private func controls(_ mode: RecordingMode) -> some View {
        VStack(spacing: 16) {
            Text(elapsedText)
                .font(.system(size: 42, weight: .regular, design: .monospaced))
                .monospacedDigit()
                .contentTransition(.numericText())
                .foregroundStyle(session.phase.isRecording ? Color.red : Color.primary)

            VStack(spacing: 6) {
                LevelMeter(label: mode.meterLabels.0, level: session.meterLeft)
                LevelMeter(label: mode.meterLabels.1, level: session.meterRight)
            }
            .opacity(session.phase.isRecording ? 1 : 0.4)

            Button {
                Task { await session.toggle() }
            } label: {
                Label(buttonTitle, systemImage: session.phase.isRecording ? "stop.fill" : "record.circle")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .tint(session.phase.isRecording ? .red : .accentColor)
            .keyboardShortcut(.space, modifiers: [])
            .disabled(session.phase.isBusy)

            if case .finishing(let message) = session.phase {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("\(message)…").font(.caption).foregroundStyle(.secondary)
                }
            }

            if mode.transcribes, let summary = session.assets.readiness.summary {
                statusLine(summary, symbol: "waveform.badge.exclamationmark", tint: .secondary)
            }
            if let notice = session.notice {
                statusLine(notice, symbol: "exclamationmark.triangle.fill", tint: .orange)
            }
            if let message = session.errorMessage {
                statusLine(message, symbol: "xmark.octagon.fill", tint: .red)
            }

            Spacer()

            if !session.phase.isRecording {
                VStack(alignment: .leading, spacing: 4) {
                    if let url = session.lastOutputURL { fileRow(url, symbol: "waveform") }
                    if let url = session.lastTranscriptURL { fileRow(url, symbol: "doc.text") }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func statusLine(_ text: String, symbol: String, tint: Color) -> some View {
        Label(text, systemImage: symbol)
            .font(.caption)
            .foregroundStyle(tint)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func fileRow(_ url: URL, symbol: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: symbol).font(.caption2).foregroundStyle(.tertiary)
            Text(url.lastPathComponent)
                .font(.caption).lineLimit(1).truncationMode(.middle)
                .foregroundStyle(.secondary)
            Button("Show") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                .buttonStyle(.link).font(.caption)
        }
    }

    private var buttonTitle: String {
        switch session.phase {
        case .recording: "Stop"
        case .preparing: "Starting"
        case .finishing: "Finishing"
        case .idle, .failed: "Record"
        }
    }

    private var elapsedText: String {
        let total = Int(session.elapsed)
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        if hours > 0 { return String(format: "%d:%02d:%02d", hours, minutes, seconds) }
        return String(format: "%02d:%02d", minutes, seconds)
    }
}

// MARK: - Mode picker

/// The first thing the app shows. The choice decides what is captured, not
/// just what is displayed, so it is made before a recording starts.
struct ModePicker: View {
    let session: RecordingSession

    var body: some View {
        VStack(spacing: 20) {
            VStack(spacing: 4) {
                Text("What are you recording?").font(.title2.weight(.semibold))
                Text("You can change this later, but not while a recording is running.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(.top, 8)

            ForEach(RecordingMode.allCases) { mode in
                Button { session.choose(mode) } label: {
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: mode.symbol)
                            .font(.title2)
                            .frame(width: 30)
                            .foregroundStyle(Color.accentColor)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(mode.title).font(.headline)
                            Text(mode.summary)
                                .font(.caption).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .multilineTextAlignment(.leading)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .background(
                    RoundedRectangle(cornerRadius: 10).fill(.quaternary.opacity(0.5))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10).strokeBorder(.separator)
                )
                .disabled(session.phase.isBusy)
                .opacity(session.phase.isBusy ? 0.5 : 1)
            }

            if case .finishing(let message) = session.phase {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("\(message)…").font(.caption).foregroundStyle(.secondary)
                }
            }
            if let message = session.errorMessage {
                Label(message, systemImage: "xmark.octagon.fill")
                    .font(.caption).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)
        }
        .padding(24)
        .frame(maxWidth: 520)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

// MARK: - Discussion guide

struct GuidePanel: View {
    @Bindable var session: RecordingSession

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Discussion Guide").font(.headline)
                if session.coverage.isChecking {
                    ProgressView().controlSize(.small)
                }
                Spacer()
                if let guide = session.coverage.guide {
                    Text("\(guide.points.count - session.coverage.outstanding.count) of \(guide.points.count)")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("Reload") { session.coverage.reloadGuide() }
                        .buttonStyle(.link).font(.caption)
                }
                Button(session.coverage.guide == nil ? "Choose file…" : "Change…") {
                    session.coverage.chooseGuide()
                }
                .font(.caption)
                .disabled(session.phase.isRecording)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            Divider()

            if let guide = session.coverage.guide, !guide.points.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(guide.points) { point in
                            GuideRow(point: point, evidence: session.coverage.covered[point.id])
                        }
                    }
                    .padding(16)
                }
            } else {
                empty
            }

            if let status = session.coverage.status {
                Divider()
                Label(status, systemImage: "info.circle")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 16).padding(.vertical, 8)
            }
        }
        .frame(maxHeight: .infinity)
    }

    private var empty: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("No guide loaded.").foregroundStyle(.secondary)
            Text("Choose a plain text file with one point per line. Blank lines and lines starting with # are ignored.")
                .font(.caption).foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
            if !session.coverage.hasKey {
                Text("Ticking points off also needs an Anthropic API key in \(session.coverage.keyPath).")
                    .font(.caption).foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("While recording, the transcript is sent to Anthropic every 15 seconds to check which points you have covered.")
                .font(.caption).foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(16)
    }
}

struct GuideRow: View {
    let point: GuidePoint
    let evidence: String?

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: evidence == nil ? "circle" : "checkmark.circle.fill")
                .foregroundStyle(evidence == nil ? Color.secondary : Color.green)
            VStack(alignment: .leading, spacing: 2) {
                Text(point.text)
                    .strikethrough(evidence != nil, color: .secondary)
                    .foregroundStyle(evidence == nil ? Color.primary : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let evidence {
                    Text("“\(evidence)”")
                        .font(.caption).foregroundStyle(.tertiary).italic()
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
    }
}

// MARK: - Transcript

struct TranscriptPanel: View {
    let session: RecordingSession

    private var transcript: Transcript { session.transcript }
    private var assets: SpeechAssets { session.assets }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Transcript").font(.headline)
                Spacer()
                if !transcript.segments.isEmpty {
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(transcript.plainText, forType: .string)
                    }
                    .buttonStyle(.link).font(.caption)
                }
                Button("Transcribe a file…") {
                    session.offline.chooseFile(locale: assets.locale)
                }
                .font(.caption)
                .disabled(session.phase.isRecording || session.offline.isRunning || !assets.readiness.isReady)
            }
            .padding(.horizontal, 16).padding(.vertical, 10)

            offlineStatus

            Divider()

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(transcript.segments) { segment in
                            line(
                                speaker: segment.speaker,
                                time: Transcript.timestamp(segment.start),
                                text: segment.text,
                                settled: true
                            )
                            .id(segment.id)
                        }
                        ForEach(AudioStreamKind.allCases, id: \.self) { kind in
                            if let flight = transcript.inFlight[kind], !flight.isEmpty {
                                line(speaker: kind, time: nil, text: flight, settled: false)
                                    .id("inflight-\(kind.rawValue)")
                            }
                        }
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .onChange(of: transcript.segments.count) {
                    if let last = transcript.segments.last {
                        withAnimation { proxy.scrollTo(last.id, anchor: .bottom) }
                    }
                }
            }

            if transcript.isEmpty {
                Text(assets.readiness.isReady
                     ? "Nothing yet. Speech appears here as it is recognised."
                     : "Transcription is unavailable, so nothing will appear here. Recording still works.")
                    .font(.caption).foregroundStyle(.tertiary)
                    .padding(.horizontal, 16).padding(.bottom, 12)
            }
        }
        .frame(maxHeight: .infinity)
    }

    /// Progress and result of transcribing a finished recording.
    @ViewBuilder
    private var offlineStatus: some View {
        switch session.offline.state {
        case .idle:
            EmptyView()
        case .running(let fraction):
            HStack(spacing: 8) {
                ProgressView(value: fraction).controlSize(.small).frame(width: 120)
                Text("Transcribing, \(Int(fraction * 100))%")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16).padding(.bottom, 8)
        case .done(let url, let count):
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).font(.caption)
                Text("Wrote \(url.lastPathComponent), \(count) lines")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Show") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                    .buttonStyle(.link).font(.caption)
            }
            .padding(.horizontal, 16).padding(.bottom, 8)
        case .failed(let reason):
            Label(reason, systemImage: "exclamationmark.triangle.fill")
                .font(.caption).foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 16).padding(.bottom, 8)
        }
    }

    private func line(speaker: AudioStreamKind, time: String?, text: String, settled: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(speaker.speakerLabel)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(speaker == .microphone ? Color.accentColor : Color.orange)
                .frame(width: 38, alignment: .leading)
            VStack(alignment: .leading, spacing: 1) {
                Text(text)
                    .foregroundStyle(settled ? Color.primary : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let time {
                    Text(time).font(.system(size: 9, design: .monospaced)).foregroundStyle(.quaternary)
                }
            }
            Spacer(minLength: 0)
        }
    }
}

// MARK: - Meter

/// One horizontal bar showing peak level. The gradient stays fixed across the
/// full width and is masked to the current level, so a given colour always sits
/// at the same loudness.
struct LevelMeter: View {
    var label: String
    var level: Double

    var body: some View {
        HStack(spacing: 6) {
            Text(label)
                .font(.system(size: 9, weight: .medium, design: .monospaced))
                .foregroundStyle(.tertiary)
                .frame(width: 30, alignment: .leading)

            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Rectangle().fill(.quaternary)
                    LinearGradient(
                        colors: [.green, .green, .green, .yellow, .orange, .red],
                        startPoint: .leading, endPoint: .trailing
                    )
                    .mask(alignment: .leading) {
                        Rectangle().frame(width: geometry.size.width * level)
                    }
                }
                .clipShape(Capsule())
            }
            .frame(height: 7)
        }
    }
}

#Preview {
    ContentView(session: RecordingSession())
}
