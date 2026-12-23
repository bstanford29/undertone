import XCTest
import CoreGraphics
import Darwin
@testable import UndertoneApp

// MARK: - Hover intent

final class DockHoverIntentTests: XCTestCase {
    func testAFreshDockIsClosed() {
        let intent = DockHoverIntent()
        XCTAssertEqual(intent.phase, .closed)
        XCTAssertFalse(intent.isOpen)
    }

    func testEnteringStartsTheOpenDelayAndOnlyTheTimerOpensIt() {
        var intent = DockHoverIntent()
        XCTAssertEqual(intent.pointerEntered(), .startOpenTimer)
        XCTAssertEqual(intent.phase, .opening)
        XCTAssertFalse(intent.isOpen)
        XCTAssertEqual(intent.openTimerFired(), .didOpen)
        XCTAssertTrue(intent.isOpen)
    }

    func testLeavingBeforeTheOpenDelayNeverOpensTheDock() {
        var intent = DockHoverIntent()
        _ = intent.pointerEntered()
        XCTAssertEqual(intent.pointerExited(), .cancelTimers)
        XCTAssertEqual(intent.phase, .closed)
        // A timer that fires after the pointer left must do nothing.
        XCTAssertEqual(intent.openTimerFired(), .none)
        XCTAssertFalse(intent.isOpen)
    }

    func testTheDockStaysDrawnThroughTheCloseDelay() {
        var intent = openDock()
        XCTAssertEqual(intent.pointerExited(), .startCloseTimer)
        XCTAssertEqual(intent.phase, .closing)
        XCTAssertTrue(intent.isOpen, "Leaving a control must not collapse the dock before the delay")
        XCTAssertEqual(intent.closeTimerFired(), .didClose)
        XCTAssertFalse(intent.isOpen)
    }

    func testComingBackDuringTheCloseDelayReopensWithoutAnotherWait() {
        var intent = openDock()
        _ = intent.pointerExited()
        XCTAssertEqual(intent.pointerEntered(), .cancelTimers)
        XCTAssertEqual(intent.phase, .open)
        XCTAssertTrue(intent.isOpen)
    }

    func testACloseTimerFromAnEarlierPassIsIgnoredOnceReopened() {
        var intent = openDock()
        _ = intent.pointerExited()
        _ = intent.pointerEntered()
        XCTAssertEqual(intent.closeTimerFired(), .none)
        XCTAssertTrue(intent.isOpen)
    }

    func testMovingWithinTheDockChangesNothing() {
        var intent = openDock()
        XCTAssertEqual(intent.pointerEntered(), .none)
        XCTAssertEqual(intent.phase, .open)
    }

    func testEscapeCollapsesTheDockAtOnce() {
        var intent = openDock()
        XCTAssertEqual(intent.escape(), .didClose)
        XCTAssertFalse(intent.isOpen)
        XCTAssertEqual(intent.escape(), .none, "Escape on a closed dock does nothing")
    }

    func testEscapeAlsoCancelsAnOpenThatHasNotLandedYet() {
        var intent = DockHoverIntent()
        _ = intent.pointerEntered()
        XCTAssertEqual(intent.escape(), .didClose)
        XCTAssertEqual(intent.phase, .closed)
    }

    func testTheDelaysMatchTheSpec() {
        XCTAssertEqual(FlowBarMetrics.hoverOpenDelay, 0.120, accuracy: 0.0001)
        XCTAssertEqual(FlowBarMetrics.hoverCloseDelay, 0.400, accuracy: 0.0001)
    }

    private func openDock() -> DockHoverIntent {
        var intent = DockHoverIntent()
        _ = intent.pointerEntered()
        _ = intent.openTimerFired()
        return intent
    }
}

// MARK: - Words

final class FlowBarLabelTests: XCTestCase {
    func testLabelTextPerControl() {
        let dictate = FlowBarDock.labelText(for: .dictate, isRecording: false)
        XCTAssertEqual(dictate.title, "Dictate")
        XCTAssertEqual(dictate.shortcut, "hold fn")

        let newNote = FlowBarDock.labelText(for: .newNote, isRecording: false)
        XCTAssertEqual(newNote.title, "New note")
        XCTAssertEqual(newNote.shortcut, "⌥M")

        let scratchpad = FlowBarDock.labelText(for: .scratchpad, isRecording: false)
        XCTAssertEqual(scratchpad.title, "Quick note")
        XCTAssertEqual(scratchpad.shortcut, "⌥S")
    }

    func testNewNoteBecomesStopWhileRecording() {
        let recording = FlowBarDock.labelText(for: .newNote, isRecording: true)
        XCTAssertEqual(recording.title, "Stop")
        XCTAssertEqual(recording.shortcut, "⌥M")
    }

    func testRecordingNeverRenamesTheOtherTwoControls() {
        XCTAssertEqual(FlowBarDock.labelText(for: .dictate, isRecording: true).title, "Dictate")
        XCTAssertEqual(FlowBarDock.labelText(for: .scratchpad, isRecording: true).title, "Quick note")
    }

    func testAccessibilityLabelNamesTheShortcut() {
        XCTAssertEqual(FlowBarDock.accessibilityLabel(for: .dictate), "Dictate, hold fn")
        XCTAssertEqual(FlowBarDock.accessibilityLabel(for: .newNote, isRecording: true), "Stop, ⌥M")
        XCTAssertEqual(FlowBarDock.accessibilityLabel(for: .scratchpad), "Quick note, ⌥S")
    }

    func testNoLabelUsesAnEmDash() {
        for control in DockControl.allCases {
            for recording in [true, false] {
                let label = FlowBarDock.labelText(for: control, isRecording: recording)
                XCTAssertFalse(label.title.contains("\u{2014}"))
                XCTAssertFalse((label.shortcut ?? "").contains("\u{2014}"))
            }
        }
    }

    func testNewNoteOffersResumeOnlyInsideTheWindowAfterAnAutoStop() {
        let now = Date()
        XCTAssertEqual(FlowBarDock.newNoteAction(isRecording: false, autoStoppedAt: nil, now: now), .start)
        XCTAssertEqual(
            FlowBarDock.newNoteAction(isRecording: false, autoStoppedAt: now.addingTimeInterval(-60), now: now),
            .resume
        )
        XCTAssertEqual(
            FlowBarDock.newNoteAction(isRecording: false, autoStoppedAt: now.addingTimeInterval(-11 * 60), now: now),
            .start,
            "Past the window the call is stale and New note means a new meeting"
        )
    }

    func testRecordingBeatsAPendingResume() {
        let now = Date()
        XCTAssertEqual(
            FlowBarDock.newNoteAction(isRecording: true, autoStoppedAt: now.addingTimeInterval(-60), now: now),
            .stop
        )
    }

    func testTheResumeWindowEndsAtTenMinutes() {
        let now = Date()
        XCTAssertEqual(FlowBarDock.resumeWindow, 10 * 60, accuracy: 0.0001)
        let justInside = now.addingTimeInterval(-FlowBarDock.resumeWindow + 1)
        XCTAssertEqual(FlowBarDock.newNoteAction(isRecording: false, autoStoppedAt: justInside, now: now), .resume)
        let onTheEdge = now.addingTimeInterval(-FlowBarDock.resumeWindow)
        XCTAssertEqual(FlowBarDock.newNoteAction(isRecording: false, autoStoppedAt: onTheEdge, now: now), .start)
    }

    func testTheLabelSaysWhatTheNextClickDoes() {
        XCTAssertEqual(FlowBarDock.labelText(for: .newNote, newNote: .start).title, "New note")
        XCTAssertEqual(FlowBarDock.labelText(for: .newNote, newNote: .stop).title, "Stop")
        XCTAssertEqual(FlowBarDock.labelText(for: .newNote, newNote: .resume).title, "Resume")
        for action in [FlowBarDock.NewNoteAction.start, .stop, .resume] {
            XCTAssertEqual(FlowBarDock.labelText(for: .newNote, newNote: action).shortcut, "⌥M")
        }
    }

    func testResumeNeverRenamesTheOtherControls() {
        XCTAssertEqual(FlowBarDock.labelText(for: .dictate, newNote: .resume).title, "Dictate")
        XCTAssertEqual(FlowBarDock.labelText(for: .scratchpad, newNote: .resume).title, "Quick note")
    }

    func testResumeReachesVoiceOverToo() {
        XCTAssertEqual(FlowBarDock.accessibilityLabel(for: .newNote, newNote: .resume), "Resume, ⌥M")
    }

    func testTimerReadsMinutesAndSeconds() {
        XCTAssertEqual(FlowBarDock.timerText(0), "0:00")
        XCTAssertEqual(FlowBarDock.timerText(9), "0:09")
        XCTAssertEqual(FlowBarDock.timerText(12 * 60 + 4), "12:04")
        XCTAssertEqual(FlowBarDock.timerText(59.9), "0:59")
    }

    func testTimerGrowsAnHourFieldOnlyWhenItNeedsOne() {
        XCTAssertEqual(FlowBarDock.timerText(3600), "1:00:00")
        XCTAssertEqual(FlowBarDock.timerText(3661), "1:01:01")
        XCTAssertEqual(FlowBarDock.timerText(-5), "0:00")
    }
}

// MARK: - What each state draws

final class RibbonContentTests: XCTestCase {
    private func ribbon(_ state: PillState, _ configure: (inout FlowBarDock.RibbonInputs) -> Void = { _ in }) -> RibbonSpec? {
        var inputs = FlowBarDock.RibbonInputs(pillState: state)
        configure(&inputs)
        return FlowBarDock.ribbon(for: inputs)
    }

    func testIdleAndTheMeetingCardDrawNoRibbon() {
        XCTAssertNil(ribbon(.idle))
        XCTAssertNil(ribbon(.meetingDetected(PreviewFixtures.detectedZoom)))
    }

    func testListeningIsOnlyTheDotAndTheWaveform() {
        XCTAssertEqual(ribbon(.listening(level: 0.4))?.pieces, [.dot(.listening), .waveform])
    }

    func testListeningShowsNoWordsAndNoAppName() {
        let pieces = ribbon(.listening(level: 0.4))?.pieces ?? []
        XCTAssertFalse(pieces.contains { if case .text = $0 { return true } else { return false } })
        XCTAssertFalse(pieces.contains { if case .mono = $0 { return true } else { return false } })
    }

    func testTheListeningCapsuleIsSizedToItsContent() {
        let spec = ribbon(.listening(level: 0.4))!
        XCTAssertEqual(spec.width, 14 + RibbonMetrics.dot + 10 + FlowingWaveform.blockLength + 14)
    }

    func testLockedAddsOnlyASmallLock() {
        let spec = ribbon(.listening(level: 0.4)) { $0.locked = true }
        XCTAssertEqual(spec?.pieces, [.dot(.listening), .glyph(.lock), .waveform])
    }

    func testCommandModeKeepsOnlyTheCommandChipAndTheWaveform() {
        XCTAssertEqual(ribbon(.listening(level: 0.4)) { $0.commandMode = true }?.pieces, [.commandChip, .waveform])
        XCTAssertEqual(ribbon(.listening(level: 0.4)) {
            $0.commandMode = true
            $0.locked = true
        }?.pieces, [.commandChip, .glyph(.lock), .waveform])
    }

    func testWorkingSaysCleaningAndNamesTheModel() {
        let spec = ribbon(.working) { $0.workingModel = "qwen3.5" }
        XCTAssertEqual(spec?.pieces, [.spinner, .text("Cleaning"), .mono("qwen3.5", reserve: "qwen3.5")])
    }

    func testAWorkingNoteReplacesCleaningAndDropsTheModel() {
        let spec = ribbon(.working) {
            $0.workingModel = "qwen3.5"
            $0.workingNote = "Release fn to insert"
        }
        XCTAssertEqual(spec?.pieces, [.spinner, .text("Release fn to insert")])
    }

    func testInsertedShowsTheReadingAndUndoOnlyWhenThereIsSomethingToUndo() {
        XCTAssertEqual(ribbon(.inserted(totalMS: 742.4)) { $0.canUndo = true }?.pieces,
                       [.glyph(.check), .mono("<1 s", reserve: "<1 s"), .button(.undo)])
        XCTAssertEqual(ribbon(.inserted(totalMS: 742.4))?.pieces,
                       [.glyph(.check), .mono("<1 s", reserve: "<1 s")])
        XCTAssertEqual(ribbon(.inserted(totalMS: 2400))?.pieces,
                       [.glyph(.check), .mono("2 s", reserve: "2 s")])
    }

    func testKeptRawOffersWhy() {
        XCTAssertEqual(ribbon(.guarded(totalMS: 900)) { $0.canExplainGuard = true }?.pieces,
                       [.glyph(.warning), .text("Kept raw"), .button(.why)])
    }

    func testAnErrorOffersInsertAgainOnlyWhenTheTextWasSaved() {
        let message = "Couldn't type into Messages. Text saved."
        XCTAssertEqual(ribbon(.error(message)) { $0.errorOffersRetry = true }?.pieces,
                       [.glyph(.failure), .text(message), .button(.insertAgain)])
        XCTAssertEqual(ribbon(.error("Microphone unavailable"))?.pieces,
                       [.glyph(.failure), .text("Microphone unavailable")])
    }

    func testRecordingAtRestKeepsClockAndRevealsStopOnHover() {
        XCTAssertEqual(ribbon(.recording(elapsed: 12 * 60 + 4))?.pieces,
                       [.waveform, .mono("12:04", reserve: "00:00")])
        XCTAssertEqual(ribbon(.recording(elapsed: 12 * 60 + 4)) { $0.recordingHovered = true }?.pieces,
                       [.waveform, .mono("12:04", reserve: "00:00"), .button(.stop)])
    }

    func testMeetingLifecycleStatesDrawSpinnerAndLabel() {
        XCTAssertEqual(ribbon(.meetingStatus(.preparing))?.pieces, [.spinner, .text("Preparing meeting")])
        XCTAssertEqual(ribbon(.meetingStatus(.savingAudio))?.pieces, [.spinner, .text("Saving audio")])
        XCTAssertEqual(ribbon(.meetingStatus(.writingNotes))?.pieces, [.spinner, .text("Writing notes")])
    }

    func testMeetingProblemDrawsFailureMessageAndOpenMeetingsButton() {
        let message = "Meeting audio needs retry"
        XCTAssertEqual(ribbon(.meetingError(message))?.pieces,
                       [.glyph(.failure), .text(message), .button(.openMeetings)])
        XCTAssertEqual(RibbonAction.openMeetings.title, "Open Meetings")
        XCTAssertNil(RibbonAction.openMeetings.shortcut)
        XCTAssertFalse(RibbonAction.openMeetings.isSolid)
    }

