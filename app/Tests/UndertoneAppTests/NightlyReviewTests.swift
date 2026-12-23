import XCTest
@testable import UndertoneApp

final class NightlyReviewTests: XCTestCase {
    func testSentenceAroundTheMisheardWord() {
        let raw = "Morning. Can you ask valora, if it is ready? Thanks."
        XCTAssertEqual(HeardSentence.find("Valora", in: raw),
                       HeardSentence(before: "Can you ask ", heard: "valora", after: ", if it is ready?"))
        XCTAssertEqual(HeardSentence.find("north wind", in: "Call north-wind")?.heard, "north-wind")
        XCTAssertEqual(HeardSentence.find("Avery's", in: "It is Avery\u{2019}s turn")?.heard, "Avery\u{2019}s")
    }

    func testOnlyWholeWordsCount() {
        XCTAssertNil(HeardSentence.find("Val", in: "Ask Valora"))
        XCTAssertNil(HeardSentence.find("?!", in: "Ask Valora"))
        XCTAssertNil(HeardSentence.find("Valora", in: ""))
    }

    func testLongSpeechIsCutOnBothSides() throws {
        let many = Array(repeating: "word", count: 30).joined(separator: " ")
        let found = try XCTUnwrap(HeardSentence.find("Valora", in: "\(many) Valora \(many)"))
        let side = Array(repeating: "word", count: HeardSentence.wordsEachSide).joined(separator: " ")
        XCTAssertEqual(found.before, "\u{2026} \(side) ")
        XCTAssertEqual(found.after, " \(side) \u{2026}")
    }

    func testReviewLineSaysHowTheLastOneWent() {
        let now = Date()
        func line(_ outcome: String, found: Int = 0, running: Bool = false, enabled: Bool = true) -> String {
            NightlyReview.line(last: SpeechReview(finishedAt: now.timeIntervalSince1970, outcome: outcome,
                                                  studied: 5, found: found),
                               running: running, enabled: enabled, now: now)
        }
        XCTAssertTrue(line("found", found: 2).hasPrefix("Checked for misheard names today at "))
        XCTAssertTrue(line("found", found: 2).hasSuffix("and found 2."))
        XCTAssertTrue(line("nothing_new").hasSuffix("found nothing new."))
        XCTAssertTrue(line("interrupted").contains("stopped early"))
        XCTAssertTrue(line("error").contains("did not finish"))
        XCTAssertTrue(line("found", running: true).hasPrefix("Checking"))
        XCTAssertTrue(line("found", enabled: false).contains("is off"))
        XCTAssertTrue(NightlyReview.line(last: nil, running: false, enabled: true).hasPrefix("No check"))
    }

    func testReviewAnswersDecodeAndTranscriptionStillDoes() throws {
        func decode(_ json: String) throws -> EngineResponse {
            try JSONDecoder().decode(EngineResponse.self, from: Data(json.utf8))
        }
        let list = try decode(#"{"id":30,"enabled":true,"running":false,"last_review":{"finished_at":1797993336.0,"outcome":"found","studied":46,"found":2},"items":[]}"#)
        XCTAssertEqual(list.lastReview?.found, 2)
        XCTAssertEqual(list.running, false)
        XCTAssertNil(try decode(#"{"id":30,"running":true,"last_review":null}"#).lastReview)
        let row = try decode(#"{"id":21,"row_id":1,"segments":[{"text":"So ","kind":"opening_so"},{"text":"send it","kind":null}]}"#)
        XCTAssertEqual(row.segmentText, "So send it")
        // Transcription uses the same key for an object of counts.
        let heard = try decode(#"{"id":1,"text":"hi","segments":{"kept":2,"dropped":0}}"#)
        XCTAssertEqual(heard.text, "hi")
        XCTAssertNil(heard.segmentText)
    }

    func testNightlyReviewIsOnUnlessTurnedOff() {
        XCTAssertTrue(NightlyReviewSetting.value(from: [:]))
        XCTAssertFalse(NightlyReviewSetting.value(from: [NightlyReviewSetting.key: .bool(false)]))
    }
}
