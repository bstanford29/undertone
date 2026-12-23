import AppKit
import SwiftUI

/// All settings on one page. Anything most people never touch sits behind
/// Details, under one line that says whether Undertone is working.
@MainActor
struct SettingsScreen: View {
    @EnvironmentObject private var model: AppModel
    @State private var showDetails: Bool
    @State private var showTones = false
    /// Apps added this session. They keep their row after Neutral removes
    /// their entry, so a choice never makes a row vanish under the pointer.
    @State private var extraApps: [String] = []
    @State private var microphone = AudioInputDevices.defaultInputName()
    @State private var restartMessage: String?
    @State private var globeKeyValue = GlobeKeySetting.current()

    /// `--settings-details` opens a preview capture with Details unfolded.
    init(showDetails: Bool = ProcessInfo.processInfo.arguments.contains("--settings-details")) {
        _showDetails = State(initialValue: showDetails)
    }

    /// The two fn gestures, then every global chord the tap claims, read from
    /// `HotkeyMonitor.chordRoster` so this list cannot drift from the tap.
    nonisolated static let shortcuts: [(String, String)] =
        [("Talk", "hold fn"), ("Talk hands-free", "fn fn")]
        + HotkeyMonitor.chordRoster.map { ($0.action, $0.chord) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text("Settings")
                    .font(Theme.title)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.bottom, 20)
                if let error = model.configError {
                    Text("That change was not saved: \(error)")
                        .foregroundStyle(Theme.cut)
                        .padding(.bottom, 16)
                }
                section("Cleanup") { cleanup }
                section("Talking") { talking }
                section("Pill") { pill }
                section("Meetings") { meetings }
                health
            }
            .padding(.top, 28)
            .padding(.bottom, 48)
            .themeColumn(Theme.settingsWidth)
        }
        .toggleStyle(ThemeSwitchStyle())
        .task { await model.loadSettings() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            microphone = AudioInputDevices.defaultInputName()
            globeKeyValue = GlobeKeySetting.current()
        }
    }

    // MARK: Layout

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: 0) {
            ThemeDivider()
            HStack(alignment: .top, spacing: 32) {
                Text(title)
                    .font(.system(size: 16, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                    .frame(width: 130, alignment: .leading)
                    .frame(minHeight: 40)
                VStack(alignment: .leading, spacing: 0) { content() }
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.vertical, 22)
        }
    }

    private func row<Control: View>(_ title: String, detail: String? = nil,
                                    @ViewBuilder control: () -> Control) -> some View {
        HStack(spacing: 20) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                if let detail {
                    Text(detail).font(Theme.label).foregroundStyle(Theme.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
            control()
        }
        .padding(.vertical, 5)
        .frame(minHeight: 42)
    }

    private func toggle(_ title: String, detail: String? = nil, isOn: Binding<Bool>) -> some View {
        row(title, detail: detail) {
            Toggle(title, isOn: isOn).labelsHidden()
        }
    }

    /// A switch that writes one config key as it flips.
    private func saved(_ setting: Binding<Bool>, _ key: String) -> Binding<Bool> {
        Binding(get: { setting.wrappedValue }, set: {
            setting.wrappedValue = $0
            model.saveSetting(key, .bool($0))
        })
    }

    private func value(_ text: String) -> some View {
        Text(text).foregroundStyle(Theme.secondary)
    }

    // MARK: Cleanup

    @ViewBuilder
    private var cleanup: some View {
        let example = CleanupExample.example(level: model.cleanupLevel, tidy: model.tidySpeech)
        ThemeSegments(label: "Cleanup level",
                      options: FlowMenu.cleanupLevels.map { (value: $0.id, title: $0.title) },
                      selection: model.cleanupLevel, select: { model.setCleanupLevel($0) }, fillsWidth: true)
        VStack(alignment: .leading, spacing: 6) {
            Text(example.text)
                .font(.system(size: 17))
                .lineSpacing(4)
                .fixedSize(horizontal: false, vertical: true)
            Text(example.about).font(Theme.label).foregroundStyle(Theme.secondary)
        }
        .padding(.vertical, 16)
        .accessibilityElement(children: .combine)
        toggle("Sort out how I think out loud",
               detail: "\u{201C}Tuesday, no wait, Wednesday\u{201D} becomes \u{201C}Wednesday\u{201D}. Works on Medium and High.",
               isOn: saved($model.tidySpeech, TidySpeechSetting.key))
        toggle("Learn when I fix a word", isOn: saved($model.learnFromCorrections, CorrectionLearningSetting.key))
        toggle("Look for misheard names at night",
               detail: "Reads your dictations on this Mac while it is plugged in and idle, and asks before it changes anything.",
               isOn: saved($model.nightlyReview, NightlyReviewSetting.key))
        row("Tone in each app") {
            Button(showTones ? "Done" : toneSummary) { showTones.toggle() }
                .buttonStyle(TextButtonStyle())
        }
        if showTones {
            VStack(spacing: 0) {
                ForEach(toneApps, id: \.self) { bundleID in toneRow(bundleID) }
                row("Everything else") { value("Neutral") }
                HStack {
                    Button("Add an app\u{2026}") { addApp() }
                        .buttonStyle(TextButtonStyle())
                        .disabled(model.previewMode)
                    Spacer()
                }
            }
            .padding(.leading, 16)
        }
    }

    private var toneApps: [String] {
        var apps = model.appPromptVariants.keys.sorted { appName($0) < appName($1) }
        for app in extraApps where !apps.contains(app) { apps.append(app) }
        return apps
    }

    private func appName(_ bundleID: String) -> String {
        model.previewMode ? ToneCatalog.fallbackName(for: bundleID)
            : (ToneCatalog.appName(for: bundleID) ?? bundleID)
    }

    /// "Mail formal, Messages casual", or a count once that gets long.
    private var toneSummary: String {
        let set = model.appPromptVariants.keys.sorted { appName($0) < appName($1) }
        if set.isEmpty { return "Neutral everywhere" }
        if set.count > 2 { return "Set for \(set.count) apps" }
        return set.map {
            "\(appName($0)) \(ToneCatalog.tone(for: $0, variants: model.appPromptVariants).rawValue.lowercased())"
        }.joined(separator: ", ")
    }

    private func toneRow(_ bundleID: String) -> some View {
        let tone = ToneCatalog.tone(for: bundleID, variants: model.appPromptVariants)
        return row(appName(bundleID)) {
            Picker(appName(bundleID), selection: Binding(
                get: { tone },
                set: { newTone in
                    if !extraApps.contains(bundleID) { extraApps.append(bundleID) }
                    model.setTone(newTone, for: bundleID)
                }
            )) {
                ForEach(ToneCatalog.Tone.allCases.filter { $0 != .custom || tone == .custom }) { option in
                    Text(option.rawValue).tag(option)
                }
            }
            .labelsHidden()
            .fixedSize()
        }
    }

    private func addApp() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.prompt = "Add"
        guard panel.runModal() == .OK, let url = panel.url,
              let bundleID = Bundle(url: url)?.bundleIdentifier else { return }
        if !extraApps.contains(bundleID) { extraApps.append(bundleID) }
    }

    // MARK: Talking

    @ViewBuilder
    private var talking: some View {
        row("Hold to talk") { value("fn or F13") }
        toggle("Double-tap to go hands-free",
               isOn: Binding(get: { model.doubleTapLock }, set: { model.setDoubleTapLock($0) }))
        toggle("Pick up quiet speech", isOn: saved($model.whisperMode, "whisper_mode"))
        toggle("Sounds", isOn: saved($model.soundsEnabled, "sounds"))
        row("Microphone") {
            Button(model.previewMode ? "MacBook Pro Microphone" : microphone ?? "No microphone found") {
                model.runFlowMenu(.openSoundSettings)
            }
            .buttonStyle(TextButtonStyle())
            .help("Undertone uses your Mac\u{2019}s input. Change it in Sound settings.")
        }
    }

    // MARK: Pill

    @ViewBuilder
    private var pill: some View {
        PillStylePicker(selection: model.pillStyle, tint: model.pillTint) { model.setPillStyle($0) }
            .padding(.top, 6)
            .padding(.bottom, 10)
        // Classic is the original pill, which has one size and one color.
        if model.pillStyle != .classic {
            row("Size") {
                ThemeSegments(label: "Pill size", options: PillSize.allCases.map { (value: $0, title: $0.title) },
                              selection: model.pillSize, select: { model.setPillSize($0) })
            }
            row("Color") {
                ThemeSegments(label: "Pill color", options: PillTint.allCases.map { (value: $0, title: $0.title) },
                              selection: model.pillTint, select: { model.setPillTint($0) })
            }
        }
        row("Sits at the") {
            ThemeSegments(label: "Pill position",
                          options: [(value: PillEdge.bottom, title: "Bottom"), (value: .top, title: "Top"),
                                    (value: .left, title: "Left"), (value: .right, title: "Right")],
                          selection: model.pillEdge,
                          select: { model.setPillDock(edge: $0, offset: model.pillOffset) })
        }
        if abs(model.pillOffset - 0.5) > 0.01 {
            row("You moved it along the edge") {
                Button("Center it") { model.resetPillPosition() }.buttonStyle(TextButtonStyle())
            }
        }
        toggle("Show it when I\u{2019}m not talking", isOn: saved($model.pillPersistent, "pill_persistent"))
        if model.pillHidden {
            row("Hidden for an hour") {
                Button("Show it now") { model.showPillNow() }.buttonStyle(TextButtonStyle())
            }
        }
    }

    // MARK: Meetings

    @ViewBuilder
    private var meetings: some View {
        toggle("Offer to take notes when a call starts",
               isOn: Binding(get: { model.detectCallsEnabled }, set: { model.setDetectCallsEnabled($0) }))
        row("Save notes to") {
            Button(vaultText) { chooseVault() }
                .buttonStyle(TextButtonStyle())
                .disabled(model.previewMode)
                .help(model.obsidianVaultPath ?? "Choose your Obsidian vault")
        }
    }

    private var vaultText: String {
        guard let path = model.obsidianVaultPath, !path.isEmpty else { return "Choose an Obsidian vault\u{2026}" }
        return (path as NSString).lastPathComponent
    }

    private func chooseVault() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose Vault"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        model.obsidianVaultPath = url.path
        model.saveSetting("obsidian_vault_path", .string(url.path))
    }

    // MARK: Health

    private var permissionsReady: Bool { model.previewMode || model.permissionSnapshot.dictationReady }

    private var health: some View {
        let status = HealthLine.current(model.engineHealth, permissionsReady: permissionsReady)
        return VStack(alignment: .leading, spacing: 0) {
            ThemeDivider()
            HStack(spacing: 12) {
                WaveMark(height: 18, color: status.needsAttention ? Theme.cut : Theme.accent)
                Text(restartMessage ?? status.text)
                Spacer(minLength: 12)
                switch status {
                case .notRunning:
                    Button("Restart") { restartEngine() }.buttonStyle(TextButtonStyle())
                case .needsPermission:
                    Button("Finish setup") { model.appPage = .setup }.buttonStyle(TextButtonStyle())
                default:
                    EmptyView()
                }
                Button(showDetails ? "Hide details" : "Details") { showDetails.toggle() }
                    .buttonStyle(TextButtonStyle())
            }
            .padding(.top, 16)
            if showDetails { details.padding(.top, 8) }
        }
    }

    @ViewBuilder
    private var details: some View {
        let engine = model.engineHealth
        VStack(alignment: .leading, spacing: 0) {
            row("Permissions", detail: "Microphone, Accessibility and Input Monitoring.") {
                if permissionsReady { value("All on") } else {
                    Button("\(model.permissionSnapshot.grantedCount) of 3 on") { model.appPage = .setup }
                        .buttonStyle(TextButtonStyle())
                }
            }
            row("The fn key alone") { globeKeyControl }
            row("Speech and cleanup models",
                detail: "\(EngineHealth.shortName(engine.model) ?? "Medium"), and \(EngineHealth.shortName(engine.highModel) ?? "a larger model") for High.") {
                value(engine.warm ? "Loaded" : engine.reachable ? "Loading" : "Not running")
            }
            toggle("Clean up while I\u{2019}m still talking", isOn: saved($model.liveDictation, "live_dictation"))
            toggle("Type words as they\u{2019}re ready", isOn: saved($model.streamInsert, "stream_insert"))
            row("Your history", detail: "Kept until you delete it. Undertone never types with the clipboard.") {
                Button("Show in Finder") { showDataFolder() }
                    .buttonStyle(TextButtonStyle())
                    .disabled(model.previewMode)
            }
            row("Something stuck?") {
                Button("Restart Undertone\u{2019}s engine") { restartEngine() }
                    .buttonStyle(TextButtonStyle())
                    .disabled(model.previewMode)
            }
            shortcutList
        }
    }

    @ViewBuilder
    private var globeKeyControl: some View {
        let hasPrevious = UserDefaults.standard.object(forKey: GlobeKeySetting.previousValueDefaultsKey) != nil
        if model.previewMode || globeKeyValue == 0 {
            value("Does nothing")
            if hasPrevious, !model.previewMode {
                Button("Put it back") {
                    GlobeKeySetting.revert()
                    globeKeyValue = GlobeKeySetting.current()
                }
                .buttonStyle(TextButtonStyle())
            }
        } else {
            Button("Stop it opening emoji") {
                GlobeKeySetting.setDoNothing()
                globeKeyValue = GlobeKeySetting.current()
            }
            .buttonStyle(TextButtonStyle())
        }
    }

    private var shortcutList: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Shortcuts")
                Spacer()
                if !model.previewMode, !model.shortcutTapActive {
                    Text("Not listening").foregroundStyle(Theme.cut)
                }
                Button("Copy shortcut log") { model.copyHotkeyTapLog() }
                    .buttonStyle(TextButtonStyle())
                    .disabled(model.previewMode)
                    .help("For troubleshooting. Listening at: \(model.hotkeyTapLevel)")
            }
            ForEach(Self.shortcuts, id: \.1) { item in
                HStack {
                    Text(item.0)
                    Spacer()
                    Text(item.1).monospacedDigit()
                }
                .font(Theme.label)
                .foregroundStyle(Theme.secondary)
                .accessibilityElement(children: .combine)
            }
        }
        .padding(.top, 10)
    }

    private func showDataFolder() {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".undertone")
        NSWorkspace.shared.activateFileViewerSelecting([url.appendingPathComponent("history.sqlite")])
    }

    /// Restarts Undertone's own launchd agent. It touches nothing else.
    private func restartEngine() {
        guard !model.previewMode else { return }
        restartMessage = "Restarting\u{2026}"
        Task {
            let ok = await EngineRestarter.restart()
            await model.refreshStatus()
            restartMessage = ok ? nil : "Undertone\u{2019}s engine did not restart. It may not be installed."
        }
    }
}

