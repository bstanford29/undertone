import AppKit
import SwiftUI

/// The colors, type and controls every Undertone window shares. The pill and
/// its cards keep their own dark chrome and do not use this.
enum Theme {
    static let background = dynamic(light: 0xFCFDFD, dark: 0x121517)
    static let fill = dynamic(light: 0xEEF2F3, dark: 0x1F2427)
    static let line = dynamic(light: 0xE3E8EA, dark: 0x282E32)
    static let ink = dynamic(light: 0x14191C, dark: 0xECF0F2)
    static let secondary = dynamic(light: 0x586269, dark: 0x9BA6AD)
    static let accent = dynamic(light: 0x00718A, dark: 0x4FD8F5)
    static let onAccent = dynamic(light: 0xFFFFFF, dark: 0x06222A)
    /// Behind something Undertone asks or offers.
    static let accentSoft = dynamic(light: 0xE3F4F8, dark: 0x12323B)
    /// Words cleanup removed, and problems the person can fix.
    static let cut = dynamic(light: 0xA23B2C, dark: 0xF0A08F)
    /// The other people in a meeting.
    static let others = dynamic(light: 0x6D4FC2, dark: 0xC4A8FF)
    static let recording = dynamic(light: 0xC9353A, dark: 0xFF6B6B)
    static let switchOff = dynamic(light: 0xB9C3C8, dark: 0x4A545A)
    /// The selected part of a segmented control.
    static let segment = dynamic(light: 0xFFFFFF, dark: 0x3A4348)

    /// The reading column every page centers.
    static let columnWidth: CGFloat = 760
    static let settingsWidth: CGFloat = 840
    static let columnPadding: CGFloat = 24
    /// The time column on the Timeline and in transcripts.
    static let timeWidth: CGFloat = 76

    static let title = Font.system(size: 30, weight: .semibold)
    static let heading = Font.system(size: 19, weight: .semibold)
    /// Anything the person said or wrote.
    static let reading = Font.system(size: 16)
    static let body = Font.system(size: 14)
    static let label = Font.system(size: 13)
    static let labelStrong = Font.system(size: 13, weight: .semibold)

    static func dynamic(light: UInt32, dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            return rgb(isDark ? dark : light)
        })
    }

    static func rgb(_ hex: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
}

/// The one filled button on a screen.
struct PrimaryButtonStyle: ButtonStyle {
    var large = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: large ? 15 : 13, weight: .semibold))
            .foregroundStyle(Theme.onAccent)
            .padding(.horizontal, large ? 26 : 16)
            .frame(minHeight: large ? 42 : 32)
            .background(Theme.accent, in: Capsule())
            .contentShape(Capsule())
            .opacity(isEnabled ? (configuration.isPressed ? 0.75 : 1) : 0.45)
    }
}

/// Every other button: words with no box around them.
struct TextButtonStyle: ButtonStyle {
    var color: Color = Theme.accent
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(color)
            .frame(minHeight: 30)
            .contentShape(Rectangle())
            .opacity(isEnabled ? (configuration.isPressed ? 0.6 : 1) : 0.45)
    }
}

/// A switch in Undertone's own accent, which stays readable while the window
/// is in the background.
struct ThemeSwitchStyle: ToggleStyle {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            Capsule()
                .fill(configuration.isOn ? Theme.accent : Theme.switchOff)
                .frame(width: 36, height: 21)
                .overlay(alignment: configuration.isOn ? .trailing : .leading) {
                    Circle().fill(configuration.isOn ? Theme.onAccent : .white).padding(2)
                }
                .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: configuration.isOn)
                .frame(minHeight: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(isEnabled ? 1 : 0.45)
        .accessibilityRepresentation { Toggle(isOn: configuration.$isOn) { configuration.label } }
    }
}

/// A small set of choices with one selected.
struct ThemeSegments<Value: Hashable>: View {
    let label: String
    let options: [(value: Value, title: String)]
    let selection: Value
    let select: (Value) -> Void
    var fillsWidth = false

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.value) { option in
                let selected = option.value == selection
                Button { select(option.value) } label: {
                    Text(option.title)
                        .font(.system(size: 13, weight: selected ? .semibold : .regular))
                        .foregroundStyle(selected ? Theme.ink : Theme.secondary)
                        .padding(.horizontal, 14)
                        .frame(maxWidth: fillsWidth ? .infinity : nil, minHeight: 30)
                        .background(selected ? Theme.segment : .clear,
                                    in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? [.isSelected] : [])
            }
        }
        .padding(3)
        .background(Theme.fill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
    }
}

/// Undertone's mark: five bars, tallest in the middle.
struct WaveMark: View {
    var height: CGFloat = 18
    var color: Color = Theme.accent

    var body: some View {
        HStack(spacing: height * 0.08) {
            ForEach(Array([0.2, 0.5, 0.8, 0.5, 0.2].enumerated()), id: \.offset) { _, scale in
                Capsule().fill(color).frame(width: height * 0.12, height: height * scale)
            }
        }
        .frame(height: height)
        .accessibilityHidden(true)
    }
}

/// A hairline between rows.
struct ThemeDivider: View {
    var body: some View {
        Rectangle().fill(Theme.line).frame(height: 1).accessibilityHidden(true)
    }
}

extension View {
    /// Centers a page in the shared reading column.
    func themeColumn(_ width: CGFloat = Theme.columnWidth) -> some View {
        padding(.horizontal, Theme.columnPadding)
            .frame(maxWidth: width, alignment: .leading)
            .frame(maxWidth: .infinity)
    }
}