    func testVoiceOverReadsRecordingMeetingWithElapsedValue() {
        let state = PillState.recording(elapsed: 12 * 60 + 4)
        XCTAssertEqual(FlowBarDock.ribbonAccessibilityLabel(for: state), "Recording meeting")
        XCTAssertEqual(FlowBarDock.ribbonAccessibilityValue(for: state), "12:04")
        XCTAssertEqual(FlowBarDock.ribbonAccessibilityLabel(for: .meetingStatus(.preparing)), "Preparing meeting")
        XCTAssertEqual(FlowBarDock.ribbonAccessibilityLabel(for: .meetingStatus(.savingAudio)), "Saving audio")
        XCTAssertEqual(FlowBarDock.ribbonAccessibilityLabel(for: .meetingStatus(.writingNotes)), "Writing notes")
        XCTAssertNil(FlowBarDock.ribbonAccessibilityValue(for: .meetingStatus(.writingNotes)))
    }

    func testANoticeIsACheckAndItsWords() {
        XCTAssertEqual(ribbon(.notice("Saved"))?.pieces, [.glyph(.check), .text("Saved")])
    }

    func testALearnedWordNoticeGetsARealUndoButton() {
        XCTAssertEqual(ribbon(.notice("Learned Velora · Undo")) { $0.canUndoLearning = true }?.pieces,
                       [.glyph(.check), .text("Learned Velora"), .button(.undoLearning)])
        XCTAssertEqual(ribbon(.notice("Learned Velora · Undo"))?.pieces,
                       [.glyph(.check), .text("Learned Velora")], "No button once the undo is spent")
    }

    func testLearningNoticeHasSixSecondsForUndo() {
        XCTAssertEqual(FlowBarMetrics.transientHold(for: .notice("Learned Velora · Undo")), .seconds(6))
        XCTAssertEqual(FlowBarMetrics.transientHold(for: .notice("Saved")), FlowBarMetrics.transientHold)
    }

    @MainActor
    func testPublishedStateResizesTheActualPanelAfterAssignment() async throws {
        let model = AppModel(previewMode: true)
        model.pillEdge = .right
        let controller = PillPanelController(model: model)
        model.pillState = .working
        try await Task.sleep(for: .milliseconds(50))

        model.pillState = .notice("Learned Velora · Undo")
        try await Task.sleep(for: .milliseconds(50))

        let expected = FlowBarDock.panelSize(
            for: FlowBarState.viewState(model: model, hovered: nil, open: false),
            edge: .right, newNote: model.newNoteAction
        )
        XCTAssertEqual(controller.panelFrameForTesting.size, expected)
    }

    func testTheButtonsReuseTheExistingShortcuts() {
        XCTAssertEqual(RibbonAction.undo.shortcut, "⌥⇧Z")
        XCTAssertEqual(RibbonAction.insertAgain.shortcut, "⌥⇧V")
        XCTAssertTrue(RibbonAction.insertAgain.isSolid)
        XCTAssertFalse(RibbonAction.undo.isSolid)
    }
}

// MARK: - Ribbon geometry

final class RibbonGeometryTests: XCTestCase {
    func testTheRibbonIs36TallWithAnEighteenPointRadius() {
        XCTAssertEqual(RibbonMetrics.height, 36)
        XCTAssertEqual(RibbonMetrics.radius, 18)
        XCTAssertEqual(RibbonSpec([.dot(.listening), .waveform]).size.height, 36)
    }

    func testWidthIsPaddingPlusEveryPieceAndTheGapsBetweenThem() {
        let spec = RibbonSpec([.dot(.listening), .waveform])
        XCTAssertEqual(spec.width, 14 + 8 + FlowingWaveform.blockLength + 10 + 14)
    }

    func testARibbonEndingInAChipOrButtonTucksItIn() {
        XCTAssertEqual(RibbonSpec([.waveform, .commandChip]).trailingPadding, 6)
        XCTAssertEqual(RibbonSpec([.glyph(.check), .button(.undo)]).trailingPadding, 6)
        XCTAssertEqual(RibbonSpec([.spinner, .text("Cleaning")]).trailingPadding, 14)
    }

    func testPieceFramesRunLeftToRightWithTenPointGaps() {
        let spec = RibbonSpec([.glyph(.check), .mono("742 ms", reserve: "742 ms"), .button(.undo)])
        let frames = spec.pieceFrames
        XCTAssertEqual(frames[0].minX, 14)
        for index in 1..<frames.count {
            XCTAssertEqual(frames[index].minX, frames[index - 1].maxX + 10, accuracy: 0.001)
        }
        XCTAssertEqual(frames.last!.maxX + spec.trailingPadding, spec.width, accuracy: 0.001)
        XCTAssertEqual(frames[2].height, 24, "Buttons are 24 tall inside the 36 ribbon")
        XCTAssertEqual(frames[2].midY, 18, accuracy: 0.001)
    }

    func testAClickOnTheButtonFindsItAndAClickBesideItDoesNot() {
        let spec = RibbonSpec([.glyph(.check), .mono("742 ms", reserve: "742 ms"), .button(.undo)])
        let button = spec.pieceFrames[2]
        XCTAssertEqual(spec.action(at: CGPoint(x: button.midX, y: button.midY)), .undo)
        XCTAssertNil(spec.action(at: CGPoint(x: spec.pieceFrames[0].midX, y: 18)))
    }

    func testAClockReservesItsWidthSoTheRibbonDoesNotJitter() {
        let early = RibbonSpec([.mono("0:09", reserve: "0:00")])
        let later = RibbonSpec([.mono("0:59", reserve: "0:00")])
        XCTAssertEqual(early.width, later.width)
        XCTAssertEqual(FlowBarDock.zeroed("12:04"), "00:00")
        XCTAssertEqual(FlowBarDock.zeroed("1:02:04"), "0:00:00")
    }

    func testLongErrorTextIsCapped() {
        let long = String(repeating: "Insertion failed ", count: 20)
        XCTAssertEqual(RibbonSpec.width(of: .text(long)), RibbonMetrics.maxTextWidth)
    }

    func testOnTheBottomDockTheRibbonSitsTenPointsUpAndCentred() {
        let spec = RibbonSpec([.dot(.listening), .waveform])
        let panel = FlowBarDock.panelSize(for: .ribbon(spec), edge: .bottom)
        let rect = FlowBarDock.ribbonRect(spec, edge: .bottom, panelSize: panel)
        XCTAssertEqual(rect.minY, 10)
        XCTAssertEqual(rect.midX, panel.width / 2, accuracy: 0.001)
        XCTAssertEqual(panel.height, 10 + 36 + FlowBarMetrics.shadowSlack)
    }

    func testOnTheTopDockItHangsTenPointsDown() {
        let spec = RibbonSpec([.dot(.listening), .waveform])
        let panel = FlowBarDock.panelSize(for: .ribbon(spec), edge: .top)
        let rect = FlowBarDock.ribbonRect(spec, edge: .top, panelSize: panel)
        XCTAssertEqual(panel.height - rect.maxY, 10)
    }

    func testOnTheSideDocksAWordRibbonStaysHorizontalAndGrowsInward() {
        let spec = RibbonSpec([.commandChip, .glyph(.lock), .waveform])
        for edge in [PillEdge.left, .right] {
            let panel = FlowBarDock.panelSize(for: .ribbon(spec), edge: edge)
            let rect = FlowBarDock.ribbonRect(spec, edge: edge, panelSize: panel)
            XCTAssertEqual(rect.width, spec.width, "The ribbon keeps its width on \(edge)")
            XCTAssertEqual(rect.height, 36, "and stays 36 tall, so its words never rotate")
            XCTAssertEqual(rect.midY, panel.height / 2, accuracy: 0.001)
            if edge == .left {
                XCTAssertEqual(rect.minX, 10)
            } else {
                XCTAssertEqual(panel.width - rect.maxX, 10)
            }
        }
    }

    func testRibbonClicksMapFromPanelCoordinates() {
        let spec = RibbonSpec([.glyph(.warning), .text("Kept raw"), .button(.why)])
        for edge in PillEdge.allCases {
            let panel = FlowBarDock.panelSize(for: .ribbon(spec), edge: edge)
            let rect = FlowBarDock.ribbonRect(spec, edge: edge, panelSize: panel)
            let button = spec.pieceFrames[2]
            let point = CGPoint(x: rect.minX + button.midX, y: rect.maxY - button.midY)
            XCTAssertEqual(FlowBarDock.ribbonAction(at: point, spec: spec, edge: edge, panelSize: panel), .why)
        }
    }

    func testEveryStateFitsInsideItsOwnPanel() {
        let specs: [RibbonSpec] = [
            RibbonSpec([.commandChip, .glyph(.lock), .waveform]),
            RibbonSpec([.glyph(.failure), .text("Couldn't type into Messages. Text saved."), .button(.insertAgain)]),
            RibbonSpec([.waveform]),
            RibbonSpec([.waveform, .mono("12:04", reserve: "00:00"), .button(.stop)]),
            RibbonSpec([.spinner, .text("Preparing meeting")]),
            RibbonSpec([.spinner, .text("Saving audio")]),
            RibbonSpec([.spinner, .text("Writing notes")]),
            RibbonSpec([.glyph(.failure), .text("Meeting audio needs retry"), .button(.openMeetings)]),
        ]
        let bounds = { (size: CGSize) in CGRect(origin: .zero, size: size) }
        for edge in PillEdge.allCases {
            for spec in specs {
                let panel = FlowBarDock.panelSize(for: .ribbon(spec), edge: edge)
                XCTAssertTrue(bounds(panel).contains(FlowBarDock.ribbonRect(spec, edge: edge, panelSize: panel)))
            }
            for hovered in [nil] + DockControl.allCases.map(Optional.some) {
                let panel = FlowBarDock.panelSize(for: .hover(hovered), edge: edge)
                XCTAssertTrue(bounds(panel).contains(
                    FlowBarDock.capsuleRect(hovered: hovered, newNote: .start, edge: edge, panelSize: panel)))
                if let hovered {
                    XCTAssertTrue(bounds(panel).contains(
                        FlowBarDock.labelRect(hovered, newNote: .start, edge: edge, panelSize: panel)),
                        "\(hovered) label on \(edge)")
                }
            }
            let nudge = FlowBarDock.panelSize(for: .nudge(PreviewFixtures.detectedZoom), edge: edge)
            XCTAssertTrue(bounds(nudge).contains(FlowBarDock.cardRect(edge: edge, panelSize: nudge)))
        }
    }
}

// MARK: - Nub and hover capsule

final class NubAndCapsuleTests: XCTestCase {
    func testTheNubIs44By6SixPointsFromTheEdge() {
        let panel = FlowBarDock.panelSize(for: .nub, edge: .bottom)
        XCTAssertEqual(panel, CGSize(width: 48, height: 44), "The panel is the hit area")
        let nub = FlowBarDock.nubRect(edge: .bottom, panelSize: panel)
        XCTAssertEqual(nub.size, CGSize(width: 44, height: 6))
        XCTAssertEqual(nub.minY, 6)
        XCTAssertEqual(FlowBarMetrics.nubDot, 4)
    }

    func testTheNubStandsOnEndOnASideDock() {
        let panel = FlowBarDock.panelSize(for: .nub, edge: .left)
        let nub = FlowBarDock.nubRect(edge: .left, panelSize: panel)
        XCTAssertEqual(nub.size, CGSize(width: 6, height: 44))
        XCTAssertEqual(nub.minX, 6)
    }

    func testTheCapsuleJoinsThreeSegments28TallInside36() {
        XCTAssertEqual(FlowBarDock.capsuleWidth, 4 + 40 + 2 + 36 + 2 + 36 + 4)
        var previous: CGRect?
        for control in DockControl.allCases {
            let frame = FlowBarDock.segmentFrame(control)
            XCTAssertEqual(frame.height, 28)
            XCTAssertEqual(frame.midY, 18, accuracy: 0.001)
            if let previous { XCTAssertEqual(frame.minX, previous.maxX + 2, accuracy: 0.001) }
            previous = frame
        }
    }

    func testTheLabelSitsEightPointsAboveTheHoveredSegmentAndCentredOnIt() {
        let panel = FlowBarDock.panelSize(for: .hover(.newNote), edge: .bottom)
        let capsule = FlowBarDock.capsuleRect(hovered: .newNote, newNote: .start, edge: .bottom, panelSize: panel)
        let segment = FlowBarDock.segmentRect(.newNote, hovered: .newNote, newNote: .start, edge: .bottom, panelSize: panel)
        let label = FlowBarDock.labelRect(.newNote, newNote: .start, edge: .bottom, panelSize: panel)
        XCTAssertEqual(label.minY, capsule.maxY + 8)
        XCTAssertEqual(label.midX, segment.midX, accuracy: 0.001)
        XCTAssertEqual(label.height, 26)
    }

    func testOnTheTopDockTheLabelHangsBelow() {
        let panel = FlowBarDock.panelSize(for: .hover(.dictate), edge: .top)
        let capsule = FlowBarDock.capsuleRect(hovered: .dictate, newNote: .start, edge: .top, panelSize: panel)
        let label = FlowBarDock.labelRect(.dictate, newNote: .start, edge: .top, panelSize: panel)
        XCTAssertEqual(label.maxY, capsule.minY - 8)
    }

    func testTheCapsuleStaysPutAsTheLabelMovesBetweenSegments() {
        var centres: Set<CGFloat> = []
        for hovered in [nil] + DockControl.allCases.map(Optional.some) {
            let panel = FlowBarDock.panelSize(for: .hover(hovered), edge: .bottom)
            let capsule = FlowBarDock.capsuleRect(hovered: hovered, newNote: .start, edge: .bottom, panelSize: panel)
            XCTAssertEqual(capsule.midX, panel.width / 2, accuracy: 0.001)
            centres.insert(capsule.minY)
        }
        XCTAssertEqual(centres, [10], "Always 10 points up from the edge")
    }

