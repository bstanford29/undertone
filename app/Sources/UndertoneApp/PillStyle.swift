import CoreGraphics
import Foundation

/// How the pill looks at rest and while you talk. The raw values are what the
/// engine config stores, so they must match `VALID_PILL_STYLES`.
enum PillStyle: String, CaseIterable, Identifiable, Sendable {
    case glow
    case drop
    case shutter
    case lit
    case ripple
    case tab
    case dot
    case trace
    case bars
    /// The original nub and capsule, drawn by `FlowBarDockView`.
    case classic

    var id: String { rawValue }

    var title: String {
        switch self {
        case .glow: return "Glow"
        case .drop: return "Drop"
        case .shutter: return "Shutter"
        case .lit: return "Lit pill"
        case .ripple: return "Ripple"
        case .tab: return "Tab"
        case .dot: return "Dot"
        case .trace: return "Trace"
        case .bars: return "Bars"
        case .classic: return "Classic"
        }
    }

    /// How far in from the edge the drawing reaches while you talk.
    var talkDepth: CGFloat {
        switch self {
        case .glow, .drop, .shutter: return 30
        case .lit: return 46
        case .ripple: return 38
        case .tab: return 32
        case .dot: return 52
        case .trace: return 42
        case .bars: return 48
        case .classic: return 0
        }
    }

    /// How far in it reaches once the text is typed, or could not be.
    var doneDepth: CGFloat {
        switch self {
        case .glow, .drop, .shutter: return 16
        case .lit: return 46
        case .ripple, .trace: return 26
        case .tab: return 8
        case .dot: return 34
        case .bars: return 36
        case .classic: return 0
        }
    }
}

enum PillSize: String, CaseIterable, Identifiable, Sendable {
    case small
    case medium
    case large

    var id: String { rawValue }
    var title: String { rawValue.capitalized }

    var scale: CGFloat {
        switch self {
        case .small: return 0.8
        case .medium: return 1
        case .large: return 1.3
        }
    }
}

enum PillTint: String, CaseIterable, Identifiable, Sendable {
    case cyan
    case plain
    case blue

    var id: String { rawValue }

    var title: String {
        switch self {
        case .cyan: return "Cyan"
        case .plain: return "Plain"
        case .blue: return "Mac blue"
        }
    }
}

/// What the drawing is doing. `hidden` covers the states the main panel draws
/// by itself: meetings, notices, and a pill that is switched off at rest.
enum PillMoment: Equatable, Sendable {
    case hidden
    case rest
    case hover
    case talk
    case clean
    case done
    /// The text went in, but kept raw.
    case problem
    /// The text could not be typed.
    case failed

    var isOpen: Bool {
        switch self {
        case .talk, .clean, .done, .problem, .failed: return true
        case .hidden, .rest, .hover: return false
        }
    }

    var isEnding: Bool { self == .done || self == .problem || self == .failed }

    init(state: PillState, hoverOpen: Bool) {
        switch state {
        case .idle: self = hoverOpen ? .hover : .rest
        case .listening: self = .talk
        case .working: self = .clean
        case .inserted: self = .done
        case .guarded: self = .problem
        case .error: self = .failed
        default: self = .hidden
        }
    }
}

extension PillStyle {
    /// True when the style draws its own tick or exclamation mark for this
    /// ending, so the words leave theirs out. Bars only has a tick.
    func drawsMark(for moment: PillMoment) -> Bool {
        switch self {
        case .lit, .dot: return moment.isEnding
        case .bars: return moment == .done
        default: return false
        }
    }

    /// How far the words move in from the edge so they clear the drawing.
    /// The ribbon already sits `RibbonMetrics.inset` in from the panel edge.
    func lift(for inputs: FlowBarDock.RibbonInputs, size: PillSize) -> CGFloat {
        guard self != .classic else { return 0 }
        let depth: CGFloat
        switch inputs.pillState {
        case .listening:
            guard inputs.commandMode else { return 0 }
            depth = talkDepth
        case .working:
            guard inputs.workingNote != nil else { return 0 }
            depth = talkDepth
        case .inserted, .guarded, .error:
            depth = doneDepth
        default:
            return 0
        }
        return max(0, depth * size.scale + 4 - RibbonMetrics.inset)
    }

    /// True when the drawing alone shows this state and the ribbon only keeps
    /// its click target and its VoiceOver label.
    func replacesRibbon(for inputs: FlowBarDock.RibbonInputs) -> Bool {
        guard self != .classic else { return false }
        switch inputs.pillState {
        case .listening: return true
        case .working: return inputs.workingNote == nil
        default: return false
        }
    }
}

/// Everything the drawing needs that is not the microphone level.
struct PillArtScene: Equatable {
    /// A resting pill is one still picture; its window does the breathing.
    enum Pace: Equatable {
        case full
        case still
    }

