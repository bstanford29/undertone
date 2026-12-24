import XCTest
import ApplicationServices
@testable import UndertoneApp

@MainActor
private final class ScriptedCorrectionFields: CorrectionFieldReading {
    let initialAnchor: CorrectionFieldAnchor?
    let retired: Bool
    let observations: [CorrectionFieldObservation?]
    private var index = 0
    private(set) var readingLog: [String] = []

    init(anchor: CorrectionFieldAnchor?, retired: Bool = false, observations: [CorrectionFieldObservation?]) {
        self.initialAnchor = anchor
        self.retired = retired
        self.observations = observations
    }

    /// Answers to `beginReading`, in order. The last one repeats.
    var readingResults = ["asked"]
    func beginReading(_ target: TargetSnapshot) -> String {
        readingLog.append("begin")
        return readingResults.count > 1 ? readingResults.removeFirst() : readingResults[0]
    }
    func unreadableReason(in appBundleID: String) -> String { "fixture" }
    func endReading() { readingLog.append("end") }
    func correctionAnchor(for target: TargetSnapshot) -> CorrectionFieldAnchor? { initialAnchor }
    func correctionReferenceIsRetired(_ target: TargetSnapshot) -> Bool { retired }
    func correctionObservation(in appBundleID: String) -> CorrectionFieldObservation? {
        guard !observations.isEmpty else { return nil }
        let observation = observations[min(index, observations.count - 1)]
        index += 1
        return observation
    }
}

@MainActor
final class CorrectionWatcherTests: XCTestCase {
    private let oldElement = AXUIElementCreateApplication(101)
    private let newElement = AXUIElementCreateApplication(102)
    private let window = AXUIElementCreateApplication(201)
    private let otherWindow = AXUIElementCreateApplication(202)

    private func anchor(y: CGFloat = 40, identifier: String? = nil, otherWindow: Bool = false, role: String = kAXTextAreaRole) -> CorrectionFieldAnchor {
        CorrectionFieldAnchor(window: otherWindow ? self.otherWindow : window, role: role,
                              identifier: identifier, frame: CGRect(x: 20, y: y, width: 400, height: 60))
    }

    private func original(value: String = "", location: Int = 0) -> TargetSnapshot {
        TargetSnapshot(bundleID: "fixture.app", element: oldElement, value: value,
                       selectedText: "", selectedRange: CFRange(location: location, length: 0))
    }

    private func field(_ value: String, newElement: Bool = false,
                       anchor: CorrectionFieldAnchor? = nil, bundle: String = "fixture.app") -> CorrectionFieldObservation {
        CorrectionFieldObservation(
            target: TargetSnapshot(bundleID: bundle, element: newElement ? self.newElement : oldElement,
                                   value: value, selectedText: nil, selectedRange: nil),
            anchor: anchor ?? self.anchor())
    }

    private func run(_ observations: [CorrectionFieldObservation?], target: TargetSnapshot? = nil,
                     produced: String = "Nora", initialAnchor: CorrectionFieldAnchor? = nil,
                     retired: Bool = false, noAnchor: Bool = false,
                     wait: Duration = .milliseconds(280)) async -> [LearningCandidate] {
        let reader = ScriptedCorrectionFields(anchor: noAnchor ? nil : initialAnchor ?? anchor(),
                                              retired: retired, observations: observations)
        let watcher = EditWatcher(inserter: reader, interval: .milliseconds(3),
                                  duration: .milliseconds(200), stability: .milliseconds(2))
        var candidates: [LearningCandidate] = []
        watcher.start(rowID: 1, produced: produced, target: target ?? original(), knownTerms: []) { candidate, _, _ in
            candidates.append(candidate)
        }
        try? await Task.sleep(for: wait)
        watcher.cancel()
        return candidates
    }

    func testLearnsWhenEditorReplacesItsAXElementDuringTheCorrection() async {
        let result = await run([field("Please call Nora"), field("Please call Zelvoriax", newElement: true)],
                               produced: "Please call Nora")
        XCTAssertEqual(result, [LearningCandidate(produced: "Nora", replacement: "Zelvoriax", reason: "capitalized")])
    }

    func testPausesWhileCopyingAndResumesInTheSameLogicalEditor() async {
        let result = await run([
            field("Please call Nora"), nil, field("Source", newElement: true, anchor: anchor(y: 300)), nil,
            field("Please call Zelvoriax", newElement: true)
        ], produced: "Please call Nora")
        XCTAssertEqual(result.first?.replacement, "Zelvoriax")
        XCTAssertEqual(result.count, 1)
    }

