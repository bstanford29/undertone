import Foundation
import AppKit
import ApplicationServices
import os

struct InsertionReceipt {
    let rowID: Int
    // Used for focused-element identity, not for text replacement. Recovery
    // receipts retain the observed post-insertion snapshot.
    let target: TargetSnapshot
    let produced: String
    let expectedValue: String
    let insertedRange: CFRange
    let appBundleID: String

    /// Some editors expose stale or placeholder AX text before insertion.
    /// Re-anchor only when the first observed field is exactly our output.
    /// A substring match or an already edited field is not sufficient proof.
    func confirmedWholeFieldBaseline(current: String) -> InsertionReceipt? {
        guard !produced.isEmpty, current == produced, current != expectedValue else { return nil }
        return InsertionReceipt(
            rowID: rowID, target: target, produced: produced,
            expectedValue: current,
            insertedRange: CFRange(location: 0, length: current.utf16.count),
            appBundleID: appBundleID
        )
    }

    static func make(rowID: Int, produced: String, target: TargetSnapshot) -> InsertionReceipt? {
        guard let before = target.value, let selected = target.selectedRange,
              selected.location >= 0, selected.length >= 0 else { return nil }
        let units = Array(before.utf16)
        guard selected.location + selected.length <= units.count else { return nil }
        let replacement = Array(produced.utf16)
        var expected = Array(units[..<selected.location])
        expected.append(contentsOf: replacement)
        expected.append(contentsOf: units[(selected.location + selected.length)...])
        return InsertionReceipt(
            rowID: rowID,
            target: target,
            produced: produced,
            expectedValue: String(decoding: expected, as: UTF16.self),
            insertedRange: CFRange(location: selected.location, length: replacement.count),
            appBundleID: target.bundleID ?? "unknown"
        )
    }
}

struct LearningCandidate: Equatable, Sendable {
    let produced: String
    let replacement: String
    let reason: String
    /// False when the word could be plain rewording, so the user is asked first.
    var automatic = true
}

@MainActor
final class EditWatcher {
    private static let logger = Logger(subsystem: "com.undertone.app", category: "correction")

    static func logUnavailable(rowID: Int, target: TargetSnapshot, stage: String = "before_insertion") {
        logger.notice("correction: row=\(rowID, privacy: .public) capture=\(stage, privacy: .public) unavailable element=\(target.element != nil, privacy: .public) value=\(target.value != nil, privacy: .public) range=\(target.selectedRange != nil, privacy: .public)")
    }

    private func log(_ reason: String, rowID: Int) {
        Self.logger.notice("correction: row=\(rowID, privacy: .public) event=\(reason, privacy: .public)")
    }

    /// Diagnose the AX boundary without retaining field or transcript text.
    private func logBoundaryMismatch(receipt: InsertionReceipt, current: String) {
        let expected = Array(receipt.expectedValue.utf16)
        let actual = Array(current.utf16)
        let start = receipt.insertedRange.location
        let end = start + receipt.insertedRange.length
        guard start >= 0, end >= start, end <= expected.count else { return }
        let prefix = Array(expected[..<start])
        let suffix = Array(expected[end...])
        let prefixMatches = Array(actual.prefix(prefix.count)) == prefix
        let suffixMatches = Array(actual.suffix(suffix.count)) == suffix
        let prefixBlank = String(decoding: prefix, as: UTF16.self).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let suffixBlank = String(decoding: suffix, as: UTF16.self).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let producedPresent = !receipt.produced.isEmpty && current.contains(receipt.produced)
        Self.logger.notice("correction boundary: row=\(receipt.rowID, privacy: .public) snapshot_units=\(receipt.target.value?.utf16.count ?? -1, privacy: .public) expected_units=\(expected.count, privacy: .public) current_units=\(actual.count, privacy: .public) start=\(start, privacy: .public) inserted_units=\(receipt.insertedRange.length, privacy: .public) prefix_matches=\(prefixMatches, privacy: .public) suffix_matches=\(suffixMatches, privacy: .public) prefix_blank=\(prefixBlank, privacy: .public) suffix_blank=\(suffixBlank, privacy: .public) produced_present=\(producedPresent, privacy: .public)")
    }

