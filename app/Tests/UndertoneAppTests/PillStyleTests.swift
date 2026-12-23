import CoreGraphics
import XCTest
@testable import UndertoneApp

final class PillStyleTests: XCTestCase {
    private let screen = CGRect(x: 0, y: 0, width: 1440, height: 860)

    // MARK: Pose

    private func run(_ pose: inout PillPose, _ moment: PillMoment, from previous: PillMoment, seconds: Double,
                     level: Double = 0.6) {
        var before = previous
        for _ in 0..<Int((seconds * 60).rounded()) {
            pose.step(1.0 / 60, moment: moment, previous: before, locked: false, level: level)
            before = moment
        }
    }

    func testThePillOpensAndClosesInItsOwnTime() {
        var pose = PillPose.settled(.rest)
        run(&pose, .talk, from: .rest, seconds: 0.25)
        XCTAssertGreaterThan(pose.open, 0.4)
        XCTAssertLessThan(pose.open, 0.7)
        run(&pose, .talk, from: .talk, seconds: 0.3)
        XCTAssertEqual(pose.open, 1)
        run(&pose, .rest, from: .talk, seconds: 0.7)
        XCTAssertEqual(pose.open, 0)
    }

    func testLettingGoHalfwayTurnsAroundWithoutAJump() {
        var pose = PillPose.settled(.rest)
        run(&pose, .talk, from: .rest, seconds: 0.2)
        let halfway = pose.open
        pose.step(1.0 / 60, moment: .rest, previous: .talk, locked: false, level: 0)
        XCTAssertLessThan(pose.open, halfway)
        XCTAssertEqual(pose.open, halfway, accuracy: 0.05)
    }

    func testTheLevelOnlyMovesWhileTalking() {
        var pose = PillPose.settled(.rest)
        run(&pose, .talk, from: .rest, seconds: 0.5)
        XCTAssertEqual(pose.level, 0.6, accuracy: 0.02)
        run(&pose, .clean, from: .talk, seconds: 1)
        XCTAssertEqual(pose.level, 0, accuracy: 0.01)
        XCTAssertEqual(pose.clean, 1, accuracy: 0.01)
    }

    func testAProblemKeepsItsColorWhileItFades() {
        var pose = PillPose.settled(.clean)
        run(&pose, .problem, from: .clean, seconds: 0.4)
        XCTAssertEqual(pose.ending, .problem)
        XCTAssertEqual(pose.doneAge, 0.4, accuracy: 0.05)
        run(&pose, .rest, from: .problem, seconds: 0.1)
        XCTAssertEqual(pose.ending, .problem, "It must not flash green on the way out")
    }

    func testEveryNumberStaysFiniteForEveryStyleAndMoment() {
        for moment in [PillMoment.hidden, .rest, .hover, .talk, .clean, .done, .problem, .failed] {
            let pose = PillPose.settled(moment, locked: true)
            XCTAssertEqual(pose.history.count, PillPose.historyCount)
            for value in [pose.open, pose.hover, pose.clean, pose.done, pose.level, pose.visible] + pose.history {
                XCTAssertTrue(value.isFinite && value >= 0 && value <= 1)
            }
        }
    }

    // MARK: States

    func testEachDictationStateHasItsMoment() {
        XCTAssertEqual(PillMoment(state: .idle, hoverOpen: false), .rest)
        XCTAssertEqual(PillMoment(state: .idle, hoverOpen: true), .hover)
        XCTAssertEqual(PillMoment(state: .listening(level: 0.2), hoverOpen: false), .talk)
        XCTAssertEqual(PillMoment(state: .working, hoverOpen: false), .clean)
        XCTAssertEqual(PillMoment(state: .inserted(totalMS: 400), hoverOpen: false), .done)
        XCTAssertEqual(PillMoment(state: .guarded(totalMS: 400), hoverOpen: false), .problem)
        XCTAssertEqual(PillMoment(state: .error("No"), hoverOpen: false), .failed)
        XCTAssertEqual(PillMoment(state: .recording(elapsed: 4), hoverOpen: false), .hidden)
        XCTAssertEqual(PillMoment(state: .notice("Saved"), hoverOpen: false), .hidden)
    }

