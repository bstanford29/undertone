import AppKit
import ApplicationServices
import AVFoundation
import Combine
import Foundation
import os
import SwiftUI

/// What the engine's `status` op last reported, for the Settings status strip
/// and the idle nub's pinhole.
struct EngineHealth: Equatable {
    var reachable = false
    var whisper = "loading"
    var cleanup = "loading"
    var model: String?
    var high = "cold"
    var highModel: String?
    var keepAlive: String?
    var errorMessage: String?

    /// Both models the dictation path needs are loaded.
    var warm: Bool { reachable && whisper == "warm" && cleanup == "warm" }

    /// "qwen3.5:latest" reads as "qwen3.5" on the pill.
    static func shortName(_ model: String?) -> String? {
        guard let model, !model.isEmpty else { return nil }
        return model.hasSuffix(":latest") ? String(model.dropLast(":latest".count)) : model
    }
}

struct PermissionSnapshot: Equatable {
    let microphoneGranted: Bool
    let microphoneUndetermined: Bool
    let accessibilityGranted: Bool
    let inputMonitoringGranted: Bool
    let screenRecordingGranted: Bool

    var dictationReady: Bool {
        microphoneGranted && accessibilityGranted && inputMonitoringGranted
    }

    /// How many of the three dictation permissions are granted.
    var grantedCount: Int {
        [microphoneGranted, accessibilityGranted, inputMonitoringGranted].filter { $0 }.count
    }

    static func current() -> Self {
        let microphone = AVAudioApplication.shared.recordPermission
        return Self(
            microphoneGranted: microphone == .granted,
            microphoneUndetermined: microphone == .undetermined,
            accessibilityGranted: AXIsProcessTrusted(),
            inputMonitoringGranted: CGPreflightListenEventAccess(),
            screenRecordingGranted: CGPreflightScreenCaptureAccess()
        )
    }
}

enum LearningReconciliationPolicy: Equatable {
    case active(actionID: Int, term: String)
    case notFound
    case receipt(String)
    case clear
}

struct PersistedLearningFallback: Codable, Equatable {
    let produced: String
    let replacement: String
    let rowID: Int
    let appBundleID: String

    var isValid: Bool {
        rowID > 0
            && !produced.isEmpty && produced.utf8.count <= 200
            && !replacement.isEmpty && replacement.utf8.count <= 200
            && !appBundleID.isEmpty && appBundleID.utf8.count <= 300
            && !produced.contains(where: { $0.isNewline || $0.asciiValue.map { $0 < 32 || $0 == 127 } == true })
            && !replacement.contains(where: { $0.isNewline || $0.asciiValue.map { $0 < 32 || $0 == 127 } == true })
    }

    var candidate: LearningCandidate {
        LearningCandidate(produced: produced, replacement: replacement, reason: "recovered")
    }
}

struct PersistedLearningRequest: Codable, Equatable {
    let token: String
    let fallback: PersistedLearningFallback

    var isValid: Bool {
        !token.isEmpty && token.utf8.count <= 128
            && token.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
            && fallback.isValid
    }
}

@MainActor
final class AppModel: ObservableObject {
    let engine: EngineClient
    let recorder = AudioRecorder()
    let meetings: MeetingModel
    let inserter = InsertionController()
    let hotkey = HotkeyMonitor()
    let editWatcher: EditWatcher

    @Published var pillState: PillState = .idle
    @Published var slowerOnBattery = false
    @Published var commandMode = false
    @Published var cleanupLevel = "medium"
    @Published var statusText = "Engine unavailable"
    /// A transient note shown in place of the normal "working" label, used
    /// while waiting out a still-held fn key before insertion.
    @Published var workingNote: String?
    @Published var engineStatusText = "Engine unavailable"
    @Published var engineReady = false
    @Published var appPage: AppPage = .timeline
    private var mainWindow: NSWindow?
    @Published var soundsEnabled = true
    @Published var streamInsert = false
    /// Stream audio to the engine while the key is held so transcription and
    /// cleanup happen during the hold and release only types.
    @Published var liveDictation = true
    @Published var keepWarm = true
    @Published var whisperMode = false
    @Published var pillPersistent = true
    @Published var pillEdge: PillEdge = .bottom
    @Published var pillOffset: Double = 0.5
    @Published var pillStyle: PillStyle = .glow
    @Published var pillSize: PillSize = .medium
    @Published var pillTint: PillTint = .cyan
    @Published var lastRow: HistoryRow?
    @Published var detectedMeeting: DetectedMeeting?
    /// The Obsidian vault Quick note writes its daily note into. Empty means
    /// no vault is chosen and notes stay in `~/.undertone/quicknotes`.
    @Published var obsidianVaultPath: String?
    /// Whether the meeting nudge may appear at all. Settings owns this.
    @Published var detectCallsEnabled = MeetingDetectionSettings.isEnabled()
    /// How much of the nudge card's 20 s is left, 1 down to 0. Hovering the
    /// card pauses the count.
    @Published private(set) var nudgeFraction: Double = 1
    @Published var configError: String?
    @Published var learnedSuggestions: [LearnedSuggestion] = []
    /// Moves after each learning call that may have changed the dictionary
    /// file, so an open Dictionary screen reloads its rows.
    @Published private(set) var dictionaryRevision = 0
    @Published var learnFromCorrections = false
    /// Medium and High tidy brain dumps: false starts, repeats, and spoken
    /// corrections. The engine keeps the raw transcript in History.
    @Published var tidySpeech = TidySpeechSetting.defaultValue
    @Published var nightlyReview = NightlyReviewSetting.defaultValue
    @Published private(set) var pendingLearningActionID: Int?
    @Published private(set) var pendingLearningTerm: String?
    @Published private(set) var permissionSnapshot = PermissionSnapshot.current()
    @Published var permissionRequestMessage: String?
    @Published private(set) var shortcutTapActive = false
    @Published private(set) var lastShortcutSeen: ShortcutSighting?
    /// Whether the hold key has latched into lock mode. Drives the lock
    /// glyph on the pill.
    @Published private(set) var dictationLocked = false
    /// Bundle id to style text, the engine's `app_prompt_variants`.
    @Published var appPromptVariants: [String: String] = ToneCatalog.defaults
    /// A double tap of the hold key locks dictation on.
    @Published var doubleTapLock = true
    @Published private(set) var engineHealth = EngineHealth()
    /// The last error came from a failed insertion whose text is saved, so
    /// Insert again (⌥⇧V) can retry it.
    @Published private(set) var errorOffersRetry = false
    /// The History row the 60% guard last kept raw, for the Why? button.
    @Published private(set) var lastGuardRowID: Int?
    /// The History row the History screen should select when it opens.
    @Published var historyFocusRowID: Int?
    /// The meeting session the Meetings screen should select when opened from
    /// the pill, so recovery controls stay reachable even if another session
    /// was previously selected.
    @Published var meetingFocusSessionID: String?
    /// Set by Hide for an hour. The nub stays away until then; dictation
    /// and meeting states still show.
    @Published private(set) var pillHiddenUntil: Date?
    private var pillHovered = false
    private var pillUnhideTask: Task<Void, Never>?
    let previewMode: Bool
    private var target: TargetSnapshot?
    // The target captured before an Undertone window takes focus. It remains
    // separate from the target of the most recent insertion for history actions.
    private var externalTarget: TargetSnapshot?
    private var lastInsertTarget: TargetSnapshot?
    private var lastInsertedText: String?
    private var lastInsertedRawText: String?
    private var lastInsertedRowID: Int?
    private var statusTask: Task<Void, Never>?
    private var pillResetTask: Task<Void, Never>?
    private var inputMonitoringUnavailable = false
    private var accessibilityUnavailable = false
    private var insertionInFlight = false
    private var learningUndoInFlight = false
    private var learningRecoveryPending = false
    private var learningReconciliationInFlight = false
    private var unresolvedLearningClientToken: String?
    private var unresolvedLearningFallback: PersistedLearningFallback?
    private var meetingsObservation: AnyCancellable?
    private var meetingStateObservation: AnyCancellable?
    private var meetingErrorObservation: AnyCancellable?
    private var detectionObservation: AnyCancellable?
    private var nudgeTask: Task<Void, Never>?
    private var deferredMeetingNudge: DetectedMeeting?
    private var nudgeHovered = false
    private var meetingElapsedTask: Task<Void, Never>?
    /// The meeting error text the pill last showed while capture runs. A
    /// failing chunk sets the same text every 250 ms; the pill shows it once.
    private var lastSurfacedRecordingError: String?
    /// Set by the app delegate, which owns the Quick note panel.
    var onQuickNoteToggle: (() -> Void)?
    /// Test seams. Production keeps the defaults: real sleeps, the real
    /// window, the real microphone recorder and the real focused element.
    var pillSleep: @MainActor @Sendable (Duration) async throws -> Void = { duration in
        try await Task.sleep(for: duration)
    }
    var onShowAppForTesting: ((AppPage?) -> Void)?
    var startDictationRecorderForTesting: (() throws -> URL)?
    var stopDictationRecorderForTesting: (() -> (url: URL?, seconds: Double))?
    var snapshotTargetForTesting: (() -> TargetSnapshot)?
    private var watchdogTask: Task<Void, Never>?
    private var workingTask: Task<Void, Never>?
    private var workToken: UUID?
    private var lockEscapeMonitors: [Any] = []
    private var powerMonitor: PowerStateMonitor?
    private var meetingDetector: MeetingAppDetector?
    private var streamInsertSession: StreamInsertSession?
    /// The live session for the recording in progress, nil while idle or in
    /// command mode.
    private var liveFeeder: LiveDictationFeeder?
    /// Same subsystem and category as the detector, so one log stream shows
    /// the detection and the dock's reaction to it side by side.
    nonisolated private static let log = Logger(subsystem: "com.undertone.app", category: "meeting")
    nonisolated private static let liveLog = Logger(subsystem: "com.undertone.app", category: "live")
    private static let unresolvedLearningTokenKey = "Undertone.unresolvedLearningClientToken"
    private static let unresolvedLearningRequestKey = "Undertone.unresolvedLearningRequest"
    /// Matches the engine's default `min_speech_seconds` gate.
    private static let minimumRecordedSeconds = 0.4
    private static let workingTimeout: Duration = .seconds(25)
    /// Longest time to wait for a physically held fn/F13 key to release
    /// before inserting anyway. macOS drops keystrokes typed while fn is
    /// still down, so lock-mode dictations must wait this out first.
    private static let holdKeyReleaseTimeout: Duration = .milliseconds(1500)
    /// Extra settle time after the hold key releases (or the wait times
    /// out) before insertion, so the modifier state has finished changing.
    private static let holdKeyReleaseSettleDelay: Duration = .milliseconds(60)
    /// How long the wait must run before the pill shows a note explaining
    /// why insertion has not happened yet.
    private static let holdKeyReleaseNoteDelay: Duration = .milliseconds(300)

    @MainActor private final class StreamInsertSession {
        let target: TargetSnapshot
        var committed = ""
        var firstKeystroke: UInt64?
        var lastKeystroke: UInt64?
        var failure: InsertOutcome?
        var holdAwaited = false

        init(target: TargetSnapshot) {
            self.target = target
        }
    }

    init(socketPath: String? = nil, previewMode: Bool = false, manifestURL: URL? = nil) {
        let configured = socketPath ?? ProcessInfo.processInfo.environment["UNDERTONE_SOCKET"]
        engine = EngineClient(path: configured ?? NSString(string: "~/.undertone/engine.sock").expandingTildeInPath)
        self.previewMode = previewMode
        editWatcher = EditWatcher(inserter: inserter)
        let socket = configured ?? NSString(string: "~/.undertone/engine.sock").expandingTildeInPath
        meetings = MeetingModel(engine: EngineClient(path: socket), assistantEngine: EngineClient(path: socket),
                                previewMode: previewMode, manifestURL: manifestURL)
        meetingsObservation = meetings.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        if let data = UserDefaults.standard.data(forKey: Self.unresolvedLearningRequestKey),
           let request = try? JSONDecoder().decode(PersistedLearningRequest.self, from: data),
           request.isValid {
            unresolvedLearningClientToken = request.token
            unresolvedLearningFallback = request.fallback
        } else {
            UserDefaults.standard.removeObject(forKey: Self.unresolvedLearningRequestKey)
            unresolvedLearningClientToken = UserDefaults.standard.string(forKey: Self.unresolvedLearningTokenKey)
        }
        meetings.canStartMeeting = { [weak self] in
            guard let self else { return false }
            switch self.pillState {
            case .listening, .working: return false
            default: return true
            }
        }
        if previewMode {
            slowerOnBattery = PreviewFixtures.slowerOnBattery
            detectedMeeting = PreviewFixtures.detectedMeeting
            engineHealth = PreviewFixtures.engineHealth
            lastRow = PreviewFixtures.rows.first
            pillState = .working
        }
    }

