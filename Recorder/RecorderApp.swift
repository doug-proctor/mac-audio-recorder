//
//  RecorderApp.swift
//  Recorder
//

import AppKit
import SwiftUI

@main
struct RecorderApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var session = RecordingSession()

    var body: some Scene {
        Window("Recorder", id: "main") {
            ContentView(session: session)
                .onAppear { delegate.session = session }
        }
        .defaultSize(width: 860, height: 560)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }
    }
}

/// Stops a quit from throwing away a recording in progress.
///
/// Without this, Cmd-Q during a call leaves the two per-stream files on disk
/// with no mixed WAV and no transcript, because neither is written until Stop.
final class AppDelegate: NSObject, NSApplicationDelegate {
    var session: RecordingSession?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let session, session.phase.isRecording else { return .terminateNow }
        Task {
            await session.finishBeforeTerminating()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        // The window stays up meanwhile, so the finishing progress is visible.
        return .terminateLater
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}