    private let inserter: any CorrectionFieldReading
    private var task: Task<Void, Never>?
    private let interval: Duration
    private let duration: Duration
    private let stability: Duration
    private let recovery: Duration

    init(inserter: any CorrectionFieldReading, interval: Duration = .milliseconds(500),
         duration: Duration = .seconds(90), stability: Duration = .seconds(1),
         recovery: Duration = .seconds(8)) {
        self.inserter = inserter
        self.interval = interval
        self.duration = duration
        self.stability = stability
        self.recovery = recovery
    }

    func cancel() {
        task?.cancel()
        task = nil
        inserter.endReading()
    }

    func start(
        rowID: Int, produced: String, target: TargetSnapshot, knownTerms: Set<String>,
        onCandidate: @escaping (LearningCandidate, String, InsertionReceipt) -> Void
    ) {
        cancel()
        let startedAt = ContinuousClock.now
        let initialReceipt = target.element == nil ? nil : InsertionReceipt.make(rowID: rowID, produced: produced, target: target)
        let originalAnchor = inserter.correctionAnchor(for: target)
        Self.logger.notice("correction identity: row=\(rowID, privacy: .public) anchor_available=\(originalAnchor != nil, privacy: .public)")
        let firstReading = inserter.beginReading(target)
        Self.logger.notice("correction reading: row=\(rowID, privacy: .public) result=\(firstReading, privacy: .public)")
        task = Task { [weak self] in
            guard let self else { return }
            // A cancelled watch was ended by `cancel`, and a new one may be reading.
            defer { if !Task.isCancelled { self.inserter.endReading() } }
            guard !Task.isCancelled else {
                self.log("watch_cancelled", rowID: rowID)
                return
            }
            guard let appBundleID = target.bundleID, !appBundleID.isEmpty else {
                Self.logUnavailable(rowID: rowID, target: target)
                return
            }
            let deadline = startedAt + self.duration
            // A missing initial snapshot may only be recovered during this
            // startup window. Chromium apps need over two seconds to build
            // their accessibility tree after the first request for it.
            let recoveryDeadline = min(deadline, startedAt + self.recovery)
            var reading = firstReading
            var baseline = initialReceipt
            var watchedTarget = target
            var lastObservedValue = initialReceipt?.expectedValue
            var anchor = originalAnchor
            var isFirstObservation = true
            var paused = false
            self.log("watch_started", rowID: rowID)
            var stableEdit: String?
            var rejectionLogged = false
            var stableSince = ContinuousClock.now
            var stableReads = 0
            var ignoredEdit: String?
            var lostSince: ContinuousClock.Instant?
            // Sending the message right after a fix clears the field before the
            // edit had time to settle. Two equal reads are enough then.
            @MainActor func settleFinishedEdit() {
                guard let stableEdit, stableReads >= 2, let baseline else { return }
                _ = self.settle(stableEdit, receipt: baseline, knownTerms: knownTerms, onCandidate: onCandidate)
            }
            while !Task.isCancelled && ContinuousClock.now < deadline {
                try? await Task.sleep(for: self.interval)
                guard !Task.isCancelled else {
                    self.log("watch_cancelled", rowID: rowID)
                    return
                }
                guard ContinuousClock.now < deadline else { break }
                guard let observation = self.inserter.correctionObservation(in: appBundleID),
                      observation.target.bundleID == appBundleID,
                      let element = observation.target.element, let value = observation.target.value else {
                    stableEdit = nil
                    if !paused { self.log("watch_paused_unavailable", rowID: rowID); paused = true }
                    // The app may have been busy, or not yet in front, at the first request.
                    if baseline == nil, reading != "asked", reading != "not_needed" {
                        let retried = self.inserter.beginReading(target)
                        if retried != reading {
                            reading = retried
                            Self.logger.notice("correction reading: row=\(rowID, privacy: .public) result=\(retried, privacy: .public)")
                        }
                    }
                    if baseline == nil && ContinuousClock.now >= recoveryDeadline {
                        let reason = self.inserter.unreadableReason(in: appBundleID)
                        Self.logger.notice("correction reading: row=\(rowID, privacy: .public) unreadable=\(reason, privacy: .public)")
                        self.log("snapshot_recovery_rejected", rowID: rowID)
                        return
                    }
                    continue
                }
                guard ContinuousClock.now < deadline else { break }
                let sameElement = watchedTarget.element.map { CFEqual($0, element) } ?? false
                // The dictated words themselves, found among any other text.
                let found = EditedSpan.find(produced: produced, in: value)
                // Terminals and chat apps rename their window at any time. The
                // title does not matter while the dictated words are there.
                let sameEditor = anchor.map { prior in
                    observation.anchor.map {
                        prior.matches($0) || (found != nil && prior.matchesIgnoringTitle($0))
                    } ?? false
                } ?? false
                // When the original reference vanished before the first poll,
                // exact unedited output can establish the insertion's field.
                let confirmedInitialValue = isFirstObservation && ContinuousClock.now < recoveryDeadline
                    && (value == baseline?.expectedValue || Self.isOnly(produced, in: value)
                        || (target.element == nil && (found?.kept ?? 0) >= 3))
                let canEstablishInitialField = confirmedInitialValue && anchor == nil
                    && (target.element == nil || self.inserter.correctionReferenceIsRetired(target))
                // Geometry can be reused by another chat. Require unchanged
                // readback or a narrow correction with at least two unchanged
                // words as textual continuity before adopting a new reference.
                let continuousRebind = sameEditor && (
                    found != nil || (confirmedInitialValue && Self.isOnly(produced, in: value)) || lastObservedValue.map {
                        Self.hasRebindContinuity(previous: $0, current: value)
                    } == true)
                if let anchor, let observedAnchor = observation.anchor,
                   (sameElement || anchor.hasSameLocation(as: observedAnchor)),
                   !anchor.hasSameContext(as: observedAnchor),
                   found == nil || !anchor.hasSameContextIgnoringTitle(as: observedAnchor) {
                    self.log("watch_ended_context_changed", rowID: rowID)
                    settleFinishedEdit()
                    return
                }
                if !sameElement && sameEditor && !continuousRebind {
                    self.log("watch_ended_ambiguous_rebind", rowID: rowID)
                    return
                }
                guard sameElement || continuousRebind || canEstablishInitialField else {
                    stableEdit = nil
                    if !paused { self.log("watch_paused_identity", rowID: rowID); paused = true }
                    if baseline == nil && ContinuousClock.now >= recoveryDeadline {
                        self.log("snapshot_recovery_rejected", rowID: rowID)
                        return
                    }
                    continue
                }
                if baseline == nil {
                    guard confirmedInitialValue else {
                        self.log("snapshot_recovery_rejected", rowID: rowID)
                        return
                    }
                    baseline = InsertionReceipt(rowID: rowID, target: observation.target, produced: produced,
                                                // Some editors end every field with a line break.
                                                expectedValue: Self.isOnly(produced, in: value) ? value : produced,
                                                insertedRange: CFRange(location: 0, length: produced.utf16.count),
                                                appBundleID: appBundleID)
                    self.log("snapshot_recovered", rowID: rowID)
                }
                guard var receipt = baseline else { return }
                if isFirstObservation {
                    isFirstObservation = false
                    if let confirmed = receipt.confirmedWholeFieldBaseline(current: value) {
                        receipt = confirmed
                        self.log("whole_field_baseline_confirmed", rowID: rowID)
                    }
                }
                if !sameElement { self.log("logical_target_rebound", rowID: rowID) }
                watchedTarget = observation.target
                lastObservedValue = value
                // Refresh geometry only after field identity or exact initial
                // output has established continuity with the original editor.
                if (sameElement || anchor == nil), let observedAnchor = observation.anchor { anchor = observedAnchor }
                receipt = InsertionReceipt(rowID: rowID, target: watchedTarget, produced: produced,
                                           expectedValue: receipt.expectedValue, insertedRange: receipt.insertedRange,
                                           appBundleID: appBundleID)
                baseline = receipt
                if paused { self.log("watch_resumed", rowID: rowID); paused = false }
                if receipt.expectedValue == produced, value != produced, value == target.value {
                    self.log("field_cleared", rowID: rowID)
                    settleFinishedEdit()
                    return
                }
                // A cleared field can still hold the editor's own line break.
                if found == nil, value.allSatisfy(\.isNewline) {
                    self.log("field_cleared", rowID: rowID)
                    settleFinishedEdit()
                    return
                }
                // Where the text around the dictation is unchanged, it says
                // which copy of the same words is the dictated one.
                let anchored = Self.isolatedEditedSpan(expected: receipt.expectedValue, current: value,
                                                       range: receipt.insertedRange)
                guard let edited = anchored.map({ EditedSpan.find(produced: produced, in: $0)?.text ?? $0 })
                    ?? found?.text else {
                    // Half of an edit can hide the dictated words for a moment.
                    let since = lostSince ?? .now
                    lostSince = since
                    if ContinuousClock.now - since < self.stability * 3 { continue }
                    self.log("outside_inserted_span", rowID: receipt.rowID)
                    self.logBoundaryMismatch(receipt: receipt, current: value)
                    return
                }
                lostSince = nil
                guard edited != receipt.produced, edited != ignoredEdit else {
                    stableEdit = nil
                    continue
                }
                if edited == stableEdit { stableReads += 1 }
                if edited != stableEdit {
                    stableEdit = edited
                    stableReads = 1
                    stableSince = .now
                    rejectionLogged = false
                    continue
                }
                guard ContinuousClock.now - stableSince >= self.stability else { continue }
                switch self.settle(edited, receipt: receipt, knownTerms: knownTerms, onCandidate: onCandidate) {
                case .reported:
                    return
                case .ignored:
                    ignoredEdit = edited
                    continue
                case .notAWordFix:
                    break
                }
                if !rejectionLogged {
                    rejectionLogged = true
                    let oldWords = receipt.produced.split(whereSeparator: \.isWhitespace).map {
                        String($0).trimmingCharacters(in: .punctuationCharacters)
                    }
                    let newWords = edited.split(whereSeparator: \.isWhitespace).map {
                        String($0).trimmingCharacters(in: .punctuationCharacters)
                    }
                    let changedWords = zip(oldWords, newWords).filter {
                        $0.caseInsensitiveCompare($1) != .orderedSame
                    }.count
                    Self.logger.notice("correction: row=\(receipt.rowID, privacy: .public) event=edit_not_learnable produced_words=\(oldWords.count, privacy: .public) edited_words=\(newWords.count, privacy: .public) changed_word_pairs=\(changedWords, privacy: .public)")
                }
            }
            if !Task.isCancelled { self.log("watch_expired", rowID: rowID) }
        }
    }

