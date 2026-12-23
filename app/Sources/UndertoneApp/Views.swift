import SwiftUI
import AppKit

enum PreviewAppearance: String, CaseIterable, Identifiable {
    case light = "Light"
    case dark = "Dark"

    var id: String { rawValue }

    var colorScheme: ColorScheme {
        self == .light ? .light : .dark
    }

    var nsAppearance: NSAppearance.Name {
        self == .light ? .aqua : .darkAqua
    }

    @MainActor static func initial() -> PreviewAppearance {
        if let index = ProcessInfo.processInfo.arguments.firstIndex(of: "--appearance"),
           ProcessInfo.processInfo.arguments.indices.contains(index + 1),
           let value = PreviewAppearance(rawValue: ProcessInfo.processInfo.arguments[index + 1].capitalized) {
            return value
        }
        return NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .dark : .light
    }
}
/// The dock states the preview can be pinned to, so a screenshot run does not
/// depend on hovering anything.
enum PreviewDockState: String, CaseIterable, Identifiable {
    case idle
    case hover
    case resume
    case listening
    case locked
    case command
    case working
    case holdkey
    case inserted
    case guarded
    case error
    case saved
    case learned
    case recording
    case recordingHover
    case preparing
    case savingAudio
    case writingNotes
    case meetingError
    case meetingEnded
    case meeting

    var id: String { rawValue }

    static let generalStates: [PreviewDockState] = [
        .idle, .hover, .resume, .listening, .locked, .command, .working,
        .holdkey, .inserted, .guarded, .error, .saved, .learned,
    ]

    static let meetingStates: [PreviewDockState] = [
        .recording, .recordingHover, .preparing, .savingAudio,
        .writingNotes, .meetingError, .meetingEnded, .meeting,
    ]

    var title: String {
        switch self {
        case .idle: return "Idle"
        case .hover: return "Hover"
        case .resume: return "Resume"
        case .listening: return "Dictating"
        case .locked: return "Locked"
        case .command: return "Command"
        case .working: return "Working"
        case .holdkey: return "Release fn"
        case .inserted: return "Inserted"
        case .guarded: return "Kept raw"
        case .error: return "Error"
        case .saved: return "Saved"
        case .learned: return "Learned"
        case .recording: return "Recording"
        case .recordingHover: return "Recording hover"
        case .preparing: return "Preparing"
        case .savingAudio: return "Saving audio"
        case .writingNotes: return "Writing notes"
        case .meetingError: return "Meeting problem"
        case .meetingEnded: return "Meeting ended"
        case .meeting: return "Meeting detected"
        }
    }

    /// `--pill-state recording` opens the Pill tab on one state. "record" is
    /// kept as an alias for the flag the older capture script used.
    static func initial() -> PreviewDockState? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "--pill-state"),
              arguments.indices.contains(index + 1) else { return nil }
        let raw = arguments[index + 1].lowercased()
        switch raw {
        case "record": return .recording
        case "recordinghover", "recording-hover", "recording_hover": return .recordingHover
        case "preparing", "meetingpreparing", "starting": return .preparing
        case "savingaudio", "saving-audio", "saving_audio", "stopping": return .savingAudio
        case "writingnotes", "writing-notes", "writing_notes", "summarizing": return .writingNotes
        case "meetingerror", "meeting-error", "meeting_error", "meetingproblem", "meeting-problem": return .meetingError
        case "meetingdetected": return .meeting
        case "meetingended", "meeting-ended": return .meetingEnded
        default: return PreviewDockState(rawValue: raw)
        }
    }
}

