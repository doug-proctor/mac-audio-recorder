//
//  SessionTimeline.swift
//  Recorder
//

import CoreMedia
import Foundation
import Synchronization

/// Which of the two capture streams a buffer arrived on.
///
/// On a call the other person's voice comes out of the speakers, so it is on
/// the system stream, and the user's voice is on the microphone. That is where
/// the speaker labels come from — there is no diarisation anywhere in this app.
nonisolated enum AudioStreamKind: String, Sendable, Hashable, CaseIterable {
    case microphone
    case system

    var speakerLabel: String {
        switch self {
        case .microphone: "You"
        case .system: "Them"
        }
    }

    /// Used in temporary file names.
    var fileTag: String {
        switch self {
        case .microphone: "you"
        case .system: "them"
        }
    }
}

/// Puts both capture streams on one clock.
///
/// ScreenCaptureKit delivers system audio and microphone audio on independent
/// clocks, so their presentation timestamps cannot be compared with each other.
/// The first buffer of the session, whichever stream it arrives on, defines
/// time zero. Every later buffer is placed relative to that.
///
/// Both writers call this from their own serial queues, so the state sits
/// behind a mutex.
nonisolated final class SessionTimeline: Sendable {
    private struct Baseline: Sendable {
        let firstPTS: CMTime
        /// Seconds from session zero to this stream's first sample.
        let offset: Double
    }

    private struct State: Sendable {
        var zeroHostSeconds: Double?
        var baselines: [AudioStreamKind: Baseline] = [:]
        var diagnostics: [String] = []
    }

    private let state = Mutex(State())

    /// Where this buffer sits on the session clock, in seconds. Registers the
    /// stream's baseline the first time it is called for that stream.
    func sessionSeconds(pts: CMTime, hostTime: CMTime, kind: AudioStreamKind) -> Double {
        state.withLock { state in
            let host = hostTime.seconds
            let zero = state.zeroHostSeconds ?? host
            state.zeroHostSeconds = zero

            let baseline: Baseline
            if let known = state.baselines[kind] {
                baseline = known
            } else {
                baseline = Baseline(firstPTS: pts, offset: max(0, host - zero))
                state.baselines[kind] = baseline
                state.diagnostics.append(
                    String(
                        format: "%@ first buffer: pts %.6f, host %.6f, session offset %.6f",
                        kind.rawValue, pts.seconds, host, baseline.offset
                    )
                )
            }
            return baseline.offset + (pts.seconds - baseline.firstPTS.seconds)
        }
    }

    /// One line per stream recording the timestamps of its first buffer.
    ///
    /// This answers a question the plan leaves open: if the gap between the two
    /// streams' `pts` values matches the gap between their `host` values, then
    /// both presentation timestamps already share the host timebase, and the
    /// offset above could be replaced with a sample-exact one.
    var diagnosticReport: [String] {
        state.withLock { $0.diagnostics }
    }
}
