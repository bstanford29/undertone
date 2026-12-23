import AppKit
import SwiftUI

/// A short history of level readings, never audio. The recorder publishes
/// each input independently, at most every 50 ms.
struct MeetingLevels {
    private(set) var samples: [Double] = []
    private(set) var lastSample: TimeInterval?
    private(set) var tick = 0
    static let count = 30

    mutating func append(_ level: Double, at time: TimeInterval) {
        if !isCurrent(at: time) {
            samples.removeAll(keepingCapacity: true)
            tick = 0
        }
        tick = (tick + 1) % 20
        if samples.count == Self.count { samples.removeFirst() }
        // Make quiet speech visible without changing the audio or VAD.
        let rms = level.isFinite ? min(1, max(0.001, level)) : 0.001
        samples.append(max(0, min(1, (20 * log10(rms) + 60) / 48)))
        lastSample = time
    }

    func isCurrent(at time: TimeInterval) -> Bool {
        guard let lastSample else { return false }
        return time - lastSample < 1
    }
}

struct MeetingPillLayout: Equatable, Sendable {
    let time: String
    let expanded: Bool

    var size: CGSize {
        if expanded { return CGSize(width: 444, height: 86) }
        return CGSize(width: 124 + CGFloat(max(0, time.count - 5)) * 8, height: 36)
    }

    var levels: CGRect {
        expanded ? CGRect(x: 150, y: 16, width: 185, height: 54)
                 : CGRect(x: 27, y: 8, width: 47, height: 20)
    }
    var clock: CGRect {
        expanded ? CGRect(x: 21, y: 18, width: 105, height: 50)
                 : CGRect(x: 81, y: 8, width: size.width - 91, height: 20)
    }
    static let stop = CGRect(x: 351, y: 25.5, width: 76, height: 35)
}

/// The same two sources remain in view as the pill expands. The recording
/// pulse is independent of speech. Only incoming levels move the bars.
struct MeetingPill: View {
    let layout: MeetingPillLayout
    @ObservedObject var meetings: MeetingModel
    /// True while the pill is tucked away, when nobody sees the meters move.
    var asleep = false
    @Environment(\.accessibilityReduceMotion) private var reduced
    private let mic = Color(red: 0.27, green: 0.85, blue: 1)
    private let system = Color(red: 0.76, green: 0.65, blue: 1)
    private let red = Color(red: 1, green: 0.32, blue: 0.28)