    func testCopyFromDifferentRoleMetadataOrWindowPausesThenLearnsOnReturn() async {
        var otherPlaceholder = anchor(y: 300)
        otherPlaceholder.placeholder = "Search"
        let sources = [otherPlaceholder, anchor(y: 300, role: kAXTextFieldRole), anchor(otherWindow: true)]
        for source in sources {
            let result = await run([field("Please call Nora"), field("Copied source", newElement: true, anchor: source),
                                    field("Please call Zelvoriax", newElement: true)], produced: "Please call Nora")
            XCTAssertEqual(result.first?.replacement, "Zelvoriax")
        }
    }

    func testShortExactFirstReadCanRepairStaleValueWithReplacedReference() async {
        let result = await run([field("Nora", newElement: true), field("Zelvoriax", newElement: true)],
                               target: original(value: "Message"))
        XCTAssertEqual(result.first?.replacement, "Zelvoriax")
    }

    func testRebindSurvivesDeletingAWordBeforeTypingItsReplacement() async {
        let result = await run([field("Please call Nora"), field("Please call", newElement: true),
                                field("Please call Zelvoriax")], produced: "Please call Nora")
        XCTAssertEqual(result.first?.replacement, "Zelvoriax")
    }

    func testSamePositionUnrelatedSingleWordDraftDoesNotLearn() async {
        let result = await run([field("Okay"), field("Thanks", newElement: true)], produced: "Okay")
        XCTAssertTrue(result.isEmpty)
    }

    func testOneWordDictationCanRebindWhileUnchangedThenLearn() async {
        let result = await run([field("Nora"), field("Nora", newElement: true), field("Zelvoriax", newElement: true)])
        XCTAssertEqual(result.first?.replacement, "Zelvoriax")
    }

    func testConversationContextChangesRejectEvenAtTheSamePosition() async {
        for key in ["placeholder", "description"] {
            var changed = anchor()
            switch key {
            case "placeholder": changed.placeholder = "Message other conversation"
            default: changed.description = "Other conversation"
            }
            let result = await run([field("Please call Nora"),
                                    field("Please call Zelvoriax", newElement: true, anchor: changed)],
                                   produced: "Please call Nora")
            XCTAssertTrue(result.isEmpty, key)
        }
    }

    func testReusedPhysicalReferenceCannotIgnoreChangedConversationMetadata() async {
        var changed = anchor()
        changed.windowTitle = "Other conversation"
        let result = await run([field("Nora"), field("Zelvoriax", anchor: changed)])
        XCTAssertTrue(result.isEmpty)
    }

    func testNeverRebindsToAnotherFieldEvenWhenItContainsTheSameOutput() async {
        let other = anchor(y: 300)
        let result = await run([field("Nora", newElement: true, anchor: other),
                                field("Zelvoriax", newElement: true, anchor: other)])
        XCTAssertTrue(result.isEmpty)
    }

    func testNeverRebindsAcrossWindowsOrApps() async {
        let result = await run([
            field("Nora"), field("Zelvoriax", newElement: true, anchor: anchor(otherWindow: true)),
            field("Zelvoriax", newElement: true, bundle: "other.app")
        ])
        XCTAssertTrue(result.isEmpty)
    }

    func testRetiredInitialReferenceRequiresExactUneditedReadback() async {
        let accepted = await run([field("Nora", newElement: true), field("Zelvoriax", newElement: true)],
                                 retired: true, noAnchor: true)
        XCTAssertEqual(accepted.first?.replacement, "Zelvoriax")
        let rejected = await run([field("Zelvoriax", newElement: true)], retired: true, noAnchor: true)
        XCTAssertTrue(rejected.isEmpty)
    }

    func testLiveUnanchoredReferenceCannotAdoptAnotherField() async {
        let result = await run([field("Nora", newElement: true), field("Zelvoriax", newElement: true)], noAnchor: true)
        XCTAssertTrue(result.isEmpty)
    }

