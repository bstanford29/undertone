import Foundation

/// Finds the dictated words again in a field that also holds other text.
///
/// Typing before or after a dictation, a terminal that redraws its screen, and
/// an app that wraps lines all change the text around the dictated words. The
/// words themselves still say where the dictation is, as long as at least two
/// of them are unchanged and no more than one spot was edited.
enum EditedSpan {
    struct Match: Equatable {
        /// The dictated text as it reads now, with its own spacing.
        let text: String
        /// Dictated words that are still there, unchanged.
        let kept: Int
        let unchanged: Bool
    }

    private struct Token {
        let word: String
        let range: Range<String.Index>
    }

    /// A long document or a terminal's scrollback is searched from its end.
    static let maximumFieldWords = 4_000
    static let maximumProducedWords = 1_000

    static func find(produced: String, in field: String, minimumKept: Int = 2) -> Match? {
        let heard = tokens(produced)
        let seen = Array(tokens(field.suffix(40_000)).suffix(maximumFieldWords)).map(\.word)
        guard heard.count >= minimumKept, heard.count <= maximumProducedWords, !seen.isEmpty else { return nil }
        let words = heard.map(\.word)

        var best: Match?
        var ambiguous = false
        for start in seen.indices {
            var prefix = 0
            while prefix < words.count, start + prefix < seen.count, seen[start + prefix] == words[prefix] {
                prefix += 1
            }
            if prefix == words.count {
                return Match(text: produced, kept: words.count, unchanged: true)
            }
            for removed in 1...3 where prefix + removed <= words.count {
                let kept = words.count - removed
                guard kept >= minimumKept, kept >= (best?.kept ?? 0) else { continue }
                let rest = words.count - prefix - removed
                for added in 0...1 {
                    // With no dictated word before the edit, a deletion at the
                    // very start cannot be told from text that was never there.
                    if added == 0, prefix == 0 || rest == 0 { continue }
                    let resume = start + prefix + added
                    guard resume + rest <= seen.count,
                          (0..<rest).allSatisfy({ seen[resume + $0] == words[prefix + removed + $0] }) else { continue }
                    let replaced = heard[prefix].range.lowerBound..<heard[prefix + removed - 1].range.upperBound
                    let replacement = added == 1 ? seen[start + prefix] : ""
                    // At an open end the next word may belong to other text.
                    if added == 1, (rest == 0 && resume < seen.count) || (prefix == 0 && start > 0),
                       !CorrectionJudge.soundsAlike(String(produced[replaced]), replacement) { continue }
                    let match = Match(text: produced.replacingCharacters(in: replaced, with: replacement),
                                      kept: kept, unchanged: false)
                    if let current = best, current.kept == kept, current.text != match.text { ambiguous = true }
                    if best.map({ $0.kept < kept }) ?? true { ambiguous = false; best = match }
                }
            }
        }
        return ambiguous ? nil : best
    }

    /// Words without their outer punctuation. Rules, bullets and box drawing
    /// hold no letter or digit and are left out.
    private static func tokens(_ text: some StringProtocol) -> [Token] {
        let text = String(text)
        var result: [Token] = []
        for piece in text.split(whereSeparator: \.isWhitespace) {
            guard let first = piece.firstIndex(where: { $0.isLetter || $0.isNumber }),
                  let last = piece.lastIndex(where: { $0.isLetter || $0.isNumber }) else { continue }
            let range = first..<text.index(after: last)
            result.append(Token(word: String(text[range]), range: range))
        }
        return result
    }
}

/// Decides what one corrected word means: a misheard word to learn, one worth
/// asking about, or plain rewording.
enum CorrectionJudge {
    enum Verdict: Equatable { case learn, ask, ignore }

    static func verdict(heard: String, replacement: String, startsSentence: Bool,
                        isSpelledCorrectly: (String) -> Bool) -> Verdict {
        guard replacement.contains(where: \.isLetter) else { return .ignore }
        // A word the spell checker does not know is a name or a term.
        guard isSpelledCorrectly(replacement) else { return .learn }
        // "Monday" to "Tuesday" is a change of mind, not a misheard word.
        guard soundsAlike(heard, replacement) else { return .ignore }
        let capital = replacement.first?.isUppercase == true
        let isName = replacement.dropFirst().contains(where: \.isUppercase) || (capital && !startsSentence)
        // "Thor" is no ordinary word in lower case, so it stood for a name.
        if isName || (capital && !isSpelledCorrectly(heard.lowercased())) { return .learn }
        // "update" to "updated" is grammar.
        let a = EditWatcher.folded(heard), b = EditWatcher.folded(replacement)
        return a.hasPrefix(b) || b.hasPrefix(a) ? .ignore : .ask
    }

    /// Spelling stands in for sound: at most half of the letters differ.
    static func soundsAlike(_ first: String, _ second: String) -> Bool {
        let a = EditWatcher.folded(first.filter { !$0.isWhitespace })
        let b = EditWatcher.folded(second.filter { !$0.isWhitespace })
        let longest = max(a.unicodeScalars.count, b.unicodeScalars.count)
        guard longest > 0, longest <= 200 else { return false }
        return EditWatcher.editDistance(a, b) * 2 <= longest
    }

    static func startsSentence(_ word: String, in text: String) -> Bool {
        let words = text.split(whereSeparator: \.isWhitespace)
        guard let index = words.firstIndex(where: { $0.trimmingCharacters(in: .punctuationCharacters) == word }) else {
            return false
        }
        guard index > 0 else { return true }
        return words[index - 1].last.map { ".?!:".contains($0) } ?? true
    }
}