/// Fixed backdrops so the light and dark captures are repeatable whichever
/// desktop picture the Mac happens to have.
struct FlowBarPreviewStage: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var chrome: FlowBarChrome
    let dark: Bool

    private static let deskSize = CGSize(width: 620, height: 380)

    private var alignment: Alignment {
        switch model.pillEdge {
        case .right: return .trailing
        case .left: return .leading
        case .bottom: return .bottom
        case .top: return .top
        }
    }

    private var edgeSet: Edge.Set {
        switch model.pillEdge {
        case .right: return .trailing
        case .left: return .leading
        case .bottom: return .bottom
        case .top: return .top
        }
    }

    var body: some View {
        let state = FlowBarState.viewState(model: model, hovered: chrome.hovered, open: chrome.open)
        let size = FlowBarDock.panelSize(for: state, edge: model.pillEdge, newNote: model.newNoteAction)
        let lift = model.pillStyle.lift(for: model.ribbonInputs, size: model.pillSize)
        ZStack(alignment: alignment) {
            wall
            if model.pillStyle != .classic {
                PillArtView(scene: PillArtScene(
                    style: model.pillStyle, size: model.pillSize, tint: model.pillTint, edge: model.pillEdge,
                    moment: PillMoment(state: model.pillState, hoverOpen: chrome.open),
                    locked: model.dictationLocked,
                    anchor: (model.pillEdge.isHorizontal ? Self.deskSize.width : Self.deskSize.height) / 2
                ), level: { model.pillArtLevel })
            }
            FlowBarDockView(chrome: chrome)
                .environmentObject(model)
                .frame(width: size.width, height: size.height)
                .padding(edgeSet, lift)
        }
        .frame(width: Self.deskSize.width, height: Self.deskSize.height)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
        )
    }

    @ViewBuilder
    private var wall: some View {
        RadialGradient(
            colors: dark
                ? [Color(red: 0.157, green: 0.192, blue: 0.235), Color(red: 0.078, green: 0.102, blue: 0.129)]
                : [Color(red: 0.980, green: 0.984, blue: 0.988), Color(red: 0.875, green: 0.894, blue: 0.914)],
            center: UnitPoint(x: 0.62, y: -0.12), startRadius: 40, endRadius: 620
        )
    }
}

/// Compact strip of meeting pill states shown under the Meetings preview screen
/// in place of the removed floating recording box.
@MainActor
struct MeetingPillPreviewStrip: View {
    let dark: Bool

    @StateObject private var fixtures = Fixtures()

    @MainActor
    private final class Fixtures: ObservableObject {
        struct Entry: Identifiable {
            let id: String
            let label: String
            let model: AppModel
            let chrome: FlowBarChrome
        }

        let entries: [Entry]

        init() {
            entries = [
                Self.make(id: "rest", label: "At rest", state: .recording(elapsed: PreviewFixtures.recordingElapsed), open: false, level: 0.175),
                Self.make(id: "hover", label: "Hovered", state: .recording(elapsed: PreviewFixtures.recordingElapsed), open: true, level: 0.175),
                Self.make(id: "preparing", label: "Starting", state: .meetingStatus(.preparing), open: false),
                Self.make(id: "saving", label: "Stopping", state: .meetingStatus(.savingAudio), open: false),
                Self.make(id: "writing", label: "Summarizing", state: .meetingStatus(.writingNotes), open: false),
                Self.make(id: "problem", label: "Problem", state: .meetingError("Meeting audio needs retry"), open: false),
            ]
        }

        private static func make(id: String, label: String, state: PillState, open: Bool, level: Double = 0) -> Entry {
            let model = AppModel(previewMode: true)
            model.pillEdge = .bottom
            model.pillState = state
            model.meetings.setPreviewAudioLevels(microphone: level, system: level * 0.7)
            let chrome = FlowBarChrome()
            chrome.open = open
            return Entry(id: id, label: label, model: model, chrome: chrome)
        }
    }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(fixtures.entries) { entry in
                    let viewState = FlowBarState.viewState(model: entry.model, hovered: nil, open: entry.chrome.open)
                    let size = FlowBarDock.panelSize(for: viewState, edge: .bottom, newNote: entry.model.newNoteAction)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.label)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.leading, FlowBarMetrics.shadowSlack)
                        FlowBarDockView(chrome: entry.chrome)
                            .environmentObject(entry.model)
                            .frame(width: size.width, height: size.height)
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 8)
        }
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(dark ? Color(red: 0.11, green: 0.14, blue: 0.18) : Color(red: 0.93, green: 0.94, blue: 0.96))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 1)
        )
    }
}

enum PreviewScreen: String, CaseIterable, Identifiable {
    case pill = "Pill"
    case styles = "Styles"
    case timeline = "Timeline"
    case words = "Words"
    case meetings = "Meetings"
    case settings = "Settings"
    case setup = "Setup"
    case app = "App"
    var id: String { rawValue }