    func testMissingSnapshotRecoversOnlyAfterExactOriginalAppReadback() async {
        let missing = TargetSnapshot(bundleID: "fixture.app", element: nil, value: nil, selectedText: nil, selectedRange: nil)
        let accepted = await run([nil, field("Nora", newElement: true), field("Zelvoriax", newElement: true)],
                                 target: missing, noAnchor: true)
        XCTAssertEqual(accepted.first?.replacement, "Zelvoriax")
        let alreadyEdited = await run([field("Zelvoriax", newElement: true)], target: missing, noAnchor: true)
        XCTAssertTrue(alreadyEdited.isEmpty)
        let unknownApp = TargetSnapshot(bundleID: nil, element: nil, value: nil, selectedText: nil, selectedRange: nil)
        let unknown = await run([field("Nora", newElement: true), field("Zelvoriax", newElement: true)],
                                target: unknownApp, noAnchor: true)
        XCTAssertTrue(unknown.isEmpty)
    }

    func testClearingComposerStopsBeforeAnUnrelatedNextMessage() async {
        let result = await run([field("Nora"), field(""), field("Zelvoriax")])
        XCTAssertTrue(result.isEmpty)
    }

    func testReturningToPreInsertionPlaceholderAlsoEndsWatching() async {
        let result = await run([field("Nora"), field("Message"), field("Zelvoriax")],
                               target: original(value: "Message"))
        XCTAssertTrue(result.isEmpty)
    }

    func testChangesOutsideTheDictatedSpanTeachNothingButKeepWatching() async {
        let target = original(value: "Before:  after", location: 8)
        let outside = await run([field("Before: Please call Nora after"), field("Changed: Please call Nora after", newElement: true)],
                                target: target, produced: "Please call Nora")
        XCTAssertTrue(outside.isEmpty)
        let fixedLater = await run([field("Before: Please call Nora after"), field("Changed: Please call Nora after", newElement: true),
                                    field("Changed: Please call Norvah after", newElement: true)],
                                   target: target, produced: "Please call Nora")
        XCTAssertEqual(fixedLater.first?.replacement, "Norvah")
        XCTAssertEqual(fixedLater.count, 1)
    }

    func testAnEarlierCopyOfTheSameSentenceDoesNotHideTheFix() async {
        let before = "Please open Thor now. "
        let result = await run([field(before + "Please open Thor now"), field(before + "Please open Thaw now"),
                                field(before + "Please open Thaw now and more")],
                               target: original(value: before, location: before.utf16.count), produced: "Please open Thor now")
        XCTAssertEqual(result.map(\.replacement), ["Thaw"])
    }

    func testATerminalThatRenamesItsWindowStillLearns() async {
        var renamed = anchor()
        renamed.windowTitle = "building"
        let result = await run([field("> Please open Thor now", anchor: renamed), field("> Please open Thaw now", anchor: renamed)],
                               target: original(value: "> ", location: 2), produced: "Please open Thor now")
        XCTAssertEqual(result, [LearningCandidate(produced: "Thor", replacement: "Thaw", reason: "capitalized")])
    }

    func testARenamedWindowWithoutTheDictatedWordsEndsTheWatch() async {
        var renamed = anchor()
        renamed.windowTitle = "Other conversation"
        let result = await run([field("Please open Thor now"), field("Something else", anchor: renamed),
                                field("Please open Thaw now")], produced: "Please open Thor now")
        XCTAssertTrue(result.isEmpty)
    }

    func testAFieldThatOnlyBecomesReadableLaterIsRecoveredBesideOtherText() async {
        let missing = TargetSnapshot(bundleID: "fixture.app", element: nil, value: nil, selectedText: nil, selectedRange: nil)
        let result = await run([nil, nil, nil, field("Hi there. Please open Thor now", newElement: true),
                                field("Hi there. Please open Thaw now", newElement: true)],
                               target: missing, produced: "Please open Thor now", noAnchor: true)
        XCTAssertEqual(result.first?.replacement, "Thaw")
        let unrelated = await run([field("Search for Thaw now", newElement: true)],
                                  target: missing, produced: "Please open Thor now", noAnchor: true)
        XCTAssertTrue(unrelated.isEmpty)
    }

    func testAnEditorThatEndsWithALineBreakLearnsAndCountsAsClearedWhenOnlyThatIsLeft() async {
        let missing = TargetSnapshot(bundleID: "fixture.app", element: nil, value: nil, selectedText: nil, selectedRange: nil)
        let learned = await run([nil, field("Nora\n", newElement: true), field("Zelvoriax\n", newElement: true)],
                                target: missing, noAnchor: true)
        XCTAssertEqual(learned.first?.replacement, "Zelvoriax")
        let cleared = await run([nil, field("Nora\n", newElement: true), field("\n", newElement: true),
                                 field("Zelvoriax\n", newElement: true)], target: missing, noAnchor: true)
        XCTAssertTrue(cleared.isEmpty)
    }

