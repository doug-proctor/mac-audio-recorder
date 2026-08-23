//
//  ContentView.swift
//  Recorder
//

import AppKit
import SwiftUI

struct ContentView: View {
    @State private var recorder = SystemAudioRecorder()

    var body: some View {
        VStack(spacing: 16) {
            Text(elapsedText)
                .font(.system(size: 46, weight: .regular, design: .monospaced))
                .monospacedDigit()
                .contentTransition(.numericText())
                .foregroundStyle(recorder.isRecording ? Color.red : Color.primary)

            VStack(spacing: 5) {
                LevelMeter(label: "L", level: recorder.meterLeft)
                LevelMeter(label: "R", level: recorder.meterRight)
            }
            .opacity(recorder.isRecording ? 1 : 0.4)

            Button {
                Task { await recorder.toggle() }
            } label: {
                Label(
                    recorder.isRecording ? "Stop" : "Record",
                    systemImage: recorder.isRecording ? "stop.fill" : "record.circle"
                )
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .tint(recorder.isRecording ? .red : .accentColor)
            .keyboardShortcut(.space, modifiers: [])

            if let url = recorder.lastSavedURL {
                HStack(spacing: 6) {
                    Text(url.lastPathComponent)
                        .font(.caption)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(.secondary)
                    Button("Show") {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }
                    .buttonStyle(.link)
                    .font(.caption)
                    .disabled(recorder.isRecording)
                }
            }

            if let message = recorder.errorMessage {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(24)
        .frame(width: 320)
    }

    private var elapsedText: String {
        let total = Int(recorder.elapsed)
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%02d:%02d", minutes, seconds)
    }
}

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
                .frame(width: 8)

            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Rectangle()
                        .fill(.quaternary)
                    LinearGradient(
                        colors: [.green, .green, .green, .yellow, .orange, .red],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .mask(alignment: .leading) {
                        Rectangle()
                            .frame(width: geometry.size.width * level)
                    }
                }
                .clipShape(Capsule())
            }
            .frame(height: 7)
        }
    }
}

#Preview {
    ContentView()
}