/// The one line under Settings that stands in for a status dashboard.
enum HealthLine: Equatable {
    case working
    case gettingReady
    case notRunning
    case needsPermission
    case problem(String)

    static func current(_ engine: EngineHealth, permissionsReady: Bool) -> HealthLine {
        if !engine.reachable { return .notRunning }
        if !permissionsReady { return .needsPermission }
        if engine.whisper == "error" || engine.cleanup == "error" {
            return .problem(engine.errorMessage ?? "A model did not load.")
        }
        return engine.warm ? .working : .gettingReady
    }

    var text: String {
        switch self {
        case .working: return "Everything is working, and nothing leaves this Mac."
        case .gettingReady: return "Getting ready. The models are loading."
        case .notRunning: return "Undertone\u{2019}s engine isn\u{2019}t running."
        case .needsPermission: return "Undertone still needs your permission to type for you."
        case .problem(let message): return message
        }
    }

    var needsAttention: Bool {
        switch self {
        case .working, .gettingReady: return false
        case .notRunning, .needsPermission, .problem: return true
        }
    }
}

/// One made-up sentence, shown the way each cleanup level would type it.
enum CleanupExample {
    static func example(level: String, tidy: Bool) -> (text: String, about: String) {
        switch level {
        case "none":
            return ("um so hey can you send me the the report by tuesday no wait wednesday",
                    "Exactly what you said. Instant.")
        case "light":
            return ("So hey, can you send me the the report by Tuesday, no wait, Wednesday?",
                    "Drops ums and adds punctuation. Instant.")
        case "high":
            return (tidy ? "Hey, could you send me the report by Wednesday?"
                    : "Hey, could you send me the report by Tuesday? No wait, Wednesday.",
                    "Extra polish for long messages. 2 to 4 seconds.")
        default:
            return (tidy ? "Hey, can you send me the report by Wednesday?"
                    : "So hey, can you send me the report by Tuesday? No wait, Wednesday.",
                    "Reads like you wrote it. About a second.")
        }
    }
}

/// Runs `launchctl kickstart -k` on the engine's own agent.
enum EngineRestarter {
    static let label = "com.undertone.engine"

    static func restart() async -> Bool {
        await withCheckedContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            process.arguments = ["kickstart", "-k", "gui/\(getuid())/\(label)"]
            process.terminationHandler = { finished in
                continuation.resume(returning: finished.terminationStatus == 0)
            }
            do { try process.run() } catch { continuation.resume(returning: false) }
        }
    }
}