    /// `--screen meetings` opens straight to one screen, so a screenshot run
    /// does not depend on clicking the picker.
    static func initial() -> PreviewScreen {
        guard let index = ProcessInfo.processInfo.arguments.firstIndex(of: "--screen"),
              ProcessInfo.processInfo.arguments.indices.contains(index + 1) else { return .pill }
        return PreviewScreen(rawValue: ProcessInfo.processInfo.arguments[index + 1].capitalized) ?? .pill
    }
}

@MainActor
struct PreviewView: View {
    @EnvironmentObject private var model: AppModel
    @State private var screen: PreviewScreen = PreviewScreen.initial()
    @State private var appearance = PreviewAppearance.initial()
    @State private var speechDemo = false

    /// `--edge left` stands the pill on end for a vertical-dock capture.
    @MainActor static func initialEdge() -> PillEdge? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "--edge"),
              arguments.indices.contains(index + 1) else { return nil }
        return PillEdge(rawValue: arguments[index + 1].lowercased())
    }

    @StateObject private var dockChrome = FlowBarChrome()
    @State private var dockState: PreviewDockState = PreviewDockState.initial() ?? .idle

    /// A capture of the app itself leaves out the preview's own controls, so
    /// the picture shows the window the way it ships.
    private var showsOnlyApp: Bool {
        screen == .app && ProcessInfo.processInfo.arguments.contains("--capture")
    }

    var body: some View {
        Group {
            if showsOnlyApp { NativeAppView() } else { workbench }
        }
        .preferredColorScheme(appearance.colorScheme)
        .onAppear {
            applyAppearance()
            applyCLIPillOptions()
            if let page = AppPage.initialPreview() { model.appPage = page }
        }
        .onChange(of: appearance) { _, _ in applyAppearance() }
        .onChange(of: model.appPage) { _, _ in screen = .app }
        .onChange(of: screen) { _, newScreen in
            if newScreen != .pill { speechDemo = false }
        }
    }

    private var workbench: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Text("Undertone preview").font(.title2.bold())
                Spacer()
                Text("Synthetic fixtures · no engine calls").font(.caption).foregroundStyle(.secondary)
                Button("Quit") { NSApp.terminate(nil) }
            }
            HStack {
                Text("Appearance").foregroundStyle(.secondary)
                Picker("Appearance", selection: $appearance) {
                    ForEach(PreviewAppearance.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 180)
            }
            Picker("Preview", selection: $screen) {
                ForEach(PreviewScreen.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            Group {
                switch screen {
                case .pill:
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Flow Bar states").font(.headline)
                        Picker("State", selection: $dockState) {
                            ForEach(PreviewDockState.generalStates) { Text($0.title).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        Picker("Meeting states", selection: $dockState) {
                            ForEach(PreviewDockState.meetingStates) { Text($0.title).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        HStack {
                            Text("Edge").foregroundStyle(.secondary)
                            Picker("Edge", selection: $model.pillEdge) {
                                Text("Bottom").tag(PillEdge.bottom)
                                Text("Top").tag(PillEdge.top)
                                Text("Left").tag(PillEdge.left)
                                Text("Right").tag(PillEdge.right)
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .frame(width: 280)
                            Picker("Style", selection: $model.pillStyle) {
                                ForEach(PillStyle.allCases) { Text($0.title).tag($0) }
                            }
                            .frame(width: 160)
                            Toggle("Command mode", isOn: $model.commandMode)
                            Button(speechDemo ? "Stop demo" : "Speech demo") { speechDemo.toggle() }
                        }
                        FlowBarPreviewStage(chrome: dockChrome, dark: appearance == .dark)
                            .environmentObject(model)
                        HStack {
                            Button("Open Meetings window") { model.openWindow("Meetings Preview") { MeetingView() } }
                        }
                        .task(id: speechDemo) {
                            guard speechDemo else { return }
                            var tick = 0.0
                            while !Task.isCancelled {
                                let level = 0.02 + (0.42 * (0.5 + 0.5 * sin(tick)))
                                if dockState == .recording || dockState == .recordingHover {
                                    model.meetings.setPreviewAudioLevels(microphone: level / 4, system: 0)
                                } else {
                                    model.pillState = .listening(level: level)
                                }
                                tick += 0.34
                                try? await Task.sleep(for: .milliseconds(20))
                            }
                        }
                    }
                    .onChange(of: dockState) { _, value in applyDockState(value) }
                case .styles:
                    PillStyleSheet(dark: appearance == .dark, size: model.pillSize, tint: model.pillTint,
                                   edge: model.pillEdge)
                case .timeline:
                    TimelineScreen()
                case .words:
                    WordsScreen()
                case .meetings:
                    VStack(alignment: .leading, spacing: 12) {
                        MeetingView()
                        Text("Meeting pill previews").font(.caption).foregroundStyle(.secondary)
                        MeetingPillPreviewStrip(dark: appearance == .dark)
                    }
                case .settings:
                    SettingsScreen()
                case .setup:
                    SetupView()
                case .app:
                    NativeAppView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .padding(28)
        .frame(minWidth: 850, minHeight: 600)
    }

    private func applyAppearance() {
        // This changes only Undertone's process appearance, never System Settings.
        NSApp.appearance = NSAppearance(named: appearance.nsAppearance)
    }

    private func applyCLIPillOptions() {
        if let edge = Self.initialEdge() { model.pillEdge = edge }
        // `--pill-style drop --pill-size large --pill-color blue`
        let look = [("--pill-style", "pill_style"), ("--pill-size", "pill_size"), ("--pill-color", "pill_color")]
        let arguments = ProcessInfo.processInfo.arguments
        for (flag, key) in look {
            guard let index = arguments.firstIndex(of: flag), arguments.indices.contains(index + 1) else { continue }
            model.applyPillLook([key: .string(arguments[index + 1].lowercased())])
        }
        applyDockState(dockState)
    }

    /// Pins the dock to one state, with no pointer and no engine behind it.
    private func applyDockState(_ state: PreviewDockState) {
        speechDemo = false
        model.commandMode = false
        model.workingNote = nil
        model.setPreviewFlags(locked: false, errorRetry: false)
        model.meetings.setPreviewAudioLevels(microphone: 0, system: 0)
        dockChrome.open = false
        dockChrome.hovered = nil
        switch state {
        case .idle:
            model.pillState = .idle
        case .hover:
            model.pillState = .idle
            dockChrome.open = true
            dockChrome.hovered = .dictate
        case .resume:
            // Arms the offer auto-stop would leave behind, then hovers the
            // control that carries it.
            model.meetings.previewAutoStop()
            model.pillState = .idle
            dockChrome.open = true
            dockChrome.hovered = .newNote
        case .listening:
            model.pillState = .listening(level: 0.7)
        case .locked:
            model.setPreviewFlags(locked: true, errorRetry: false)
            model.pillState = .listening(level: 0.5)
        case .command:
            model.commandMode = true
            model.pillState = .listening(level: 0.6)
        case .working:
            model.pillState = .working
        case .holdkey:
            model.workingNote = "Release fn to insert"
            model.pillState = .working
        case .inserted:
            model.pillState = .inserted(totalMS: 742)
        case .guarded:
            model.pillState = .guarded(totalMS: 957)
        case .error:
            model.setPreviewFlags(locked: false, errorRetry: true)
            model.pillState = .error(AppModel.pillFailureMessage(.appChanged, appName: "Messages"))
        case .saved:
            model.pillState = .notice("Saved")
        case .learned:
            model.pillState = .notice(AppModel.learningNotice(for: "Velora"))
        case .recording:
            model.meetings.setPreviewAudioLevels(microphone: 0.175, system: 0.12)
            model.pillState = .recording(elapsed: PreviewFixtures.recordingElapsed)
        case .recordingHover:
            model.meetings.setPreviewAudioLevels(microphone: 0.175, system: 0.12)
            model.pillState = .recording(elapsed: PreviewFixtures.recordingElapsed)
            dockChrome.open = true
        case .preparing:
            model.pillState = .meetingStatus(.preparing)
        case .savingAudio:
            model.pillState = .meetingStatus(.savingAudio)
        case .writingNotes:
            model.pillState = .meetingStatus(.writingNotes)
        case .meetingError:
            model.pillState = .meetingError("Meeting audio needs retry")
        case .meetingEnded:
            model.pillState = .notice("Meeting ended")
        case .meeting:
            model.pillState = .meetingDetected(Self.initialDetectedMeeting())
        }
    }

    /// `--platform teams` picks which call the nudge card names.
    @MainActor static func initialDetectedMeeting() -> DetectedMeeting {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "--platform"),
              arguments.indices.contains(index + 1) else { return PreviewFixtures.detectedMeeting }
        return PreviewFixtures.detectedMeeting(named: arguments[index + 1].lowercased())
    }
}