    nonisolated static func hasCommandSelection(_ selectedText: String?) -> Bool {
        guard let selectedText else { return false }
        return !selectedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    nonisolated static func hasEditableCommandSelection(
        _ selectedText: String?, selectedRange: CFRange?, axSettable: Bool
    ) -> Bool {
        guard axSettable, let selectedRange, selectedRange.location >= 0, selectedRange.length > 0 else { return false }
        return hasCommandSelection(selectedText)
    }

    nonisolated static func commandSelectionWithinLimit(_ selectedText: String) -> Bool {
        selectedText.utf8.count <= 1_048_576
    }

    nonisolated static func commandInstructionWithinLimit(_ instruction: String) -> Bool {
        instruction.utf8.count <= 4_096
    }

    nonisolated static func canShowLearningNotice(for state: PillState) -> Bool {
        switch state {
        case .idle, .notice:
            return true
        case .listening, .working, .inserted, .guarded, .error, .recording, .meetingStatus, .meetingError, .meetingDetected:
            return false
        }
    }

    nonisolated static func learningNotice(for term: String) -> String {
        "Learned \(term) · Undo"
    }

    nonisolated static func learningClientToken() -> String {
        UUID().uuidString
    }

    nonisolated static func learningReconciliationPolicy(
        status: String?, actionStatus: String?, actionID: Int?, term: String?
    ) -> LearningReconciliationPolicy {
        if status == "not_found" { return .notFound }
        guard status == "learned", let actionID, let term, !term.isEmpty else { return .clear }
        switch actionStatus {
        case "active":
            return .active(actionID: actionID, term: term)
        case "superseded", "undone":
            return learningUndoReceipt(status: actionStatus, term: term).map(LearningReconciliationPolicy.receipt) ?? .clear
        default:
            return .clear
        }
    }

    nonisolated static func isLearningNotice(_ state: PillState, term: String) -> Bool {
        guard case .notice(let message) = state else { return false }
        return message == learningNotice(for: term)
    }

    nonisolated static func shouldDeferMeetingNudge(for state: PillState, pendingLearningTerm: String?) -> Bool {
        if case .meetingError = state { return true }
        if preservesDeferredMeetingNudge(state) { return true }
        guard let pendingLearningTerm else { return false }
        return isLearningNotice(state, term: pendingLearningTerm)
    }

    nonisolated static func preservesDeferredMeetingNudge(_ state: PillState) -> Bool {
        guard case .notice(let message) = state else { return false }
        return message.hasPrefix("Undid learning ")
            || message.hasPrefix("Kept newer dictionary entry for ")
            || message.hasPrefix("Kept newer learning for ")
            || message.hasPrefix("Learning for ") && message.hasSuffix(" was already undone")
            || message.hasSuffix(" was already removed")
    }

    nonisolated static func learningUndoReceipt(status: String?, term: String) -> String? {
        switch status {
        case "removed":
            return "Undid learning \(term)"
        case "superseded":
            return "Kept newer dictionary entry for \(term)"
        case "preserved":
            return "Kept newer learning for \(term)"
        case "undone":
            return "Learning for \(term) was already undone"
        case "absent":
            return "\(term) was already removed"
        default:
            return nil
        }
    }

    nonisolated static func shouldShowDeferredMeetingNudge(
        current: DetectedMeeting?, deferred: DetectedMeeting?, enabled: Bool,
        persistent: Bool, ignored: Bool, busy: Bool, pillIsIdle: Bool
    ) -> Bool {
        guard let current, let deferred, current == deferred else { return false }
        return shouldShowNudge(enabled: enabled, persistent: persistent, ignored: ignored,
                               busy: busy, pillIsIdle: pillIsIdle)
    }

    nonisolated static func canBeginLearningUndo(actionID: Int?, inFlight: Bool) -> Bool {
        actionID != nil && !inFlight
    }

    nonisolated static func shouldKeepLearningActionAfterRollback(rollbackSucceeded: Bool) -> Bool {
        !rollbackSucceeded
    }

    nonisolated static func canShowLearningRecoveryNotice(for state: PillState) -> Bool {
        if case .idle = state { return true }
        return false
    }

    nonisolated static func canSupersedeLearningRecovery(_ recoveryPending: Bool) -> Bool {
        !recoveryPending
    }

    nonisolated static func shouldKeepLearningRecoveryAfterReshowing(inFlight: Bool) -> Bool {
        inFlight
    }

    nonisolated static func shouldPreserveLearningRecoveryWhileShowingNotice(
        state: PillState, nextState: PillState, actionID: Int?, term: String?, recoveryPending: Bool
    ) -> Bool {
        guard case .notice = nextState else { return false }
        if recoveryPending { return true }
        guard actionID != nil, let term else { return false }
        return isLearningNotice(state, term: term)
    }

    nonisolated static func shouldFallbackForPendingLearning(actionID: Int?, unresolvedToken: String? = nil) -> Bool {
        actionID != nil || unresolvedToken != nil
    }

    nonisolated static func canBeginLearningReconciliation(
        tokenPresent: Bool, inFlight: Bool
    ) -> Bool {
        tokenPresent && !inFlight
    }

    nonisolated static func commandSidecarPayload(selectedText: String, instruction: String) -> [String: String] {
        ["kind": "command", "raw_text": selectedText, "instruction_text": instruction]
    }

    func start() {
        recorder.levelHandler = { [weak self] level in
            guard let self, case .listening = self.pillState else { return }
            self.pillState = .listening(level: level)
        }
        recorder.errorHandler = { [weak self] error in
            guard let self else { return }
            _ = self.recorder.stop()
            self.discardLiveFeeder()
            self.commandMode = false
            self.showTransientError("Recording failed: \(error.localizedDescription)")
        }
        // The microphone went away mid-recording with nothing to take over.
        // Finish with the audio captured so far rather than dropping it. A
        // locked recording ends through the hotkey so its lock clears too.
        recorder.inputLostHandler = { [weak self] in
            guard let self, case .listening = self.pillState else { return }
            if self.hotkey.isLocked { self.hotkey.stopByEscape() } else { self.endDictation() }
        }
        hotkey.onStart = { [weak self] in self?.beginDictation() }
        hotkey.onStop = { [weak self] in self?.endDictation() }
        hotkey.onLockChange = { [weak self] locked in self?.dictationLocked = locked }
        installLockEscapeMonitors()
        hotkey.onDiagnosticsChange = { [weak self] tapActive, lastSeen in
            self?.shortcutTapActive = tapActive
            self?.lastShortcutSeen = lastSeen
        }
        hotkey.onShortcut = { [weak self] key in
            switch key {
            case "v": self?.insertLast()
            case "z": self?.insertLast(raw: true)
            case "c": self?.copyLast()
            case "m":
                self?.showApp(.meetings)
                self?.meetings.start()
            default: break
            }
        }
        hotkey.onOptionShortcut = { [weak self] key in
            switch key {
            case "m": self?.toggleMeetingCapture()
            case "s": self?.toggleQuickNote()
            default: break
            }
        }
        bindMeetingObservations()
        refreshPermissionsAndHotkey()
        if accessibilityUnavailable { statusText = "Accessibility permission required" }
        else if inputMonitoringUnavailable { statusText = "Input Monitoring permission required" }
        Task { await refreshStatus() }
        statusTask?.cancel()
        statusTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                await self.refreshStatus()
                try? await Task.sleep(for: .seconds(5))
            }
        }
        Task {
            guard let response = try? await engine.request(op: "config.get"), let config = response.config else { return }
            if case .string(let value) = config["cleanup_level"] { cleanupLevel = value }
            if case .bool(let value) = config["sounds"] { soundsEnabled = value }
            if case .bool(let value) = config["stream_insert"] { streamInsert = value }
            if case .bool(let value) = config["live_dictation"] { liveDictation = value }
            if case .bool(let value) = config["whisper_mode"] { whisperMode = value }
            learnFromCorrections = CorrectionLearningSetting.value(from: config)
            tidySpeech = TidySpeechSetting.value(from: config)
            nightlyReview = NightlyReviewSetting.value(from: config)
            if case .bool(let value) = config["pill_persistent"] { pillPersistent = value }
            applyPillLook(config)
            if case .string(let value) = config["pill_edge"], let edge = PillEdge(rawValue: value) { pillEdge = edge }
            if case .number(let value) = config["pill_offset"] { pillOffset = value }
            if case .string(let value) = config["obsidian_vault_path"] { obsidianVaultPath = value }
            if case .bool(let value) = config["double_tap_lock"] {
                doubleTapLock = value
                hotkey.doubleTapLockEnabled = value
            }
            if case .object(let value) = config["app_prompt_variants"] {
                appPromptVariants = value.compactMapValues { if case .string(let text) = $0 { return text } else { return nil } }
            }
        }
        Task { await refreshLearnedSuggestions() }
        Task { await meetings.loadSessions() }
        startPowerMonitor()
        startMeetingDetector()
    }

    /// Subscribes the pill lifecycle to `MeetingModel`'s published state and
    /// error streams. Called from `start()` and directly by synthetic tests.
    func bindMeetingObservations() {
        detectionObservation = $detectedMeeting.sink { [weak self] detected in
            MainActor.assumeIsolated { self?.detectionChanged(detected) }
        }
        meetingStateObservation = meetings.$state.sink { [weak self] state in
            MainActor.assumeIsolated { self?.meetingStateChanged(state) }
        }
        meetingErrorObservation = meetings.$errorMessage.dropFirst().sink { [weak self] message in
            MainActor.assumeIsolated { self?.meetingErrorMessageChanged(message) }
        }
    }

    func refreshPermissions() {
        refreshPermissionsAndHotkey()
        if permissionSnapshot.microphoneGranted {
            permissionRequestMessage = nil
        }
        guard !previewMode else { return }
        Task { await refreshStatus() }
    }

    /// Diagnostic label for the tap location, shown next to the "Global
    /// shortcuts" status line in Settings.
    var hotkeyTapLevel: String { hotkey.tapLevel }

    /// Copies the in-memory ring buffer of recent hotkey tap log lines to
    /// the clipboard. An explicit user action, so it is exempt from the
    /// no-clipboard-for-dictation rule.
    func copyHotkeyTapLog() {
        guard !previewMode else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(hotkey.tapLogText, forType: .string)
    }

    func requestMicrophonePermission() {
        guard !previewMode else { return }
        permissionRequestMessage = nil
        AVAudioApplication.requestRecordPermission { [weak self] granted in
            Task { @MainActor in
                guard let self else { return }
                self.permissionRequestMessage = granted
                    ? "Microphone permission granted."
                    : "Microphone permission was not granted."
                self.refreshPermissions()
            }
        }
    }

    func stop() {
        statusTask?.cancel()
        statusTask = nil
        pillResetTask?.cancel()
        pillResetTask = nil
        nudgeTask?.cancel()
        nudgeTask = nil
        deferredMeetingNudge = nil
        meetingElapsedTask?.cancel()
        meetingElapsedTask = nil
        powerMonitor?.stop()
        powerMonitor = nil
        meetingDetector?.stop()
        meetingDetector = nil
        removeLockEscapeMonitors()
        hotkey.stop()
        editWatcher.cancel()
        _ = recorder.stop()
        discardLiveFeeder()
    }

    /// Forgets the live session of a recording that will not be processed.
    private func discardLiveFeeder() {
        guard let feeder = liveFeeder else { return }
        liveFeeder = nil
        recorder.sampleHandler = nil
        Task { await feeder.cancel() }
    }

    /// Escape ends a locked recording and proceeds to transcription, the
    /// same as a single tap of the hold key while locked. A local monitor
    /// catches Escape inside the app; a global monitor catches it while
    /// another app is frontmost, since the pill panel never becomes key.
    /// Mirrors `DraggablePillPanel`'s drag-cancel Escape monitors.
    private func installLockEscapeMonitors() {
        guard lockEscapeMonitors.isEmpty else { return }
        if let local = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { [weak self] event in
            guard event.keyCode == 53 else { return event }
            let consumed = MainActor.assumeIsolated { [weak self] () -> Bool in
                guard let self, self.hotkey.isLocked else { return false }
                self.hotkey.stopByEscape()
                return true
            }
            return consumed ? nil : event
        }) {
            lockEscapeMonitors.append(local)
        }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: { [weak self] event in
            guard event.keyCode == 53 else { return }
            MainActor.assumeIsolated { [weak self] in
                guard let self, self.hotkey.isLocked else { return }
                self.hotkey.stopByEscape()
            }
        }) {
            lockEscapeMonitors.append(global)
        }
    }

    private func removeLockEscapeMonitors() {
        for monitor in lockEscapeMonitors { NSEvent.removeMonitor(monitor) }
        lockEscapeMonitors = []
    }

    func beginDictation() {
        guard !insertionInFlight else { return }
        guard !meetings.state.isRecording else {
            showTransientError("Stop meeting capture before dictating")
            return
        }
        switch pillState {
        case .idle, .inserted, .guarded, .error, .notice, .meetingDetected, .meetingStatus, .meetingError:
            break
        case .listening, .working, .recording:
            return
        }
        workingTask?.cancel()
        workToken = nil
        streamInsertSession = nil
        clearPendingLearningUnlessRecovering()
        cancelNudge()
        editWatcher.cancel()
        pillResetTask?.cancel()
        pillResetTask = nil
        workingNote = nil
        target = snapshotTargetForTesting?() ?? inserter.snapshot()
        let hasSelectionText = Self.hasCommandSelection(target?.selectedText)
        let hasSelectionRange = (target?.selectedRange?.length ?? 0) > 0
        if hasSelectionText || hasSelectionRange {
            guard let target,
                  Self.hasEditableCommandSelection(target.selectedText,
                                                   selectedRange: target.selectedRange,
                                                   axSettable: inserter.canReplaceSelection(target)) else {
                self.target = nil
                commandMode = false
                showTransientError("Selected text cannot be edited via Accessibility")
                return
            }
            guard Self.commandSelectionWithinLimit(target.selectedText ?? "") else {
                self.target = nil
                commandMode = false
                showTransientError("Selected text exceeds the 1 MiB UTF-8 limit")
                return
            }
            commandMode = true
        } else {
            commandMode = false
        }
        recorder.whisperMode = whisperMode
        let feeder: LiveDictationFeeder? = (liveDictation && !commandMode && !previewMode && startDictationRecorderForTesting == nil)
            ? LiveDictationFeeder(engine: engine)
            : nil
        if let feeder {
            recorder.sampleHandler = { @Sendable samples in feeder.push(samples) }
        } else {
            recorder.sampleHandler = nil
        }
        do {
            if let startDictationRecorderForTesting {
                _ = try startDictationRecorderForTesting()
            } else {
                _ = try recorder.start()
            }
            pillState = .listening(level: 0)
            if soundsEnabled { NSSound(named: "Tink")?.play() }
        } catch {
            recorder.sampleHandler = nil
            commandMode = false
            showTransientError("Microphone unavailable: \(error.localizedDescription)")
            return
        }
        if let feeder, let target { startLiveSession(feeder, target: target) }
    }

    /// Opens the engine's live session for the recording that just started,
    /// with the same app, context, and harvested terms the one-shot path
    /// sends after release. The dictionary is added engine-side.
    private func startLiveSession(_ feeder: LiveDictationFeeder, target: TargetSnapshot) {
        liveFeeder = feeder
        let context = AXContextReader.context(for: target)
        let harvestedTerms = AXContextReader.harvestedTerms(for: target)
        let fields: [String: JSONValue] = [
            "level": .string(cleanupLevel),
            "app": .string(target.bundleID ?? "unknown"),
            "vocab_extra": .array(harvestedTerms.map(JSONValue.string)),
            "context": .object([
                "before": .string(context.before), "after": .string(context.after), "selected": .string(context.selected),
            ]),
        ]
        Task { await feeder.begin(fields: fields) }
    }

    func endDictation() {
        guard case .listening = pillState else { return }
        let feeder = liveFeeder
        liveFeeder = nil
        // stop() flushes the last partial frame through the sample handler
        // before returning, so every sample is queued before finish runs.
        let stopped: URL?
        let recordedSeconds: Double
        if let stopDictationRecorderForTesting {
            let result = stopDictationRecorderForTesting()
            stopped = result.url
            recordedSeconds = result.seconds
        } else {
            stopped = recorder.stop()
            recordedSeconds = recorder.lastRecordedSeconds
        }
        recorder.sampleHandler = nil
        guard let path = stopped, let target else {
            if let feeder { Task { await feeder.cancel() } }
            commandMode = false
            showTransientError("Recording failed, no audio retained")
            return
        }
        guard recordedSeconds >= Self.minimumRecordedSeconds else {
            if let feeder { Task { await feeder.cancel() } }
            commandMode = false
            self.target = nil
            statusText = "No speech detected"
            pillState = restPillState()
            showPendingLearningRecoveryIfSafe()
            return
        }
        pillState = .working
        let token = UUID()
        workToken = token
        let task = Task { await self.process(audioPath: path, target: target, feeder: feeder, token: token) }
        startWatchdog(for: task, token: token)
    }

    private func startWatchdog(for task: Task<Void, Never>, token: UUID) {
        workingTask = task
        watchdogTask?.cancel()
        watchdogTask = Task { [weak self] in
            do { try await Task.sleep(for: Self.workingTimeout) } catch { return }
            guard !Task.isCancelled else { return }
            guard let self, self.workToken == token, case .working = self.pillState else { return }
            task.cancel()
            self.commandMode = false
            self.showTransientError("Cleanup took too long")
        }
    }

    private func checkActiveWork(_ token: UUID) throws {
        try Task.checkCancellation()
        guard workToken == token else { throw CancellationError() }
    }

    /// The cleanup time budget ends before typing starts. Paced delivery has
    /// its own focus/cancellation checks and must not be cut off by that timer.
    private func prepareForInsertion() {
        watchdogTask?.cancel()
        watchdogTask = nil
    }

    /// Waits for a physically held fn/F13 key to release before insertion.
    /// A lock-mode stop tap fires on the key-down; the key can still be
    /// physically down while transcription and cleanup run, and macOS drops
    /// keystrokes typed while it is. No-op if the key is already up (the
    /// ordinary hold-and-release path, where the release itself is what
    /// triggered `endDictation`). Always returns, even if the key never
    /// releases; a second dictation cannot start while this runs because
    /// `pillState` is `.working` for its whole duration, which blocks
    /// `beginDictation`.
    private func awaitHoldKeyRelease() async {
        guard hotkey.holdKeyIsDown else { return }
        let noteTask = Task { [weak self] in
            try? await Task.sleep(for: Self.holdKeyReleaseNoteDelay)
            guard !Task.isCancelled else { return }
            self?.workingNote = "Release fn to insert"
        }
        await HoldKeyReleaseWaiter.wait(timeout: Self.holdKeyReleaseTimeout) { [weak hotkey] signal in
            hotkey?.onHoldKeyReleased = signal
        }
        hotkey.onHoldKeyReleased = nil
        noteTask.cancel()
        workingNote = nil
        try? await Task.sleep(for: Self.holdKeyReleaseSettleDelay)
    }

    private func consumeStreamChunk(_ chunk: String, session: StreamInsertSession) async {
        guard streamInsertSession === session, !Task.isCancelled else { return }
        if session.failure != nil { return }
        if !session.holdAwaited {
            prepareForInsertion()
            await awaitHoldKeyRelease()
            guard streamInsertSession === session, !Task.isCancelled else { return }
            session.holdAwaited = true
            workingNote = "Inserting"
        }
        guard !Task.isCancelled else { return }
        let outcome = await inserter.appendStreamed(chunk, target: session.target)
        switch outcome {
        case .inserted:
            if session.firstKeystroke == nil {
                session.firstKeystroke = DispatchTime.now().uptimeNanoseconds
            }
            session.lastKeystroke = DispatchTime.now().uptimeNanoseconds
            session.committed += chunk
        case .failed:
            session.failure = StreamInsertion.failure(outcome, committed: session.committed)
        }
    }

    func refreshStatus() async {
        refreshPermissionsAndHotkey()
        guard !previewMode else { return }
        do {
            let response = try await engine.request(op: "status")
            engineHealth = EngineHealth(
                reachable: response.error == nil,
                whisper: response.whisper ?? "loading", cleanup: response.cleanup ?? "loading",
                model: response.model, high: response.high ?? "cold", highModel: response.highModel,
                keepAlive: response.keepAlive, errorMessage: response.errorMessage
            )
            if let error = response.error { setEngineStatus(error.message) }
            else if response.whisper == "error" || response.cleanup == "error" {
                setEngineStatus(response.errorMessage ?? "Engine error")
            } else if response.whisper == "warm" && response.cleanup == "warm" {
                setEngineStatus("Whisper and \(response.model ?? "cleanup") warm · ready")
            } else { setEngineStatus("Engine loading…") }
            await reconcileUnresolvedLearningIfAvailable()
        } catch {
            engineHealth = EngineHealth()
            setEngineStatus("Engine unavailable")
        }
    }

    private func persistUnresolvedLearning(token: String, fallback: PersistedLearningFallback) -> Bool {
        let request = PersistedLearningRequest(token: token, fallback: fallback)
        guard request.isValid, let data = try? JSONEncoder().encode(request) else { return false }
        unresolvedLearningClientToken = token
        unresolvedLearningFallback = fallback
        UserDefaults.standard.set(data, forKey: Self.unresolvedLearningRequestKey)
        UserDefaults.standard.removeObject(forKey: Self.unresolvedLearningTokenKey)
        return true
    }

    private func clearUnresolvedLearning() {
        unresolvedLearningClientToken = nil
        unresolvedLearningFallback = nil
        UserDefaults.standard.removeObject(forKey: Self.unresolvedLearningRequestKey)
        UserDefaults.standard.removeObject(forKey: Self.unresolvedLearningTokenKey)
    }

    private func handleLearningFallbackFailure(_ error: Error) {
        if let clientError = error as? EngineClientError, clientError.isRetryableRecoveryFailure {
            statusText = "Learning unavailable: suggestion fallback could not be saved"
            return
        }
        clearUnresolvedLearning()
        statusText = "Learning unavailable: correction could not be queued"
    }

    private func handleLearningLookupFailure(_ error: Error) {
        if let clientError = error as? EngineClientError, clientError.isRetryableRecoveryFailure {
            statusText = "Learning unavailable: response could not be resolved"
            return
        }
        clearUnresolvedLearning()
        statusText = "Learning unavailable: recovery request was rejected"
    }

    private func reconcileUnresolvedLearningIfAvailable() async {
        guard Self.canBeginLearningReconciliation(
            tokenPresent: unresolvedLearningClientToken != nil,
            inFlight: learningReconciliationInFlight
        ), let token = unresolvedLearningClientToken else { return }
        learningReconciliationInFlight = true
        defer { learningReconciliationInFlight = false }
        let response: EngineResponse
        do {
            response = try await engine.request(op: "learning.lookup", fields: [
                "client_token": .string(token),
            ])
        } catch {
            handleLearningLookupFailure(error)
            return
        }
        let policy = Self.learningReconciliationPolicy(
            status: response.status,
            actionStatus: response.learningActionStatus,
            actionID: response.learningActionID,
            term: response.term
        )
        switch policy {
        case .active(let actionID, let term):
            clearUnresolvedLearning()
            dictionaryRevision += 1
            pendingLearningActionID = actionID
            pendingLearningTerm = term
            learningRecoveryPending = true
            showPendingLearningRecoveryIfSafe()
        case .notFound:
            guard let fallback = unresolvedLearningFallback else {
                statusText = "Learning unavailable: correction details could not be recovered"
                clearUnresolvedLearning()
                return
            }
            do {
                try await proposeEdit(
                    candidate: fallback.candidate,
                    rowID: fallback.rowID,
                    appBundleID: fallback.appBundleID
                )
                clearUnresolvedLearning()
            } catch {
                handleLearningFallbackFailure(error)
            }
        case .receipt(let message):
            clearUnresolvedLearning()
            if Self.canShowLearningNotice(for: pillState) {
                showNotice(message, hold: FlowBarMetrics.transientHold)
            }
        case .clear:
            statusText = "Learning unavailable: unexpected resolution"
            clearUnresolvedLearning()
        }
    }

    private func process(audioPath: URL, target: TargetSnapshot, feeder: LiveDictationFeeder? = nil, token: UUID) async {
        defer {
            if workToken == token {
                watchdogTask?.cancel()
                watchdogTask = nil
                workingTask = nil
                streamInsertSession = nil
                workToken = nil
            }
        }
        do {
            try checkActiveWork(token)
            let commandMode = Self.hasCommandSelection(target.selectedText)
            let selectedText = target.selectedText ?? ""
            let context = AXContextReader.context(for: target)
            let harvestedTerms = commandMode ? [] : AXContextReader.harvestedTerms(for: target)
            let knownTerms: Set<String> = commandMode
                ? []
                : Set((try? await engine.request(op: "dictionary.list"))?.terms?.map { $0.lowercased() } ?? [])
            try checkActiveWork(token)
            if let feeder {
                if commandMode {
                    await feeder.cancel()
                } else if case .finished = try await processLive(
                    feeder: feeder, audioPath: audioPath, target: target, knownTerms: knownTerms, token: token
                ) {
                    return
                }
            }
            let transcript = try await engine.request(op: "transcribe", fields: [
                "audio_path": .string(audioPath.path), "vocab_extra": .array(harvestedTerms.map(JSONValue.string))
            ])
            let raw = transcript.raw ?? ""
            if !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                try? retainRawTranscript(kind: commandMode ? "command" : "dictation",
                                         rawText: commandMode ? selectedText : raw,
                                         instructionText: commandMode ? raw : nil, alongside: audioPath)
            }
            try checkActiveWork(token)
            guard transcript.noSpeech != true, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                statusText = "No speech detected"
                self.commandMode = false
                pillState = restPillState()
                showPendingLearningRecoveryIfSafe()
                return
            }
            if commandMode {
                guard Self.commandInstructionWithinLimit(raw) else {
                    self.commandMode = false
                    showTransientError("Command instruction exceeds the 4 KiB UTF-8 limit")
                    return
                }
            }
            let app = target.bundleID ?? "unknown"
            let sttMS = transcript.sttMS ?? 0
            let audioSeconds = audioSeconds(audioPath)
            let historyRaw = commandMode ? selectedText : raw
            let recorded = try await engine.request(op: "history.record", fields: [
                "kind": .string(commandMode ? "command" : "dictation"),
                "raw_text": .string(historyRaw), "instruction_text": commandMode ? .string(raw) : .null,
                "clean_text": .string(""),
                "stt_ms": .number(sttMS), "llm_ms": .number(0),
                "insert_ms": .number(0), "total_ms": .number(sttMS),
                "insert_mode": .string("skipped"), "audio_seconds": .number(audioSeconds),
                "app_bundle_id": .string(app), "guard_fired": .bool(false),
                "model": .null, "audio_path": .string(audioPath.path)
            ])
            try checkActiveWork(token)
            guard let rowID = recorded.rowID else {
                throw EngineClientError.protocolViolation("history.record did not return row_id")
            }
            let result: EngineResponse
            let usedStreamInsert = !commandMode && StreamInsertion.enabled(requested: streamInsert, bundleID: target.bundleID)
            if commandMode {
                result = try await engine.request(op: "command", fields: [
                    "selected": .string(selectedText), "instruction": .string(raw)
                ])
            } else if usedStreamInsert {
                let session = StreamInsertSession(target: target)
                streamInsertSession = session
                let cleanFields: [String: JSONValue] = [
                    "raw": .string(raw), "level": .string(cleanupLevel), "app": .string(app),
                    "context": .object(["before": .string(context.before), "after": .string(context.after), "selected": .string(context.selected)])
                ]
                result = try await engine.requestStream(op: "clean.stream", fields: cleanFields) { chunk in
                    await self.consumeStreamChunk(chunk, session: session)
                }
            } else {
                result = try await engine.request(op: "clean", fields: [
                    "raw": .string(raw), "level": .string(cleanupLevel), "app": .string(app),
                    "context": .object(["before": .string(context.before), "after": .string(context.after), "selected": .string(context.selected)])
                ])
            }
            let text = commandMode
                ? (result.rewrite ?? "")
                : ([result.clean, result.cleanText]
                    .compactMap { $0 }
                    .first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) ?? "")
            let guardFired = commandMode ? false : (result.guardFired ?? false)
            let streamCutShort = result.streamTruncated == true || result.streamInterrupted == true
            let keptRaw = !commandMode && guardFired
                && (result.model == nil || result.model?.isEmpty == true || streamCutShort)
            let llmMS = result.llmMS ?? 0
            _ = try await engine.request(op: "history.complete", fields: [
                "row_id": .number(Double(rowID)), "clean_text": .string(text),
                "model": result.model.map(JSONValue.string) ?? .null,
                "guard_fired": .bool(guardFired), "llm_ms": .number(llmMS)
            ])
            try checkActiveWork(token)
            if let latest = try? await engine.request(op: "history.last") {
                try checkActiveWork(token)
                lastRow = latest.row
            }
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                self.commandMode = false
                workingNote = nil
                showTransientError("Cleanup returned no text; original retained")
                return
            }
            let outcome: InsertOutcome
            let insertMS: Double
            let chunksSent = result.chunksSent ?? 0
            try checkActiveWork(token)
            prepareForInsertion()
            if commandMode || !usedStreamInsert || chunksSent == 0 {
                await awaitHoldKeyRelease()
                let insertStart = DispatchTime.now().uptimeNanoseconds
                outcome = await inserter.insert(text, target: target, axOnly: commandMode)
                insertMS = Double(DispatchTime.now().uptimeNanoseconds &- insertStart) / 1_000_000
            } else {
                let session = streamInsertSession ?? StreamInsertSession(target: target)
                let streamed = await insertStreamRemainder(text, target: target, session: session)
                outcome = streamed.outcome
                insertMS = streamed.insertMS
            }
            await completeDictation(
                rowID: rowID, text: text, rawForUndo: commandMode ? selectedText : raw, outcome: outcome,
                sttMS: sttMS, llmMS: llmMS, insertMS: insertMS, keptRaw: keptRaw, commandMode: commandMode,
                target: target, knownTerms: knownTerms, token: token
            )
        } catch is CancellationError {
            // The watchdog already reported the timeout and reset the pill.
        } catch {
            guard workToken == token, !Task.isCancelled else { return }
            commandMode = false
            showTransientError(error.localizedDescription)
        }
    }

    private enum LiveOutcome {
        case finished
        /// Nothing was typed and the one-shot path should run instead.
        case useOneShot
    }

    /// The live path. The engine transcribed and cleaned most of the recording
    /// while the key was held, so release types the committed text as soon
    /// as the engine confirms it, waits only for the short tail, and types the
    /// rest. Throws after text was typed; before that, a failure means the
    /// one-shot path runs on the retained audio instead.
    private func processLive(feeder: LiveDictationFeeder, audioPath: URL, target: TargetSnapshot,
                             knownTerms: Set<String>, token: UUID) async throws -> LiveOutcome {
        try checkActiveWork(token)
        let session = StreamInsertSession(target: target)
        streamInsertSession = session
        let typeEarly = StreamInsertion.enabled(requested: streamInsert, bundleID: target.bundleID)
        let result: EngineResponse
        do {
            result = try await feeder.finish(audioPath: audioPath) { chunk in
                if typeEarly { await self.consumeStreamChunk(chunk, session: session) }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try checkActiveWork(token)
            streamInsertSession = nil
            guard StreamInsertion.canUseOneShotFallback(committed: session.committed, failure: session.failure) else {
                throw error
            }
            Self.liveLog.notice("live dictation unavailable, using the one-shot path: \(error.localizedDescription, privacy: .public)")
            return .useOneShot
        }
        // Notice level persists in the unified log, so `log show --predicate
        // 'subsystem == "com.undertone.app" AND category == "live"'` can show
        // which path a dictation took hours later. Numbers only, no text.
        Self.liveLog.notice("live dictation: release \(Int(result.liveReleaseMS ?? 0)) ms, units \(result.liveUnits ?? 0), fallback \(result.liveFallback ?? "none", privacy: .public)")
        let raw = result.raw ?? ""
        guard result.noSpeech != true, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            try checkActiveWork(token)
            statusText = "No speech detected"
            self.commandMode = false
            pillState = restPillState()
            showPendingLearningRecoveryIfSafe()
            return .finished
        }
        try? retainRawTranscript(kind: "dictation", rawText: raw, instructionText: nil, alongside: audioPath)
        let app = target.bundleID ?? "unknown"
        let sttMS = result.sttMS ?? 0
        let llmMS = result.llmMS ?? 0
        let text = result.clean ?? ""
        let guardFired = result.guardFired ?? false
        let keptRaw = guardFired
            && (result.model == nil || result.model?.isEmpty == true || result.streamInterrupted == true)
        let recorded = try await engine.request(op: "history.record", fields: [
            "kind": .string("dictation"),
            "raw_text": .string(raw), "instruction_text": .null,
            "clean_text": .string(text),
            "stt_ms": .number(sttMS), "llm_ms": .number(llmMS),
            "insert_ms": .number(0), "total_ms": .number(sttMS + llmMS),
            "insert_mode": .string("skipped"), "audio_seconds": .number(audioSeconds(audioPath)),
            "app_bundle_id": .string(app), "guard_fired": .bool(guardFired),
            "model": result.model.map(JSONValue.string) ?? .null, "audio_path": .string(audioPath.path)
        ])
        guard let rowID = recorded.rowID else {
            throw EngineClientError.protocolViolation("history.record did not return row_id")
        }
        try checkActiveWork(token)
        if let latest = try? await engine.request(op: "history.last") {
            try checkActiveWork(token)
            lastRow = latest.row
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            self.commandMode = false
            workingNote = nil
            showTransientError("Cleanup returned no text; original retained")
            return .finished
        }
        let outcome: InsertOutcome
        let insertMS: Double
        try checkActiveWork(token)
        prepareForInsertion()
        if session.committed.isEmpty, session.failure == nil {
            // Nothing was typed during finish (no committed units, or typing
            // as it streams is off), so the whole text goes in at once.
            await awaitHoldKeyRelease()
            let insertStart = DispatchTime.now().uptimeNanoseconds
            outcome = await inserter.insert(text, target: target, axOnly: false)
            insertMS = Double(DispatchTime.now().uptimeNanoseconds &- insertStart) / 1_000_000
        } else {
            let streamed = await insertStreamRemainder(text, target: target, session: session)
            outcome = streamed.outcome
            insertMS = streamed.insertMS
        }
        await completeDictation(
            rowID: rowID, text: text, rawForUndo: raw, outcome: outcome, sttMS: sttMS, llmMS: llmMS,
            insertMS: insertMS, keptRaw: keptRaw, commandMode: false, target: target, knownTerms: knownTerms, token: token
        )
        return .finished
    }

    /// Types whatever the final text adds beyond the streamed prefix and
    /// settles the session's outcome and keystroke timing.
    private func insertStreamRemainder(_ text: String, target: TargetSnapshot,
                                       session: StreamInsertSession) async -> (outcome: InsertOutcome, insertMS: Double) {
        if session.failure == nil {
            if let rest = StreamInsertion.remainder(clean: text, committed: session.committed) {
                if !rest.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, Task.isCancelled {
                    session.failure = StreamInsertion.failure(.failed(.cancelled), committed: session.committed)
                } else if !rest.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let remOutcome = await inserter.appendStreamed(rest, target: target)
                    if case .inserted = remOutcome {
                        if session.firstKeystroke == nil {
                            session.firstKeystroke = DispatchTime.now().uptimeNanoseconds
                        }
                        session.lastKeystroke = DispatchTime.now().uptimeNanoseconds
                        session.committed += rest
                    } else {
                        session.failure = StreamInsertion.failure(remOutcome, committed: session.committed)
                    }
                }
            } else {
                InsertionController.logStreamPrefixMismatch(bundleID: target.bundleID)
                session.failure = .failed(.prefixMismatch)
            }
        }
        let outcome: InsertOutcome
        if let failure = session.failure {
            outcome = failure
        } else if !session.committed.isEmpty {
            outcome = .inserted(.type)
        } else {
            outcome = .failed(.emptyText)
        }
        let insertMS: Double
        if let first = session.firstKeystroke, let last = session.lastKeystroke {
            insertMS = Double(last &- first) / 1_000_000
        } else {
            insertMS = 0
        }
        if streamInsertSession === session { workingNote = nil }
        return (outcome, insertMS)
    }

    /// The end of every dictation: undo state, the edit watcher, the history
    /// row's insertion fields, and the pill's receipt.
    private func completeDictation(rowID: Int, text: String, rawForUndo: String, outcome: InsertOutcome,
                                   sttMS: Double, llmMS: Double, insertMS: Double, keptRaw: Bool,
                                   commandMode: Bool, target: TargetSnapshot, knownTerms: Set<String>, token: UUID) async {
        let total = sttMS + llmMS + insertMS
        // Per-row persistence belongs to the completed operation even when
        // its UI work is stale. Only the current token may change app state.
        var historyUpdateFailed = false
        do {
            _ = try await engine.request(op: "history.update", fields: [
                "row_id": .number(Double(rowID)),
                "insert_mode": .string(outcome.historyValue),
                "insert_ms": .number(insertMS),
                "total_ms": .number(total),
            ])
        } catch { historyUpdateFailed = true }
        guard workToken == token, !Task.isCancelled else { return }
        if !outcome.isFailure {
            lastInsertTarget = target
            lastInsertedText = text
            lastInsertedRawText = rawForUndo
            lastInsertedRowID = rowID
            if !commandMode {
                editWatcher.start(rowID: rowID, produced: text, target: target, knownTerms: knownTerms) { [weak self] candidate, edited, receipt in
                    self?.handleEdit(candidate: candidate, editedText: edited, receipt: receipt)
                }
            }
        }
        let latest = try? await engine.request(op: "history.last")
        guard workToken == token, !Task.isCancelled else { return }
        self.commandMode = false
        if let latest { lastRow = latest.row }
        lastGuardRowID = keptRaw ? rowID : nil
        // Undertone never types into itself. Talking over its own window, as the
        // last setup step asks, still worked: the words are in lastRow.
        let overOwnWindow = target.bundleID != nil && target.bundleID == Bundle.main.bundleIdentifier
        if case .failed(let reason) = outcome, !overOwnWindow {
            statusText = historyUpdateFailed
                ? "Insertion failed, history update unknown"
                : Self.failureMessage(reason)
            showTransientError(Self.pillFailureMessage(reason, appName: ToneCatalog.appName(for: target.bundleID)),
                               retry: Self.canRetryInsertion(reason, commandMode: commandMode))
        } else if historyUpdateFailed {
            statusText = "Inserted, history update unknown"
            showTransientState(keptRaw ? .guarded(totalMS: total) : .inserted(totalMS: total))
        } else {
            showTransientState(keptRaw ? .guarded(totalMS: total) : .inserted(totalMS: total))
        }
        if soundsEnabled, !outcome.isFailure { NSSound(named: "Pop")?.play() }
    }

    private func handleEdit(candidate: LearningCandidate, editedText: String, receipt: InsertionReceipt) {
        let rowID = receipt.rowID
        Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await engine.request(op: "history.update", fields: [
                    "row_id": .number(Double(rowID)), "edited_text": .string(editedText)
                ])
                guard candidate.reason != "already_known" else {
                    try await proposeEdit(candidate: candidate, rowID: rowID, appBundleID: receipt.appBundleID)
                    return
                }
                guard learnFromCorrections, candidate.automatic else {
                    try await proposeEdit(candidate: candidate, rowID: rowID, appBundleID: receipt.appBundleID)
                    return
                }
                guard !Self.shouldFallbackForPendingLearning(
                    actionID: pendingLearningActionID, unresolvedToken: unresolvedLearningClientToken
                ) else {
                    try await proposeEdit(candidate: candidate, rowID: rowID, appBundleID: receipt.appBundleID)
                    return
                }
                guard Self.canShowLearningNotice(for: pillState) else {
                    try await proposeEdit(candidate: candidate, rowID: rowID, appBundleID: receipt.appBundleID)
                    return
                }
                let clientToken = Self.learningClientToken()
                let fallback = PersistedLearningFallback(
                    produced: candidate.produced,
                    replacement: candidate.replacement,
                    rowID: rowID,
                    appBundleID: receipt.appBundleID
                )
                guard persistUnresolvedLearning(token: clientToken, fallback: fallback) else {
                    try await proposeEdit(candidate: candidate, rowID: rowID, appBundleID: receipt.appBundleID)
                    return
                }
                let response: EngineResponse
                do {
                    response = try await engine.request(op: "learning.auto_learn", fields: [
                        "produced": .string(candidate.produced),
                        "replacement": .string(candidate.replacement), "row_id": .number(Double(rowID)),
                        "app_bundle_id": .string(receipt.appBundleID),
                        "client_token": .string(clientToken),
                    ])
                } catch {
                    let resolved: EngineResponse
                    do {
                        resolved = try await engine.request(op: "learning.lookup", fields: [
                            "client_token": .string(clientToken),
                        ])
                    } catch {
                        handleLearningLookupFailure(error)
                        return
                    }
                    switch Self.learningReconciliationPolicy(
                        status: resolved.status, actionStatus: resolved.learningActionStatus,
                        actionID: resolved.learningActionID, term: resolved.term
                    ) {
                    case .active:
                        clearUnresolvedLearning()
                        response = resolved
                    case .notFound:
                        do {
                            try await proposeEdit(
                                candidate: candidate, rowID: rowID,
                                appBundleID: receipt.appBundleID
                            )
                            clearUnresolvedLearning()
                        } catch {
                            handleLearningFallbackFailure(error)
                        }
                        return
                    case .receipt(let message):
                        clearUnresolvedLearning()
                        if Self.canShowLearningNotice(for: pillState) {
                            showNotice(message, hold: FlowBarMetrics.transientHold)
                        }
                        return
                    case .clear:
                        statusText = "Learning unavailable: unexpected resolution"
                        clearUnresolvedLearning()
                        return
                    }
                }
                if response.status == "learned", response.learningActionID == nil {
                    statusText = "Learning unavailable: action was not returned"
                    return
                }
                clearUnresolvedLearning()
                try await applyAutoLearnResponse(
                    response, candidate: candidate, rowID: rowID, appBundleID: receipt.appBundleID
                )
            } catch {
                statusText = "Learning unavailable: \(error.localizedDescription)"
            }
        }
    }

    private func applyAutoLearnResponse(
        _ response: EngineResponse,
        candidate: LearningCandidate,
        rowID: Int,
        appBundleID: String
    ) async throws {
        if response.status == "learned" {
            dictionaryRevision += 1
            let term = response.term ?? candidate.replacement
            if let actionStatus = response.learningActionStatus, actionStatus != "active" {
                if let receipt = Self.learningUndoReceipt(status: actionStatus, term: term),
                   Self.canShowLearningNotice(for: pillState) {
                    showNotice(receipt, hold: FlowBarMetrics.transientHold)
                }
                return
            }
            guard let actionID = response.learningActionID else {
                statusText = "Learning unavailable: action was not returned"
                return
            }
            guard Self.canShowLearningNotice(for: pillState) else {
                let rollbackSucceeded: Bool
                do {
                    _ = try await engine.request(op: "learning.undo", fields: [
                        "action_id": .number(Double(actionID))
                    ])
                    rollbackSucceeded = true
                    dictionaryRevision += 1
                } catch {
                    rollbackSucceeded = false
                }
                if Self.shouldKeepLearningActionAfterRollback(rollbackSucceeded: rollbackSucceeded) {
                    pendingLearningActionID = actionID
                    pendingLearningTerm = term
                    learningRecoveryPending = true
                }
                do {
                    try await proposeEdit(candidate: candidate, rowID: rowID, appBundleID: appBundleID)
                } catch {
                    statusText = "Learning unavailable: \(error.localizedDescription)"
                }
                showPendingLearningRecoveryIfSafe()
                return
            }
            pendingLearningActionID = actionID
            pendingLearningTerm = term
            learningRecoveryPending = false
            showTransientState(.notice(Self.learningNotice(for: term)))
        } else if response.status == "already_known" {
            // The term became known after the watcher read the dictionary. No
            // action exists to undo a pair, so the fix waits for an Add.
            try await proposeEdit(candidate: candidate, rowID: rowID, appBundleID: appBundleID)
        } else if response.status == "disabled" {
            try await proposeEdit(candidate: candidate, rowID: rowID, appBundleID: appBundleID)
        }
    }

    private func proposeEdit(candidate: LearningCandidate, rowID: Int, appBundleID: String) async throws {
        let response = try await engine.request(op: "learned.propose", fields: [
            "produced": .string(candidate.produced), "replacement": .string(candidate.replacement),
            "row_id": .number(Double(rowID)), "app_bundle_id": .string(appBundleID)
        ])
        if let suggestion = response.suggestion,
           !learnedSuggestions.contains(where: { $0.id == suggestion.id }) {
            learnedSuggestions.insert(suggestion, at: 0)
        }
    }

    private func clearPendingLearning() {
        pendingLearningActionID = nil
        pendingLearningTerm = nil
        learningRecoveryPending = false
    }

    private func clearPendingLearningUnlessRecovering() {
        guard Self.canSupersedeLearningRecovery(learningRecoveryPending) else { return }
        clearPendingLearning()
    }

    private func clearDeferredMeetingNudge() {
        deferredMeetingNudge = nil
    }

    private func showPendingLearningRecoveryIfSafe() {
        guard learningRecoveryPending,
              pendingLearningActionID != nil,
              let term = pendingLearningTerm,
              Self.canShowLearningRecoveryNotice(for: pillState) else { return }
        learningRecoveryPending = Self.shouldKeepLearningRecoveryAfterReshowing(inFlight: learningUndoInFlight)
        showTransientState(.notice(Self.learningNotice(for: term)))
    }

    func undoPendingLearning() {
        guard Self.canBeginLearningUndo(actionID: pendingLearningActionID, inFlight: learningUndoInFlight),
              let actionID = pendingLearningActionID else { return }
        guard !previewMode else {
            pendingLearningActionID = nil
            pendingLearningTerm = nil
            learningRecoveryPending = false
            return
        }
        learningUndoInFlight = true
        learningRecoveryPending = true
        let term = pendingLearningTerm ?? "term"
        Task { [weak self] in
            guard let self else { return }
            defer { learningUndoInFlight = false }
            do {
                let response = try await engine.request(op: "learning.undo", fields: ["action_id": .number(Double(actionID))])
                dictionaryRevision += 1
                guard pendingLearningActionID == actionID else { return }
                guard let receipt = Self.learningUndoReceipt(status: response.status, term: term) else {
                    learningRecoveryPending = true
                    statusText = "Learning unavailable: unexpected undo status"
                    return
                }
                pendingLearningActionID = nil
                pendingLearningTerm = nil
                learningRecoveryPending = false
                showNotice(receipt, hold: FlowBarMetrics.transientHold)
            } catch {
                if pendingLearningActionID == actionID {
                    learningRecoveryPending = true
                }
                statusText = "Learning unavailable: \(error.localizedDescription)"
            }
        }
    }

    func refreshLearnedSuggestions() async {
        if previewMode {
            learnedSuggestions = PreviewFixtures.suggestions
            return
        }
        do {
            let response = try await engine.request(op: "learned.list")
            learnedSuggestions = response.suggestions ?? []
        } catch { statusText = "Learning unavailable: \(error.localizedDescription)" }
    }

    func decideSuggestion(_ suggestion: LearnedSuggestion, action: String) {
        guard ["learned.add", "learned.ignore", "learned.never_ask"].contains(action) else { return }
        guard !previewMode else {
            learnedSuggestions.removeAll { $0.id == suggestion.id }
            return
        }
        Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await engine.request(op: action, fields: ["suggestion_id": .number(Double(suggestion.id))])
                learnedSuggestions.removeAll { $0.id == suggestion.id }
                if action == "learned.add" { dictionaryRevision += 1 }
            } catch { statusText = "Learning unavailable: \(error.localizedDescription)" }
        }
    }

    /// Teaches one fix the person typed on the Timeline. False means the
    /// engine already has an answer for that word, or was told never to ask.
    func learnFix(from produced: String, to replacement: String, row: HistoryRow) async throws -> Bool {
        let response = try await engine.request(op: "learned.propose", fields: [
            "produced": .string(produced), "replacement": .string(replacement),
            "row_id": .number(Double(row.id)), "app_bundle_id": .string(row.appBundleID ?? "unknown"),
        ])
        // The engine returns no suggestion when the same one is already waiting.
        guard let id = response.suggestion?.id ?? learnedSuggestions.first(where: {
            $0.produced.lowercased() == produced.lowercased() && $0.replacement == replacement
        })?.id else { return false }
        _ = try await engine.request(op: "learned.add", fields: ["suggestion_id": .number(Double(id))])
        learnedSuggestions.removeAll { $0.id == id }
        dictionaryRevision += 1
        return true
    }

    func insertLast(raw: Bool = false) {
        // The chord can fire while Undertone's own window is frontmost. Never
        // insert into a stale background target in that case; do nothing.
        guard inserter.snapshot().bundleID != Bundle.main.bundleIdentifier else { return }
        guard beginInsertAction() else { return }
        editWatcher.cancel()
        let capturedTarget = captureExternalTarget()
        if raw {
            guard let priorText = lastInsertedText,
                  let priorTarget = lastInsertTarget,
                  let replacement = lastInsertedRawText else {
                insertionInFlight = false
                showTransientError("Undo unavailable, no captured insertion target")
                return
            }
            Task { [weak self] in
                guard let self else { return }
                defer { self.insertionInFlight = false }
                if let bundleID = priorTarget.bundleID,
                   let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first {
                    app.activate(options: [])
                }
                try? await Task.sleep(for: .milliseconds(120))
                let outcome = await self.inserter.replaceLastInsertion(priorText, with: replacement, target: priorTarget)
                if case .inserted = outcome {
                    self.lastInsertedText = replacement
                } else if case .failed(let reason) = outcome {
                    self.showTransientError(Self.failureMessage(reason))
                }
            }
            return
        }
        Task {
            defer { insertionInFlight = false }
            do {
                let response = try await engine.request(op: "history.last")
                guard let row = response.row, let text = row.preferredText else { return }
                guard let capturedTarget else {
                    showTransientError("No external insertion target")
                    return
                }
                if let bundleID = capturedTarget.bundleID,
                   let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first {
                    app.activate(options: [])
                }
                try? await Task.sleep(for: .milliseconds(120))
                let outcome = await insertHistoryText(text, target: capturedTarget)
                if case .inserted = outcome {
                    lastInsertedText = text
                    lastInsertedRawText = row.rawText
                    lastInsertedRowID = row.id
                } else if case .failed(let reason) = outcome {
                    showTransientError(Self.failureMessage(reason))
                }
            } catch { showTransientError(error.localizedDescription) }
        }
    }

    func insert(row: HistoryRow, raw: Bool = false) {
        guard let text = raw ? row.rawText : row.preferredText else { return }
        guard beginInsertAction() else { return }
        editWatcher.cancel()
        guard let selectedTarget = externalTarget ?? captureExternalTarget() else {
            insertionInFlight = false
            showTransientError("No external insertion target")
            return
        }
        Task { [weak self] in
            guard let self else { return }
            defer { self.insertionInFlight = false }
            if let bundleID = selectedTarget.bundleID,
               let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first {
                app.activate(options: [])
            }
            try? await Task.sleep(for: .milliseconds(120))
            let outcome = await self.insertHistoryText(text, target: selectedTarget)
            if case .inserted = outcome {
                self.lastInsertedText = text
                self.lastInsertedRawText = row.rawText
                self.lastInsertedRowID = row.id
            } else if case .failed(let reason) = outcome {
                self.showTransientError(Self.failureMessage(reason))
            }
        }
    }

    private func insertHistoryText(_ text: String, target: TargetSnapshot) async -> InsertOutcome {
        let result = await inserter.insert(text, target: target)
        if !result.isFailure { lastInsertTarget = target }
        return result
    }

    /// Plain-language reason for the transient pill and the accessibility
    /// permission prompt it can otherwise mask.
    nonisolated static func failureMessage(_ reason: InsertFailure) -> String {
        switch reason {
        case .emptyText: return "Insertion failed: nothing to insert"
        case .notTrusted: return "Accessibility permission required"
        case .appChanged: return "Insertion failed: app changed"
        case .elementChanged: return "Insertion failed: element changed"
        case .axRejected: return "Insertion failed: Accessibility rejected"
        case .typeFailed: return "Insertion failed: typing failed"
        case .prefixMismatch: return "Insertion failed: text changed while inserting"
        case .partialInsertion: return "Partly typed; full text saved in History"
        case .cancelled: return "Insertion cancelled; text saved"
        case .deliveryBusy: return "Finish the current insertion first"
        case .unsupportedCharacters: return "Remote typing cannot carry some characters; text saved"
        }
    }

    /// The pill's words for a failed insertion. The text is in History either
    /// way, so the message says so and Insert again can retry it.
    nonisolated static func pillFailureMessage(_ reason: InsertFailure, appName: String?) -> String {
        switch reason {
        case .partialInsertion, .prefixMismatch: return "Partly typed. Full text saved."
        case .unsupportedCharacters: return "Remote typing can't carry it. Text saved."
        case .notTrusted: return failureMessage(reason)
        case .emptyText: return "Nothing to insert"
        default:
            guard let appName, !appName.isEmpty else { return "Couldn't type it in. Text saved." }
            return "Couldn't type into \(appName). Text saved."
        }
    }

    nonisolated static func canRetryInsertion(_ reason: InsertFailure, commandMode: Bool) -> Bool {
        !commandMode && ![.notTrusted, .partialInsertion, .prefixMismatch, .cancelled, .unsupportedCharacters].contains(reason)
    }

    func copyLast() {
        Task {
            do {
                let response = try await engine.request(op: "history.last")
                guard let text = response.row?.preferredText else { return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            } catch { statusText = error.localizedDescription }
        }
    }

    func showApp(_ page: AppPage? = nil) {
        if let page { appPage = page }
        if let onShowAppForTesting {
            onShowAppForTesting(page)
            return
        }
        if !previewMode { externalTarget = captureExternalTarget() }
        if let mainWindow {
            mainWindow.makeKeyAndOrderFront(nil)
        } else {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 760),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                  backing: .buffered, defer: false)
            window.title = "Undertone"
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.isReleasedWhenClosed = false
            window.setFrameAutosaveName("UndertoneMainWindow")
            window.contentView = NSHostingView(rootView: NativeAppView().environmentObject(self))
            window.center()
            mainWindow = window
            window.makeKeyAndOrderFront(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
        refreshPermissions()
    }

    func openWindow<Content: View>(_ title: String, @ViewBuilder content: () -> Content) {
        if !previewMode { externalTarget = captureExternalTarget() }
        // macOS keeps a titled window no taller than the screen, so a preview
        // capture of a whole page (`--height`) uses a window without a title.
        let tallCapture = previewMode && CommandLine.arguments.contains("--height")
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: previewMode ? 1200 : 850, height: previewMode ? 900 : 560),
                              styleMask: tallCapture ? [.borderless] : [.titled, .closable, .resizable],
                              backing: .buffered, defer: false)
        window.title = title
        window.contentView = NSHostingView(rootView: content().environmentObject(self))
        window.center(); window.makeKeyAndOrderFront(nil)
    }

    /// Starts meeting capture named after the detected call, used by a click
    /// on the dock's New note control. Drags do not call this. The pid goes
    /// through so the detector watches the process that is actually on the
    /// call, which is what auto-stop keys off.
    func recordDetectedMeeting() {
        guard !meetings.state.isBusy else { return }
        meetings.start(title: detectedMeeting?.suggestedTitle, callPID: detectedMeeting?.pid)
    }

    /// The level the dictation capsule is drawing right now.
    var listeningLevel: Double {
        guard case .listening(let level) = pillState else { return 0 }
        return level
    }

    /// The microphone level a pill style draws, on the meter's scale. Room
    /// noise counts as silence.
    var pillArtLevel: Double {
        let level = MeterScale.visual(listeningLevel)
        return level <= 0.08 ? 0 : level
    }

    /// Reads the pill's style, size, and color. An unknown value, from a newer
    /// or hand-edited config, leaves the current one alone.
    func applyPillLook(_ config: [String: JSONValue]) {
        if case .string(let value) = config["pill_style"], let style = PillStyle(rawValue: value) { pillStyle = style }
        if case .string(let value) = config["pill_size"], let size = PillSize(rawValue: value) { pillSize = size }
        if case .string(let value) = config["pill_color"], let tint = PillTint(rawValue: value) { pillTint = tint }
    }

    func setPillStyle(_ style: PillStyle) {
        pillStyle = style
        saveSetting("pill_style", .string(style.rawValue))
    }

    func setPillSize(_ size: PillSize) {
        pillSize = size
        saveSetting("pill_size", .string(size.rawValue))
    }

    func setPillTint(_ tint: PillTint) {
        pillTint = tint
        saveSetting("pill_color", .string(tint.rawValue))
    }

    /// What the New note control does on the next click: stop what is
    /// running, resume what auto-stop just ended, or start something new.
    var newNoteAction: FlowBarDock.NewNoteAction {
        FlowBarDock.newNoteAction(
            isRecording: meetings.state.isRecording,
            autoStoppedAt: meetings.lastAutoStop?.at,
            now: Date()
        )
    }

    // MARK: - Dock actions

    /// A click on Dictate is one tap of the hold key in lock mode: it starts
    /// dictation and leaves it running until the next click, Escape, or a tap
    /// of the hold key.
    func toggleDictationFromDock() {
        guard !previewMode else { return }
        hotkey.toggleByClick()
    }

    /// New note and Opt+M both land here. Right after an auto-stop the same
    /// control resumes that call instead of opening a blank meeting, which is
    /// the whole point of remembering it.
    func toggleMeetingCapture() {
        guard !previewMode else { return }
        switch newNoteAction {
        case .stop:
            meetings.stop()
        case .resume:
            cancelNudge()
            meetings.resumeLast()
        case .start:
            guard !meetings.state.isBusy else { return }
            cancelNudge()
            recordDetectedMeeting()
        }
    }

    /// Quick note and Opt+S both land here.
    func toggleQuickNote() {
        onQuickNoteToggle?()
    }

    /// Start note on the nudge card: capture named for the platform and the
    /// window that raised it.
    func startDetectedMeeting(_ detected: DetectedMeeting) {
        cancelNudge()
        guard !previewMode, !meetings.state.isBusy else { return }
        meetings.start(title: FlowBarDock.startNoteTitle(for: detected), callPID: detected.pid)
    }

    /// Ignore on the nudge card. `MeetingModel` owns the memory, so the card
    /// and the meeting screen cannot disagree about what was dismissed.
    func ignoreDetectedMeeting() {
        if let detected = detectedMeeting { meetings.ignore(detected) }
        cancelNudge()
        showPendingLearningRecoveryIfSafe()
    }

    /// Hovering the card pauses its countdown so a reachable mouse does not
    /// let the nudge time out underneath it.
    func setNudgeHovered(_ hovered: Bool) {
        nudgeHovered = hovered
    }

    /// Turns the nudge on or off wholesale. Settings writes the same key the
    /// detector reads.
    func setDetectCallsEnabled(_ enabled: Bool) {
        detectCallsEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: MeetingDetectionSettings.detectCallsKey)
        if !enabled {
            cancelNudge()
            showPendingLearningRecoveryIfSafe()
        }
    }

    // MARK: - Meeting nudge

    /// Every reason the card stays down, in one place so the rule can be read
    /// and tested without a detector, a screen, or an engine.
    nonisolated static func shouldShowNudge(
        enabled: Bool, persistent: Bool, ignored: Bool, busy: Bool, pillIsIdle: Bool
    ) -> Bool {
        enabled && persistent && !ignored && !busy && pillIsIdle
    }

    private func detectionChanged(_ detected: DetectedMeeting?) {
        guard let detected else {
            meetings.clearIgnored()
            deferredMeetingNudge = nil
            cancelNudge()
            showPendingLearningRecoveryIfSafe()
            return
        }
        guard Self.shouldShowNudge(
            enabled: detectCallsEnabled,
            persistent: pillPersistent,
            ignored: meetings.isIgnored(detected),
            busy: meetings.state.isBusy,
            pillIsIdle: true
        ) else {
            deferredMeetingNudge = nil
            return
        }
        guard pillState == .idle else {
            if Self.shouldDeferMeetingNudge(for: pillState, pendingLearningTerm: pendingLearningTerm) {
                deferredMeetingNudge = detected
            }
            return
        }
        showNudge(detected)
    }

    private func showNudge(_ detected: DetectedMeeting) {
        clearPendingLearningUnlessRecovering()
        clearDeferredMeetingNudge()
        nudgeTask?.cancel()
        nudgeHovered = false
        nudgeFraction = 1
        Self.log.info("""
        nudge platform=\(detected.platform.rawValue, privacy: .public) \
        source=\(detected.source.rawValue, privacy: .public)
        """)
        pillState = .meetingDetected(detected)
        let total = FlowBarMetrics.nudgeAutoDismiss
        nudgeTask = Task { [weak self] in
            var remaining = total
            let step = 0.1
            while remaining > 0 {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                guard let self, case .meetingDetected = self.pillState else { return }
                if !self.nudgeHovered { remaining -= step }
                self.nudgeFraction = max(0, remaining / total)
            }
            guard let self, case .meetingDetected = self.pillState else { return }
            self.pillState = self.restPillState()
            self.nudgeTask = nil
            self.showPendingLearningRecoveryIfSafe()
        }
    }

    private func cancelNudge(preservingDeferredCall: Bool = false) {
        nudgeTask?.cancel()
        nudgeTask = nil
        if !preservingDeferredCall { clearDeferredMeetingNudge() }
        nudgeHovered = false
        nudgeFraction = 1
        if case .meetingDetected = pillState {
            pillState = restPillState()
        }
    }

    // MARK: - Auto-stop

    /// The tracked call let go of the microphone for longer than the grace
    /// interval. Mute does not get here: Zoom and Teams keep the input open
    /// while muted, so the detector never sees a release.
    private func callEnded(_ meeting: DetectedMeeting) {
        // The call is over, so a dismissed card for it is spent too.
        meetings.clearIgnored()
        guard meetings.state.isRecording else { return }
        Self.log.info("""
        auto-stop platform=\(meeting.platform.rawValue, privacy: .public) \
        pid=\(meeting.pid ?? -1, privacy: .public)
        """)
        meetings.autoStop(reason: "\(meeting.platform.displayName) released the microphone")
        showNotice("Meeting ended", hold: FlowBarMetrics.meetingEndedHold)
    }

    // MARK: - Meeting pill lifecycle

    /// The pill state the dock returns to whenever a transient notice or error
    /// finishes. Never returns `.idle` while a meeting is in a non-idle state.
    nonisolated static func restingPillState(
        for meetingState: MeetingModel.State,
        recordingStartedAt: Date?,
        now: Date = Date()
    ) -> PillState {
        switch meetingState {
        case .idle:
            return .idle
        case .starting:
            return .meetingStatus(.preparing)
        case .recording:
            let elapsed = recordingStartedAt.map { max(0, now.timeIntervalSince($0)) } ?? 0
            return .recording(elapsed: elapsed)
        case .stopping:
            return .meetingStatus(.savingAudio)
        case .summarizing:
            return .meetingStatus(.writingNotes)
        case .error(let message):
            return .meetingError(meetingProblemMessage(from: message))
        }
    }

    nonisolated static func isMeetingPillState(_ state: PillState) -> Bool {
        switch state {
        case .recording, .meetingStatus, .meetingError:
            return true
        default:
            return false
        }
    }

    /// True while dictation owns the pill (`endDictation` keys off `.listening`
    /// and cleanup/insertion runs under `.working`). Meeting lifecycle updates
    /// must never overwrite these states.
    nonisolated static func isDictationActive(_ state: PillState) -> Bool {
        switch state {
        case .listening, .working:
            return true
        default:
            return false
        }
    }

    /// Short, single-line pill wording for a meeting problem. Full detail stays
    /// in the Meetings window that the Open Meetings button brings up.
    nonisolated static func meetingProblemMessage(from raw: String) -> String {
        let trimmed = raw
            .split(whereSeparator: \.isNewline)
            .first
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
        guard !trimmed.isEmpty else { return "Meeting needs attention" }
        let lower = trimmed.lowercased()
        if lower.contains("microphone and screen recording") {
            return "Mic & Screen Recording needed"
        }
        if lower.contains("screen recording permission") {
            return "Screen Recording permission needed"
        }
        if lower.contains("microphone permission") {
            return "Microphone permission needed"
        }
        if lower.contains("pending") || lower.contains("retained") {
            return "Meeting audio needs retry"
        }
        if lower.hasPrefix("meeting capture failed:") {
            return "Meeting capture failed"
        }
        if trimmed.hasSuffix(".") {
            return String(trimmed.dropLast())
        }
        return trimmed
    }

    private func restPillState(now: Date = Date()) -> PillState {
        Self.restingPillState(for: meetings.state, recordingStartedAt: meetings.recordingStartedAt, now: meetings.clock(at: now))
    }

    private func beginMeetingPillLifecycle(preservingDeferredCall: Bool = false) {
        // Export can pass through summarizing or another error before a
        // failed meeting clears. Keep a new call waiting through recovery.
        cancelNudge(preservingDeferredCall: preservingDeferredCall)
        clearPendingLearningUnlessRecovering()
        meetingElapsedTask?.cancel()
        meetingElapsedTask = nil
        pillResetTask?.cancel()
        pillResetTask = nil
        errorOffersRetry = false
    }

    private func meetingStateChanged(_ state: MeetingModel.State) {
        if state != .recording {
            lastSurfacedRecordingError = nil
        }
        // Active dictation owns the pill until it settles; `restPillState()`
        // restores the current meeting status once dictation finishes.
        if Self.isDictationActive(pillState) {
            if state != .recording {
                meetingElapsedTask?.cancel()
                meetingElapsedTask = nil
            }
            return
        }
        switch state {
        case .idle:
            meetingElapsedTask?.cancel()
            meetingElapsedTask = nil
            if Self.isMeetingPillState(pillState) {
                pillState = .idle
                showPendingLearningRecoveryIfSafe()
                // Published state arrives before meetings.state changes.
                showDeferredMeetingIfSafe(meetingState: state)
            }
        case .starting:
            beginMeetingPillLifecycle()
            pillState = .meetingStatus(.preparing)
        case .recording:
            beginMeetingPillLifecycle()
            let started = meetings.recordingStartedAt ?? Date()
            pillState = .recording(elapsed: max(0, Date().timeIntervalSince(started)))
            let sleep = pillSleep
            meetingElapsedTask = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await sleep(.milliseconds(500)) } catch { return }
                    guard let self, self.meetings.state == .recording else { return }
                    self.tickMeetingElapsed()
                }
            }
        case .stopping:
            // Preserve an auto-stop "Meeting ended" notice if already showing;
            // its reset will land on the active meeting status when it ends.
            guard pillState != .notice("Meeting ended") else {
                meetingElapsedTask?.cancel()
                meetingElapsedTask = nil
                return
            }
            beginMeetingPillLifecycle()
            pillState = .meetingStatus(.savingAudio)
        case .summarizing:
            guard pillState != .notice("Meeting ended") else {
                meetingElapsedTask?.cancel()
                meetingElapsedTask = nil
                return
            }
            beginMeetingPillLifecycle(preservingDeferredCall: true)
            pillState = .meetingStatus(.writingNotes)
        case .error(let message):
            beginMeetingPillLifecycle(preservingDeferredCall: true)
            pillState = .meetingError(Self.meetingProblemMessage(from: message))
        }
    }

    /// Advances the recording clock only when the pill is actually showing the
    /// recording waveform, so a transient notice or error is never cut short.
    private func tickMeetingElapsed(now: Date = Date()) {
        guard meetings.state == .recording else { return }
        guard case .recording = pillState else { return }
        let started = meetings.recordingStartedAt ?? now
        pillState = .recording(elapsed: max(0, meetings.clock(at: now).timeIntervalSince(started)))
    }

    /// Surfaces meeting failures that only set `MeetingModel.errorMessage`
    /// (such as permission checks, pending-audio guards, chunk failures, or
    /// summary retries) on the pill with an Open Meetings button.
    private func meetingErrorMessageChanged(_ message: String?) {
        guard let message, !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            lastSurfacedRecordingError = nil
            return
        }
        // `.error` states already drive the pill through `meetingStateChanged`.
        if case .error = meetings.state { return }
        // Never disrupt active dictation; `endDictation` keys off `.listening`.
        if Self.isDictationActive(pillState) { return }
        let nextState = PillState.meetingError(Self.meetingProblemMessage(from: message))
        // A repeat of the error on screen must not restart its own hold.
        if pillState == nextState { return }
        // A failing chunk sets the same error every 250 ms while capture runs.
        // Show it once, so the waveform and its Stop come back after the hold.
        if meetings.state == .recording {
            if lastSurfacedRecordingError == message { return }
            lastSurfacedRecordingError = message
        }
        errorOffersRetry = false
        pillState = nextState
        schedulePillReset(from: nextState, after: FlowBarMetrics.errorHold)
    }

    // MARK: - Quick note

    /// Where a Quick note saved right now would go.
    var quickNoteDestination: QuickNoteDestination {
        QuickNoteRouter.destination(
            recordingSessionID: meetings.state.isRecording ? meetings.currentSession?.sessionID : nil,
            vaultPath: obsidianVaultPath,
            date: Date(),
            home: FileManager.default.homeDirectoryForCurrentUser.path
        )
    }

    /// Commits a Quick note. Returns a message when it could not be saved,
    /// and nil when it landed.
    @discardableResult
    func commitQuickNote(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let destination = quickNoteDestination
        guard !previewMode else {
            showQuickNoteReceipt()
            return nil
        }
        switch destination {
        case .meetingNotes:
            // The engine owns meeting notes, so append through the model that
            // already debounces and retries those saves.
            meetings.updateNotes(QuickNoteRouter.appended(existing: meetings.currentSession?.notes,
                                                          addition: trimmed))
            meetings.flushEdits()
        case .dailyNote(let path), .localFallback(let path):
            do {
                try QuickNoteRouter.appendToFile(trimmed, path: path)
            } catch {
                return "Quick note not saved: \(error.localizedDescription)"
            }
        }
        showQuickNoteReceipt()
        return nil
    }

    private func showQuickNoteReceipt() {
        showNotice("Saved", hold: FlowBarMetrics.savedHold)
    }

    /// A short receipt on the dock. It never interrupts dictation or a live
    /// capture: those states own the dock while they run.
    private func showNotice(_ message: String, hold: Duration) {
        let nextState = PillState.notice(message)
        let preservesRecovery = Self.shouldPreserveLearningRecoveryWhileShowingNotice(
            state: pillState, nextState: nextState,
            actionID: pendingLearningActionID,
            term: pendingLearningTerm,
            recoveryPending: learningRecoveryPending
        )
        if preservesRecovery { learningRecoveryPending = true }
        switch pillState {
        case .idle, .notice, .recording, .meetingStatus:
            break
        case .listening, .working, .inserted, .guarded, .error, .meetingDetected, .meetingError:
            return
        }
        if !preservesRecovery { clearPendingLearning() }
        if !preservesRecovery && !Self.preservesDeferredMeetingNudge(nextState) {
            clearDeferredMeetingNudge()
        }
        pillState = nextState
        schedulePillReset(from: nextState, after: hold)
    }

    /// Persists a new pill dock position, applied immediately for the panel
    /// and written through to the engine config.
    func setPillDock(edge: PillEdge, offset: Double) {
        pillEdge = edge
        pillOffset = offset
        guard !previewMode else { return }
        updateConfig("pill_edge", .string(edge.rawValue))
        updateConfig("pill_offset", .number(offset))
    }

    func resetPillPosition() {
        setPillDock(edge: pillEdge, offset: 0.5)
    }

    func updateConfig(_ key: String, _ value: JSONValue) {
        configError = nil
        Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await engine.request(op: "config.update", fields: ["config": .object([key: value])])
            } catch {
                configError = error.localizedDescription
                statusText = "Settings error: \(error.localizedDescription)"
            }
        }
    }

    private func captureExternalTarget() -> TargetSnapshot? {
        let snapshot = inserter.snapshot()
        if snapshot.bundleID != Bundle.main.bundleIdentifier {
            // A frontmost external app with no focused element is not a valid
            // insertion target. Clear the old target so a later action cannot
            // inject into a previous application.
            externalTarget = snapshot.element == nil ? nil : snapshot
        }
        return externalTarget
    }

    private func beginInsertAction() -> Bool {
        switch pillState {
        case .listening:
            statusText = "Finish dictation before inserting"
            return false
        case .working:
            statusText = "Please wait for dictation to finish"
            return false
        default:
            break
        }
        guard !insertionInFlight else {
            statusText = "Insertion already in progress"
            return false
        }
        insertionInFlight = true
        return true
    }

    private func showTransientError(_ message: String) {
        showTransientError(message, duration: FlowBarMetrics.errorHold)
    }

    private func showTransientError(_ message: String, retry: Bool = false, duration: Duration = FlowBarMetrics.errorHold) {
        errorOffersRetry = retry
        if !learningRecoveryPending {
            clearPendingLearning()
            clearDeferredMeetingNudge()
        }
        pillState = .error(message)
        schedulePillReset(from: .error(message), after: duration)
    }

    /// How long a settled state holds before the pill folds back to the nub.
    /// A learned-word notice holds longest so its Undo is reachable.
    nonisolated static func hold(for state: PillState) -> Duration {
        switch state {
        case .inserted: return FlowBarMetrics.insertedHold
        case .guarded: return FlowBarMetrics.guardedHold
        case .error: return FlowBarMetrics.errorHold
        case .notice(let message) where isLearningNoticeText(message): return FlowBarMetrics.learningHold
        default: return FlowBarMetrics.transientHold
        }
    }

    /// "Learned Qwen · Undo", the notice correction learning shows.
    nonisolated static func isLearningNoticeText(_ message: String) -> Bool {
        message.hasPrefix("Learned ") && message.hasSuffix(" · Undo")
    }

    private func showTransientState(_ state: PillState) {
        let preservesLearning = if case .notice = state,
                                    let term = pendingLearningTerm {
            Self.isLearningNotice(state, term: term)
        } else { false }
        if !preservesLearning && !learningRecoveryPending {
            clearPendingLearning()
            clearDeferredMeetingNudge()
        }
        pillState = state
        schedulePillReset(from: state, after: Self.hold(for: state))
    }

    /// Folds the pill back to its resting state after `duration`, but never
    /// while the pointer is on it: a hovered Undo, Insert again or Stop stays
    /// reachable.
    private func schedulePillReset(from expected: PillState, after duration: Duration) {
        pillResetTask?.cancel()
        let sleep = pillSleep
        pillResetTask = Task { [weak self] in
            do { try await sleep(duration) } catch { return }
            while let self, self.pillHovered, self.pillState == expected {
                do { try await sleep(.milliseconds(150)) } catch { return }
            }
            guard let self, self.pillState == expected else { return }
            self.pillState = self.restPillState()
            if case .notice = expected, !self.learningRecoveryPending {
                self.pendingLearningActionID = nil
                self.pendingLearningTerm = nil
            }
            self.pillResetTask = nil
            self.showPendingLearningRecoveryIfSafe()
            self.showDeferredMeetingIfSafe(meetingState: self.meetings.state)
        }
    }

    private func showDeferredMeetingIfSafe(meetingState: MeetingModel.State) {
        guard pillState == .idle, let deferredMeetingNudge else { return }
        guard Self.shouldShowDeferredMeetingNudge(
            current: detectedMeeting, deferred: deferredMeetingNudge,
            enabled: detectCallsEnabled, persistent: pillPersistent,
            ignored: meetings.isIgnored(detectedMeeting), busy: meetingState.isBusy,
            pillIsIdle: true
        ) else {
            clearDeferredMeetingNudge()
            return
        }
        showNudge(deferredMeetingNudge)
    }

    // MARK: - Ribbon

    /// The pointer is over a settled ribbon, so its hold must not run out.
    func setPillHovered(_ hovered: Bool) {
        pillHovered = hovered
    }

    /// Undo AI edit is possible: there is an insertion with a raw version.
    var canUndoLastInsert: Bool {
        lastInsertedText != nil && lastInsertTarget != nil && lastInsertedRawText != nil
    }

    /// The model the current cleanup level runs on, for the Cleaning ribbon.
    var workingModelName: String? {
        switch cleanupLevel {
        case "high": return EngineHealth.shortName(engineHealth.highModel ?? "gemma4:31b")
        case "medium": return EngineHealth.shortName(engineHealth.model ?? "qwen3.5:latest")
        case "light": return "rules"
        default: return nil
        }
    }

    func ribbonInputs(recordingHovered: Bool = false) -> FlowBarDock.RibbonInputs {
        FlowBarDock.RibbonInputs(
            pillState: pillState, locked: dictationLocked,
            commandMode: commandMode, workingNote: workingNote,
            workingModel: workingModelName, canUndo: canUndoLastInsert || previewMode,
            canExplainGuard: lastGuardRowID != nil || previewMode, errorOffersRetry: errorOffersRetry,
            canUndoLearning: canUndoPendingLearning || previewMode,
            recordingHovered: recordingHovered,
            meetingRecording: meetings.state == .recording
        )
    }

    var ribbonInputs: FlowBarDock.RibbonInputs {
        ribbonInputs(recordingHovered: false)
    }

    /// Runs a ribbon button. Each one reuses a path that already exists.
    func performRibbonAction(_ action: RibbonAction) {
        guard !previewMode else { return }
        switch action {
        case .undo: insertLast(raw: true)
        case .insertAgain: insertLast()
        case .why: openHistory(rowID: lastGuardRowID)
        case .stop: stopMeetingCapture()
        case .openMeetings: openMeetingsFromPill()
        case .undoLearning: if canUndoPendingLearning { undoPendingLearning() }
        }
    }

    /// Stops meeting capture directly. Used by Stop on the recording pill, so
    /// a late click can never start or resume a meeting.
    func stopMeetingCapture(expectedSessionID: String? = nil) {
        guard !previewMode else { return }
        meetings.stop(expectedSessionID: expectedSessionID)
    }

    /// Opens the Meetings window from a meeting problem pill, focuses the
    /// affected session so Retry/Export controls are reachable, and clears any
    /// non-recovery error once acknowledged.
    func openMeetingsFromPill() {
        meetingFocusSessionID = meetings.currentSession?.sessionID
        showApp(.meetings)
        meetings.acknowledgeErrorIfIdle()
        if case .meetingError = pillState, meetings.state == .idle {
            pillResetTask?.cancel()
            pillResetTask = nil
            pillState = .idle
            showDeferredMeetingIfSafe(meetingState: meetings.state)
        }
    }

    /// The pill shows this learned word's notice and its undo is still open.
    var canUndoPendingLearning: Bool {
        guard let term = pendingLearningTerm, pendingLearningActionID != nil else { return false }
        return Self.isLearningNotice(pillState, term: term)
    }

    /// Opens the Timeline on one row, used by Why? on a Kept raw ribbon.
    func openHistory(rowID: Int?) {
        historyFocusRowID = rowID
        showApp(.timeline)
    }

    func setCleanupLevel(_ level: String) {
        guard FlowMenu.cleanupLevels.contains(where: { $0.id == level }) else { return }
        cleanupLevel = level
        guard !previewMode else { return }
        updateConfig("cleanup_level", .string(level))
    }

    func setDoubleTapLock(_ enabled: Bool) {
        doubleTapLock = enabled
        hotkey.doubleTapLockEnabled = enabled
        guard !previewMode else { return }
        updateConfig("double_tap_lock", .bool(enabled))
    }

    func setTone(_ tone: ToneCatalog.Tone, for bundleID: String) {
        appPromptVariants = ToneCatalog.setting(tone, for: bundleID, in: appPromptVariants)
        guard !previewMode else { return }
        updateConfig("app_prompt_variants", .object(appPromptVariants.mapValues(JSONValue.string)))
    }

    var pillHidden: Bool {
        guard let pillHiddenUntil else { return false }
        return pillHiddenUntil > Date()
    }

    /// Hide for an hour: the nub leaves the screen until then.
    func hidePill(for interval: TimeInterval = 3600) {
        pillHiddenUntil = Date().addingTimeInterval(interval)
        pillUnhideTask?.cancel()
        pillUnhideTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(interval)) } catch { return }
            self?.pillHiddenUntil = nil
        }
    }

    func showPillNow() {
        pillUnhideTask?.cancel()
        pillHiddenUntil = nil
    }

    /// Settings is a page of the main window. ⌘, opens it too.
    func openSettings() { showApp(.settings) }

    /// Preview only: pins the lock and the retry offer for a screenshot.
    func setPreviewFlags(locked: Bool, errorRetry: Bool) {
        guard previewMode else { return }
        dictationLocked = locked
        errorOffersRetry = errorRetry
    }

    /// Writes one setting through to the engine. Preview mode writes nothing.
    func saveSetting(_ key: String, _ value: JSONValue) {
        guard !previewMode else { return }
        updateConfig(key, value)
    }

    /// Fills the Settings window: config, engine status, and the last
    /// dictation for the cleanup preview.
    func loadSettings() async {
        guard !previewMode else { return }
        if let response = try? await engine.request(op: "config.get"), let config = response.config {
            if case .string(let value) = config["cleanup_level"] { cleanupLevel = value }
            if case .bool(let value) = config["sounds"] { soundsEnabled = value }
            if case .bool(let value) = config["stream_insert"] { streamInsert = value }
            if case .bool(let value) = config["live_dictation"] { liveDictation = value }
            if case .bool(let value) = config["whisper_mode"] { whisperMode = value }
            if case .bool(let value) = config["pill_persistent"] { pillPersistent = value }
            applyPillLook(config)
            if case .string(let value) = config["obsidian_vault_path"] { obsidianVaultPath = value }
            if case .bool(let value) = config["double_tap_lock"] {
                doubleTapLock = value
                hotkey.doubleTapLockEnabled = value
            }
            if case .object(let value) = config["app_prompt_variants"] {
                appPromptVariants = value.compactMapValues { if case .string(let text) = $0 { return text } else { return nil } }
            }
            learnFromCorrections = CorrectionLearningSetting.value(from: config)
            tidySpeech = TidySpeechSetting.value(from: config)
            nightlyReview = NightlyReviewSetting.value(from: config)
        }
        await refreshStatus()
        if lastRow == nil, let latest = try? await engine.request(op: "history.last") { lastRow = latest.row }
    }

    func runFlowMenu(_ command: FlowMenu.Command) {
        switch command {
        case .insertLast: insertLast()
        case .copyLast: copyLast()
        case .setCleanup(let level): setCleanupLevel(level)
        case .hideForAnHour: hidePill()
        case .openSettings: openSettings()
        case .openSoundSettings:
            guard let url = URL(string: "x-apple.systempreferences:com.apple.Sound-Settings.extension") else { return }
            NSWorkspace.shared.open(url)
        }
    }

    private func retainRawTranscript(kind: String, rawText: String, instructionText: String?, alongside audioURL: URL) throws {
        let sidecarURL = audioURL.appendingPathExtension("json")
        var payload: [String: String]
        if kind == "command", let instructionText {
            payload = Self.commandSidecarPayload(selectedText: rawText, instruction: instructionText)
        } else {
            payload = ["kind": "dictation", "raw_text": rawText]
        }
        let data = try JSONSerialization.data(withJSONObject: payload, options: [])
        try data.write(to: sidecarURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: sidecarURL.path)
    }

    private func setEngineStatus(_ message: String) {
        engineStatusText = message
        engineReady = message.hasSuffix("· ready")
        let permissionMessage = accessibilityUnavailable ? "Accessibility permission required · \(message)" : message
        statusText = inputMonitoringUnavailable
            ? "Input Monitoring permission required · \(permissionMessage)"
            : permissionMessage
    }

    private func startPowerMonitor() {
        guard !previewMode else {
            slowerOnBattery = PreviewFixtures.slowerOnBattery
            return
        }
        let monitor = PowerStateMonitor()
        monitor.onChange = { [weak self] slower in
            self?.slowerOnBattery = slower
        }
        monitor.start()
        slowerOnBattery = monitor.slowerOnBattery
        powerMonitor = monitor
    }

    private func startMeetingDetector() {
        guard !previewMode else {
            detectedMeeting = PreviewFixtures.detectedMeeting
            return
        }
        let detector = MeetingAppDetector()
        detector.onChange = { [weak self] detected in
            self?.detectedMeeting = detected
        }
        detector.onCallEnded = { [weak self] meeting in
            self?.callEnded(meeting)
        }
        detector.start()
        detectedMeeting = detector.detected
        meetingDetector = detector
    }

    private func refreshPermissionsAndHotkey() {
        accessibilityUnavailable = !AXIsProcessTrusted()
        inputMonitoringUnavailable = !CGPreflightListenEventAccess()
        permissionSnapshot = .current()
        guard !previewMode else { return }
        guard !accessibilityUnavailable, !inputMonitoringUnavailable else {
            hotkey.stop()
            return
        }
        guard !hotkey.isRunning else { return }
        _ = hotkey.start()
    }

    private func audioSeconds(_ url: URL) -> Double {
        guard let file = try? AVAudioFile(forReading: url), file.fileFormat.sampleRate > 0 else { return 0 }
        return Double(file.length) / file.fileFormat.sampleRate
    }
}
