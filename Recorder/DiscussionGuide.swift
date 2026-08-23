//
//  DiscussionGuide.swift
//  Recorder
//

import Foundation

/// One thing that has to get said during the conversation.
nonisolated struct GuidePoint: Sendable, Identifiable, Equatable {
    /// The line number in the file, which is what the model reports back.
    /// Asking it to restate the text would leave nothing reliable to match on.
    let id: Int
    let text: String
}

nonisolated struct DiscussionGuide: Sendable, Equatable {
    let url: URL
    let points: [GuidePoint]

    var name: String { url.lastPathComponent }

    /// Reads a plain text file, one point per line.
    ///
    /// Blank lines and lines starting with `#` are ignored. Files saved out of
    /// Word arrive as UTF-16 with a byte order mark and carriage returns, so
    /// the encoding is detected rather than assumed.
    static func load(from url: URL) throws -> DiscussionGuide {
        var encoding = String.Encoding.utf8
        let contents: String
        if let detected = try? String(contentsOf: url, usedEncoding: &encoding) {
            contents = detected
        } else {
            contents = try String(contentsOf: url, encoding: .utf8)
        }

        let points = contents
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
            .enumerated()
            .compactMap { index, line -> GuidePoint? in
                let trimmed = line
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\u{FEFF}"))
                guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { return nil }
                return GuidePoint(id: index + 1, text: trimmed)
            }

        return DiscussionGuide(url: url, points: points)
    }
}
