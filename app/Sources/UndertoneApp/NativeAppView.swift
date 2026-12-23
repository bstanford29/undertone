import AppKit
import SwiftUI

/// Everything the main window can show. The first three are tabs; Settings
/// opens from the corner, and setup appears only while something is missing.
enum AppPage: String, CaseIterable, Hashable, Identifiable {
    case timeline = "Timeline"
    case meetings = "Meetings"
    case words = "Words"
    case settings = "Settings"
    case setup = "Setup"

    var id: String { rawValue }

    static let tabs: [AppPage] = [.timeline, .meetings, .words]

    /// `--page words` opens the App preview on one page.
    static func initialPreview(arguments: [String] = ProcessInfo.processInfo.arguments) -> AppPage? {
        guard let index = arguments.firstIndex(of: "--page"),
              arguments.indices.contains(index + 1) else { return nil }
        return AppPage(rawValue: arguments[index + 1].capitalized)
    }
}

@MainActor
struct NativeAppView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            topBar
            page
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        // The title bar is transparent, so the tabs sit in it beside the
        // window's own buttons.
        .ignoresSafeArea(.container, edges: .top)
        .frame(minWidth: 760, idealWidth: 1000, minHeight: 560)
        .font(Theme.body)
        .foregroundStyle(Theme.ink)
        .tint(Theme.accent)
        .background(Theme.background.ignoresSafeArea())
    }

    private var topBar: some View {
        ZStack {
            if model.appPage != .setup {
                HStack(spacing: 28) {
                    ForEach(Array(AppPage.tabs.enumerated()), id: \.element) { index, tab in
                        tabButton(tab, key: KeyEquivalent(Character("\(index + 1)")))
                    }
                }
                HStack {
                    Spacer()
                    Button { model.appPage = .settings } label: {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 15))
                            .foregroundStyle(model.appPage == .settings ? Theme.ink : Theme.secondary)
                            .frame(width: 40, height: 40)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Settings")
                    .accessibilityLabel("Settings")
                    .accessibilityAddTraits(model.appPage == .settings ? [.isSelected] : [])
                }
                .padding(.trailing, 10)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 48)
    }

    private func tabButton(_ tab: AppPage, key: KeyEquivalent) -> some View {
        let selected = model.appPage == tab
        let live = tab == .meetings && model.meetings.state.isRecording
        return Button { model.appPage = tab } label: {
            HStack(spacing: 6) {
                Text(tab.rawValue)
                    .font(.system(size: 14, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? Theme.ink : Theme.secondary)
                if live {
                    Circle().fill(Theme.recording).frame(width: 7, height: 7)
                }
            }
            .frame(height: 40)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(key, modifiers: .command)
        .accessibilityLabel(live ? "\(tab.rawValue), recording" : tab.rawValue)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    @ViewBuilder
    private var page: some View {
        switch model.appPage {
        case .timeline: TimelineScreen()
        case .meetings: MeetingView()
        case .words: WordsScreen()
        case .settings: SettingsScreen()
        case .setup: SetupView()
        }
    }
}