    func testHitTestingFindsTheSegmentUnderThePointerWithNoDeadGap() {
        let panel = FlowBarDock.panelSize(for: .hover(nil), edge: .bottom)
        for control in DockControl.allCases {
            let segment = FlowBarDock.segmentRect(control, hovered: nil, newNote: .start, edge: .bottom, panelSize: panel)
            XCTAssertEqual(FlowBarDock.control(at: CGPoint(x: segment.midX, y: segment.midY), hovered: nil,
                                               newNote: .start, edge: .bottom, panelSize: panel), control)
        }
        let dictate = FlowBarDock.segmentRect(.dictate, hovered: nil, newNote: .start, edge: .bottom, panelSize: panel)
        let inTheGap = CGPoint(x: dictate.maxX + 0.5, y: dictate.midY)
        XCTAssertNotNil(FlowBarDock.control(at: inTheGap, hovered: nil, newNote: .start, edge: .bottom, panelSize: panel))
        XCTAssertNil(FlowBarDock.control(at: CGPoint(x: 1, y: panel.height - 1), hovered: nil,
                                         newNote: .start, edge: .bottom, panelSize: panel))
    }

    func testTheCardIs236WideAndItsButtonsAnswerClicks() {
        let panel = FlowBarDock.panelSize(for: .nudge(PreviewFixtures.detectedZoom), edge: .bottom)
        let card = FlowBarDock.cardRect(edge: .bottom, panelSize: panel)
        XCTAssertEqual(card.width, 236)
        let buttons = FlowBarDock.cardButtonRects(card: card)
        XCTAssertEqual(FlowBarDock.nudgeAction(at: CGPoint(x: buttons.notNow.midX, y: buttons.notNow.midY),
                                               edge: .bottom, panelSize: panel), .ignore)
        XCTAssertEqual(FlowBarDock.nudgeAction(at: CGPoint(x: buttons.start.midX, y: buttons.start.midY),
                                               edge: .bottom, panelSize: panel), .startNote)
        XCTAssertNil(FlowBarDock.nudgeAction(at: CGPoint(x: card.midX, y: card.maxY - 6),
                                             edge: .bottom, panelSize: panel))
    }

    func testTheCardNamesTheCallAndAsksOneQuestion() {
        XCTAssertEqual(FlowBarDock.cardTitle(for: PreviewFixtures.detectedZoom), "Zoom call")
        XCTAssertEqual(FlowBarDock.cardTitle(for: PreviewFixtures.detectedMeetInChrome), "Google Meet in Chrome")
        XCTAssertEqual(FlowBarDock.cardQuestion, "Take notes on this Mac?")
    }
}

// MARK: - Side docks stand on end

final class SideDockTests: XCTestCase {
    private func column(_ configure: (inout FlowBarDock.RibbonInputs) -> Void = { _ in }) -> ColumnSpec? {
        var inputs = FlowBarDock.RibbonInputs(pillState: .listening(level: 0.4))
        configure(&inputs)
        return FlowBarDock.column(for: inputs)
    }

    func testListeningOnASideDockIsADotOnTopTheWaveformThenTheLock() {
        XCTAssertEqual(column()?.pieces, [.dot(.listening), .waveform])
        XCTAssertEqual(column { $0.locked = true }?.pieces, [.dot(.listening), .waveform, .glyph(.lock)])
        XCTAssertNil(FlowBarDock.column(for: FlowBarDock.RibbonInputs(pillState: .inserted(totalMS: 742))),
                     "States with words stay horizontal ribbons")
    }

    func testRecordingStaysHorizontalEvenOnASideDock() {
        let rest = FlowBarDock.RibbonInputs(pillState: .recording(elapsed: 42))
        XCTAssertNil(FlowBarDock.column(for: rest))
        XCTAssertEqual(FlowBarDock.ribbon(for: rest)?.size, CGSize(width: 124, height: 36))
        XCTAssertEqual(FlowBarDock.ribbon(for: rest)?.pieces, [.waveform, .mono("00:42", reserve: "00:00")])
        let hover = FlowBarDock.RibbonInputs(pillState: .recording(elapsed: 42), recordingHovered: true)
        XCTAssertNil(FlowBarDock.column(for: hover))
        XCTAssertEqual(FlowBarDock.ribbon(for: hover)?.size, CGSize(width: 444, height: 86))
        XCTAssertEqual(FlowBarDock.ribbon(for: hover)?.pieces,
                       [.waveform, .mono("00:42", reserve: "00:00"), .button(.stop)])
        let long = FlowBarDock.RibbonInputs(pillState: .recording(elapsed: 3600))
        XCTAssertGreaterThan(FlowBarDock.ribbon(for: long)!.size.width, 124)
    }

    func testTheColumnIs36WideAndAsTallAsItsPieces() {
        let spec = column()!
        XCTAssertEqual(spec.size.width, 36)
        XCTAssertEqual(spec.capsuleLength, 12 + 8 + 8 + FlowingWaveform.blockLength + 12)
        let frames = spec.pieceFrames
        XCTAssertLessThan(frames[0].minY, frames[1].minY, "The dot sits above the waveform")
        for frame in frames { XCTAssertEqual(frame.midX, 18, accuracy: 0.001) }
    }

    func testTheColumnHugsItsEdge() {
        let spec = column()!
        for edge in [PillEdge.left, .right] {
            let panel = FlowBarDock.panelSize(for: .column(spec), edge: edge)
            let rect = FlowBarDock.columnCapsuleRect(spec, edge: edge, panelSize: panel)
            XCTAssertEqual(rect.size, CGSize(width: 36, height: spec.capsuleLength))
            XCTAssertEqual(edge == .left ? rect.minX : panel.width - rect.maxX, 10)
            XCTAssertEqual(rect.midY, panel.height / 2, accuracy: 0.001)
        }
    }

    func testCommandPutsItsChipBesideTheColumnTowardTheInterior() {
        let spec = column { $0.commandMode = true }!
        XCTAssertEqual(spec.pieces, [.waveform])
        for edge in [PillEdge.left, .right] {
            let panel = FlowBarDock.panelSize(for: .column(spec), edge: edge)
            let capsule = FlowBarDock.columnCapsuleRect(spec, edge: edge, panelSize: panel)
            let chip = FlowBarDock.columnLabelRect(spec, edge: edge, panelSize: panel)!
            XCTAssertTrue(CGRect(origin: .zero, size: panel).contains(chip))
            XCTAssertEqual(chip.midY, capsule.midY, accuracy: 0.001)
            if edge == .left { XCTAssertGreaterThan(chip.minX, capsule.maxX) }
            else { XCTAssertLessThan(chip.maxX, capsule.minX) }
        }
        XCTAssertNil(FlowBarDock.columnLabelRect(column()!, edge: .left, panelSize: .zero))
    }

    func testTheHoverCapsuleStacksDictateOnTop() {
        let panel = FlowBarDock.panelSize(for: .hover(nil), edge: .left)
        let rects = DockControl.allCases.map {
            FlowBarDock.segmentRect($0, hovered: nil, newNote: .start, edge: .left, panelSize: panel)
        }
        XCTAssertGreaterThan(rects[0].minY, rects[1].maxY, "AppKit y runs up, so Dictate is highest")
        XCTAssertGreaterThan(rects[1].minY, rects[2].maxY)
        for (control, rect) in zip(DockControl.allCases, rects) {
            XCTAssertEqual(rect.width, 28)
            XCTAssertEqual(FlowBarDock.control(at: CGPoint(x: rect.midX, y: rect.midY), hovered: nil,
                                               newNote: .start, edge: .left, panelSize: panel), control)
        }
    }

    func testTheSideLabelSitsBesideTheHoveredSegmentAndFits() {
        for edge in [PillEdge.left, .right] {
            for control in DockControl.allCases {
                let panel = FlowBarDock.panelSize(for: .hover(control), edge: edge)
                let capsule = FlowBarDock.capsuleRect(hovered: control, newNote: .start, edge: edge, panelSize: panel)
                let segment = FlowBarDock.segmentRect(control, hovered: control, newNote: .start, edge: edge, panelSize: panel)
                let label = FlowBarDock.labelRect(control, newNote: .start, edge: edge, panelSize: panel)
                XCTAssertTrue(CGRect(origin: .zero, size: panel).contains(label), "\(control) on \(edge)")
                XCTAssertEqual(label.midY, segment.midY, accuracy: 0.001)
                XCTAssertEqual(edge == .left ? capsule.minX : panel.width - capsule.maxX, 10)
                if edge == .left { XCTAssertEqual(label.minX, capsule.maxX + 8) }
                else { XCTAssertEqual(label.maxX, capsule.minX - 8) }
            }
        }
    }
}

// MARK: - Tone chip and Flow menu

final class ToneAndMenuTests: XCTestCase {
    func testThePresetsReadAsTheirNamesAndAnythingElseIsCustom() {
        let variants = ToneCatalog.defaults.merging(["com.openai.codex": "Short."]) { $1 }
        XCTAssertEqual(ToneCatalog.tone(for: "com.apple.MobileSMS", variants: variants), .casual)
        XCTAssertEqual(ToneCatalog.tone(for: "com.apple.mail", variants: variants), .formal)
        XCTAssertEqual(ToneCatalog.tone(for: "com.openai.codex", variants: variants), .custom)
        XCTAssertEqual(ToneCatalog.tone(for: "com.mitchellh.ghostty", variants: variants), .neutral)
        XCTAssertEqual(ToneCatalog.tone(for: nil, variants: variants), .neutral)
    }

    func testTheDefaultsMatchTheEngine() {
        // engine/undertone/config.py ships these two texts as app_prompt_variants.
        XCTAssertEqual(ToneCatalog.defaults["com.apple.MobileSMS"], ToneCatalog.casualText)
        XCTAssertEqual(ToneCatalog.defaults["com.apple.mail"], ToneCatalog.formalText)
    }

    func testSettingNeutralRemovesTheEntryAndCustomLeavesItAlone() {
        var variants = ToneCatalog.defaults
        variants = ToneCatalog.setting(.neutral, for: "com.apple.mail", in: variants)
        XCTAssertNil(variants["com.apple.mail"])
        variants = ToneCatalog.setting(.formal, for: "com.openai.codex", in: variants)
        XCTAssertEqual(variants["com.openai.codex"], ToneCatalog.formalText)
        let custom = ["x.y": "Mine."]
        XCTAssertEqual(ToneCatalog.setting(.custom, for: "x.y", in: custom), custom)
    }

    func testSettingsNamesAppsFromTheirBundleIDs() {
        XCTAssertEqual(ToneCatalog.fallbackName(for: "com.apple.MobileSMS"), "Messages")
        XCTAssertEqual(ToneCatalog.fallbackName(for: "org.example.Writer"), "Writer")
    }

    private func titles(_ entries: [FlowMenu.Entry]) -> [String] {
        entries.compactMap {
            switch $0 {
            case .item(let title, _, _, _, _, _): return title
            case .submenu(let title, _, _): return title
            case .separator: return nil
            }
        }
    }

    func testTheFlowMenuHoldsWhatPeopleChangeMidDay() {
        let entries = FlowMenu.entries(cleanupLevel: "medium", microphones: [])
        XCTAssertEqual(titles(entries), ["Insert last again", "Copy last transcript", "Microphone", "Cleanup",
                                         "Hide for an hour", "Settings…"])
    }

    func testTheCleanupSubmenuChecksTheCurrentLevelAndSetsANewOne() {
        let entries = FlowMenu.entries(cleanupLevel: "high", microphones: [])
        guard case .submenu(_, let detail, let children)? = entries.first(where: {
            if case .submenu("Cleanup", _, _) = $0 { return true } else { return false }
        }) else { return XCTFail("No Cleanup submenu") }
        XCTAssertEqual(detail, "High")
        let checked = children.compactMap { entry -> FlowMenu.Command? in
            if case .item(_, _, _, let command, true, _) = entry { return command } else { return nil }
        }
        XCTAssertEqual(checked, [.setCleanup("high")])
    }

    func testTheMicrophoneSubmenuShowsDevicesButDoesNotPickOne() {
        let mics = [AudioInputDevices.Device(id: 1, name: "MacBook Pro Microphone", isDefault: true),
                    AudioInputDevices.Device(id: 2, name: "Studio Display Microphone", isDefault: false)]
        let entries = FlowMenu.entries(cleanupLevel: "medium", microphones: mics)
        guard case .submenu(_, let detail, let children)? = entries.first(where: {
            if case .submenu("Microphone", _, _) = $0 { return true } else { return false }
        }) else { return XCTFail("No Microphone submenu") }
        XCTAssertEqual(detail, "MacBook Pro Microphone")
        for child in children {
            if case .item(let title, _, _, let command, _, let enabled) = child, title != "Sound Settings…" {
                XCTAssertNil(command)
                XCTAssertFalse(enabled)
            }
        }
    }

    func testOnlyCopyLastTouchesTheClipboardAndOnlyWhenChosen() {
        let commands = FlowMenu.entries(cleanupLevel: "medium", microphones: []).compactMap { entry -> FlowMenu.Command? in
            if case .item(_, _, _, let command, _, _) = entry { return command } else { return nil }
        }
        XCTAssertEqual(commands.filter { $0 == .copyLast }.count, 1)
    }
}

// MARK: - The nudge card's words

final class MeetingNudgeTextTests: XCTestCase {
    func testANativeCallAppNamesItself() {
        XCTAssertEqual(FlowBarDock.nudgeReason(for: PreviewFixtures.detectedZoom),
                       "Zoom is using the microphone.")
        XCTAssertEqual(FlowBarDock.nudgeReason(for: PreviewFixtures.detectedTeams),
                       "Teams is using the microphone.")
        XCTAssertEqual(FlowBarDock.nudgeReason(for: PreviewFixtures.detectedFaceTime),
                       "FaceTime is using the microphone.")
    }

    func testABrowserNamesItselfAndTheTabItFound() {
        XCTAssertEqual(FlowBarDock.nudgeReason(for: PreviewFixtures.detectedMeetInChrome),
                       "Chrome is using the microphone and a Google Meet tab is open.")
    }

    func testAnUnknownMicOwnerStaysGenericRatherThanGuessing() {
        let unknown = DetectedMeeting(appName: "Voice Memos", suggestedTitle: "New recording",
                                      bundleID: "com.apple.VoiceMemos")
        XCTAssertEqual(unknown.platform, .unknown)
        XCTAssertEqual(FlowBarDock.nudgeReason(for: unknown), "Call is using the microphone.")
    }

    func testTheCardReadsTheDetectorsPlatformRatherThanGuessingAgain() {
        XCTAssertEqual(PreviewFixtures.detectedZoom.platform, .zoom)
        XCTAssertEqual(PreviewFixtures.detectedTeams.platform, .teams)
        XCTAssertEqual(PreviewFixtures.detectedMeetInChrome.platform, .meet)
    }