    var body: some View {
        let expanded = layout.expanded
        let shape = RoundedRectangle(cornerRadius: expanded ? 23 : 15, style: .continuous)
        ZStack {
            shape.fill(LinearGradient(colors: [Color(white: 0.09), Color(white: 0.045)],
                                      startPoint: .topLeading, endPoint: .bottomTrailing))
                .overlay(shape.strokeBorder(.white.opacity(0.15)))
            TimelineView(.periodic(from: .now, by: asleep ? 1 : reduced ? 0.25 : 1.0 / 30)) { context in
                let now = ProcessInfo.processInfo.systemUptime
                let phase = reduced ? 0 : context.date.timeIntervalSinceReferenceDate
                    .truncatingRemainder(dividingBy: 1.85) / 1.85
                ZStack {
                    Circle().fill(meetings.isPaused ? Color.gray : red).frame(width: expanded ? 9 : 7, height: expanded ? 9 : 7)
                        .shadow(color: red.opacity(meetings.isPaused ? 0 : 0.6), radius: 4)
                        .overlay {
                            if !reduced && !meetings.isPaused {
                                Circle().stroke(red.opacity(0.8 * (1 - phase)), lineWidth: 1)
                                    .scaleEffect(1 + 1.7 * phase)
                            }
                        }
                        .position(x: expanded ? 25.5 : 14, y: expanded ? 29 : 18)
                    if expanded {
                        VStack(spacing: 4) {
                            lane("Me", meetings.micHistory, color: mic, now: now)
                            lane("Others", meetings.systemHistory, color: system, now: now)
                        }.inPill(layout.levels)
                    } else {
                        HStack(spacing: 3) {
                            bars(meetings.micHistory, color: mic, now: now)
                            bars(meetings.systemHistory, color: system, now: now)
                        }.inPill(layout.levels)
                    }
                }
            }
            if expanded {
                Text(meetings.isPaused ? "Paused" : "Recording").font(.system(size: 12, weight: .semibold))
                    .frame(width: 86, alignment: .leading).position(x: 81, y: 29)
                Rectangle().fill(.white.opacity(0.13)).frame(width: 1, height: 54).position(x: 134, y: 43)
                HStack(spacing: 7) {
                    RoundedRectangle(cornerRadius: 2).fill(red).frame(width: 10, height: 10)
                    Text("Stop").font(.system(size: 13, weight: .semibold))
                }
                .frame(width: MeetingPillLayout.stop.width, height: MeetingPillLayout.stop.height)
                .background(Color(white: 0.2), in: Capsule())
                .position(x: MeetingPillLayout.stop.midX, y: MeetingPillLayout.stop.midY)
            }
            Text(layout.time).font(.system(size: expanded ? 22 : 12, weight: .bold))
                .monospacedDigit().lineLimit(1).minimumScaleFactor(0.75)
                .frame(width: layout.clock.width, alignment: expanded ? .leading : .center)
                .position(x: layout.clock.midX, y: expanded ? 54 : 18)
        }
        .foregroundStyle(.white)
        .frame(width: layout.size.width, height: layout.size.height)
        .clipped(antialiased: true)
        .shadow(color: .black.opacity(0.32), radius: 6, y: 4)
    }

    private func lane(_ label: String, _ levels: MeetingLevels, color: Color, now: TimeInterval) -> some View {
        HStack(spacing: 6) {
            Text(label).font(.system(size: 12, weight: .semibold))
                .foregroundStyle(color).frame(width: 43, alignment: .leading)
            bars(levels, color: color, now: now)
        }
    }

    private func bars(_ levels: MeetingLevels, color: Color, now: TimeInterval) -> some View {
        let count = layout.expanded ? MeetingLevels.count : 6
        let stopped = !meetings.previewMode && !levels.isCurrent(at: now)
        let still = reduced
        let fixed = meetings.previewMode || !layout.expanded
        let age = max(0, now - (levels.lastSample ?? now))
        return Canvas { context, size in
            if still {
                let track = CGRect(x: 0, y: size.height / 2 - 2, width: size.width, height: 4)
                context.fill(Path(roundedRect: track, cornerRadius: 2), with: .color(color.opacity(0.22)))
                if !stopped, let sample = levels.samples.last, sample > 0 {
                    var fill = track
                    fill.size.width *= sample
                    context.fill(Path(roundedRect: fill, cornerRadius: 2), with: .color(color))
                }
                return
            }
            let pitch = size.width / CGFloat(count)
            let shift = fixed || stopped ? 0 : min(age / 0.05, 1) * pitch
            for i in 0..<count {
                let index = levels.samples.count - 1 - i
                let sample = index >= 0 && !stopped ? levels.samples[index] : 0
                let height = 2.5 + (size.height - 3) * sample
                let x = size.width - pitch * (CGFloat(i) + 0.5) - shift
                let rect = CGRect(x: x - 1.3, y: (size.height - height) / 2, width: 2.6, height: height)
                let tick = (levels.tick + 40 - i) % 20
                let quiet = tick == 0 ? 0.95 : 0.4
                let alpha = stopped || index < 0 ? 0.26 : (sample > 0 ? 0.95 : quiet)
                context.fill(Path(roundedRect: rect, cornerRadius: 1.3),
                             with: .color((stopped ? Color.gray : color).opacity(alpha)))
            }
        }
    }
}

private extension View {
    func inPill(_ rect: CGRect) -> some View {
        frame(width: rect.width, height: rect.height).position(x: rect.midX, y: rect.midY)
    }
}
