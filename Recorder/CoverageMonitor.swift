//
//  CoverageMonitor.swift
//  Recorder
//

import AppKit
import Foundation
import Observation
import OSLog
import UniformTypeIdentifiers

/// Ticks discussion points off as the conversation covers them.
///
/// Coverage only ever grows. A point once marked covered is never unmarked and
/// is never sent to the model again, which keeps later prompts small and stops
/// the model changing its mind about something already settled. It also makes
/// a duplicate or out-of-order reply harmless.
@Observable
final class CoverageMonitor {
    /// How often the outstanding points are checked.
    private static let interval = Duration.seconds(15)
    /// How far back before the last successful check to re-read, so evidence
    /// spanning the boundary is not missed.
    private static let overlap: Double = 30
    /// Hard cap on prompt size, for when the API has been down for a while.
    private static let maximumPromptCharacters = 12_000

    private(set) var guide: DiscussionGuide?
    private(set) var covered: [Int: String] = [:]
    private(set) var status: String?
    private(set) var isChecking = false

    var hasKey: Bool { (try? ClaudeClient.apiKey()) != nil }
    var keyPath: String { ClaudeClient.keyURL.path }

    var outstanding: [GuidePoint] {
        guide?.points.filter { covered[$0.id] == nil } ?? []
    }

    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var lastSuccessSeconds: Double = 0
    @ObservationIgnored private let log = Logger(subsystem: "com.dougproctor.recorder", category: "coverage")
    @ObservationIgnored private static let bookmarkKey = "discussionGuideURL"

    init() {
        if let saved = UserDefaults.standard.url(forKey: Self.bookmarkKey) {
            load(from: saved, quietly: true)
        }
    }

    // MARK: Guide

    func chooseGuide() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.plainText, .text]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.title = "Choose Discussion Guide"
        panel.message = "A plain text file with one point per line. Blank lines and lines starting with # are ignored."
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        load(from: url, quietly: false)
    }

    func reloadGuide() {
        guard let url = guide?.url else { return }
        load(from: url, quietly: false)
    }

    private func load(from url: URL, quietly: Bool) {
        do {
            let loaded = try DiscussionGuide.load(from: url)
            guide = loaded
            covered = [:]
            UserDefaults.standard.set(url, forKey: Self.bookmarkKey)
            status = loaded.points.isEmpty ? "That file has no usable lines." : nil
        } catch {
            guide = nil
            if !quietly { status = "Could not read the guide: \(error.localizedDescription)" }
        }
    }

    // MARK: Checking

    func start(watching transcript: Transcript) {
        guard guide != nil else { return }
        covered = [:]
        lastSuccessSeconds = 0
        status = hasKey ? nil : "No API key at \(keyPath), so points will not tick off."
        guard hasKey else { return }

        task = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.interval)
                guard let self, !Task.isCancelled else { return }
                await self.check(transcript)
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        isChecking = false
    }

    private func check(_ transcript: Transcript) async {
        let pending = outstanding
        guard !pending.isEmpty else {
            status = "Everything on the guide has been covered."
            return
        }

        // Re-reading from the last success, not from a fixed window, is what
        // stops evidence being lost when the API is unreachable for a while.
        let window = transcript.text(from: max(0, lastSuccessSeconds - Self.overlap))
        guard window.count > 20 else { return }
        let excerpt = String(window.suffix(Self.maximumPromptCharacters))

        isChecking = true
        defer { isChecking = false }

        do {
            let key = try ClaudeClient.apiKey()
            let verdict = try await ClaudeClient.checkCoverage(
                points: pending, transcript: excerpt, key: key
            )
            for hit in verdict.covered where covered[hit.id] == nil {
                guard pending.contains(where: { $0.id == hit.id }) else { continue }
                covered[hit.id] = hit.evidence
                log.info("point \(hit.id) covered")
            }
            lastSuccessSeconds = transcript.segments.last?.end ?? lastSuccessSeconds
            status = nil
        } catch {
            // A failed check marks nothing. The window stays open so the next
            // attempt sees the same evidence again.
            status = error.localizedDescription
            log.error("coverage check failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}
