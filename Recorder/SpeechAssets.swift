//
//  SpeechAssets.swift
//  Recorder
//

import Foundation
import Observation
import OSLog
import Speech

/// Gets the on-device speech model in place.
///
/// Transcription needs a language model that macOS downloads once and shares
/// between apps. This runs at launch, never at Record: audio is the deliverable
/// and a missing model must never stop a recording starting.
@Observable
final class SpeechAssets {
    enum Readiness: Equatable {
        case checking
        case downloading(Double)
        case ready
        case unsupported(String)
        case failed(String)

        var isReady: Bool { self == .ready }

        var summary: String? {
            switch self {
            case .ready: nil
            case .checking: "Checking the speech model"
            case .downloading(let fraction):
                "Downloading the speech model, \(Int(fraction * 100))%"
            case .unsupported(let locale):
                "No speech model for \(locale). Recording still works; there will be no transcript."
            case .failed(let reason):
                "Speech model unavailable: \(reason). Recording still works; there will be no transcript."
            }
        }
    }

    private(set) var readiness: Readiness = .checking
    private(set) var locale: Locale?

    @ObservationIgnored private let log = Logger(subsystem: "com.dougproctor.recorder", category: "speech")

    /// Builds a transcriber configured the way both streams will use it.
    ///
    /// Both streams must be configured identically. Matching transcribers share
    /// their backing engine, which is what keeps the second one from failing
    /// with `insufficientResources`.
    nonisolated static func makeTranscriber(locale: Locale) -> SpeechTranscriber {
        SpeechTranscriber(
            locale: locale,
            transcriptionOptions: [],
            reportingOptions: [.volatileResults],
            attributeOptions: [.audioTimeRange]
        )
    }

    func prepare() async {
        readiness = .checking

        guard let supported = await SpeechTranscriber.supportedLocale(equivalentTo: Locale.current) else {
            readiness = .unsupported(Locale.current.identifier)
            log.warning("no speech model for \(Locale.current.identifier, privacy: .public)")
            return
        }
        locale = supported
        let transcriber = Self.makeTranscriber(locale: supported)

        do {
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                readiness = .downloading(0)
                let watcher = Task { [weak self] in
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .milliseconds(400))
                        guard let self, case .downloading = self.readiness else { return }
                        self.readiness = .downloading(request.progress.fractionCompleted)
                    }
                }
                defer { watcher.cancel() }
                try await request.downloadAndInstall()
            }
            // Reservations are limited per app, so release anything stale first.
            for stale in await AssetInventory.reservedLocales where stale != supported {
                _ = await AssetInventory.release(reservedLocale: stale)
            }
            _ = try await AssetInventory.reserve(locale: supported)
            readiness = .ready
            log.info("speech model ready for \(supported.identifier, privacy: .public)")
        } catch {
            readiness = .failed(error.localizedDescription)
            log.error("speech model failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}