    func testWordsClearTheDrawingAndClassicNeverMoves() {
        let done = FlowBarDock.RibbonInputs(pillState: .inserted(totalMS: 400))
        for style in PillStyle.allCases where style != .classic {
            for size in PillSize.allCases {
                XCTAssertGreaterThanOrEqual(style.lift(for: done, size: size) + RibbonMetrics.inset,
                                            style.doneDepth * size.scale, "\(style) \(size)")
            }
        }
        for state in [PillState.idle, .listening(level: 0.4), .working, .inserted(totalMS: 1), .error("No")] {
            let inputs = FlowBarDock.RibbonInputs(pillState: state, commandMode: true, workingNote: "Release fn")
            XCTAssertEqual(PillStyle.classic.lift(for: inputs, size: .large), 0)
            XCTAssertFalse(PillStyle.classic.replacesRibbon(for: inputs))
        }
    }

    func testANoteWhileWorkingIsStillShown() {
        var inputs = FlowBarDock.RibbonInputs(pillState: .working)
        XCTAssertTrue(PillStyle.glow.replacesRibbon(for: inputs))
        inputs.workingNote = "Release fn to insert"
        XCTAssertFalse(PillStyle.glow.replacesRibbon(for: inputs))
        XCTAssertGreaterThan(PillStyle.glow.lift(for: inputs, size: .medium), 0)
    }

    // MARK: Window

    @MainActor
    func testTheLightLeavesMostOfASideEdgeAlone() {
        let nub = PillPlacement.frame(size: FlowBarDock.panelSize(for: .nub, edge: .right), edge: .right,
                                      offset: 0.5, inset: 0, in: screen)
        let place = PillArtController.layout(nub: nub, edge: .right, scale: 1, in: screen)
        XCTAssertGreaterThan(place.frame.height, PillArt.maxReach, "Room to fade out inside the window")
        XCTAssertLessThan(PillArt.maxReach, screen.height / 2)
    }

    @MainActor
    func testTheDrawingHugsItsEdgeAndCentersOnThePill() {
        for edge in PillEdge.allCases {
            for offset in [0.0, 0.5, 1.0] {
                let nub = PillPlacement.frame(size: FlowBarDock.panelSize(for: .nub, edge: edge), edge: edge,
                                              offset: offset, inset: 0, in: screen)
                let place = PillArtController.layout(nub: nub, edge: edge, scale: 1, in: screen)
                XCTAssertTrue(screen.contains(place.frame), "\(edge) \(offset)")
                switch edge {
                case .bottom: XCTAssertEqual(place.frame.minY, screen.minY)
                case .top: XCTAssertEqual(place.frame.maxY, screen.maxY)
                case .left: XCTAssertEqual(place.frame.minX, screen.minX)
                case .right: XCTAssertEqual(place.frame.maxX, screen.maxX)
                }
                if edge.isHorizontal {
                    XCTAssertEqual(place.frame.minX + place.anchor, nub.midX, accuracy: 0.01)
                } else {
                    XCTAssertEqual(place.frame.maxY - place.anchor, nub.midY, accuracy: 0.01)
                }
            }
        }
    }