    var style: PillStyle = .glow
    var size: PillSize = .medium
    var tint: PillTint = .cyan
    var edge: PillEdge = .bottom
    var moment: PillMoment = .rest
    var locked = false
    /// False while the models load, which draws the resting pill in gray.
    var warm = true
    /// The pill's middle along the edge, from the left or the top.
    var anchor: CGFloat = 0
    var pace: Pace = .full
}

/// One frame of the animation. Every part of the geometry is a function of
/// these numbers, so a pill can turn around halfway without a jump.
struct PillPose: Equatable {
    /// 0 at rest, 1 fully open. Moves at a steady pace; the drawing eases it.
    var open: Double = 0
    /// 1 while the hover capsule covers the resting pill.
    var hover: Double = 0
    var clean: Double = 0
    /// 1 once the text is typed, or could not be.
    var done: Double = 0
    /// Which ending is showing: `done`, `problem`, or `failed`. It stays put
    /// while the color fades.
    var ending: PillMoment = .done
    /// Seconds since `done` began.
    var doneAge: Double = 9
    var level: Double = 0
    var locked: Double = 0
    var visible: Double = 1
    var time: Double = 12.35
    /// Recent levels, oldest first, for Trace.
    var history: [Double] = Array(repeating: 0, count: PillPose.historyCount)
    /// How far the trace has slid toward its next sample.
    var slide: Double = 0

    static let historyCount = 38
    static let openTime = 0.46
    static let closeTime = 0.56
    static let sampleTime = 0.075

    /// Moves the pose `dt` seconds toward `moment`.
    mutating func step(_ dt: Double, moment: PillMoment, previous: PillMoment, locked isLocked: Bool, level target: Double) {
        func ease(_ value: Double, _ to: Double, _ rate: Double) -> Double {
            value + (to - value) * (1 - exp(-dt * rate))
        }
        time += dt
        open = Self.unit(open + (moment.isOpen ? dt / Self.openTime : -dt / Self.closeTime))
        hover = Self.unit(hover + (moment == .hover ? dt / 0.16 : -dt / 0.2))
        visible = Self.unit(visible + (moment == .hidden ? -dt / 0.25 : dt / 0.15))
        clean = ease(clean, moment == .clean ? 1 : 0, 12)
        let finished = moment.isEnding
        if finished { ending = moment }
        done = ease(done, finished ? 1 : 0, 14)
        doneAge = finished && previous != moment ? 0 : doneAge + dt
        locked = ease(locked, isLocked && moment == .talk ? 1 : 0, 14)
        let heard = moment == .talk ? target : 0
        level = ease(level, heard, heard > level ? 26 : 9)

        guard moment == .talk else { return }
        slide += dt / Self.sampleTime
        while slide >= 1 {
            slide -= 1
            history.removeFirst()
            history.append(level)
        }
    }

    /// The finished look of a moment with nothing moving, for Reduce Motion
    /// and for the pictures in Settings.
    static func settled(_ moment: PillMoment, locked: Bool = false, level: Double = 0.6) -> PillPose {
        var pose = PillPose()
        pose.open = moment.isOpen ? 1 : 0
        pose.hover = moment == .hover ? 1 : 0
        pose.visible = moment == .hidden ? 0 : 1
        pose.clean = moment == .clean ? 1 : 0
        pose.done = moment.isEnding ? 1 : 0
        if moment.isEnding { pose.ending = moment }
        pose.doneAge = 0.6
        pose.locked = locked && moment == .talk ? 1 : 0
        pose.level = moment == .talk ? level : 0
        pose.history = (0..<historyCount).map { index in
            let shape = 0.5 + 0.3 * sin(Double(index) * 0.9) + 0.2 * sin(Double(index) * 2.3)
            return max(0.04, shape * (moment == .clean ? 0.6 : level))
        }
        return pose
    }

    static func unit(_ value: Double) -> Double { min(1, max(0, value)) }
}

/// Carries the pose from one frame to the next.
@MainActor
final class PillMotion {
    private(set) var pose = PillPose.settled(.hidden)
    private var last: Date?
    private var moment: PillMoment = .hidden

    func advance(to date: Date, scene: PillArtScene, level: Double, reduceMotion: Bool) -> PillPose {
        defer { last = date; moment = scene.moment }
        if reduceMotion {
            pose = .settled(scene.moment, locked: scene.locked, level: level)
            return pose
        }
        // The clock stops while nothing moves, so a long gap is one short step.
        let elapsed = last.map { date.timeIntervalSince($0) } ?? 0
        pose.step(min(0.1, max(0, elapsed)), moment: scene.moment, previous: moment,
                  locked: scene.locked, level: level)
        return pose
    }
}
