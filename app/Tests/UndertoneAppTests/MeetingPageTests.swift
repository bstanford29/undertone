import XCTest
@testable import UndertoneApp

@MainActor
final class MeetingPageTests: XCTestCase {
    private func chunk(_ seq: Int, _ offset: Double, _ speaker: MeetingSpeaker, _ text: String?,
                       clean: String? = nil, status: String = "complete") -> MeetingChunkRecord {
        MeetingChunkRecord(seq: seq, offsetS: offset, durationS: 10, speaker: speaker, status: status, text: text,
                           sttMS: nil, errorCode: nil, retainedPath: nil, voiceActivity: true, cleanText: clean)
    }

    // MARK: Notes

    private let summary = """
    The launch moves to March.

    ## Key points
    - Design signs off first.
    - Priya tells Northwind.

    ## Decisions
    - None noted.

    ## Action items
    - You send v4.
    """

    func testFilledLinesSitUnderTheTypedLineTheyAnswer() {
        let links = [
            MeetingNoteLink(section: "Key points", text: "Design signs off first.", note: "- can it move up?", sources: [4]),
            MeetingNoteLink(section: "Key points", text: "Priya tells Northwind.", note: nil, sources: [9]),
        ]
        let layout = MeetingNotesLayout.build(notes: "launch\n- can it move up?\n\n  sam??  ", summary: summary,
                                              links: links, showsTodos: true)
        XCTAssertEqual(layout.lead, ["The launch moves to March."])
        XCTAssertEqual(layout.blocks, [
            .init(typed: ["launch", "- can it move up?"], lines: [.init(text: "Design signs off first.", sources: [4])]),
            .init(typed: ["sam??"]),
            .init(heading: "Also came up", lines: [.init(text: "Priya tells Northwind.", sources: [9])]),
        ])
    }

    func testEveryTypedLineAndEveryFilledLineIsShownExactlyOnce() {
        let layout = MeetingNotesLayout.build(notes: "same\nsame\nother", summary: summary, links: [
            MeetingNoteLink(section: "Key points", text: "Design signs off first.", note: "same", sources: []),
            MeetingNoteLink(section: "Key points", text: "Priya tells Northwind.", note: "gone since", sources: []),
        ], showsTodos: false)
        XCTAssertEqual(layout.blocks.flatMap(\.typed), ["same", "same", "other"])
        XCTAssertEqual(layout.blocks.flatMap(\.lines).map(\.text),
                       ["Design signs off first.", "Priya tells Northwind.", "You send v4."])
    }

    func testAnEditedLineKeepsItsWordsButLosesItsSource() {
        let links = [MeetingNoteLink(section: "Key points", text: "The old wording.", note: nil, sources: [3])]
        let layout = MeetingNotesLayout.build(notes: "", summary: "## Key points\n- My wording.", links: links, showsTodos: true)
        XCTAssertEqual(layout.blocks, [.init(heading: "Key points", lines: [.init(text: "My wording.", sources: [])])])
    }

    // MARK: Transcript

    func testTurnsJoinOneSpeakerAndSkipSilence() {
        let turns = MeetingTurn.build([
            chunk(3, 30, .others, "Bye."), chunk(0, 0, .me, "Um, hello", clean: "Hello"),
            chunk(1, 0, .others, ""), chunk(2, 10, .me, "there."),
        ], exact: false)
        XCTAssertEqual(turns.map(\.id), [0, 3])
        XCTAssertEqual(turns[0].text(exact: false), "Hello there.")
        XCTAssertEqual(turns[0].text(exact: true), "Um, hello there.")
    }

    func testAChunkOfOnlyUmsShowsOnlyWithEveryWord() {
        let chunks = [chunk(0, 0, .me, "Um.", clean: "")]
        XCTAssertTrue(MeetingTurn.build(chunks, exact: false).isEmpty)
        XCTAssertEqual(MeetingTurn.build(chunks, exact: true).count, 1)
    }