    @MainActor
    private func drainMain() async {
        for _ in 0..<3 {
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
    }

    @MainActor
    func testTheDrawingFollowsDictationAndNeverTakesAClick() async {
        let model = AppModel(previewMode: true)
        model.pillState = .idle
        let panel = PillPanelController(model: model, screenFrameForTesting: screen)
        await drainMain()
        XCTAssertEqual(model.pillStyle, .glow)
        XCTAssertEqual(panel.artForTesting.sceneForTesting.moment, .rest)
        XCTAssertTrue(panel.artForTesting.ignoresClicksForTesting)

        model.pillState = .listening(level: 0.4)
        await drainMain()
        XCTAssertEqual(panel.artForTesting.sceneForTesting.moment, .talk)

        model.pillState = .working
        await drainMain()
        XCTAssertEqual(panel.artForTesting.sceneForTesting.moment, .clean)

        model.pillState = .inserted(totalMS: 400)
        await drainMain()
        XCTAssertEqual(panel.artForTesting.sceneForTesting.moment, .done)
        XCTAssertEqual(panel.panelFrameForTesting.minY,
                       model.pillStyle.lift(for: model.ribbonInputs, size: .medium), accuracy: 0.01)

        model.pillState = .recording(elapsed: 3)
        await drainMain()
        XCTAssertEqual(panel.artForTesting.sceneForTesting.moment, .hidden)
    }

    @MainActor
    func testAClickWhereYouTalkStillStopsDictation() async {
        for edge in PillEdge.allCases {
            let model = AppModel(previewMode: true)
            model.pillEdge = edge
            model.pillState = .listening(level: 0.4)
            let panel = PillPanelController(model: model, screenFrameForTesting: screen)
            await drainMain()
            let frame = panel.panelFrameForTesting
            XCTAssertTrue(panel.isClickPointForTesting(screenPoint: CGPoint(x: frame.midX, y: frame.midY)), "\(edge)")
            let onTheLight: CGPoint
            switch edge {
            case .bottom: onTheLight = CGPoint(x: frame.midX, y: screen.minY + 2)
            case .top: onTheLight = CGPoint(x: frame.midX, y: screen.maxY - 2)
            case .left: onTheLight = CGPoint(x: screen.minX + 2, y: frame.midY)
            case .right: onTheLight = CGPoint(x: screen.maxX - 2, y: frame.midY)
            }
            XCTAssertTrue(panel.isClickPointForTesting(screenPoint: onTheLight), "\(edge)")
            model.pillStyle = .classic
            XCTAssertFalse(panel.isClickPointForTesting(screenPoint: onTheLight), "Classic \(edge)")
        }
    }

    @MainActor
    func testCommandModeShowsOnlyItsChipOnEveryEdge() async {
        let model = AppModel(previewMode: true)
        model.commandMode = true
        model.pillState = .listening(level: 0.4)
        for edge in PillEdge.allCases {
            model.pillEdge = edge
            XCTAssertEqual(FlowBarState.viewState(model: model, hovered: nil, open: false),
                           .ribbon(RibbonSpec([.commandChip])))
        }
        model.pillStyle = .classic
        guard case .column = FlowBarState.viewState(model: model, hovered: nil, open: false) else {
            return XCTFail("Classic keeps its column on a side edge")
        }
    }

    @MainActor
    func testARestingPillStopsRedrawing() async throws {
        let model = AppModel(previewMode: true)
        model.pillState = .idle
        let panel = PillPanelController(model: model, screenFrameForTesting: screen)
        await drainMain()
        XCTAssertEqual(panel.artForTesting.sceneForTesting.pace, .full)
        try await Task.sleep(for: .seconds(PillArtController.settleTime + 0.3))
        XCTAssertEqual(panel.artForTesting.sceneForTesting.pace, .still)
        model.pillState = .listening(level: 0.4)
        await drainMain()
        XCTAssertEqual(panel.artForTesting.sceneForTesting.pace, .full)
    }

    @MainActor
    func testOnlyOneTickShowsWhenTheStyleDrawsItsOwn() {
        let model = AppModel(previewMode: true)
        model.pillState = .inserted(totalMS: 400)
        for style in PillStyle.allCases {
            model.pillStyle = style
            guard case .ribbon(let spec) = FlowBarState.viewState(model: model, hovered: nil, open: false) else {
                return XCTFail("No words for \(style)")
            }
            XCTAssertEqual(spec.pieces.contains(.glyph(.check)), !style.drawsMark(for: .done), "\(style)")
            XCTAssertFalse(spec.pieces.contains { if case .button = $0 { true } else { false } }, "\(style)")
        }
    }

    @MainActor
    func testADragPutsTheDrawingAwayAndEscapeBringsItBack() async throws {
        let model = AppModel(previewMode: true)
        model.pillState = .idle
        let panel = PillPanelController(model: model, screenFrameForTesting: screen)
        await drainMain()
        let start = CGPoint(x: panel.panelFrameForTesting.midX, y: panel.panelFrameForTesting.midY)
        panel.simulateMouseDownForTesting(screenPoint: start)
        panel.simulateDragForTesting(screenPoint: CGPoint(x: start.x, y: start.y + 60))
        XCTAssertEqual(panel.artForTesting.sceneForTesting.moment, .hidden)
        panel.simulateDockEscapeForTesting()
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(panel.artForTesting.sceneForTesting.moment, .rest)
    }

    @MainActor
    func testClassicLeavesTheEdgeAlone() async {
        let model = AppModel(previewMode: true)
        model.pillStyle = .classic
        let panel = PillPanelController(model: model, screenFrameForTesting: screen)
        model.pillState = .listening(level: 0.4)
        await drainMain()
        XCTAssertEqual(panel.artForTesting.sceneForTesting.moment, .hidden)
    }

    @MainActor
    func testSavedLookLoadsAndUnknownValuesAreIgnored() {
        let model = AppModel(previewMode: true)
        model.applyPillLook(["pill_style": .string("trace"), "pill_size": .string("large"), "pill_color": .string("blue")])
        XCTAssertEqual(model.pillStyle, .trace)
        XCTAssertEqual(model.pillSize, .large)
        XCTAssertEqual(model.pillTint, .blue)
        model.applyPillLook(["pill_style": .string("sparkles"), "pill_size": .bool(true)])
        XCTAssertEqual(model.pillStyle, .trace)
        XCTAssertEqual(model.pillSize, .large)
    }
}
