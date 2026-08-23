//
//  ClaudeClient.swift
//  Recorder
//

import Foundation

nonisolated enum ClaudeError: LocalizedError {
    case noKeyFile(URL)
    case emptyKey(URL)
    case http(Int, String)
    case noToolUse

    var errorDescription: String? {
        switch self {
        case .noKeyFile(let url):
            "No API key. Put your Anthropic key in \(url.path)."
        case .emptyKey(let url):
            "The key file at \(url.path) is empty."
        case .http(let status, let body):
            "Anthropic API returned \(status): \(body.prefix(200))"
        case .noToolUse:
            "The model replied without reporting coverage."
        }
    }
}

nonisolated struct CoverageVerdict: Sendable, Decodable {
    struct Hit: Sendable, Decodable {
        let id: Int
        let evidence: String
    }
    let covered: [Hit]
}

/// Asks Claude which discussion points have been covered.
///
/// Only the points still outstanding are ever sent, and only the transcript
/// since the last successful check. That keeps each request small, keeps the
/// cost down, and stops the model reconsidering things already settled.
nonisolated enum ClaudeClient {
    static let model = "claude-haiku-4-5"
    static let keyURL = FileManager.default
        .homeDirectoryForCurrentUser
        .appendingPathComponent(".recorder-api-key")

    static func apiKey() throws -> String {
        guard let contents = try? String(contentsOf: keyURL, encoding: .utf8) else {
            throw ClaudeError.noKeyFile(keyURL)
        }
        let key = contents.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw ClaudeError.emptyKey(keyURL) }
        return key
    }

    @concurrent
    static func checkCoverage(
        points: [GuidePoint],
        transcript: String,
        key: String
    ) async throws -> CoverageVerdict {
        let list = points.map { "\($0.id). \($0.text)" }.joined(separator: "\n")
        let prompt = """
            Here is part of a live conversation. "You" is the person working \
            through the checklist. "Them" is the other person.

            <transcript>
            \(transcript)
            </transcript>

            These points have not been covered yet:

            <points>
            \(list)
            </points>

            Report every point that this excerpt shows has now been covered. A \
            point counts as covered if the speaker got the substance across in \
            their own words; it does not have to match the wording. Do not \
            report a point that was only alluded to, asked about, or left \
            unanswered. If none are covered, report an empty list.
            """

        let body: [String: Any] = [
            "model": model,
            "max_tokens": 1024,
            "system": "You track whether points on a checklist have been said out loud in a conversation. You are strict: you only mark a point covered when the transcript plainly shows it.",
            "messages": [["role": "user", "content": prompt]],
            "tools": [[
                "name": "report_coverage",
                "description": "Report which discussion points the transcript shows have been covered.",
                "input_schema": [
                    "type": "object",
                    "properties": [
                        "covered": [
                            "type": "array",
                            "description": "One entry per point now covered. Empty if none are.",
                            "items": [
                                "type": "object",
                                "properties": [
                                    "id": ["type": "integer", "description": "The number of the point."],
                                    "evidence": ["type": "string", "description": "The words from the transcript that cover it."],
                                ],
                                "required": ["id", "evidence"],
                            ],
                        ]
                    ],
                    "required": ["covered"],
                ],
            ]],
            // Forcing the tool is what makes the reply parseable every time.
            "tool_choice": ["type": "tool", "name": "report_coverage"],
        ]

        var request = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
        request.httpMethod = "POST"
        request.setValue(key, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.timeoutInterval = 20

        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw ClaudeError.http(http.statusCode, String(decoding: data, as: UTF8.self))
        }

        return try decode(data)
    }

    /// Pulls the forced tool call out of a Messages API reply.
    static func decode(_ data: Data) throws -> CoverageVerdict {
        struct Reply: Decodable {
            struct Block: Decodable {
                let type: String
                let input: CoverageVerdict?
            }
            let content: [Block]
        }
        let reply = try JSONDecoder().decode(Reply.self, from: data)
        guard let verdict = reply.content.first(where: { $0.type == "tool_use" })?.input else {
            throw ClaudeError.noToolUse
        }
        return verdict
    }
}
