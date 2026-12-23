import XCTest
@testable import UndertoneApp

@MainActor
final class TimelineFeedTests: XCTestCase {
    private let calendar = Calendar.current
    private var now: Date { calendar.date(from: DateComponents(year: 2026, month: 12, day: 22, hour: 12))! }

    private func row(_ id: Int, daysAgo: Int, hour: Int = 9) -> HistoryRow {
        HistoryRow(id: id, ts: stamp(daysAgo, hour), appBundleID: nil, rawText: "hello", cleanText: "Hello.",
                   editedText: nil, sttMS: nil, llmMS: nil, insertMS: nil, totalMS: nil, insertMode: nil,
                   audioSeconds: nil, guardFired: nil, model: nil, audioPath: nil)
    }

    private func stamp(_ daysAgo: Int, _ hour: Int) -> Double {
        let day = calendar.date(byAdding: .day, value: -daysAgo, to: calendar.startOfDay(for: now))!
        return calendar.date(byAdding: .hour, value: hour, to: day)!.timeIntervalSince1970
    }

    private func meeting(_ id: String, daysAgo: Int, hour: Int = 10, summary: String? = nil) -> MeetingSession {
        let start = stamp(daysAgo, hour)
        return MeetingSession(sessionID: id, title: "Planning \(id)", startedAt: start, endedAt: start + 2_400,
                              status: "ended", summary: summary)
    }

    func testDictationsAndMeetingsShareDaysNewestFirst() {
        let days = TimelineFeed.days(rows: [row(3, daysAgo: 0), row(1, daysAgo: 1)],
                                     meetings: [meeting("a", daysAgo: 0), meeting("b", daysAgo: 1, hour: 8)],
                                     filter: .everything, query: "", hasEarlierRows: false, now: now)
        XCTAssertEqual(days.map(\.name), ["Today", "Yesterday"])
        XCTAssertEqual(days[0].entries.map(\.id), ["meeting a", "dictation 3"])
        XCTAssertEqual(days[1].entries.map(\.id), ["dictation 1", "meeting b"])
    }

    func testFiltersAndSearchNarrowMeetings() {
        let rows = [row(1, daysAgo: 0)]
        let meetings = [meeting("a", daysAgo: 0), meeting("b", daysAgo: 0, summary: "- Roadmap moves")]
        func ids(_ filter: TimelineFilter, _ query: String = "") -> [String] {
            TimelineFeed.days(rows: rows, meetings: meetings, filter: filter, query: query,
                              hasEarlierRows: false, now: now).flatMap(\.entries).map(\.id).sorted()
        }
        XCTAssertEqual(ids(.dictation), ["dictation 1"])
        XCTAssertEqual(ids(.meetings), ["meeting a", "meeting b"])
        XCTAssertEqual(ids(.meetings, "roadmap"), ["meeting b"])
    }

    func testOlderMeetingsWaitForTheDictationsAroundThem() {
        let rows = [row(9, daysAgo: 0), row(8, daysAgo: 1)]
        let meetings = [meeting("old", daysAgo: 5)]
        func count(_ filter: TimelineFilter, earlier: Bool) -> Int {
            TimelineFeed.days(rows: rows, meetings: meetings, filter: filter, query: "",
                              hasEarlierRows: earlier, now: now).count
        }
        XCTAssertEqual(count(.everything, earlier: true), 2)
        XCTAssertEqual(count(.everything, earlier: false), 3)
        XCTAssertEqual(count(.meetings, earlier: true), 1)
    }

    func testMeetingLineSkipsHeadingsAndEmptySections() {
        let summary = "## Decisions\n- None noted.\n\n## Key points\n- The v4 plan is confirmed."
        XCTAssertEqual(TimelineFeed.meetingLine(meeting("a", daysAgo: 0, summary: summary)),
                       "40 min. The v4 plan is confirmed.")
        XCTAssertEqual(TimelineFeed.meetingLine(meeting("a", daysAgo: 0)), "40 min. No summary yet.")
    }

    func testElapsedReadsLikeAClock() {
        let start = Date(timeIntervalSince1970: 1_000)
        XCTAssertEqual(RecordingStrip.elapsed(since: start, now: start.addingTimeInterval(724)), "12:04")
        XCTAssertEqual(RecordingStrip.elapsed(since: start, now: start.addingTimeInterval(3_725)), "1:02:05")
        XCTAssertEqual(RecordingStrip.elapsed(since: nil, now: start), "0:00")
    }
}

final class RemovedWordsTests: XCTestCase {
    private func marked(_ raw: String, _ cleaned: String) -> String {
        RemovedWords.parts(raw: raw, cleaned: cleaned)
            .map { $0.removed ? "[\($0.text.trimmingCharacters(in: .whitespaces))] " : $0.text }.joined()
    }