    func testWaitingAndFailedAudioKeepTheirOwnRows() {
        let turns = MeetingTurn.build([
            chunk(0, 0, .me, "One"), chunk(1, 10, .me, nil, status: "error"),
            chunk(2, 20, .me, nil, status: "pending"), chunk(3, 30, .me, "Four"),
        ], exact: false)
        XCTAssertEqual(turns.map(\.id), [0, 1, 2, 3])
        XCTAssertTrue(turns[1].hasFailed)
        XCTAssertTrue(turns[2].isWaiting)
    }

    func testLongSpeechStillBreaksAndFindIgnoresCase() {
        let turns = MeetingTurn.build((0..<8).map { chunk($0, Double($0) * 10, .me, "Part \($0)") }, exact: false)
        XCTAssertEqual(turns.map(\.start), [0, 60])
        XCTAssertEqual(MeetingTurn.matching(turns, query: "part 7", exact: false).map(\.id), [6])
        XCTAssertEqual(MeetingTurn.matching(turns, query: " ", exact: false).count, 2)
    }

    func testClockText() {
        XCTAssertEqual(MeetingClockText.position(65.4), "01:05")
        XCTAssertEqual(MeetingClockText.position(3_723), "1:02:03")
        XCTAssertEqual(MeetingClockText.position(-.infinity), "00:00")
    }

    // MARK: Download