    func testTheReasonFollowsThePlatformEvenWhenTheBundleIDWouldSayOtherwise() {
        // The detector can read a background tab this view cannot see. If the
        // card re-classified the bundle id it would name the browser, not the
        // call the detector is tracking.
        let teamsInChrome = DetectedMeeting(
            appName: "Chrome", suggestedTitle: "Standup", bundleID: "com.google.Chrome",
            platform: .teams, source: .micOwner, pid: 900, browserName: "Chrome"
        )
        XCTAssertEqual(FlowBarDock.nudgeReason(for: teamsInChrome),
                       "Chrome is using the microphone and a Teams tab is open.")
        XCTAssertEqual(FlowBarDock.startNoteTitle(for: teamsInChrome), "Teams · Standup")
    }

    func testANativeCallWithNoBrowserNameNeverClaimsATab() {
        XCTAssertFalse(FlowBarDock.nudgeReason(for: PreviewFixtures.detectedZoom).contains("tab"))
        XCTAssertNil(PreviewFixtures.detectedZoom.browserName)
    }

    func testTheCardNeverUsesAnEmDash() {
        for detected in [PreviewFixtures.detectedZoom, PreviewFixtures.detectedTeams,
                         PreviewFixtures.detectedMeetInChrome] {
            XCTAssertFalse(FlowBarDock.nudgeReason(for: detected).contains("\u{2014}"))
        }
        XCTAssertFalse(FlowBarDock.nudgeTitle.contains("\u{2014}"))
        XCTAssertFalse(FlowBarDock.cardQuestion.contains("\u{2014}"))
    }

    func testStartNoteNamesThePlatformAndTheWindow() {
        XCTAssertEqual(FlowBarDock.startNoteTitle(for: PreviewFixtures.detectedZoom),
                       "Zoom · Sprint plan review")
        XCTAssertEqual(FlowBarDock.startNoteTitle(for: PreviewFixtures.detectedTeams),
                       "Teams · Northwind intake sync")
    }

    func testStartNoteDoesNotRepeatAPlatformTheTitleAlreadyHas() {
        let zoomTitled = DetectedMeeting(appName: "Zoom", suggestedTitle: "Zoom Meeting",
                                         bundleID: "us.zoom.xos")
        XCTAssertEqual(FlowBarDock.startNoteTitle(for: zoomTitled), "Zoom Meeting")
    }

    func testStartNoteFallsBackWhenTheWindowHasNoTitle() {
        let blank = DetectedMeeting(appName: "Zoom", suggestedTitle: "   ", bundleID: "us.zoom.xos")
        XCTAssertEqual(FlowBarDock.startNoteTitle(for: blank), "Zoom call")
    }
}

// MARK: - When the card is allowed up

@MainActor
final class MeetingNudgeGateTests: XCTestCase {
    private func meetings() -> MeetingModel {
        MeetingModel(engine: EngineClient(path: "/dev/null/undertone-test.sock"), previewMode: true)
    }

    private func shows(enabled: Bool = true, persistent: Bool = true, ignored: Bool = false,
                       busy: Bool = false, pillIsIdle: Bool = true) -> Bool {
        AppModel.shouldShowNudge(enabled: enabled, persistent: persistent, ignored: ignored,
                                 busy: busy, pillIsIdle: pillIsIdle)
    }

    func testAFreshDetectionRaisesTheCard() {
        XCTAssertTrue(shows())
    }

    func testEveryGateCanHoldTheCardDownOnItsOwn() {
        XCTAssertFalse(shows(enabled: false), "Detect calls automatically is off")
        XCTAssertFalse(shows(persistent: false), "The dock is not on screen")
        XCTAssertFalse(shows(ignored: true), "The user already dismissed this call")
        XCTAssertFalse(shows(busy: true), "A capture is already running")
        XCTAssertFalse(shows(pillIsIdle: false), "The dock is showing something else")
    }

    /// The dock reads one Ignore memory, the one `MeetingModel` owns. A second
    /// copy in `AppModel` would let the two disagree about what was dismissed.
    func testIgnoreRoundTripsThroughTheMeetingModel() {
        let model = meetings()
        let zoom = PreviewFixtures.detectedZoom
        XCTAssertTrue(shows(ignored: model.isIgnored(zoom)))

        model.ignore(zoom)
        XCTAssertTrue(model.isIgnored(zoom))
        XCTAssertFalse(shows(ignored: model.isIgnored(zoom)), "The same call must not come back")

        // A different call is a different value, so it is not suppressed.
        XCTAssertFalse(model.isIgnored(PreviewFixtures.detectedTeams))
        XCTAssertTrue(shows(ignored: model.isIgnored(PreviewFixtures.detectedTeams)))
    }

    func testClearingTheIgnoreLetsTheSameCallBackIn() {
        let model = meetings()
        model.ignore(PreviewFixtures.detectedZoom)
        model.clearIgnored()
        XCTAssertFalse(model.isIgnored(PreviewFixtures.detectedZoom))
        XCTAssertTrue(shows(ignored: model.isIgnored(PreviewFixtures.detectedZoom)))
    }
}

// MARK: - Quick note routing

final class QuickNoteRouterTests: XCTestCase {
    private let home = "/Users/test"
    private let utc = TimeZone(identifier: "UTC")!

    private func date(_ iso: String) -> Date {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = utc
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.date(from: iso)!
    }

    func testARecordingMeetingTakesTheNote() {
        let destination = QuickNoteRouter.destination(
            recordingSessionID: "sess-1", vaultPath: "/Vault",
            date: date("2026-09-16 10:00"), home: home, timeZone: utc
        )
        XCTAssertEqual(destination, .meetingNotes(sessionID: "sess-1"))
        XCTAssertNil(destination.filePath, "The engine stores meeting notes, not a file here")
    }

    func testWithNoMeetingTheVaultDailyNoteTakesIt() {
        let destination = QuickNoteRouter.destination(
            recordingSessionID: nil, vaultPath: "/Vault",
            date: date("2026-09-16 10:00"), home: home, timeZone: utc
        )
        XCTAssertEqual(destination, .dailyNote(path: "/Vault/Daily/2026-09-16.md"))
    }

    func testWithNoVaultTheNoteStaysBesideUndertone() {
        let destination = QuickNoteRouter.destination(
            recordingSessionID: nil, vaultPath: nil,
            date: date("2026-09-16 10:00"), home: home, timeZone: utc
        )
        XCTAssertEqual(destination, .localFallback(path: "/Users/test/.undertone/quicknotes/2026-09-16.md"))
    }

    func testABlankVaultPathCountsAsNoVault() {
        let destination = QuickNoteRouter.destination(
            recordingSessionID: nil, vaultPath: "   ",
            date: date("2026-09-16 10:00"), home: home, timeZone: utc
        )
        XCTAssertEqual(destination, .localFallback(path: "/Users/test/.undertone/quicknotes/2026-09-16.md"))
    }

    func testABlankSessionIDIsNotARecordingMeeting() {
        let destination = QuickNoteRouter.destination(
            recordingSessionID: "", vaultPath: "/Vault",
            date: date("2026-09-16 10:00"), home: home, timeZone: utc
        )
        XCTAssertEqual(destination, .dailyNote(path: "/Vault/Daily/2026-09-16.md"))
    }

    func testTheStampIsTheLocalCalendarDay() {
        XCTAssertEqual(QuickNoteRouter.dateStamp(date("2026-01-02 12:00"), timeZone: utc), "2026-01-02")
        XCTAssertEqual(QuickNoteRouter.dateStamp(date("2026-12-31 23:59"), timeZone: utc), "2026-12-31")
    }

    func testAppendingNeverOverwritesWhatIsAlreadyThere() {
        XCTAssertEqual(QuickNoteRouter.appended(existing: "First line", addition: "Second"),
                       "First line\nSecond")
        XCTAssertEqual(QuickNoteRouter.appended(existing: nil, addition: "Only"), "Only")
        XCTAssertEqual(QuickNoteRouter.appended(existing: "", addition: "Only"), "Only")
    }

    func testAppendingCollapsesTrailingBlankLinesToExactlyOne() {
        XCTAssertEqual(QuickNoteRouter.appended(existing: "First\n\n\n", addition: "Second"),
                       "First\nSecond")
        XCTAssertEqual(QuickNoteRouter.appended(existing: "\n\n", addition: "Only"), "Only")
    }

    func testAppendingTrimsTheNewTextButKeepsItsShape() {
        XCTAssertEqual(QuickNoteRouter.appended(existing: "First", addition: "  Second\nthird  "),
                       "First\nSecond\nthird")
    }

    func testAppendToFileCreatesTheFolderThenAddsWithoutLosingAnything() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("undertone-quicknote-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("Daily/2026-09-16.md").path

        try QuickNoteRouter.appendToFile("First note", path: path)
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "First note\n")

        try QuickNoteRouter.appendToFile("Second note", path: path)
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "First note\nSecond note\n")
    }
}

// MARK: - Option chords

final class OptionShortcutTests: XCTestCase {
    func testOptionMAndOptionSAreTheOnlyOptionOnlyChords() {
        let option: CGEventFlags = [.maskAlternate]
        XCTAssertEqual(HotkeyMonitor.optionShortcut(for: 46, flags: option, autorepeat: false), "m")
        XCTAssertEqual(HotkeyMonitor.optionShortcut(for: 1, flags: option, autorepeat: false), "s")
        XCTAssertNil(HotkeyMonitor.optionShortcut(for: 9, flags: option, autorepeat: false))
    }

    func testAnOptionChordNeedsOptionAloneAndNoRepeat() {
        let option: CGEventFlags = [.maskAlternate]
        XCTAssertNil(HotkeyMonitor.optionShortcut(for: 46, flags: [], autorepeat: false))
        XCTAssertNil(HotkeyMonitor.optionShortcut(for: 46, flags: option, autorepeat: true))
        XCTAssertNil(HotkeyMonitor.optionShortcut(for: 46, flags: [.maskAlternate, .maskShift], autorepeat: false),
                     "Option+Shift+M is the existing Meetings chord")
        XCTAssertNil(HotkeyMonitor.optionShortcut(for: 46, flags: [.maskAlternate, .maskCommand], autorepeat: false))
        XCTAssertNil(HotkeyMonitor.optionShortcut(for: 46, flags: [.maskAlternate, .maskControl], autorepeat: false))
    }

    func testCapsLockAndFnDoNotBlockAnOptionChord() {
        let base: CGEventFlags = [.maskAlternate]
        XCTAssertEqual(HotkeyMonitor.optionShortcut(for: 1, flags: base.union(.maskAlphaShift), autorepeat: false), "s")
        XCTAssertEqual(HotkeyMonitor.optionShortcut(for: 1, flags: base.union(.maskSecondaryFn), autorepeat: false), "s")
    }

    func testTheTapConsumesAnOptionChordAndItsMatchingKeyUp() {
        let monitor = HotkeyMonitor()
        var seen: [Character] = []
        monitor.onOptionShortcut = { seen.append($0) }
        XCTAssertTrue(monitor.consumeShortcut(type: .keyDown, keyCode: 46, flags: [.maskAlternate], autorepeat: false))
        XCTAssertTrue(monitor.consumeShortcut(type: .keyUp, keyCode: 46, flags: [], autorepeat: false))
        XCTAssertEqual(seen, ["m"])
        XCTAssertEqual(monitor.lastShortcutSeen?.chordName, "⌥M")
    }

    func testOptionShiftMStillGoesToTheOldHandler() {
        let monitor = HotkeyMonitor()
        var plain: [Character] = []
        var option: [Character] = []
        monitor.onShortcut = { plain.append($0) }
        monitor.onOptionShortcut = { option.append($0) }
        XCTAssertTrue(monitor.consumeShortcut(type: .keyDown, keyCode: 46,
                                              flags: [.maskAlternate, .maskShift], autorepeat: false))
        XCTAssertEqual(plain, ["m"])
        XCTAssertTrue(option.isEmpty)
        XCTAssertEqual(monitor.lastShortcutSeen?.chordName, "⌥⇧M")
    }

    func testThePermissionsRosterListsEveryChordOnce() {
        let chords = HotkeyMonitor.chordRoster.map(\.chord)
        XCTAssertEqual(Set(chords).count, chords.count)
        XCTAssertTrue(chords.contains("⌥M"))
        XCTAssertTrue(chords.contains("⌥S"))
    }

    func testSettingsListsOnlyChordsTheTapHandles() {
        let chords = SettingsScreen.shortcuts.map(\.1).filter { $0.hasPrefix("⌥") }
        XCTAssertEqual(chords, HotkeyMonitor.chordRoster.map(\.chord))
        XCTAssertFalse(chords.contains("⌥⇧H"))
    }
}

// MARK: - The click toggle

final class HotkeyClickToggleTests: XCTestCase {
    func testAClickLatchesRecordingOnAndTheNextClickStopsIt() {
        var state = HotkeyStateMachine()
        XCTAssertEqual(state.clickToggle(), .start)
        XCTAssertTrue(state.locked, "A click is lock mode, so the pill shows the lock glyph")
        XCTAssertEqual(state.clickToggle(), .stop)
        XCTAssertFalse(state.locked)
    }

    func testAHoldKeyTapStillStopsADictationStartedByAClick() {
        var state = HotkeyStateMachine()
        _ = state.clickToggle()
        XCTAssertEqual(state.press(at: 10), .stop)
        XCTAssertFalse(state.locked)
    }

    func testAClickAfterAHoldKeyTapDoesNotReadAsADoubleTap() {
        var state = HotkeyStateMachine()
        _ = state.press(at: 1)
        _ = state.release(at: 1.5)
        XCTAssertEqual(state.clickToggle(), .start)
        // The click cleared the tap history, so the next press is a plain stop.
        XCTAssertEqual(state.press(at: 1.6), .stop)
    }

    func testEscapeStillStopsADictationStartedByAClick() {
        var state = HotkeyStateMachine()
        _ = state.clickToggle()
        XCTAssertTrue(state.stopIfLocked())
        XCTAssertFalse(state.locked)
    }
}

// MARK: - Holds

final class FlowBarHoldTests: XCTestCase {
    func testInsertedHoldsTwoSecondsAndAnErrorFour() {
        XCTAssertEqual(AppModel.hold(for: .inserted(totalMS: 742)), .seconds(2))
        XCTAssertEqual(AppModel.hold(for: .error("x")), .seconds(4))
        XCTAssertEqual(AppModel.hold(for: .guarded(totalMS: 900)), .seconds(3))
        XCTAssertEqual(FlowBarMetrics.savedHold, .milliseconds(1200))
    }

