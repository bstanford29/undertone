import AppKit
import SwiftUI

/// The things macOS has to allow, in the order Undertone asks for them.
enum SetupStep: Equatable {
    case microphone
    case accessibility
    case inputMonitoring
    case globeKey
    case tryIt

    /// The first thing still missing, or trying it out when nothing is.
    static func current(_ permissions: PermissionSnapshot, globeKeyNeedsChange: Bool) -> SetupStep {
        if !permissions.microphoneGranted { return .microphone }
        if !permissions.accessibilityGranted { return .accessibility }
        if !permissions.inputMonitoringGranted { return .inputMonitoring }
        return globeKeyNeedsChange ? .globeKey : .tryIt
    }

    var number: Int? {
        switch self {
        case .microphone: return 1
        case .accessibility: return 2
        case .inputMonitoring: return 3
        case .globeKey: return 4
        case .tryIt: return nil
        }
    }

    var title: String {
        switch self {
        case .microphone: return "Let Undertone hear you"
        case .accessibility: return "Let it type for you"
        case .inputMonitoring: return "Let it notice the fn key"
        case .globeKey: return "Give the fn key one job"
        case .tryIt: return "Hold fn and say hello"
        }
    }

    var detail: String {
        switch self {
        case .microphone: return "It listens only while you hold the key, or while you record a meeting."
        case .accessibility: return "Your words go straight into whatever app you\u{2019}re using. macOS calls this Accessibility."
        case .inputMonitoring: return "So you can talk from any app. macOS calls this Input Monitoring."
        case .globeKey: return "Right now a tap on fn also opens emoji or another macOS action. This turns that off, and Settings can put it back."
        case .tryIt: return "Let go when you\u{2019}re done. That\u{2019}s the whole app."
        }
    }

    /// `--setup-step accessibility` pins one step for a preview capture.
    static func preview(arguments: [String] = ProcessInfo.processInfo.arguments) -> SetupStep {
        guard let index = arguments.firstIndex(of: "--setup-step"),
              arguments.indices.contains(index + 1) else { return .microphone }
        switch arguments[index + 1].lowercased() {
        case "accessibility": return .accessibility
        case "input": return .inputMonitoring
        case "globe": return .globeKey
        case "try": return .tryIt
        default: return .microphone
        }
    }
}

/// First launch: one thing at a time. Each step moves on by itself once macOS
/// reports the permission.
@MainActor
struct SetupView: View {
    @EnvironmentObject private var model: AppModel
    @State private var globeKeyNeedsChange = GlobeKeySetting.needsChange
    @State private var startRowID: Int?
    @State private var openedSettings = false

    private var step: SetupStep {
        model.previewMode ? .preview()
            : .current(model.permissionSnapshot, globeKeyNeedsChange: globeKeyNeedsChange)
    }

    var body: some View {
        let step = self.step
        ScrollView {
            VStack(spacing: 0) {
                WaveMark(height: 96)
                    .padding(.bottom, 44)
                Text(step.number.map { "Step \($0) of 4" } ?? "You\u{2019}re set")
                    .font(Theme.label)
                    .foregroundStyle(Theme.secondary)
                Text(step.title)
                    .font(.system(size: 34, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                    .padding(.top, 8)
                Text(step.detail)
                    .font(Theme.reading)
                    .lineSpacing(4)
                    .foregroundStyle(Theme.secondary)
                    .padding(.top, 10)
                if step == .tryIt { heardBox.padding(.top, 24) }
                actions(step).padding(.top, 28)
                if openedSettings, step == .accessibility || step == .inputMonitoring { troubleshooting }
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 24)
            .padding(.top, 72)
            .padding(.bottom, 48)
        }
        .onAppear {
            startRowID = model.lastRow?.id
            model.refreshPermissions()
        }
        .onChange(of: step) { _, _ in openedSettings = false }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            globeKeyNeedsChange = GlobeKeySetting.needsChange
        }
    }

    @ViewBuilder
    private func actions(_ step: SetupStep) -> some View {
        VStack(spacing: 8) {
            switch step {
            case .microphone:
                // macOS asks once. After a no, only System Settings can change it.
                if model.permissionSnapshot.microphoneUndetermined || model.previewMode {
                    primary("Allow microphone") { model.requestMicrophonePermission() }
                } else {
                    primary("Open System Settings") { openPrivacyPane("Privacy_Microphone") }
                }
            case .accessibility:
                primary("Open System Settings") { openPrivacyPane("Privacy_Accessibility") }
            case .inputMonitoring:
                primary("Open System Settings") { openPrivacyPane("Privacy_ListenEvent") }
            case .globeKey:
                primary("Make fn just for talking") {
                    guard !model.previewMode else { return }
                    GlobeKeySetting.setDoNothing()
                    globeKeyNeedsChange = GlobeKeySetting.needsChange
                }
                Button("Open Keyboard settings") { open("x-apple.systempreferences:com.apple.Keyboard-Settings.extension") }
                    .buttonStyle(TextButtonStyle())
            case .tryIt:
                primary("Done") { model.appPage = .timeline }
            }
            if step != .tryIt {
                Button("Not now") { model.appPage = .timeline }
                    .buttonStyle(TextButtonStyle(color: Theme.secondary))
            }
        }
    }

    private func primary(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action).buttonStyle(PrimaryButtonStyle(large: true))
    }

    /// Undertone never types into its own window, so the words it heard are
    /// shown here instead.
    private var heardBox: some View {
        let row = model.lastRow
        let words = !model.previewMode && row?.id != startRowID ? row?.preferredText : nil
        return Text(words ?? "Your words land here")
            .font(.system(size: 19))
            .lineSpacing(4)
            .foregroundStyle(words == nil ? Theme.secondary : Theme.ink)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, minHeight: 60, alignment: .topLeading)
            .padding(18)
            .background(Theme.fill, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var troubleshooting: some View {
        VStack(spacing: 8) {
            Text("Already switched on? Remove Undertone from that list with the minus button, then add it again from Applications. An old entry can keep the wrong copy of the app.")
            Button("Quit Undertone, then open it again") { if !model.previewMode { NSApp.terminate(nil) } }
                .buttonStyle(TextButtonStyle())
            Text("Running from \(Bundle.main.bundleURL.path)").textSelection(.enabled)
        }
        .font(Theme.label)
        .foregroundStyle(Theme.secondary)
        .padding(.top, 28)
    }

    private func openPrivacyPane(_ pane: String) {
        openedSettings = true
        open("x-apple.systempreferences:com.apple.preference.security?\(pane)")
    }

    private func open(_ address: String) {
        guard !model.previewMode, let url = URL(string: address) else { return }
        NSWorkspace.shared.open(url)
    }
}