    func testDownloadNeverReplacesAFileAndNeverLeavesTheFolder() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = try MeetingTranscriptFile.save("one", named: "Sync.txt", in: folder)
        let second = try MeetingTranscriptFile.save("two", named: "../Sync.txt", in: folder)
        XCTAssertEqual(first.lastPathComponent, "Sync.txt")
        XCTAssertEqual(second.lastPathComponent, "Sync 2.txt")
        XCTAssertEqual(second.deletingLastPathComponent().path, folder.path)
        XCTAssertEqual(try String(contentsOf: first, encoding: .utf8), "one")
        XCTAssertEqual(try String(contentsOf: second, encoding: .utf8), "two")
    }

    // MARK: Pause

    func testPausedTimeIsLeftOutAndPausedAudioHasNoPlace() {
        var clock = MeetingCaptureClock(startedAt: 100)
        XCTAssertEqual(clock.offset(at: 110), 10)
        clock.pause(at: 110)
        clock.pause(at: 115)
        XCTAssertNil(clock.offset(at: 120))
        clock.resume(at: 130)
        clock.resume(at: 140)
        XCTAssertEqual(clock.offset(at: 135), 15)
    }

    func testPauseHoldsTheRecordingClockAndResumeContinuesIt() throws {
        let model = MeetingModel(engine: EngineClient(path: "/nonexistent"), previewMode: true)
        model.togglePause()
        XCTAssertFalse(model.isPaused, "Only a running recording can pause")
        let start = Date().addingTimeInterval(-60)
        model.setSyntheticStateForTesting(.recording, recordingStartedAt: start, updateRecordingStartedAt: true)
        model.togglePause()
        let pausedAt = try XCTUnwrap(model.pausedAt)
        XCTAssertEqual(model.clock(at: pausedAt.addingTimeInterval(500)), pausedAt)
        model.togglePause()
        XCTAssertFalse(model.isPaused)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(model.recordingStartedAt), start)
    }

    // MARK: To-dos and decoding

    func testTickingAToDoMarksItEverywhereItShows() async throws {
        let model = MeetingModel(engine: EngineClient(path: "/nonexistent"), previewMode: true)
        await model.loadSessions()
        let session = try XCTUnwrap(model.sessions.first { $0.id == "preview-quarterly" })
        await model.load(session)
        let text = "You send v4 to Priya on Tuesday."
        model.setTodo(sessionID: session.id, text: text, done: true)
        XCTAssertEqual(model.openTodos.first { $0.text == text }?.done, true)
        XCTAssertEqual(model.currentSession?.todos?.first { $0.text == text }?.done, true)
    }

    func testPromisesDropTheRepeatedYou() {
        func promise(_ text: String, mine: Bool = true) -> String {
            MeetingTodo(text: text, done: false, mine: mine).promise
        }
        XCTAssertEqual(promise("You send v4 to Priya."), "Send v4 to Priya.")
        XCTAssertEqual(promise("You will call the school."), "Call the school.")
        XCTAssertEqual(promise("You offered to send another email."), "Send another email.")
        XCTAssertEqual(promise("Your draft goes to Priya."), "Your draft goes to Priya.")
        XCTAssertEqual(promise("You"), "You")
        XCTAssertEqual(promise("You guys book a room.", mine: false), "You guys book a room.")
    }

    func testSessionDecodesLinksAndToDosAndToleratesNone() throws {
        let data = Data(#"""
        {"session_id":"a","started_at":1,"status":"ended",
         "links":[{"section":"Key points","text":"T","note":null,"sources":[2]}],
         "todos":[{"text":"You send it","done":false,"mine":true}],
         "chunks":[{"seq":2,"offset_s":0,"duration_s":10,"speaker":"me","status":"complete","text":"Um hi","clean_text":"Hi"}]}
        """#.utf8)
        let session = try JSONDecoder().decode(MeetingSession.self, from: data)
        XCTAssertEqual(session.links, [MeetingNoteLink(section: "Key points", text: "T", note: nil, sources: [2])])
        XCTAssertEqual(session.todos?.first?.mine, true)
        XCTAssertEqual(session.chunks?.first?.cleanText, "Hi")
        let old = try JSONDecoder().decode(MeetingSession.self,
                                           from: Data(#"{"session_id":"a","started_at":1,"status":"ended"}"#.utf8))
        XCTAssertNil(old.links)
        XCTAssertNil(old.todos)
    }

    // MARK: List

    func testMeetingsAreGroupedByDayWithTheLiveOneFirst() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func session(_ id: String, daysAgo: Double, status: String = "ended") -> MeetingSession {
            MeetingSession(sessionID: id, title: id, startedAt: now.timeIntervalSince1970 - daysAgo * 86_400, status: status)
        }
        let days = MeetingView.days([session("live", daysAgo: 0, status: "recording"), session("a", daysAgo: 0),
                                     session("b", daysAgo: 1), session("c", daysAgo: 1)], now: now, calendar: calendar)
        XCTAssertEqual(days.map(\.title), ["Now", "Today", "Yesterday"])
        XCTAssertEqual(days.last?.sessions.map(\.id), ["b", "c"])
    }

    func testWaitingAudioKeepsTheRetryAfterItsErrorIsGone() {
        XCTAssertNotNil(MeetingView.problemText(error: nil, pendingCount: 2, isBusy: false))
        XCTAssertEqual(MeetingView.problemText(error: "No connection", pendingCount: 2, isBusy: false), "No connection")
        XCTAssertNil(MeetingView.problemText(error: nil, pendingCount: 2, isBusy: true), "waiting audio is normal while recording")
        XCTAssertNil(MeetingView.problemText(error: nil, pendingCount: 0, isBusy: false))
    }

    // MARK: Questions

    func testAnswersDecodeFromTheEngine() throws {
        let json = """
        {"id":1,"answer":{"found":true,"text":"March.","searched":3,"points":[],"sources":[
        {"session_id":"a","title":"Launch","started_at":10,"seq":null,"offset_s":null,"speaker":null,"quote":"March"}]}}
        """
        let answer = try XCTUnwrap(JSONDecoder().decode(EngineResponse.self, from: Data(json.utf8)).answer)
        XCTAssertEqual(answer.searched, 3)
        XCTAssertNil(answer.sources[0].seq)
        let caught = try JSONDecoder().decode(EngineResponse.self, from: Data(
            #"{"id":1,"catch_up":{"lines":[{"text":"Budget next","sources":[2]}],"from_s":0.0}}"#.utf8)).catchUp
        XCTAssertEqual(caught, MeetingCatchUp(lines: [.init(text: "Budget next", sources: [2])], fromS: 0))
    }

    func testASourceNamesItsMeetingOnlyOutsideThatMeeting() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func source(at offset: Double?) -> MeetingAnswerSource {
            MeetingAnswerSource(sessionID: "a", title: "Launch", startedAt: now.timeIntervalSince1970,
                                seq: 1, offsetS: offset, speaker: .me, quote: "Yes")
        }
        XCTAssertEqual(source(at: 65).label(within: nil, now: now, calendar: calendar), "Launch, today, at 01:05")
        XCTAssertEqual(source(at: nil).label(within: "b", now: now, calendar: calendar), "Launch, today")
        XCTAssertEqual(source(at: 65).label(within: "a", now: now, calendar: calendar), "At 01:05")
        XCTAssertEqual(source(at: nil).label(within: "a", now: now, calendar: calendar), "In the notes")
    }

    func testAnAnswerStaysOnlyWhileItsQuestionIsInTheBox() {
        func shows(_ query: String, session: String? = nil) -> Bool {
            MeetingAssistant.showsAnswer(.working, question: "When?", query: query, askedSessionID: session)
        }
        XCTAssertTrue(shows(" When? "))
        XCTAssertFalse(shows("When? And"))
        XCTAssertFalse(shows("When?", session: "a"), "an answer about one meeting stays on its page")
        XCTAssertFalse(MeetingAssistant.showsAnswer(.idle, question: "", query: "", askedSessionID: nil))
    }

    func testTheDraftKeepsEditsAndOpensAsOneMessage() async throws {
        let assistant = MeetingAssistant(engine: EngineClient(path: "/nonexistent"), previewMode: true)
        await assistant.writeEmail(sessionID: "a")
        assistant.editEmail("Q&A + notes\nDone = 100%")
        guard case .ready(let draft) = assistant.email else { return XCTFail("no draft") }
        let url = try XCTUnwrap(draft.mailURL?.absoluteString)
        XCTAssertTrue(url.hasSuffix("&body=Q%26A%20%2B%20notes%0D%0ADone%20%3D%20100%25"), url)
        await assistant.ask("When?")
        assistant.clearPage()
        XCTAssertEqual(assistant.email, .idle)
        XCTAssertNotEqual(assistant.answer, .idle, "an answer about every meeting outlives one page")
        await assistant.ask("When?", sessionID: "a")
        assistant.clearPage()
        XCTAssertEqual(assistant.answer, .idle)
    }

    func testAFailedQuestionSaysSo() async {
        let assistant = MeetingAssistant(engine: EngineClient(path: "/nonexistent"), previewMode: false)
        await assistant.ask("  When?  ")
        guard case .failed = assistant.answer else { return XCTFail("no failure") }
        XCTAssertEqual(assistant.question, "When?")
        await assistant.ask("   ")
        XCTAssertEqual(assistant.question, "When?", "an empty question asks nothing")
    }

    // MARK: Before a meeting

    private let noon = Date(timeIntervalSince1970: 1_800_014_400)

    private func upcoming(_ title: String, inMinutes start: Double, lasting: Double = 30, people: [String] = []) -> UpcomingMeeting {
        UpcomingMeeting(id: title, title: title, startsAt: noon.addingTimeInterval(start * 60),
                        endsAt: noon.addingTimeInterval((start + lasting) * 60), people: people)
    }

    func testWhatIsNextToday() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let left = UpcomingMeeting.remaining(
            [upcoming("Later", inMinutes: 60), upcoming("Over", inMinutes: -60), upcoming("Tomorrow", inMinutes: 24 * 60),
             upcoming("On now", inMinutes: -5)], now: noon, calendar: calendar)
        XCTAssertEqual(left.map(\.title), ["On now", "Later"])
        XCTAssertEqual(upcoming("a", inMinutes: 18.4).countdown(now: noon), "In 19 minutes")
        XCTAssertEqual(upcoming("a", inMinutes: 1).countdown(now: noon), "In 1 minute")
        XCTAssertEqual(upcoming("a", inMinutes: -3).countdown(now: noon), "Now")
        XCTAssertEqual(upcoming("a", inMinutes: 0, people: ["Priya", "Jo", "Sam", "Lee"]).peopleText, "Priya, Jo and 2 others")
        XCTAssertNil(upcoming("a", inMinutes: 0).peopleText)
        XCTAssertEqual(UpcomingMeeting.personName("priya@example.com"), "priya")
    }

    func testARecordingTakesACalendarTitleOnlyWhenOneMeetingFits() {
        let soon = upcoming("Soon", inMinutes: 8), later = upcoming("Later", inMinutes: 45)
        XCTAssertEqual(UpcomingMeeting.happening([soon, later], now: noon)?.title, "Soon")
        XCTAssertNil(UpcomingMeeting.happening([later], now: noon))
        XCTAssertNil(UpcomingMeeting.happening([soon, upcoming("Also", inMinutes: 0)], now: noon))
    }

    func testLastTimeIsTheNewestFinishedMeetingWithThatName() {
        func session(_ id: String, _ title: String, at start: Double, ended: Bool = true) -> MeetingSession {
            MeetingSession(sessionID: id, title: title, startedAt: start, endedAt: ended ? start + 60 : nil,
                           status: ended ? "ended" : "recording")
        }
        let sessions = [session("old", "Roadmap review", at: 1), session("new", "Zoom · roadmap  Review", at: 2),
                        session("other", "Roadmap", at: 3), session("live", "Roadmap review", at: 4, ended: false)]
        XCTAssertEqual(UpcomingMeeting.lastTime("Roadmap review", in: sessions)?.id, "new")
        XCTAssertNil(UpcomingMeeting.lastTime("Budget", in: sessions))
        XCTAssertNil(UpcomingMeeting.lastTime("  ", in: sessions))
    }

    func testPlansAreKeptUntilUsedOrLongOver() {
        var plans = MeetingPlans()
        plans.set("ask about dates", for: upcoming("a", inMinutes: 10))
        XCTAssertEqual(plans["a"], "ask about dates")
        plans.prune(now: noon.addingTimeInterval(13 * 86_400))
        XCTAssertEqual(plans["a"], "ask about dates")
        plans.prune(now: noon.addingTimeInterval(16 * 86_400))
        XCTAssertEqual(plans["a"], "")
        plans.set("x", for: upcoming("b", inMinutes: 0))
        plans.set("", for: upcoming("b", inMinutes: 0))
        XCTAssertEqual(plans, MeetingPlans())
    }

    // MARK: Voices

    func testVoicesSplitATurnAndKeepEveryWord() {
        let turns = MeetingTurn.build(PreviewFixtures.voicedTranscript, exact: true)
        XCTAssertEqual(turns.prefix(2).map(\.voice), [1, 2])
        XCTAssertEqual(turns.prefix(2).map(\.id), [0, 100_000])
        XCTAssertEqual(Set(turns.map(\.id)).count, turns.count)
        XCTAssertEqual(turns[1].chunks[0].startInFile, 5)
        let whole = MeetingTurn.build(PreviewFixtures.finishedTranscript, exact: true)
        XCTAssertEqual(turns.map { $0.text(exact: true) }.joined(separator: " "),
                       whole.map { $0.text(exact: true) }.joined(separator: " "))
    }

    func testVoicesAreCalledByTheNameTheyWereGiven() {
        XCTAssertEqual(MeetingTurn.name(.others, voice: 1, names: ["1": "Priya"]), "Priya")
        XCTAssertEqual(MeetingTurn.name(.others, voice: 2, names: ["1": "Priya"]), "Voice 2")
        XCTAssertEqual(MeetingTurn.name(.others, voice: nil, names: nil), "Others")
        XCTAssertEqual(MeetingTurn.name(.me, voice: nil, names: nil), "Me")
        XCTAssertEqual(MeetingTurn.people(PreviewFixtures.voicedTranscript[0], names: ["1": "Priya"]), "Priya and Voice 2")
    }

    func testAChunkReadsItsVoicesAndAnOlderEngineSendsNone() throws {
        let plain = #"{"seq":3,"offset_s":30,"duration_s":10,"speaker":"others","status":"complete","text":"Yes. No."}"#
        XCTAssertEqual(try JSONDecoder().decode(MeetingChunkRecord.self, from: Data(plain.utf8)).pieces.count, 1)
        let voiced = plain.dropLast() + #","voices":[{"voice":1,"start":0,"end":4,"text":"Yes.","clean_text":"Yes."},{"voice":2,"start":4,"end":10,"text":"No.","clean_text":"No."}]}"#
        let pieces = try JSONDecoder().decode(MeetingChunkRecord.self, from: Data(voiced.utf8)).pieces
        XCTAssertEqual(pieces.map(\.offsetS), [30, 34])
        XCTAssertEqual(pieces.map(\.text), ["Yes.", "No."])
    }
}