    func testTheNudgeGivesTheUser20Seconds() {
        XCTAssertEqual(FlowBarMetrics.nudgeAutoDismiss, 20, accuracy: 0.0001)
    }

    func testTheOpenTimingsMatchTheSpec() {
        XCTAssertEqual(FlowBarMetrics.hoverOpenDelay, 0.120, accuracy: 0.0001)
        XCTAssertEqual(FlowBarMetrics.collapseDuration, 0.160, accuracy: 0.0001)
        XCTAssertEqual(FlowBarMetrics.pulsePeriod, 1.2, accuracy: 0.0001)
    }

    func testAFailedInsertSaysTheTextIsSafe() {
        XCTAssertEqual(AppModel.pillFailureMessage(.appChanged, appName: "Messages"),
                       "Couldn't type into Messages. Text saved.")
        XCTAssertEqual(AppModel.pillFailureMessage(.typeFailed, appName: nil), "Couldn't type it in. Text saved.")
        XCTAssertEqual(AppModel.pillFailureMessage(.notTrusted, appName: "Mail"), "Accessibility permission required")
    }
}

// MARK: - Double-tap lock switch

final class DoubleTapLockSettingTests: XCTestCase {
    func testWithLockOffADoubleTapIsTwoDictationsNeverALock() {
        var state = HotkeyStateMachine()
        state.doubleTapLock = false
        XCTAssertEqual(state.press(at: 0), .start)
        XCTAssertEqual(state.release(at: 0.1), .stopImmediately, "No second tap to wait for")
        XCTAssertEqual(state.press(at: 0.2), .start)
        XCTAssertFalse(state.locked)
    }

    func testWithLockOnTheSameTapsLatch() {
        var state = HotkeyStateMachine()
        XCTAssertEqual(state.press(at: 0), .start)
        XCTAssertEqual(state.release(at: 0.1), .stopAfterDelay)
        _ = state.press(at: 0.2)
        XCTAssertTrue(state.locked)
    }
}

// MARK: - Meeting waveform pill

/// A clock the tests move by hand. `AppModel.pillSleep` waits on it, so a pill
/// hold and the recording clock wake only when a test advances time.
@MainActor
private final class ManualPillClock {
    private struct Sleeper {
        let id: Int
        let deadline: Duration
        let continuation: CheckedContinuation<Void, Error>
    }

    private(set) var now: Duration = .zero
    /// How many sleeps have ended so far, to show a timer really ran.
    private(set) var wakeCount = 0
    private var sleepers: [Sleeper] = []
    private var nextID = 0

    func sleep(for duration: Duration) async throws {
        try Task.checkCancellation()
        nextID += 1
        let id = nextID
        let deadline = now + duration
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                sleepers.append(Sleeper(id: id, deadline: deadline, continuation: continuation))
            }
        } onCancel: {
            Task { @MainActor in self.cancel(id) }
        }
    }

    /// Moves time forward, waking sleepers in deadline order. Each woken task
    /// runs, and may sleep again, before time moves on.
    func advance(by delta: Duration) async {
        let target = now + delta
        await settle()
        while let next = sleepers.map(\.deadline).filter({ $0 <= target }).min() {
            now = next
            let due = sleepers.filter { $0.deadline <= next }
            sleepers.removeAll { $0.deadline <= next }
            wakeCount += due.count
            for sleeper in due { sleeper.continuation.resume() }
            await settle()
        }
        now = target
    }

    /// Lets queued main-actor work run, so a new task reaches its first sleep.
    func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

    func cancelAll() {
        let remaining = sleepers
        sleepers.removeAll()
        for sleeper in remaining { sleeper.continuation.resume(throwing: CancellationError()) }
    }

    private func cancel(_ id: Int) {
        guard let index = sleepers.firstIndex(where: { $0.id == id }) else { return }
        sleepers.remove(at: index).continuation.resume(throwing: CancellationError())
    }
}

/// A stand-in engine on a Unix socket. It holds every `meeting.get` reply
/// until the test lets it go, so a load is still out when Open Meetings lands.
/// Any other op gets an error at once.
private final class HeldMeetingEngine: @unchecked Sendable {
    let path = "/tmp/undertone-held-\(UUID().uuidString).sock"
    private let server: Int32
    private let sessionJSON: String
    private let gate = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var requested: [String] = []

    /// `sessionJSON` is the `session` object each `meeting.get` returns.
    init(sessionJSON: String) throws {
        self.sessionJSON = sessionJSON
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw EngineClientError.system("socket") }
        server = fd
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8CString)
        withUnsafeMutableBytes(of: &address.sun_path) { destination in
            destination.initializeMemory(as: UInt8.self, repeating: 0)
            for (index, byte) in bytes.enumerated() { destination[index] = UInt8(bitPattern: byte) }
        }
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, listen(fd, 4) == 0 else {
            Darwin.close(fd)
            throw EngineClientError.system("bind")
        }
        DispatchQueue.global().async { [self] in self.serve() }
    }

    /// The session IDs `meeting.get` was asked for, in order.
    var requestedSessionIDs: [String] {
        lock.lock(); defer { lock.unlock() }
        return requested
    }

    /// Sends one held reply.
    func release() { gate.signal() }

    func close() {
        shutdown(server, SHUT_RDWR)
        Darwin.close(server)
        unlink(path)
    }

    private func serve() {
        while true {
            let client = accept(server, nil, nil)
            guard client >= 0 else { return }
            DispatchQueue.global().async { [self] in self.handle(client) }
        }
    }

    private func handle(_ client: Int32) {
        defer { Darwin.close(client) }
        var request = Data()
        var byte: UInt8 = 0
        while Darwin.read(client, &byte, 1) == 1, byte != 10 { request.append(byte) }
        guard let object = try? JSONSerialization.jsonObject(with: request) as? [String: Any] else { return }
        let id = object["id"] as? Int ?? 0
        let reply: String
        if object["op"] as? String == "meeting.get" {
            lock.lock()
            requested.append(object["session_id"] as? String ?? "")
            lock.unlock()
            gate.wait()
            reply = "{\"id\":\(id),\"session\":\(sessionJSON)}"
        } else {
            reply = "{\"id\":\(id),\"error\":{\"code\":\"bad_request\",\"message\":\"unknown op\"}}"
        }
        var payload = Data(reply.utf8)
        payload.append(10)
        payload.withUnsafeBytes { buffer in
            if let base = buffer.baseAddress { _ = Darwin.write(client, base, buffer.count) }
        }
    }
}

