//
//  Timeout.swift
//  Recorder
//

import Foundation

/// Runs `operation`, giving up after `limit` and returning nil.
///
/// The shutdown path talks to ScreenCaptureKit and the speech analyser, both of
/// which live in other processes. When one of those dies mid-recording its
/// calls can never return, and waiting forever would strand a finished
/// recording that is already safely on disk.
nonisolated func withTimeout<T: Sendable>(
    _ limit: Duration,
    operation: @escaping @Sendable () async -> T
) async -> T? {
    await withTaskGroup(of: T?.self, returning: T?.self) { group in
        group.addTask { await operation() }
        group.addTask {
            try? await Task.sleep(for: limit)
            return nil
        }
        let first = await group.next() ?? nil
        group.cancelAll()
        return first
    }
}