    func testRemovedWordsGoBackWhereTheyWereSaid() {
        XCTAssertEqual(
            marked("Um so hey can you uh send it by Tuesday no wait Wednesday", "Hey, can you send it by Wednesday?"),
            "[Um so] Hey, can you [uh] send it by [Tuesday no wait] Wednesday?")
    }

    func testCaseAndPunctuationAloneRemoveNothing() {
        let parts = RemovedWords.parts(raw: "okay tell me what you fixed", cleaned: "Okay, tell me what you fixed.")
        XCTAssertFalse(RemovedWords.removedAny(parts))
        XCTAssertEqual(parts.map(\.text).joined(), "Okay, tell me what you fixed.")
    }

    func testTheCleanedTextSurvivesWhole() {
        let cleaned = "First point.\n\nSecond point, with Qwen."
        let kept = RemovedWords.parts(raw: "um first point second point with quinn you know", cleaned: cleaned)
            .filter { !$0.removed }.map(\.text).joined()
        XCTAssertEqual(kept.split(whereSeparator: \.isWhitespace), cleaned.split(whereSeparator: \.isWhitespace))
        XCTAssertTrue(kept.contains("\n\n"))
    }

    func testEmptyTextsAreSafe() {
        XCTAssertEqual(RemovedWords.parts(raw: "", cleaned: ""), [])
        XCTAssertEqual(marked("um", ""), "[um] ")
        XCTAssertEqual(marked("", "Hello."), "Hello.")
    }
}

final class SettingsAndSetupTests: XCTestCase {
    private func permissions(_ mic: Bool, _ accessibility: Bool, _ input: Bool) -> PermissionSnapshot {
        PermissionSnapshot(microphoneGranted: mic, microphoneUndetermined: false, accessibilityGranted: accessibility,
                           inputMonitoringGranted: input, screenRecordingGranted: false)
    }

    func testSetupAsksForOneMissingThingAtATime() {
        XCTAssertEqual(SetupStep.current(permissions(false, false, false), globeKeyNeedsChange: true), .microphone)
        XCTAssertEqual(SetupStep.current(permissions(true, false, false), globeKeyNeedsChange: true), .accessibility)
        XCTAssertEqual(SetupStep.current(permissions(true, true, false), globeKeyNeedsChange: true), .inputMonitoring)
        XCTAssertEqual(SetupStep.current(permissions(true, true, true), globeKeyNeedsChange: true), .globeKey)
        XCTAssertEqual(SetupStep.current(permissions(true, true, true), globeKeyNeedsChange: false), .tryIt)
    }

    func testHealthLineNamesTheFirstProblem() {
        var engine = EngineHealth()
        XCTAssertEqual(HealthLine.current(engine, permissionsReady: true), .notRunning)
        engine.reachable = true
        XCTAssertEqual(HealthLine.current(engine, permissionsReady: true), .gettingReady)
        engine.whisper = "warm"; engine.cleanup = "warm"
        XCTAssertEqual(HealthLine.current(engine, permissionsReady: true), .working)
        XCTAssertEqual(HealthLine.current(engine, permissionsReady: false), .needsPermission)
        engine.cleanup = "error"; engine.errorMessage = "Model missing"
        XCTAssertEqual(HealthLine.current(engine, permissionsReady: true), .problem("Model missing"))
    }

    func testEveryCleanupLevelHasItsOwnExample() {
        let texts = FlowMenu.cleanupLevels.map { CleanupExample.example(level: $0.id, tidy: true).text }
        XCTAssertEqual(Set(texts).count, FlowMenu.cleanupLevels.count)
        XCTAssertTrue(CleanupExample.example(level: "medium", tidy: false).text.contains("No wait"))
    }

    func testRemovedKindsDecodeAndReadPlainly() throws {
        let json = #"{"id":20,"days":7,"dictations":2,"kinds":[{"kind":"um_uh","count":9,"kept":false},{"kind":"like","count":1,"kept":true},{"kind":"new_kind","count":3,"kept":false}]}"#
        let kinds = try XCTUnwrap(JSONDecoder().decode(EngineResponse.self, from: Data(json.utf8)).kinds)
        XCTAssertEqual(kinds.map(\.countText), ["9 times", "about once", "about 3 times"])
        XCTAssertEqual(kinds.map(\.kept), [false, true, false])
        XCTAssertNil(kinds[2].name)
    }

    func testPreviewCanOpenOnePage() {
        XCTAssertEqual(AppPage.initialPreview(arguments: ["app", "--page", "words"]), .words)
        XCTAssertNil(AppPage.initialPreview(arguments: ["app", "--page"]))
    }
}