    func testAFailedRequestToReadIsMadeAgainAndAnAnsweredOneIsNot() async {
        for (results, begins) in [(["not_in_front", "not_in_front", "asked"], 3), (["asked"], 1), (["not_needed"], 1)] {
            let reader = ScriptedCorrectionFields(anchor: nil, observations: [nil])
            reader.readingResults = results
            let watcher = EditWatcher(inserter: reader, interval: .milliseconds(3), duration: .milliseconds(200),
                                      stability: .milliseconds(2), recovery: .milliseconds(100))
            let missing = TargetSnapshot(bundleID: "fixture.app", element: nil, value: nil, selectedText: nil, selectedRange: nil)
            watcher.start(rowID: 1, produced: "Nora", target: missing, knownTerms: []) { _, _, _ in }
            try? await Task.sleep(for: .milliseconds(180))
            XCTAssertEqual(reader.readingLog.filter { $0 == "begin" }.count, begins, "\(results)")
            XCTAssertEqual(reader.readingLog.last, "end")
        }
    }

    func testReadingEndsWithTheWatchAndNeverEndsTheNextOne() async {
        let reader = ScriptedCorrectionFields(anchor: anchor(), observations: [field("Nora"), field("")])
        let watcher = EditWatcher(inserter: reader, interval: .milliseconds(3), duration: .milliseconds(200), stability: .milliseconds(2))
        watcher.start(rowID: 1, produced: "Nora", target: original(), knownTerms: []) { _, _, _ in }
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(reader.readingLog, ["end", "begin", "end"])

        let steady = ScriptedCorrectionFields(anchor: anchor(), observations: [field("Nora")])
        let second = EditWatcher(inserter: steady, interval: .milliseconds(20), duration: .seconds(5), stability: .milliseconds(2))
        second.start(rowID: 1, produced: "Nora", target: original(), knownTerms: []) { _, _, _ in }
        second.start(rowID: 2, produced: "Nora", target: original(), knownTerms: []) { _, _, _ in }
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(steady.readingLog.last, "begin")
        second.cancel()
        XCTAssertEqual(steady.readingLog.last, "end")
    }

    func testSendingRightAfterTheFixStillLearns() async {
        let reader = ScriptedCorrectionFields(anchor: anchor(), observations: [
            field("Please open Thor now"), field("Please open Thaw now"), field("Please open Thaw now"), field("")])
        let watcher = EditWatcher(inserter: reader, interval: .milliseconds(3), duration: .milliseconds(400), stability: .seconds(5))
        var found: [LearningCandidate] = []
        watcher.start(rowID: 1, produced: "Please open Thor now", target: original(), knownTerms: []) { candidate, _, _ in
            found.append(candidate)
        }
        try? await Task.sleep(for: .milliseconds(200))
        watcher.cancel()
        XCTAssertEqual(found.map(\.replacement), ["Thaw"])
    }

    func testRewordingIsNotLearnedAndOrdinaryLookalikesAskFirst() async {
        let reworded = await run([field("See you on Monday then"), field("See you on Tuesday then")], produced: "See you on Monday then")
        XCTAssertTrue(reworded.isEmpty)
        let lookalike = await run([field("It came form there"), field("It came from there")], produced: "It came form there")
        XCTAssertEqual(lookalike.first?.automatic, false)
    }

    func testSpanIsFoundInWrappedAndDecoratedText() {
        let produced = "Open the Thor app, and then close it."
        let screen = "\u{2502} > Open the Thaw app, \u{2502}\n\u{2502}   and then close it.   \u{2502}\n  ? for shortcuts"
        XCTAssertEqual(EditedSpan.find(produced: produced, in: screen),
                       EditedSpan.Match(text: "Open the Thaw app, and then close it.", kept: 7, unchanged: false))
        XCTAssertEqual(EditedSpan.find(produced: produced, in: "x " + produced + " more")?.unchanged, true)
        XCTAssertNil(EditedSpan.find(produced: produced, in: "Nothing of that here"))
        XCTAssertNil(EditedSpan.find(produced: "Nora", in: "Zelvoriax"))
        XCTAssertEqual(EditedSpan.find(produced: "Check the super base logs", in: "Check the Supabase logs")?.text, "Check the Supabase logs")
        // The next word on a screen is not a correction of a deleted last word.
        XCTAssertNil(EditedSpan.find(produced: "Please open Thor", in: "Please open shortcuts menu"))
        XCTAssertEqual(EditedSpan.find(produced: "Please open Thor", in: "Please open Thaw menu")?.text, "Please open Thaw")
        // Two different fixes of the same words cannot be told apart.
        XCTAssertNil(EditedSpan.find(produced: "Please open Thor now", in: "Please open Thaw now. Please open Thob now"))
    }