@MainActor
final class MeetingWaveformPillTests: XCTestCase {
    private let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)

    // MARK: Fixtures

    /// A real model outside preview mode, on a socket that does not exist
    /// unless a test passes a stand-in engine's.
    /// Meeting publications reach the pill through the sinks `start()` binds.
    /// Nothing here touches the microphone, the engine or the real
    /// pending-audio file.
    private func makeModel(clock: ManualPillClock, socketPath: String = "/dev/null/undertone-test.sock",
                           opened: ((AppPage?) -> Void)? = nil) -> AppModel {
        let manifest = FileManager.default.temporaryDirectory
            .appendingPathComponent("undertone-pill-tests-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("pending.json")
        let model = AppModel(socketPath: socketPath, previewMode: false, manifestURL: manifest)
        model.soundsEnabled = false
        model.pillSleep = { duration in try await clock.sleep(for: duration) }
        model.onShowAppForTesting = opened ?? { _ in }
        model.bindMeetingObservations()
        return model
    }

    private func tearDown(_ model: AppModel, _ clock: ManualPillClock) {
        clock.cancelAll()
        model.stop()
    }

    private func session(_ id: String, title: String = "Weekly sync", status: String = "recording",
                         startedAt: Double = 1_800_000_000) -> MeetingSession {
        MeetingSession(sessionID: id, title: title, startedAt: startedAt, status: status, chunkCount: 1)
    }

    /// Publishes a running capture the way `MeetingModel.start()` ends.
    private func startRecording(_ model: AppModel, sessionID: String, secondsAgo: TimeInterval = 20) {
        model.meetings.setSyntheticStateForTesting(
            .recording, session: session(sessionID), updateSession: true,
            recordingStartedAt: Date().addingTimeInterval(-secondsAgo), updateRecordingStartedAt: true
        )
    }

    /// The real panel controller, laid out on a test screen it never shows on.
    private func makePanel(_ model: AppModel, edge: PillEdge, offset: Double = 0.5) async -> PillPanelController {
        model.pillEdge = edge
        model.pillOffset = offset
        let panel = PillPanelController(model: model, screenFrameForTesting: screen)
        await drainMain()
        return panel
    }

    /// Runs the main-queue blocks the panel's publishers scheduled.
    private func drainMain() async {
        for _ in 0..<3 {
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
    }

    private func shownState(_ panel: PillPanelController, _ model: AppModel) -> FlowBarViewState {
        FlowBarState.viewState(model: model, hovered: panel.hoveredControlForTesting, open: panel.isHoverOpenForTesting)
    }

    private func ribbonShown(_ panel: PillPanelController, _ model: AppModel) -> RibbonSpec? {
        if case .ribbon(let spec) = shownState(panel, model) { return spec }
        return nil
    }

    private func toScreen(_ local: CGPoint, _ panel: PillPanelController) -> CGPoint {
        CGPoint(x: panel.panelFrameForTesting.minX + local.x, y: panel.panelFrameForTesting.minY + local.y)
    }

    private func center(_ rect: CGRect, _ panel: PillPanelController) -> CGPoint {
        toScreen(CGPoint(x: rect.midX, y: rect.midY), panel)
    }

    /// The screen point in the middle of `action`'s button on `spec`.
    private func buttonPoint(_ action: RibbonAction, on spec: RibbonSpec, _ panel: PillPanelController,
                             edge: PillEdge) throws -> CGPoint {
        let index = try XCTUnwrap(spec.pieces.firstIndex(of: .button(action)), "\(action) is not on \(spec.pieces)")
        let rect = FlowBarDock.ribbonRect(spec, edge: edge, panelSize: panel.panelFrameForTesting.size)
        let frame = spec.pieceFrames[index]
        return toScreen(CGPoint(x: rect.minX + frame.midX, y: rect.maxY - frame.midY), panel)
    }

    private func point(_ panel: PillPanelController, at screenPoint: CGPoint) {
        panel.mouseLocationForTesting = { screenPoint }
        panel.simulatePointerMovedForTesting(screenPoint: screenPoint)
    }

    private func click(_ panel: PillPanelController, at screenPoint: CGPoint) {
        panel.simulateMouseDownForTesting(screenPoint: screenPoint)
        panel.simulateMouseUpForTesting(screenPoint: screenPoint)
    }

    // MARK: Layout

    func testStopIsHitOnlyInTheHoveredRecordingRibbon() {
        let elapsed: TimeInterval = 12 * 60 + 4
        let restSpec = FlowBarDock.ribbon(for: FlowBarDock.RibbonInputs(
            pillState: .recording(elapsed: elapsed), recordingHovered: false
        ))!
        let hoverSpec = FlowBarDock.ribbon(for: FlowBarDock.RibbonInputs(
            pillState: .recording(elapsed: elapsed), recordingHovered: true
        ))!

        for edge in PillEdge.allCases {
            // At rest, no point inside the waveform ribbon hits Stop.
            let restPanel = FlowBarDock.panelSize(for: .ribbon(restSpec), edge: edge)
            let restRect = FlowBarDock.ribbonRect(restSpec, edge: edge, panelSize: restPanel)
            for fraction in [0.1, 0.5, 0.9] {
                let point = CGPoint(x: restRect.minX + restRect.width * fraction, y: restRect.midY)
                XCTAssertNil(FlowBarDock.ribbonAction(at: point, spec: restSpec, edge: edge, panelSize: restPanel))
            }

            // On hover, the Stop button frame hits `.stop`, while the waveform does not.
            let hoverPanel = FlowBarDock.panelSize(for: .ribbon(hoverSpec), edge: edge)
            let hoverRect = FlowBarDock.ribbonRect(hoverSpec, edge: edge, panelSize: hoverPanel)
            let stopFrame = hoverSpec.pieceFrames[2]
            let stopPoint = CGPoint(x: hoverRect.minX + stopFrame.midX, y: hoverRect.maxY - stopFrame.midY)
            XCTAssertEqual(FlowBarDock.ribbonAction(at: stopPoint, spec: hoverSpec, edge: edge, panelSize: hoverPanel),
                           .stop)

            let waveFrame = hoverSpec.pieceFrames[0]
            let wavePoint = CGPoint(x: hoverRect.minX + waveFrame.midX, y: hoverRect.maxY - waveFrame.midY)
            XCTAssertNil(FlowBarDock.ribbonAction(at: wavePoint, spec: hoverSpec, edge: edge, panelSize: hoverPanel))
        }
    }

    func testOpenMeetingsButtonIsHitInMeetingProblemRibbon() {
        let spec = FlowBarDock.ribbon(for: FlowBarDock.RibbonInputs(
            pillState: .meetingError("Screen Recording permission needed")
        ))!
        for edge in PillEdge.allCases {
            let panel = FlowBarDock.panelSize(for: .ribbon(spec), edge: edge)
            let rect = FlowBarDock.ribbonRect(spec, edge: edge, panelSize: panel)
            let buttonFrame = spec.pieceFrames[2]
            let point = CGPoint(x: rect.minX + buttonFrame.midX, y: rect.maxY - buttonFrame.midY)
            XCTAssertEqual(FlowBarDock.ribbonAction(at: point, spec: spec, edge: edge, panelSize: panel),
                           .openMeetings)
        }
    }

    func testPillStaysVisibleDuringAnyNonIdleMeetingStateEvenWhenHiddenAtRest() {
        let nonIdleStates: [MeetingModel.State] = [
            .starting,
            .recording,
            .stopping,
            .summarizing,
            .error("Meeting audio needs retry"),
        ]
        for state in nonIdleStates {
            XCTAssertTrue(
                FlowBarState.shouldShowPanel(pillState: .idle, meetingState: state, persistent: false, hidden: true),
                "Pill must stay visible during \(state) even when Show nub at rest is off and Hidden for an hour is on"
            )
        }
        XCTAssertFalse(
            FlowBarState.shouldShowPanel(pillState: .idle, meetingState: .idle, persistent: false, hidden: false),
            "Idle nub obeys Show nub at rest when no meeting is active"
        )
        XCTAssertFalse(
            FlowBarState.shouldShowPanel(pillState: .idle, meetingState: .idle, persistent: true, hidden: true),
            "Idle nub obeys Hidden for an hour when no meeting is active"
        )
        XCTAssertTrue(
            FlowBarState.shouldShowPanel(pillState: .recording(elapsed: 10), meetingState: .idle, persistent: false, hidden: true)
        )
    }

    func testLevelsDistinguishSilenceFromMissingBuffersAndResetAfterGap() {
        var levels = MeetingLevels()
        XCTAssertFalse(levels.isCurrent(at: 2))
        levels.append(0, at: 2)
        XCTAssertEqual(levels.samples, [0])
        XCTAssertTrue(levels.isCurrent(at: 2.9))
        XCTAssertFalse(levels.isCurrent(at: 3))
        levels.append(0.01, at: 4)
        XCTAssertEqual(levels.samples.count, 1)
        XCTAssertGreaterThan(levels.samples[0], 0)
        for i in 1...60 { levels.append(1, at: 4 + Double(i) / 20) }
        XCTAssertEqual(levels.samples, Array(repeating: 1, count: MeetingLevels.count))
        levels.append(.nan, at: 7.1)
        XCTAssertEqual(levels.samples.last, 0)
    }

    func testOnlyTheInputThatReceivedAudioAdvances() {
        let clock = ManualPillClock()
        let model = makeModel(clock: clock)
        defer { tearDown(model, clock) }
        startRecording(model, sessionID: "live")
        model.meetings.receiveAudioLevel(.me, level: 0.05)
        XCTAssertEqual(model.meetings.micHistory.samples.count, 1)
        XCTAssertNil(model.meetings.systemHistory.lastSample)
        model.meetings.receiveAudioLevel(.others, level: 0)
        XCTAssertEqual(model.meetings.systemHistory.samples, [0])
        XCTAssertEqual(model.meetings.micHistory.samples.count, 1)
    }

    func testDragFromStopCollapsesAndRemembersPositionWithoutMovingDictation() async throws {
        let clock = ManualPillClock()
        let model = makeModel(clock: clock)
        let suite = "meeting-position-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { tearDown(model, clock); defaults.removePersistentDomain(forName: suite) }
        startRecording(model, sessionID: "A")
        model.pillEdge = .bottom
        model.pillOffset = 0.5
        model.meetings.syntheticStopHandlerForTesting = { XCTFail("Dragging must never stop capture") }
        let panel = PillPanelController(model: model, screenFrameForTesting: screen, positionDefaults: defaults)
        await drainMain()
        let compact = panel.panelFrameForTesting
        point(panel, at: CGPoint(x: compact.midX, y: compact.midY))
        panel.fireOpenTimerForTesting()
        let open = try XCTUnwrap(ribbonShown(panel, model))
        let stop = try buttonPoint(.stop, on: open, panel, edge: .bottom)
        point(panel, at: stop)
        panel.simulateMouseDownForTesting(screenPoint: stop)
        let drop = CGPoint(x: 920, y: 620)
        panel.simulateDragForTesting(screenPoint: drop)
        point(panel, at: drop)
        panel.simulateMouseUpForTesting(screenPoint: drop)
        let parked = panel.panelFrameForTesting
        XCTAssertEqual(parked.size, compact.size)
        XCTAssertTrue(parked.contains(drop))
        XCTAssertFalse(panel.isHoverOpenForTesting)
        XCTAssertEqual(panel.hoverPhaseForTesting, .closed)
        XCTAssertEqual(model.pillEdge, .bottom)
        XCTAssertEqual(model.pillOffset, 0.5)
        XCTAssertEqual(model.meetings.state, .recording)

        point(panel, at: .zero)
        point(panel, at: drop)
        panel.fireOpenTimerForTesting()
        XCTAssertTrue(panel.isHoverOpenForTesting)
        panel.simulateMouseDownForTesting(screenPoint: drop)
        panel.simulateDragForTesting(screenPoint: .zero)
        panel.simulateDockEscapeForTesting()
        panel.simulateMouseUpForTesting(screenPoint: .zero)
        XCTAssertEqual(panel.panelFrameForTesting, parked)
        startRecording(model, sessionID: "B")
        let restored = PillPanelController(model: model, screenFrameForTesting: screen, positionDefaults: defaults)
        await drainMain()
        XCTAssertEqual(restored.panelFrameForTesting, parked)
    }

    func testOpeningAtAnyCornerProtectsTheEntireGrabAreaUntilThePointerLeaves() async throws {
        for edge in [PillEdge.left, .right] {
            for offset in [0.0, 0.5, 1.0] {
                let clock = ManualPillClock()
                let model = makeModel(clock: clock)
                defer { tearDown(model, clock) }
                var stops = 0
                model.meetings.syntheticStopHandlerForTesting = { stops += 1 }
                startRecording(model, sessionID: "at-edge")
                let panel = await makePanel(model, edge: edge, offset: offset)
                let parked = panel.panelFrameForTesting
                let spec = try XCTUnwrap(ribbonShown(panel, model))
                let body = FlowBarDock.ribbonRect(spec, edge: edge, panelSize: parked.size)
                    .offsetBy(dx: parked.minX, dy: parked.minY)
                point(panel, at: CGPoint(x: body.midX, y: body.midY))
                panel.fireOpenTimerForTesting()
                let open = try XCTUnwrap(ribbonShown(panel, model))
                let stop = try buttonPoint(.stop, on: open, panel, edge: edge)
                XCTAssertTrue(panel.panelFrameForTesting.contains(parked))
                XCTAssertTrue(screen.contains(panel.panelFrameForTesting))

                // Try every corner, both edges, and the actual overlap with
                // Stop. A press anywhere on the old pill can still start a drag.
                let button = MeetingPillLayout.stop
                let overlap = body.intersection(CGRect(x: stop.x - button.width / 2, y: stop.y - button.height / 2,
                                                       width: button.width, height: button.height))
                if edge == .right { XCTAssertFalse(overlap.isNull) }
                if !overlap.isNull {
                    let grab = CGPoint(x: overlap.midX, y: overlap.midY)
                    point(panel, at: grab)
                    click(panel, at: grab)
                    XCTAssertEqual(stops, 0, "Hovering must not turn a grab into Stop")
                }
                for x in [body.minX + 1, body.midX, body.maxX - 1] {
                    for y in [body.minY + 1, body.midY, body.maxY - 1] {
                        let grab = CGPoint(x: x, y: y)
                        point(panel, at: grab)
                        click(panel, at: grab)
                    }
                }
                XCTAssertEqual(stops, 0)
                XCTAssertEqual(model.meetings.state, .recording)
                point(panel, at: stop)
                let deliberate = overlap.isNull ? stop : CGPoint(x: overlap.midX, y: overlap.midY)
                point(panel, at: deliberate)
                click(panel, at: deliberate)
                XCTAssertEqual(stops, 1, "All of Stop works after leaving the old footprint")
            }
        }
    }

    func testCallDetectedDuringMeetingErrorReturnsAfterRecoveryOnlyIfStillPresent() {
        for stillPresent in [true, false] {
            let clock = ManualPillClock()
            let model = makeModel(clock: clock)
            defer { tearDown(model, clock) }
            model.detectCallsEnabled = true
            model.pillPersistent = true
            model.meetings.setSyntheticStateForTesting(.error("Capture failed"), session: session("failed"),
                                                        updateSession: true)
            let call = PreviewFixtures.detectedMeeting
            model.detectedMeeting = call
            guard case .meetingError = model.pillState else { return XCTFail("Keep recovery visible") }
            if !stillPresent { model.detectedMeeting = nil }
            model.meetings.setSyntheticStateForTesting(.summarizing)
            model.meetings.setSyntheticStateForTesting(.idle, session: session("failed", status: "ended"),
                                                        updateSession: true)
            XCTAssertEqual(model.pillState, stillPresent ? .meetingDetected(call) : .idle)
        }
    }

    func testOpeningAMessageOnlyErrorRestoresTheWaitingCall() {
        let clock = ManualPillClock()
        let model = makeModel(clock: clock)
        defer { tearDown(model, clock) }
        model.detectCallsEnabled = true
        model.pillPersistent = true
        model.meetings.errorMessage = "Microphone unavailable"
        let call = PreviewFixtures.detectedMeeting
        model.detectedMeeting = call
        guard case .meetingError = model.pillState else { return XCTFail("Keep the error visible") }
        model.openMeetingsFromPill()
        XCTAssertEqual(model.pillState, .meetingDetected(call))
    }

    func testPreparingOpensBothInputsOnceAndEscapeLeavesRecordingActive() async {
        let clock = ManualPillClock()
        let model = makeModel(clock: clock)
        defer { tearDown(model, clock) }
        let panel = await makePanel(model, edge: .bottom)
        model.meetings.setSyntheticStateForTesting(.starting)
        await drainMain()
        XCTAssertFalse(panel.isHoverOpenForTesting)
        startRecording(model, sessionID: "live")
        await drainMain()
        XCTAssertTrue(panel.isHoverOpenForTesting)
        panel.simulateDockEscapeForTesting()
        await drainMain()
        XCTAssertFalse(panel.isHoverOpenForTesting)
        XCTAssertEqual(model.meetings.state, .recording)

        // Escape happened away from the pill. A direct re-entry should work.
        let frame = panel.panelFrameForTesting
        point(panel, at: CGPoint(x: frame.midX, y: frame.midY))
        panel.fireOpenTimerForTesting()
        XCTAssertTrue(panel.isHoverOpenForTesting)
    }

    func testTheRecordingPillShowsOnlyUnderThePointer() async throws {
        let clock = ManualPillClock()
        let model = makeModel(clock: clock)
        defer { tearDown(model, clock) }
        startRecording(model, sessionID: "live")
        let panel = await makePanel(model, edge: .right)
        XCTAssertTrue(panel.isTuckedForTesting)
        XCTAssertNotNil(ribbonShown(panel, model), "It stays in place for the pointer and VoiceOver")

        let frame = panel.panelFrameForTesting
        point(panel, at: CGPoint(x: frame.midX, y: frame.midY))
        panel.fireOpenTimerForTesting()
        XCTAssertFalse(panel.isTuckedForTesting)

        point(panel, at: .zero)
        panel.fireCloseTimerForTesting()
        await drainMain()
        XCTAssertTrue(panel.isTuckedForTesting)
        XCTAssertEqual(model.meetings.state, .recording)

        model.pillState = .meetingError("Meeting audio needs retry")
        await drainMain()
        XCTAssertFalse(panel.isTuckedForTesting, "A problem is always in view")
    }

    func testMeetingPositionClampsInsideSmallerDisplayWithNegativeOrigin() {
        let destination = CGRect(x: -960, y: -200, width: 960, height: 620)
        for center in [CGPoint.zero, CGPoint(x: screen.maxX, y: screen.maxY)] {
            let position = MeetingPillPosition(center: center, in: screen, display: 2)
            let small = position.frame(size: CGSize(width: 144, height: 56), in: destination)
            let large = position.frame(size: CGSize(width: 464, height: 106), in: destination)
            XCTAssertTrue(large.contains(small))
            XCTAssertTrue(destination.contains(large))
        }
    }

    func testRestingStateNeverIdlesWhileAMeetingIsBusy() {
        let started = Date().addingTimeInterval(-30)
        XCTAssertEqual(AppModel.restingPillState(for: .starting, recordingStartedAt: nil), .meetingStatus(.preparing))
        XCTAssertEqual(AppModel.restingPillState(for: .stopping, recordingStartedAt: started), .meetingStatus(.savingAudio))
        XCTAssertEqual(AppModel.restingPillState(for: .summarizing, recordingStartedAt: started), .meetingStatus(.writingNotes))
        XCTAssertEqual(
            AppModel.restingPillState(for: .error("Meeting capture requires Microphone permission"), recordingStartedAt: nil),
            .meetingError("Microphone permission needed")
        )
        guard case .recording(let elapsed) = AppModel.restingPillState(for: .recording, recordingStartedAt: started) else {
            return XCTFail("Expected .recording resting state while a meeting records")
        }
        XCTAssertGreaterThanOrEqual(elapsed, 29)
    }

    // MARK: Lifecycle through real publications

    func testStopNeverStartsOrResumesAMeetingOutsidePreview() {
        let clock = ManualPillClock()
        let model = makeModel(clock: clock)
        defer { tearDown(model, clock) }
        XCTAssertFalse(model.previewMode, "This path must not lean on the preview guard")
        var stopped: [String?] = []
        model.meetings.syntheticStopHandlerForTesting = { [weak model] in
            stopped.append(model?.meetings.currentSession?.sessionID)
        }

        // Auto-stop just ended a call, so the dock offers Resume.
        let autoStop = MeetingModel.AutoStop(title: "Zoom · Standup", at: Date(), reason: "Zoom released the microphone")
        model.meetings.setSyntheticStateForTesting(.idle, lastAutoStop: autoStop, updateLastAutoStop: true)
        XCTAssertEqual(model.newNoteAction, .resume)

        model.performRibbonAction(.stop)
        XCTAssertEqual(model.meetings.state, .idle)
        XCTAssertEqual(model.meetings.lastAutoStop, autoStop, "Stop must not resume or spend the auto-stopped call")
        XCTAssertNil(model.meetings.errorMessage, "Stop must not try to start capture")
        XCTAssertTrue(stopped.isEmpty)

        // The same action ends a capture that is running.
        startRecording(model, sessionID: "live")
        model.performRibbonAction(.stop)
        XCTAssertEqual(stopped, ["live"])
        XCTAssertEqual(model.meetings.state, .stopping)
        XCTAssertEqual(model.pillState, .meetingStatus(.savingAudio))
    }

    func testPublishedMeetingStatesDriveThePillAndAMessageOnlyFailureHoldsFourSeconds() async {
        let clock = ManualPillClock()
        let model = makeModel(clock: clock)
        defer { tearDown(model, clock) }

        model.meetings.setSyntheticStateForTesting(.starting)
        XCTAssertEqual(model.pillState, .meetingStatus(.preparing))
        startRecording(model, sessionID: "live", secondsAgo: 15)
        guard case .recording(let elapsed) = model.pillState else {
            return XCTFail("Expected the waveform, got \(model.pillState)")
        }
        XCTAssertGreaterThanOrEqual(elapsed, 14)
        model.meetings.setSyntheticStateForTesting(.stopping)
        XCTAssertEqual(model.pillState, .meetingStatus(.savingAudio))
        model.meetings.setSyntheticStateForTesting(.summarizing)
        XCTAssertEqual(model.pillState, .meetingStatus(.writingNotes))
        model.meetings.setSyntheticStateForTesting(.error("Some meeting chunks are still pending. Retry before ending."))
        XCTAssertEqual(model.pillState, .meetingError("Meeting audio needs retry"))
        model.meetings.setSyntheticStateForTesting(.idle)
        XCTAssertEqual(model.pillState, .idle)

        // A failure that only sets the message shows for its hold, then goes.
        model.meetings.errorMessage = "Meeting capture requires Screen Recording permission"
        XCTAssertEqual(model.pillState, .meetingError("Screen Recording permission needed"))
        await clock.advance(by: .milliseconds(3900))
        XCTAssertEqual(model.pillState, .meetingError("Screen Recording permission needed"))
        await clock.advance(by: .milliseconds(100))
        XCTAssertEqual(model.pillState, .idle)
    }

    func testTheRecordingClockNeverCutsANoticeShortAndTicksAgainAfterIt() async {
        let clock = ManualPillClock()
        let model = makeModel(clock: clock)
        defer { tearDown(model, clock) }
        startRecording(model, sessionID: "live", secondsAgo: 30)

        // The dictation key during capture shows a notice.
        model.beginDictation()
        let notice = PillState.error("Stop meeting capture before dictating")
        XCTAssertEqual(model.pillState, notice)

        // The 500 ms recording clock ticks seven times under the notice.
        await clock.advance(by: .milliseconds(3500))
        XCTAssertGreaterThanOrEqual(clock.wakeCount, 7, "The recording clock must really tick")
        XCTAssertEqual(model.pillState, notice)

        // The hold ends on the waveform, never on idle, and the clock goes on.
        await clock.advance(by: .milliseconds(500))
        guard case .recording(let first) = model.pillState else {
            return XCTFail("Expected the waveform after the 4 s hold, got \(model.pillState)")
        }
        XCTAssertGreaterThanOrEqual(first, 29)
        await clock.advance(by: .milliseconds(500))
        guard case .recording(let second) = model.pillState else {
            return XCTFail("Expected the waveform to keep ticking, got \(model.pillState)")
        }
        XCTAssertGreaterThanOrEqual(second, first)
    }

    // MARK: Finding 1: Stop stays reachable under notices

    func testFinding1StopStaysOnANoticeUnderAParkedPointerAndEndsTheRecording() async throws {
        let clock = ManualPillClock()
        let model = makeModel(clock: clock)
        defer { tearDown(model, clock) }
        var stopped: [String?] = []
        model.meetings.syntheticStopHandlerForTesting = { [weak model] in
            stopped.append(model?.meetings.currentSession?.sessionID)
        }
        startRecording(model, sessionID: "live")
        let panel = await makePanel(model, edge: .bottom)

        model.beginDictation()
        let notice = PillState.error("Stop meeting capture before dictating")
        XCTAssertEqual(model.pillState, notice)
        await drainMain()
        let spec = try XCTUnwrap(ribbonShown(panel, model))
        XCTAssertEqual(spec.pieces, [.glyph(.failure), .text("Stop meeting capture before dictating"), .button(.stop)])

        // The pointer parks on the notice. Its hold pauses, and Stop is right there.
        let stop = try buttonPoint(.stop, on: spec, panel, edge: .bottom)
        point(panel, at: stop)
        await clock.advance(by: .seconds(10))
        XCTAssertEqual(model.pillState, notice)
        XCTAssertTrue(FlowBarDock.offersStopAccessibilityAction(for: model.ribbonInputs),
                      "VoiceOver keeps its Stop action under the notice")

        click(panel, at: stop)
        XCTAssertEqual(stopped, ["live"])
        XCTAssertEqual(model.meetings.state, .stopping)
    }

    func testFinding1AQuickNoteReceiptKeepsStopForPointerAndVoiceOver() async throws {
        let clock = ManualPillClock()
        let model = makeModel(clock: clock)
        defer { tearDown(model, clock) }
        var stopped: [String?] = []
        model.meetings.syntheticStopHandlerForTesting = { [weak model] in
            stopped.append(model?.meetings.currentSession?.sessionID)
        }
        startRecording(model, sessionID: "live")
        let panel = await makePanel(model, edge: .right)

        // The small pill keeps the clock visible, and VoiceOver still
        // has Stop on it.
        XCTAssertNotNil(ribbonShown(panel, model))
        XCTAssertTrue(FlowBarDock.offersStopAccessibilityAction(for: model.ribbonInputs))

        // Nothing below awaits: the note's save fails later on the dead socket
        // and would replace the receipt with its own error.
        XCTAssertNil(model.commitQuickNote("Budget check"))
        XCTAssertEqual(model.pillState, .notice("Saved"))
        panel.updateForTesting()
        let spec = try XCTUnwrap(ribbonShown(panel, model))
        XCTAssertEqual(spec.pieces, [.glyph(.check), .text("Saved"), .button(.stop)])
        XCTAssertTrue(panel.isClickPointForTesting(screenPoint: try buttonPoint(.stop, on: spec, panel, edge: .right)))
        XCTAssertTrue(FlowBarDock.offersStopAccessibilityAction(for: model.ribbonInputs),
                      "VoiceOver keeps its Stop action under the receipt")

        // The action VoiceOver runs is the ribbon's own Stop.
        model.performRibbonAction(.stop)
        XCTAssertEqual(stopped, ["live"])
        XCTAssertEqual(model.meetings.state, .stopping)
    }

    func testFinding1ARepeatingChunkErrorShowsOnceAndDoesNotExtendItsHold() async throws {
        let clock = ManualPillClock()
        let model = makeModel(clock: clock)
        defer { tearDown(model, clock) }
        startRecording(model, sessionID: "live")

        let chunkError = "Meeting chunk 3 retained; transcription failed. Retry to try again."
        model.meetings.errorMessage = chunkError
        let shown = PillState.meetingError("Meeting audio needs retry")
        XCTAssertEqual(model.pillState, shown)
        XCTAssertEqual(FlowBarDock.ribbon(for: model.ribbonInputs)?.pieces,
                       [.glyph(.failure), .text("Meeting audio needs retry"), .button(.openMeetings), .button(.stop)])

        // The upload loop sets the same error every 250 ms.
        for _ in 0..<15 {
            await clock.advance(by: .milliseconds(250))
            model.meetings.errorMessage = chunkError
        }
        XCTAssertEqual(model.pillState, shown, "3.75 s into its 4 s hold")
        await clock.advance(by: .milliseconds(250))
        guard case .recording = model.pillState else {
            return XCTFail("The repeats extended the hold: \(model.pillState)")
        }

        // Later repeats of the same error leave the waveform alone.
        for _ in 0..<8 {
            await clock.advance(by: .milliseconds(250))
            model.meetings.errorMessage = chunkError
        }
        guard case .recording = model.pillState else {
            return XCTFail("The same error came back: \(model.pillState)")
        }

        // A different error still shows.
        model.meetings.errorMessage = "Meeting chunk 4 pending: connect: Connection refused"
        XCTAssertEqual(model.pillState, shown)
    }

    // MARK: Finding 2: dictation keeps the pill

    func testFinding2DictationKeepsThePillWhileAMeetingStatusArrivesAndTheStatusReturns() {
        let clock = ManualPillClock()
        let model = makeModel(clock: clock)
        defer { tearDown(model, clock) }
        var recorderStops = 0
        model.snapshotTargetForTesting = {
            TargetSnapshot(bundleID: "com.example.editor", element: nil, value: nil, selectedText: nil, selectedRange: nil)
        }
        model.startDictationRecorderForTesting = { URL(fileURLWithPath: "/dev/null") }
        // Too short to transcribe, so each stop settles at once with no engine call.
        model.stopDictationRecorderForTesting = {
            recorderStops += 1
            return (URL(fileURLWithPath: "/dev/null"), 0.1)
        }
        model.hotkey.onStart = { [weak model] in model?.beginDictation() }
        model.hotkey.onStop = { [weak model] in model?.endDictation() }

        // A locked dictation, then Regenerate on an older meeting.
        model.meetings.setSyntheticStateForTesting(
            .idle, session: session("older", status: "ended"), updateSession: true
        )
        model.toggleDictationFromDock()
        XCTAssertTrue(model.hotkey.isLocked)
        XCTAssertEqual(model.pillState, .listening(level: 0))
        model.meetings.regenerateSummary()
        XCTAssertEqual(model.meetings.state, .summarizing)
        XCTAssertEqual(model.pillState, .listening(level: 0), "Writing notes must not replace dictation")
        model.meetings.errorMessage = "Stop dictation before starting meeting capture."
        XCTAssertEqual(model.pillState, .listening(level: 0), "A meeting message must not replace dictation")

        // Escape still reaches the recorder, and the meeting status comes back.
        model.hotkey.stopByEscape()
        XCTAssertEqual(recorderStops, 1)
        XCTAssertEqual(model.pillState, .meetingStatus(.writingNotes))

        // Dictation while the meeting finalizes, then the meeting fails.
        model.beginDictation()
        XCTAssertEqual(model.pillState, .listening(level: 0))
        model.meetings.setSyntheticStateForTesting(.error("meeting.end failed: engine offline"))
        XCTAssertEqual(model.pillState, .listening(level: 0), "A meeting error must not replace dictation")

        // Releasing the key still reaches the recorder, and the error comes back.
        model.endDictation()
        XCTAssertEqual(recorderStops, 2)
        XCTAssertEqual(model.pillState, .meetingError("meeting.end failed: engine offline"))
    }

    // MARK: Finding 3: a press acts only on what it started on

    func testFinding3AClickOnTheClosedRightDockWaveformNeverStopsTheRecording() async throws {
        let clock = ManualPillClock()
        let model = makeModel(clock: clock)
        defer { tearDown(model, clock) }
        var stopped: [String?] = []
        model.meetings.syntheticStopHandlerForTesting = { [weak model] in
            stopped.append(model?.meetings.currentSession?.sessionID)
        }
        startRecording(model, sessionID: "A")
        let panel = await makePanel(model, edge: .right)

        // The pointer enters the closed waveform, and the press comes before
        // the hover delay ends.
        let compact = try XCTUnwrap(ribbonShown(panel, model))
        let press = center(FlowBarDock.ribbonRect(compact, edge: .right, panelSize: panel.panelFrameForTesting.size), panel)
        point(panel, at: press)
        XCTAssertEqual(panel.hoverPhaseForTesting, .opening)
        panel.simulateMouseDownForTesting(screenPoint: press)
        XCTAssertEqual(panel.hoverPhaseForTesting, .closed, "A press freezes hover")
        panel.fireOpenTimerForTesting()
        XCTAssertFalse(panel.isHoverOpenForTesting, "The hover delay must not open the ribbon mid-press")

        // The release acts on the waveform it started on: it reveals Stop.
        panel.simulateMouseUpForTesting(screenPoint: press)
        XCTAssertTrue(stopped.isEmpty, "A click on the closed waveform must never end the recording")
        XCTAssertEqual(model.meetings.state, .recording)
        XCTAssertTrue(panel.isHoverOpenForTesting)

        // A press on Stop for meeting A, released after meeting B took over.
        let open = try XCTUnwrap(ribbonShown(panel, model))
        let stop = try buttonPoint(.stop, on: open, panel, edge: .right)
        point(panel, at: stop)
        panel.simulateMouseDownForTesting(screenPoint: stop)
        startRecording(model, sessionID: "B")
        panel.simulateMouseUpForTesting(screenPoint: stop)
        XCTAssertTrue(stopped.isEmpty, "The release must not stop a meeting the press did not start on")
        XCTAssertEqual(model.meetings.state, .recording)

        // A whole click on meeting B's Stop ends meeting B.
        click(panel, at: stop)
        XCTAssertEqual(stopped, ["B"])
        XCTAssertEqual(model.meetings.state, .stopping)
        await drainMain()
        XCTAssertFalse(panel.isHoverOpenForTesting, "Saving audio folds the hover away")
    }

    // MARK: Finding 4: Open Meetings lands on the affected session

    func testFinding4OpenMeetingsSelectsTheAffectedSessionWithItsRecoveryControls() async throws {
        let clock = ManualPillClock()
        var opened: [AppPage?] = []
        let model = makeModel(clock: clock, opened: { opened.append($0) })
        defer { tearDown(model, clock) }

        // An older meeting is selected in the list.
        let older = session("older", title: "Earlier sync", status: "ended", startedAt: 1_700_000_000)
        model.meetings.setSyntheticStateForTesting(.idle, session: older, updateSession: true, sessions: [older])
        let listSelection: String? = older.id

        // Another meeting starts, then ends with a chunk still retained.
        startRecording(model, sessionID: "affected")
        model.meetings.setSyntheticStateForTesting(.stopping)
        let retained = MeetingChunk(sequence: 4, speaker: .others, path: URL(fileURLWithPath: "/dev/null"),
                                    offset: 40, duration: 10, voiceActivity: true)
        model.meetings.setSyntheticStateForTesting(
            .error("Some meeting chunks are still pending. Retry before ending."), pendingChunks: [retained]
        )
        XCTAssertEqual(model.pillState, .meetingError("Meeting audio needs retry"))
        XCTAssertFalse(model.meetings.canLoadSession, "Pending audio disables the list")

        // Open Meetings on the pill.
        let panel = await makePanel(model, edge: .bottom)
        let spec = try XCTUnwrap(ribbonShown(panel, model))
        click(panel, at: try buttonPoint(.openMeetings, on: spec, panel, edge: .bottom))
        XCTAssertEqual(opened, [.meetings])
        XCTAssertEqual(model.meetingFocusSessionID, "affected")

        // The Meetings screen moves off the older row onto the affected one,
        // and its detail pane shows that session instead of "Opening meeting…".
        XCTAssertEqual(MeetingView.syncedSelectionID(
            selectedSessionID: listSelection, focusSessionID: model.meetingFocusSessionID,
            currentSession: model.meetings.currentSession, canLoadSession: model.meetings.canLoadSession,
            needsRecovery: model.meetings.needsRecovery
        ), "affected")
        XCTAssertEqual(MeetingView.resolvedDetailSession(
            current: model.meetings.currentSession, selectedSessionID: listSelection,
            canLoadSession: model.meetings.canLoadSession, needsRecovery: model.meetings.needsRecovery
        )?.sessionID, "affected")

        // Retry failed shows and is enabled.
        XCTAssertEqual(model.meetings.pendingCount, 1)
        XCTAssertFalse(model.meetings.state.isBusy)

        // Once the retry lands the chunk, Export is enabled, and the screen
        // stays on the session that still needs it.
        model.meetings.setSyntheticStateForTesting(
            .error("Some meeting chunks are still pending. Retry before ending."), pendingChunks: []
        )
        XCTAssertTrue(model.meetings.canExportCurrent)
        XCTAssertNotEqual(model.meetings.currentSession?.status, "ended")
        XCTAssertEqual(MeetingView.syncedSelectionID(
            selectedSessionID: listSelection, focusSessionID: nil,
            currentSession: model.meetings.currentSession, canLoadSession: model.meetings.canLoadSession,
            needsRecovery: model.meetings.needsRecovery
        ), "affected")
    }

    // MARK: Finding 5: hover covers only the controls

    func testFinding5TheOpeningTargetSurvivesTheResizeAndShadowNeverHoldsHoverOrClicks() async throws {
        let clock = ManualPillClock()
        let model = makeModel(clock: clock)
        defer { tearDown(model, clock) }
        startRecording(model, sessionID: "live")

        // Side docks, corners included: a still pointer at either end of the
        // compact pill stays open after the panel resizes.
        for edge in [PillEdge.left, .right] {
            for offset in [0.0, 0.5, 1.0] {
                let panel = await makePanel(model, edge: edge, offset: offset)
                let compact = try XCTUnwrap(ribbonShown(panel, model))
                let capsule = FlowBarDock.ribbonRect(compact, edge: edge, panelSize: panel.panelFrameForTesting.size)
                let ends = [
                    toScreen(CGPoint(x: capsule.midX, y: capsule.maxY - 2), panel),
                    toScreen(CGPoint(x: capsule.midX, y: capsule.minY + 2), panel),
                ]
                for end in ends {
                    let label = "\(edge) at \(offset), pointer at y \(end.y)"
                    point(panel, at: end)
                    XCTAssertEqual(panel.hoverPhaseForTesting, .opening, label)
                    panel.fireOpenTimerForTesting()
                    XCTAssertEqual(panel.hoverPhaseForTesting, .open, label)
                    XCTAssertTrue(panel.panelFrameForTesting.contains(end), label)

                    // On the ribbon, then into the shadow below it: hover closes
                    // and the shadow takes no click.
                    let ribbon = try XCTUnwrap(ribbonShown(panel, model), label)
                    let rect = FlowBarDock.ribbonRect(ribbon, edge: edge, panelSize: panel.panelFrameForTesting.size)
                    point(panel, at: center(rect, panel))
                    XCTAssertEqual(panel.hoverPhaseForTesting, .open, label)
                    let shadow = toScreen(CGPoint(x: rect.midX, y: rect.minY - 4), panel)
                    XCTAssertTrue(panel.panelFrameForTesting.contains(shadow), label)
                    point(panel, at: shadow)
                    XCTAssertEqual(panel.hoverPhaseForTesting, .closing, label)
                    XCTAssertFalse(panel.isClickPointForTesting(screenPoint: shadow), label)
                    panel.fireCloseTimerForTesting()
                    XCTAssertFalse(panel.isHoverOpenForTesting, label)
                }
            }
        }

        // All four docks: the open recording ribbon lets go in its shadow.
        for edge in PillEdge.allCases {
            let panel = await makePanel(model, edge: edge)
            let rest = try XCTUnwrap(ribbonShown(panel, model))
            let closed = FlowBarDock.ribbonRect(rest, edge: edge, panelSize: panel.panelFrameForTesting.size)
            point(panel, at: center(closed, panel))
            panel.fireOpenTimerForTesting()
            let ribbon = try XCTUnwrap(ribbonShown(panel, model), "\(edge)")
            let rect = FlowBarDock.ribbonRect(ribbon, edge: edge, panelSize: panel.panelFrameForTesting.size)
            point(panel, at: center(rect, panel))
            XCTAssertEqual(panel.hoverPhaseForTesting, .open, "\(edge)")
            XCTAssertTrue(panel.isClickPointForTesting(screenPoint: center(rect, panel)), "\(edge)")
            let corner = toScreen(CGPoint(x: 2, y: 2), panel)
            point(panel, at: corner)
            XCTAssertEqual(panel.hoverPhaseForTesting, .closing, "Recording shadow on \(edge)")
            XCTAssertFalse(panel.isClickPointForTesting(screenPoint: corner), "Recording shadow on \(edge)")
            panel.fireCloseTimerForTesting()
        }

        // All four docks: the idle capsule holds on its segments, the hovered
        // label and the gap between them, and lets go in its shadow.
        model.meetings.setSyntheticStateForTesting(.idle)
        XCTAssertEqual(model.pillState, .idle)
        for edge in PillEdge.allCases {
            let panel = await makePanel(model, edge: edge)
            point(panel, at: CGPoint(x: panel.panelFrameForTesting.midX, y: panel.panelFrameForTesting.midY))
            panel.fireOpenTimerForTesting()
            XCTAssertEqual(panel.hoverPhaseForTesting, .open, "\(edge)")

            let dictate = FlowBarDock.segmentRect(.dictate, hovered: nil, newNote: model.newNoteAction,
                                                  edge: edge, panelSize: panel.panelFrameForTesting.size)
            point(panel, at: center(dictate, panel))
            XCTAssertEqual(panel.hoveredControlForTesting, .dictate, "\(edge)")

            let size = panel.panelFrameForTesting.size
            let bridge = FlowBarDock.labelBridgeRect(for: .dictate, newNote: model.newNoteAction, edge: edge, panelSize: size)
            point(panel, at: center(bridge, panel))
            XCTAssertEqual(panel.hoverPhaseForTesting, .open, "The gap to the label on \(edge)")
            XCTAssertEqual(panel.hoveredControlForTesting, .dictate, "\(edge)")
            XCTAssertTrue(panel.isClickPointForTesting(screenPoint: center(bridge, panel)), "\(edge)")

            let label = FlowBarDock.labelRect(.dictate, newNote: model.newNoteAction, edge: edge, panelSize: size)
            point(panel, at: center(label, panel))
            XCTAssertEqual(panel.hoverPhaseForTesting, .open, "The label on \(edge)")

            let corner = toScreen(CGPoint(x: 2, y: 2), panel)
            point(panel, at: corner)
            XCTAssertEqual(panel.hoverPhaseForTesting, .closing, "Idle shadow on \(edge)")
            XCTAssertFalse(panel.isClickPointForTesting(screenPoint: corner), "Idle shadow on \(edge)")
            panel.fireCloseTimerForTesting()
        }
    }

    // MARK: Second review, finding 1: a release lays the panel out again

    func testSecondReviewFinding1AReleaseAfterAHeldPressLaysOutSoStopIsWhole() async throws {
        let clock = ManualPillClock()
        let model = makeModel(clock: clock)
        defer { tearDown(model, clock) }
        var stopped: [String?] = []
        model.meetings.syntheticStopHandlerForTesting = { [weak model] in
            stopped.append(model?.meetings.currentSession?.sessionID)
        }
        startRecording(model, sessionID: "live")
        let panel = await makePanel(model, edge: .left)

        // The mouse goes down on the closed left-dock waveform and stays there.
        let compact = try XCTUnwrap(ribbonShown(panel, model))
        let restSize = panel.panelFrameForTesting.size
        let press = center(FlowBarDock.ribbonRect(compact, edge: .left, panelSize: restSize), panel)
        point(panel, at: press)
        panel.simulateMouseDownForTesting(screenPoint: press)

        // The first chunk error arrives mid-press. The press holds the
        // layout, so the panel keeps the compact pill size for now.
        model.meetings.errorMessage = "Meeting chunk 3 retained; transcription failed. Retry to try again."
        XCTAssertEqual(model.pillState, .meetingError("Meeting audio needs retry"))
        await drainMain()
        XCTAssertEqual(panel.panelFrameForTesting.size, restSize, "A press holds the layout still")

        // The release lays the panel out for the error ribbon, so Stop is whole.
        panel.simulateMouseUpForTesting(screenPoint: press)
        let spec = try XCTUnwrap(ribbonShown(panel, model))
        XCTAssertEqual(spec.pieces, [.glyph(.failure), .text("Meeting audio needs retry"),
                                     .button(.openMeetings), .button(.stop)])
        let size = panel.panelFrameForTesting.size
        XCTAssertEqual(size, FlowBarDock.panelSize(for: .ribbon(spec), edge: .left, newNote: model.newNoteAction),
                       "The release must lay out for the error, not keep the compact pill")
        let ribbon = FlowBarDock.ribbonRect(spec, edge: .left, panelSize: size)
        XCTAssertTrue(CGRect(origin: .zero, size: size).contains(ribbon), "The ribbon, Stop included, fits the panel")
        let stop = try buttonPoint(.stop, on: spec, panel, edge: .left)
        XCTAssertTrue(panel.isClickPointForTesting(screenPoint: stop))

        // Stop still ends the recording.
        click(panel, at: stop)
        XCTAssertEqual(stopped, ["live"])
        XCTAssertEqual(model.meetings.state, .stopping)
    }

    // MARK: Second review, finding 2: Escape cancels the press it interrupts

    func testSecondReviewFinding2EscapeDuringAPressOnStopCancelsTheRelease() async throws {
        let clock = ManualPillClock()
        let model = makeModel(clock: clock)
        defer { tearDown(model, clock) }
        var stopped: [String?] = []
        model.meetings.syntheticStopHandlerForTesting = { [weak model] in
            stopped.append(model?.meetings.currentSession?.sessionID)
        }
        startRecording(model, sessionID: "live")
        let panel = await makePanel(model, edge: .bottom)

        // Hover opens the ribbon, and the mouse goes down on Stop.
        let rest = try XCTUnwrap(ribbonShown(panel, model))
        point(panel, at: center(FlowBarDock.ribbonRect(rest, edge: .bottom, panelSize: panel.panelFrameForTesting.size), panel))
        panel.fireOpenTimerForTesting()
        let open = try XCTUnwrap(ribbonShown(panel, model))
        let stop = try buttonPoint(.stop, on: open, panel, edge: .bottom)
        point(panel, at: stop)
        panel.simulateMouseDownForTesting(screenPoint: stop)

        // Escape, from whichever app is in front, closes the ribbon and
        // cancels the press, so letting go does nothing.
        panel.simulateDockEscapeForTesting()
        XCTAssertFalse(panel.isHoverOpenForTesting)
        panel.simulateMouseUpForTesting(screenPoint: stop)
        XCTAssertTrue(stopped.isEmpty, "A release after Escape must not end the recording")
        XCTAssertEqual(model.meetings.state, .recording)

        // The cancelled press lays the panel out for the closed waveform.
        let closed = try XCTUnwrap(ribbonShown(panel, model))
        XCTAssertEqual(closed.pieces, rest.pieces)
        XCTAssertEqual(panel.panelFrameForTesting.size,
                       FlowBarDock.panelSize(for: .ribbon(closed), edge: .bottom, newNote: model.newNoteAction))

        // A fresh click on Stop still ends the recording.
        point(panel, at: center(FlowBarDock.ribbonRect(closed, edge: .bottom, panelSize: panel.panelFrameForTesting.size), panel))
        panel.fireOpenTimerForTesting()
        let reopened = try XCTUnwrap(ribbonShown(panel, model))
        click(panel, at: try buttonPoint(.stop, on: reopened, panel, edge: .bottom))
        XCTAssertEqual(stopped, ["live"])
    }

    // MARK: Second review, finding 3: a late load never replaces the focused session

    func testSecondReviewFinding3AcceptingFocusDropsALateLoadOfAnOlderMeeting() async throws {
        let engine = try HeldMeetingEngine(sessionJSON: """
            {"session_id":"older","title":"Earlier sync","started_at":1700000000,"status":"ended",\
            "chunk_count":0,"chunks":[]}
            """)
        defer { engine.release(); engine.close() }
        let clock = ManualPillClock()
        var opened: [AppPage?] = []
        let model = makeModel(clock: clock, socketPath: engine.path, opened: { opened.append($0) })
        defer { tearDown(model, clock) }

        // A meeting ended with a chunk retained, and a retry has just landed it.
        let older = session("older", title: "Earlier sync", status: "ended", startedAt: 1_700_000_000)
        startRecording(model, sessionID: "affected")
        model.meetings.setSyntheticStateForTesting(.stopping, sessions: [older, session("affected")])
        let pendingError = MeetingModel.State.error("Some meeting chunks are still pending. Retry before ending.")
        let retained = MeetingChunk(sequence: 4, speaker: .others, path: URL(fileURLWithPath: "/dev/null"),
                                    offset: 40, duration: 10, voiceActivity: true)
        model.meetings.setSyntheticStateForTesting(pendingError, pendingChunks: [retained])
        model.meetings.setSyntheticStateForTesting(pendingError, pendingChunks: [])
        XCTAssertTrue(model.meetings.canLoadSession, "With nothing pending the list takes clicks again")

        // The user picks the older meeting. Its load is still out.
        var listSelection: String? = older.id
        let loading = Task { await model.meetings.load(older) }
        var waits = 0
        while engine.requestedSessionIDs.isEmpty, waits < 500 {
            try await Task.sleep(nanoseconds: 10_000_000)
            waits += 1
        }
        XCTAssertEqual(engine.requestedSessionIDs, ["older"])

        // Open Meetings on the pill, and the Meetings screen takes the focus.
        let panel = await makePanel(model, edge: .bottom)
        let spec = try XCTUnwrap(ribbonShown(panel, model))
        click(panel, at: try buttonPoint(.openMeetings, on: spec, panel, edge: .bottom))
        XCTAssertEqual(opened, [.meetings])
        let focus = MeetingView.acceptFocus(model: model)
        XCTAssertEqual(focus, "affected")
        XCTAssertNil(model.meetingFocusSessionID, "Focus is taken once")
        listSelection = MeetingView.syncedSelectionID(
            selectedSessionID: listSelection, focusSessionID: focus,
            currentSession: model.meetings.currentSession, canLoadSession: model.meetings.canLoadSession,
            needsRecovery: model.meetings.needsRecovery
        )
        XCTAssertEqual(listSelection, "affected")

        // The older load comes back late. It must not replace the focused session.
        engine.release()
        await loading.value
        XCTAssertEqual(model.meetings.currentSession?.sessionID, "affected",
                       "A load started before Open Meetings must not replace the session it focused")
        XCTAssertEqual(MeetingView.resolvedDetailSession(
            current: model.meetings.currentSession, selectedSessionID: listSelection,
            canLoadSession: model.meetings.canLoadSession, needsRecovery: model.meetings.needsRecovery
        )?.sessionID, "affected", "The detail pane shows the affected session, not Opening meeting")
        XCTAssertTrue(model.meetings.canExportCurrent, "Export stays in reach")
    }
}
