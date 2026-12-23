import Foundation

/// The engine's last look through past dictations for misheard names.
struct SpeechReview: Codable, Equatable, Sendable {
    let finishedAt: Double
    let outcome: String
    let studied: Int
    let found: Int

    enum CodingKeys: String, CodingKey {
        case finishedAt = "finished_at", outcome, studied, found
    }
}

/// The nightly review is on unless the config says otherwise, matching the
/// engine's default.
enum NightlyReviewSetting {
    static let key = "nightly_review"
    static let defaultValue = true

    static func value(from config: [String: JSONValue]) -> Bool {
        guard case .bool(let value) = config[key] else { return defaultValue }
        return value
    }
}

enum NightlyReview {
    /// The one line on Words that says when the last review ran and how it went.
    static func line(last: SpeechReview?, running: Bool, enabled: Bool, now: Date = Date()) -> String {
        if running { return "Checking your dictations for misheard names. It stops if you start talking." }
        if !enabled { return "The nightly check for misheard names is off. You can turn it on in Settings." }
        guard let last else {
            return "No check for misheard names yet. It runs while your Mac is plugged in and idle."
        }
        switch last.outcome {
        case "interrupted": return "The last check for misheard names stopped early. It will try again."
        case "error": return "The last check for misheard names did not finish. It will try again."
        default: break
        }
        let date = Date(timeIntervalSince1970: last.finishedAt)
        let name = TimelineFeed.dayName(date, now: now)
        let day = ["Today", "Yesterday"].contains(name) ? name.lowercased() : "on \(name)"
        let time = date.formatted(date: .omitted, time: .shortened)
        return "Checked for misheard names \(day) at \(time), and found "
            + (last.found == 0 ? "nothing new." : "\(last.found).")
    }
}

/// The part of a dictation around a word that was probably misheard. Two names
/// can be one letter apart, so only the sentence tells which one was said.
struct HeardSentence: Equatable, Sendable {
    let before: String
    let heard: String
    let after: String

    /// Speech often has no full stops, so a long sentence is cut on both sides.
    static let wordsEachSide = 14

    static func find(_ heard: String, in raw: String) -> HeardSentence? {
        let words = heard.split { !$0.isLetter && !$0.isNumber && !"_'\u{2019}".contains($0) }.map {
            NSRegularExpression.escapedPattern(for: String($0))
                .replacingOccurrences(of: "['\u{2019}]", with: "['\u{2019}]", options: .regularExpression)
        }
        guard !words.isEmpty, let found = raw.range(
            of: "(?<!\\w)" + words.joined(separator: "\\W+") + "(?!\\w)",
            options: [.regularExpression, .caseInsensitive]
        ) else { return nil }

        var start = raw.startIndex, end = raw.endIndex
        raw.enumerateSubstrings(in: raw.startIndex..., options: [.bySentences, .substringNotRequired]) { _, range, _, _ in
            if range.contains(found.lowerBound) { start = range.lowerBound }
            if range.contains(raw.index(before: found.upperBound)) { end = range.upperBound }
        }
        let head = raw[start..<found.lowerBound], tail = raw[found.upperBound..<end]
        let before = head.split(whereSeparator: \.isWhitespace), after = tail.split(whereSeparator: \.isWhitespace)
        return HeardSentence(
            before: (before.count > wordsEachSide ? "\u{2026} " : "")
                + before.suffix(wordsEachSide).joined(separator: " ")
                + (head.last?.isWhitespace == true ? " " : ""),
            heard: String(raw[found]),
            after: (tail.first?.isWhitespace == true && !after.isEmpty ? " " : "")
                + after.prefix(wordsEachSide).joined(separator: " ")
                + (after.count > wordsEachSide ? " \u{2026}" : "")
        )
    }
}