    /// The dictated text alone, with or without line breaks after it.
    nonisolated static func isOnly(_ produced: String, in value: String) -> Bool {
        !produced.isEmpty && value.hasPrefix(produced) && value.dropFirst(produced.count).allSatisfy(\.isNewline)
    }

    private enum Settlement { case reported, ignored, notAWordFix }

    /// Reports one finished edit, unless it is plain rewording.
    private func settle(
        _ edited: String, receipt: InsertionReceipt, knownTerms: Set<String>,
        onCandidate: (LearningCandidate, String, InsertionReceipt) -> Void
    ) -> Settlement {
        if var candidate = Self.candidate(produced: receipt.produced, replacement: edited, knownTerms: knownTerms) {
            let verdict = CorrectionJudge.verdict(
                heard: candidate.produced, replacement: candidate.replacement,
                startsSentence: CorrectionJudge.startsSentence(candidate.replacement, in: edited),
                isSpelledCorrectly: {
                    NSSpellChecker.shared.checkSpelling(of: $0, startingAt: 0).location == NSNotFound
                })
            guard verdict != .ignore else {
                log("reworded", rowID: receipt.rowID)
                return .ignored
            }
            candidate.automatic = verdict == .learn
            log(candidate.automatic ? "candidate_accepted" : "candidate_needs_answer", rowID: receipt.rowID)
            onCandidate(candidate, edited, receipt)
            return .reported
        }
        // A term already in the dictionary is still an accepted edit for
        // history, but it must not create a learning action. Keep the public
        // candidate classifier's old nil result for callers that only want
        // new vocabulary.
        if let knownCandidate = Self.alreadyKnownCandidate(
            produced: receipt.produced, replacement: edited, knownTerms: knownTerms
        ) {
            log("already_known", rowID: receipt.rowID)
            onCandidate(knownCandidate, edited, receipt)
            return .reported
        }
        return .notAWordFix
    }