    func testJudgeSeparatesNamesLookalikesAndRewording() {
        let words: Set<String> = ["thaw", "Thaw", "monday", "Monday", "Tuesday", "great", "Great", "good", "Good",
                                  "from", "form", "updated", "update", "claude", "Claude", "cloud"]
        func verdict(_ heard: String, _ now: String, start: Bool = false) -> CorrectionJudge.Verdict {
            CorrectionJudge.verdict(heard: heard, replacement: now, startsSentence: start) { words.contains($0) }
        }
        XCTAssertEqual(verdict("Thor", "Thaw"), .learn)
        XCTAssertEqual(verdict("Thor", "Thaw", start: true), .learn)
        XCTAssertEqual(verdict("Quinn", "Qwen"), .learn)
        XCTAssertEqual(verdict("cloud", "Claude"), .learn)
        XCTAssertEqual(verdict("Monday", "Tuesday"), .ignore)
        XCTAssertEqual(verdict("Good", "Great", start: true), .ignore)
        XCTAssertEqual(verdict("form", "from"), .ask)
        XCTAssertEqual(verdict("update", "updated"), .ignore)
        XCTAssertEqual(verdict("10", "12"), .ignore)
        XCTAssertTrue(CorrectionJudge.startsSentence("Thaw", in: "Done. Thaw it"))
        XCTAssertFalse(CorrectionJudge.startsSentence("Thaw", in: "Open Thaw, please"))
    }

    func testAnchorRequiresWindowRoleAndPositionAndRejectsDuplicateIDsElsewhere() {
        XCTAssertTrue(anchor().matches(anchor()))
        XCTAssertFalse(anchor().matches(anchor(y: 300)))
        XCTAssertFalse(anchor().matches(anchor(otherWindow: true)))
        XCTAssertFalse(anchor(identifier: "composer").matches(anchor(identifier: "search")))
        XCTAssertFalse(anchor(identifier: "composer").matches(anchor(y: 300, identifier: "composer")))
        let grown = CorrectionFieldAnchor(window: window, role: kAXTextAreaRole, identifier: nil,
                                          frame: CGRect(x: 20, y: 10, width: 400, height: 90))
        XCTAssertTrue(anchor().matches(grown))
        let noGeometry = CorrectionFieldAnchor(window: window, role: kAXTextAreaRole, identifier: nil, frame: nil)
        XCTAssertFalse(noGeometry.matches(noGeometry))
    }

    func testPausedWatchDoesNotExtendItsDeadline() async {
        let observations = [field("Nora")] + Array<CorrectionFieldObservation?>(repeating: nil, count: 90)
            + [field("Zelvoriax")]
        // A broken extended deadline would reach the late edit around 280ms.
        // Keep the harness alive well beyond that point so it cannot hide it.
        let result = await run(observations, wait: .milliseconds(650))
        XCTAssertTrue(result.isEmpty)
    }

    func testStartingAnotherDictationCancelsThePreviousWatch() async {
        let reader = ScriptedCorrectionFields(anchor: anchor(), observations: [field("Noah"), field("Zelvoriax")])
        let watcher = EditWatcher(inserter: reader, interval: .milliseconds(3),
                                  duration: .milliseconds(200), stability: .milliseconds(2))
        var rows: [Int] = []
        watcher.start(rowID: 1, produced: "Nora", target: original(), knownTerms: []) { _, _, receipt in rows.append(receipt.rowID) }
        watcher.start(rowID: 2, produced: "Noah", target: original(), knownTerms: []) { _, _, receipt in rows.append(receipt.rowID) }
        try? await Task.sleep(for: .milliseconds(280))
        watcher.cancel()
        XCTAssertEqual(rows, [2])
    }
}
