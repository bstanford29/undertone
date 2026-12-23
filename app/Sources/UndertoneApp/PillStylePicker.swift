import SwiftUI

/// The wall behind the small pictures of each style, standing in for a
/// desktop picture.
private func pillWall(dark: Bool) -> Color {
    Color(nsColor: Theme.rgb(dark ? 0x1B2229 : 0xDCE5E8))
}

/// Every style as a small picture of it hearing you. The chosen one plays
/// through a whole dictation.
struct PillStylePicker: View {
    let selection: PillStyle
    let tint: PillTint
    let select: (PillStyle) -> Void

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 12), count: 5)

    var body: some View {
        LazyVGrid(columns: columns, spacing: 12) {
            ForEach(PillStyle.allCases) { style in
                let selected = style == selection
                Button { select(style) } label: {
                    VStack(alignment: .leading, spacing: 6) {
                        PillStyleTile(style: style, tint: tint, plays: selected)
                            .frame(height: 78)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(selected ? Theme.accent : Color.primary.opacity(0.10),
                                                  lineWidth: selected ? 2 : 1)
                            )
                        Text(style.title)
                            .font(.system(size: 13, weight: selected ? .semibold : .regular))
                            .foregroundStyle(selected ? Theme.ink : Theme.secondary)
                            .padding(.leading, 2)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(style.title)
                .accessibilityAddTraits(selected ? [.isSelected] : [])
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Pill style")
    }
}

private struct PillStyleTile: View {
    let style: PillStyle
    let tint: PillTint
    let plays: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var motion = PillMotion()
    @State private var start = Date()

    /// Rest, talk, clean up, done, and back.
    nonisolated static func demo(at seconds: Double) -> (moment: PillMoment, level: Double) {
        let time = seconds.truncatingRemainder(dividingBy: 8.8)
        switch time {
        case ..<1.4: return (.rest, 0)
        case ..<5.6:
            let word = 0.44 + 0.3 * sin(seconds * 6.1) + 0.26 * sin(seconds * 9.7 + 1.3)
            return (.talk, PillPose.unit(max(0.12, word)))
        case ..<7: return (.clean, 0)
        default: return (.done, 0)
        }
    }

    var body: some View {
        let dark = colorScheme == .dark
        GeometryReader { geometry in
            if plays, !reduceMotion {
                TimelineView(.animation(minimumInterval: 1.0 / 30)) { timeline in
                    // Opens on talking, so a click shows the style at once.
                    let now = Self.demo(at: timeline.date.timeIntervalSince(start) + 1.4)
                    let scene = scene(now.moment, width: geometry.size.width)
                    picture(scene, motion.advance(to: timeline.date, scene: scene, level: now.level,
                                                  reduceMotion: false), dark: dark)
                }
            } else {
                picture(scene(.talk, width: geometry.size.width), .settled(.talk), dark: dark)
            }
        }
        .background(pillWall(dark: dark))
        .onChange(of: plays) { _, isPlaying in if isPlaying { start = Date() } }
    }

    private func scene(_ moment: PillMoment, width: CGFloat) -> PillArtScene {
        PillArtScene(style: style, tint: tint, moment: moment, anchor: width / 2)
    }

    private func picture(_ scene: PillArtScene, _ pose: PillPose, dark: Bool) -> some View {
        Canvas { context, size in
            PillArt(context: context, size: size, scene: scene, pose: pose, dark: dark,
                    scale: PillArt.fittedScale(0.8, style: scene.style, along: size.width)).draw()
        }
    }
}

/// Preview only: every style at fixed points of a dictation, so one capture
/// shows the opening, the states, and the closing side by side.
struct PillStyleSheet: View {
    let dark: Bool
    let size: PillSize
    let tint: PillTint
    let edge: PillEdge

    private struct Step: Identifiable {
        let id: String
        let moment: PillMoment
        let pose: PillPose
    }

    private static let steps: [Step] = {
        func partway(_ open: Double) -> PillPose {
            var pose = PillPose.settled(.talk, level: 0.35 * open)
            pose.open = open
            return pose
        }
        return [
            Step(id: "Rest", moment: .rest, pose: .settled(.rest)),
            Step(id: "25%", moment: .talk, pose: partway(0.25)),
            Step(id: "50%", moment: .talk, pose: partway(0.5)),
            Step(id: "75%", moment: .talk, pose: partway(0.75)),
            Step(id: "Talk", moment: .talk, pose: .settled(.talk, level: 0.65)),
            Step(id: "Hands-free", moment: .talk, pose: .settled(.talk, locked: true, level: 0.5)),
            Step(id: "Clean", moment: .clean, pose: .settled(.clean)),
            Step(id: "Done", moment: .done, pose: .settled(.done)),
            Step(id: "Kept raw", moment: .problem, pose: .settled(.problem)),
            Step(id: "Failed", moment: .failed, pose: .settled(.failed)),
        ]
    }()

    var body: some View {
        Grid(horizontalSpacing: 6, verticalSpacing: 6) {
            GridRow {
                Text("")
                ForEach(Self.steps) { Text($0.id).font(.caption) }
            }
            ForEach(PillStyle.allCases) { style in
                GridRow {
                    Text(style.title).font(.caption.bold()).frame(width: 60, alignment: .leading)
                    ForEach(Self.steps) { step in
                        GeometryReader { geometry in
                            let middle = edge.isHorizontal ? geometry.size.width / 2 : geometry.size.height / 2
                            Canvas { context, area in
                                PillArt(context: context, size: area,
                                        scene: PillArtScene(style: style, size: size, tint: tint, edge: edge,
                                                            moment: step.moment, anchor: middle),
                                        pose: step.pose, dark: dark,
                                        scale: PillArt.fittedScale(size.scale * 0.62, style: style, along: middle * 2)).draw()
                            }
                        }
                        .frame(minWidth: 80, maxWidth: .infinity)
                        .frame(height: edge.isHorizontal ? 52 : 100)
                        .background(pillWall(dark: dark))
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                }
            }
        }
    }
}