    /// A changed AX object plus an unrelated one-word draft is ambiguous.
    /// Identical readback or a one-word edit retaining two exact words supplies
    /// continuity; field metadata must also match before this rule is used.
    nonisolated static func hasRebindContinuity(previous: String, current: String) -> Bool {
        if previous == current { return true }
        let before = previous.split(whereSeparator: \.isWhitespace)
        let after = current.split(whereSeparator: \.isWhitespace)
        var prefix = 0
        while prefix < min(before.count, after.count), before[prefix] == after[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < min(before.count, after.count) - prefix,
              before[before.count - suffix - 1] == after[after.count - suffix - 1] { suffix += 1 }
        // Selecting/deleting the old word can be observed before typing the
        // replacement. Preserve that gap while retaining two exact words.
        let removed = before.count - prefix - suffix
        let added = after.count - prefix - suffix
        guard prefix + suffix >= 2, added <= 1 else { return false }
        if removed <= 1 { return true }
        // A split fix joins two or three words into one. The same gap applies:
        // the old words can be seen deleted before the joined word is typed.
        guard removed <= 3 else { return false }
        if added == 0 { return true }
        let heard = before[prefix ..< (before.count - suffix)].joined(separator: " ")
        return isSplit(heard.trimmingCharacters(in: .punctuationCharacters),
                       into: after[prefix].trimmingCharacters(in: .punctuationCharacters))
    }

    nonisolated static func isolatedEditedSpan(expected: String, current: String, range: CFRange) -> String? {
        // A sent or cleared composer ends this dictation's observation window.
        guard !current.isEmpty else { return nil }
        let expectedUnits = Array(expected.utf16)
        let currentUnits = Array(current.utf16)
        guard range.location >= 0, range.length >= 0,
              range.location + range.length <= expectedUnits.count,
              currentUnits.count >= expectedUnits.count - range.length else { return nil }
        let prefix = Array(expectedUnits[..<range.location])
        let suffix = Array(expectedUnits[(range.location + range.length)...])
        guard Array(currentUnits.prefix(prefix.count)) == prefix,
              Array(currentUnits.suffix(suffix.count)) == suffix else { return nil }
        let start = prefix.count
        let end = currentUnits.count - suffix.count
        guard end >= start else { return nil }
        return String(decoding: currentUnits[start..<end], as: UTF16.self)
    }

    /// Case folding close to the engine's `str.casefold()`: "ß" becomes "ss".
    /// The engine counts code points, so the split rule here does too.
    nonisolated static func folded(_ text: String) -> String {
        text.uppercased().lowercased()
    }

    /// The engine's split rule (`learning._is_real_split`) without its word
    /// list: `heard` is two or three words that join into `word`.
    nonisolated static func isSplit(_ heard: String, into word: String) -> Bool {
        // The engine takes phrases up to 200 characters. A longer span is no
        // word fix, and the distance below must stay cheap on the main actor.
        guard heard.unicodeScalars.count <= 200, word.unicodeScalars.count <= 200 else { return false }
        let joined = folded(heard.filter { !$0.isWhitespace })
        let target = folded(word)
        guard let joinedFirst = joined.unicodeScalars.first,
              joinedFirst == target.unicodeScalars.first else { return false }
        return editDistance(joined, target) <= min(2, word.unicodeScalars.count / 3)
    }

    nonisolated static func editDistance(_ first: String, _ second: String) -> Int {
        let a = Array(first.unicodeScalars)
        let b = Array(second.unicodeScalars)
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var previous = Array(0...b.count)
        for (i, aChar) in a.enumerated() {
            var current = [i + 1]
            current.reserveCapacity(b.count + 1)
            for (j, bChar) in b.enumerated() {
                let cost = aChar == bChar ? 0 : 1
                current.append(min(
                    previous[j + 1] + 1,
                    current[j] + 1,
                    previous[j] + cost
                ))
            }
            previous = current
        }
        return previous[b.count]
    }

    nonisolated static func candidate(produced: String, replacement: String, knownTerms: Set<String>) -> LearningCandidate? {
        let oldWords = produced.split(whereSeparator: \.isWhitespace).map(String.init)
        let newWords = replacement.split(whereSeparator: \.isWhitespace).map(String.init)
        let oldClean = oldWords.map { $0.trimmingCharacters(in: CharacterSet.punctuationCharacters) }
        let newClean = newWords.map { $0.trimmingCharacters(in: CharacterSet.punctuationCharacters) }
        if oldClean.count == newClean.count {
            let changed = zip(oldClean, newClean).enumerated().filter { _, pair in
                pair.0.caseInsensitiveCompare(pair.1) != .orderedSame
            }
            if changed.count == 1 {
                for (_, pair) in changed {
                    let oldWord = pair.0
                    let clean = pair.1
                    guard let first = clean.first, clean.count > 1 else { continue }
                    let known = knownTerms.contains(clean.lowercased())
                    guard !known else { continue }
                    return LearningCandidate(produced: oldWord, replacement: clean, reason: first.isUppercase ? "capitalized" : "unknown")
                }
                return nil
            }
            guard changed.isEmpty else { return nil }
            let caseChanged = zip(oldClean, newClean).filter { pair in
                pair.0 != pair.1
            }
            guard caseChanged.count == 1, let pair = caseChanged.first else { return nil }
            let oldWord = pair.0
            let clean = pair.1
            guard clean.count > 1, clean.dropFirst().contains(where: \.isUppercase) else { return nil }
            guard !knownTerms.contains(clean.lowercased()) else { return nil }
            return LearningCandidate(produced: oldWord, replacement: clean, reason: "capitalized")
        }
        let diff = oldClean.count - newClean.count
        guard diff == 1 || diff == 2, !newClean.isEmpty else { return nil }
        var prefix = 0
        while prefix < newClean.count,
              oldClean[prefix].caseInsensitiveCompare(newClean[prefix]) == .orderedSame {
            prefix += 1
        }
        var suffix = 0
        while suffix < newClean.count - prefix,
              oldClean[oldClean.count - suffix - 1].caseInsensitiveCompare(newClean[newClean.count - suffix - 1]) == .orderedSame {
            suffix += 1
        }
        let oldMiddle = oldClean[prefix ..< (oldClean.count - suffix)]
        let newMiddle = newClean[prefix ..< (newClean.count - suffix)]
        guard (2...3).contains(oldMiddle.count), newMiddle.count == 1,
              oldMiddle.allSatisfy({ !$0.isEmpty }),
              let clean = newMiddle.first, clean.count > 1 else {
            return nil
        }
        // Keep punctuation inside the span ("Jean- Luc"), so the pair matches
        // what Undertone types the next time. Only the outer edges are trimmed.
        let heard = oldWords[prefix ..< (oldWords.count - suffix)].joined(separator: " ")
            .trimmingCharacters(in: .punctuationCharacters)
        guard isSplit(heard, into: clean) else { return nil }
        guard !knownTerms.contains(clean.lowercased()) else { return nil }
        // A capital anywhere marks a name ("iPhone"). The spell checker knows
        // such names, so it must not be asked whether they are misspelled.
        return LearningCandidate(
            produced: heard,
            replacement: clean,
            reason: clean.contains(where: \.isUppercase) ? "capitalized" : "unknown"
        )
    }

    nonisolated static func alreadyKnownCandidate(
        produced: String, replacement: String, knownTerms: Set<String>
    ) -> LearningCandidate? {
        guard let candidate = candidate(produced: produced, replacement: replacement, knownTerms: []) else {
            return nil
        }
        guard knownTerms.contains(candidate.replacement.lowercased()) else { return nil }
        return LearningCandidate(produced: candidate.produced,
                                 replacement: candidate.replacement,
                                 reason: "already_known")
    }
}
