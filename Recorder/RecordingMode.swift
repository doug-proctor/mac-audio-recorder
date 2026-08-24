//
//  RecordingMode.swift
//  Recorder
//

import Foundation

/// The two jobs this app does. Chosen when the app opens, and fixed for the
/// length of a recording.
///
/// The modes differ in what is captured, not just in what is shown. System
/// audio mode never opens the microphone at all, so it needs no microphone
/// permission and produces a plain stereo file with the original left and
/// right channels intact.
nonisolated enum RecordingMode: String, Sendable, Codable, CaseIterable, Identifiable {
    case systemAudio
    case conversation

    var id: String { rawValue }

    var title: String {
        switch self {
        case .systemAudio: "System Audio"
        case .conversation: "Conversation"
        }
    }

    var summary: String {
        switch self {
        case .systemAudio:
            "Records whatever is playing out of your Mac to a stereo WAV file, left and right as they were. No microphone, no transcript, no discussion guide."
        case .conversation:
            "Records a call. Your microphone goes to the left channel and the other person to the right, with a live transcript and a discussion guide that ticks itself off."
        }
    }

    var symbol: String {
        switch self {
        case .systemAudio: "waveform"
        case .conversation: "bubble.left.and.bubble.right"
        }
    }

    var capturesMicrophone: Bool { self == .conversation }

    /// Live transcription, the discussion guide, and the transcript file.
    var transcribes: Bool { self == .conversation }

    /// What the save panel offers as a file name.
    var fileNamePrefix: String {
        switch self {
        case .systemAudio: "Recording"
        case .conversation: "Conversation"
        }
    }

    var savePanelMessage: String {
        switch self {
        case .systemAudio:
            "Choose where to write the WAV file. Everything playing out of your Mac is recorded in stereo."
        case .conversation:
            "Choose where to write the WAV file. Your microphone goes to the left channel and the call to the right."
        }
    }

    /// The two level meters, top then bottom.
    var meterLabels: (String, String) {
        switch self {
        case .systemAudio: ("L", "R")
        case .conversation: ("You", "Them")
        }
    }
}
