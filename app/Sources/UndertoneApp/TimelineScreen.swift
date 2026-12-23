import AppKit
import AVFoundation
import SwiftUI

/// Everything the person said, newest first: dictations and meetings in one
/// list. Opening a dictation shows the words cleanup took out, in place.
@MainActor
struct TimelineScreen: View {
    @EnvironmentObject private var model: AppModel
    @State private var rows: [HistoryRow] = []
    @State private var query = ""
    @State private var filter: TimelineFilter = .everything
    @State private var openRowID: Int?
    @State private var scrollTarget: Int?
    @State private var limit = Self.pageSize
    @State private var reload = 0
    @State private var loaded = false
    @State private var loadError: String?
    @State private var restarting = false
    @FocusState private var searching: Bool

    private static let pageSize = 100
    /// The most rows the engine returns for one request.
    private static let engineLimit = 1000

    private struct LoadKey: Equatable {
        let query: String
        let limit: Int
        let reload: Int
    }

    private var hasEarlierRows: Bool { rows.count >= limit && limit < Self.engineLimit }

    var body: some View {
        let days = TimelineFeed.days(rows: rows, meetings: model.meetings.sessions, filter: filter,
                                     query: query, hasEarlierRows: hasEarlierRows)
        VStack(spacing: 0) {
            searchBar.themeColumn()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        notices
                        ForEach(days) { day in
                            Text(day.name)
                                .font(Theme.labelStrong)
                                .foregroundStyle(Theme.secondary)
                                .accessibilityAddTraits(.isHeader)
                                .padding(.top, 32)
                                .padding(.bottom, 4)
                            ForEach(day.entries) { entry in
                                entryView(entry)
                            }
                        }
                        if days.isEmpty, loaded { emptyState }
                        if hasEarlierRows, filter != .meetings {
                            Button("Show earlier") { limit = min(limit * 2, Self.engineLimit) }
                                .buttonStyle(TextButtonStyle())
                                .padding(.leading, Theme.timeWidth)
                                .padding(.top, 20)
                        }
                    }
                    .padding(.bottom, 56)
                    .themeColumn()
                }
                .onChange(of: rows) { _, _ in scroll(proxy) }
                .onChange(of: scrollTarget) { _, _ in scroll(proxy) }
            }
        }
        .task(id: LoadKey(query: query, limit: limit, reload: reload)) { await load() }
        .task { await model.meetings.loadSessions() }
        .onAppear(perform: takeFocusRow)
        .onChange(of: model.historyFocusRowID) { _, _ in takeFocusRow() }
        .onChange(of: model.lastRow?.id) { _, _ in reload += 1 }
    }

    private var searchBar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 20) {
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(Theme.secondary)
                        .accessibilityHidden(true)
                    TextField("Search everything you\u{2019}ve said", text: $query)
                        .textFieldStyle(.plain)
                        .font(.system(size: 15))
                        .focused($searching)
                        .onExitCommand { query = "" }
                }
                ForEach(TimelineFilter.allCases) { item in
                    Button { filter = item } label: {
                        Text(item.rawValue)
                            .font(.system(size: 13, weight: item == filter ? .semibold : .regular))
                            .foregroundStyle(item == filter ? Theme.ink : Theme.secondary)
                            .frame(height: 36)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(item == filter ? [.isSelected] : [])
                }
            }
            .frame(height: 48)
            ThemeDivider()
        }
        .padding(.top, 8)
        .background {
            Button("Search") { searching = true }
                .keyboardShortcut("f", modifiers: .command)
                .opacity(0)
                .accessibilityHidden(true)
        }
    }

    // MARK: Notices

    /// Only what needs the person: a meeting in progress, missing access, or
    /// an engine that does not answer.
    @ViewBuilder
    private var notices: some View {
        if model.meetings.state.isBusy {
            RecordingStrip(meetings: model.meetings) { model.stopMeetingCapture(expectedSessionID: $0) }
                .padding(.top, 20)
        }
        if !model.previewMode, !model.permissionSnapshot.dictationReady {
            notice("Undertone needs your permission before it can type for you.") {
                Button("Finish setup") { model.appPage = .setup }.buttonStyle(PrimaryButtonStyle())
            }
        }
        if let loadError {
            notice("Undertone can\u{2019}t load what you\u{2019}ve said.", detail: loadError) {
                Button("Try again") { reload += 1 }.buttonStyle(TextButtonStyle())
                Button(restarting ? "Restarting\u{2026}" : "Restart engine") { restartEngine() }
                    .buttonStyle(TextButtonStyle())
                    .disabled(restarting)
            }
        }
    }

    private func notice<Actions: View>(_ text: String, detail: String? = nil,
                                       @ViewBuilder actions: () -> Actions) -> some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text(text).font(.system(size: 14, weight: .medium))
                if let detail { Text(detail).font(Theme.label).foregroundStyle(Theme.secondary) }
            }
            Spacer(minLength: 0)
            actions()
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(Theme.accentSoft, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .padding(.top, 20)
    }

    @ViewBuilder
    private var emptyState: some View {
        let searched = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if loadError == nil {
            Text(searched ? "Nothing matches that. Try fewer words."
                 : filter == .meetings ? "Your meetings will show up here."
                 : "Hold fn and talk. What you say shows up here.")
                .font(Theme.reading)
                .foregroundStyle(Theme.secondary)
                .padding(.top, 44)
        }
    }

    // MARK: Entries

    @ViewBuilder
    private func entryView(_ entry: TimelineEntry) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            Text(Date(timeIntervalSince1970: entry.timestamp).formatted(date: .omitted, time: .shortened))
                .font(.system(size: 12).monospacedDigit())
                .foregroundStyle(Theme.secondary)
                .frame(width: Theme.timeWidth, alignment: .leading)
            switch entry {
            case .dictation(let row):
                DictationEntry(row: row, isOpen: openRowID == row.id) {
                    openRowID = openRowID == row.id ? nil : row.id
                } onDelete: {
                    await delete(row)
                }
            case .meeting(let session):
                meetingEntry(session)
            }
        }
        .padding(.vertical, 11)
        .id(entry.id)
    }

    private func meetingEntry(_ session: MeetingSession) -> some View {
        Button {
            model.meetingFocusSessionID = session.sessionID
            model.appPage = .meetings
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(session.title).font(.system(size: 16, weight: .semibold))
                Text(TimelineFeed.meetingLine(session))
                    .foregroundStyle(Theme.secondary)
                    .lineLimit(2)
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("Opens the meeting")
    }

    // MARK: Data

    private func load() async {
        if model.previewMode {
            rows = query.isEmpty ? PreviewFixtures.rows
                : PreviewFixtures.rows.filter { ($0.preferredText ?? "").localizedCaseInsensitiveContains(query) }
            if !loaded { openRowID = rows.first?.id }
            loaded = true
            return
        }
        if !query.isEmpty {
            // Wait for a pause in typing; a newer query cancels this one.
            do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
        }
        do {
            let response = try await model.engine.request(op: "history.list", fields: [
                "limit": .number(Double(limit)), "query": .string(query),
            ])
            guard !Task.isCancelled else { return }
            rows = response.rows ?? []
            loadError = nil
        } catch {
            guard !Task.isCancelled else { return }
            loadError = error.localizedDescription
        }
        loaded = true
    }

    /// Why? on a Kept raw ribbon opens the Timeline on that row, so clear
    /// anything that could hide it.
    private func takeFocusRow() {
        guard let focus = model.historyFocusRowID else { return }
        model.historyFocusRowID = nil
        query = ""
        filter = .everything
        openRowID = focus
        scrollTarget = focus
        reload += 1
    }

    private func scroll(_ proxy: ScrollViewProxy) {
        guard let target = scrollTarget, rows.contains(where: { $0.id == target }) else { return }
        proxy.scrollTo(TimelineEntry.dictationID(target), anchor: .center)
        scrollTarget = nil
    }

    private func delete(_ row: HistoryRow) async {
        if !model.previewMode {
            do {
                _ = try await model.engine.request(op: "history.delete", fields: ["row_id": .number(Double(row.id))])
            } catch {
                loadError = error.localizedDescription
                return
            }
        }
        rows.removeAll { $0.id == row.id }
        openRowID = nil
    }

    private func restartEngine() {
        restarting = true
        Task {
            _ = await EngineRestarter.restart()
            await model.refreshStatus()
            restarting = false
            reload += 1
        }
    }
}

/// One dictation. Closed, it is just the text that was typed.
@MainActor
struct DictationEntry: View {
    @EnvironmentObject private var model: AppModel
    let row: HistoryRow
    let isOpen: Bool
    let toggle: () -> Void
    let onDelete: () async -> Void
    @State private var player: AVAudioPlayer?
    @State private var fixing = false
    @State private var heard = ""
    @State private var right = ""
    @State private var message: String?
    @State private var confirmDelete = false

    private var isCommand: Bool { row.kind == "command" }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button(action: toggle) {
                Group {
                    if isOpen, !isCommand {
                        SpokenText(raw: row.rawText ?? "", cleaned: row.preferredText ?? "")
                    } else {
                        Text(row.preferredText ?? "No words heard")
                            .foregroundStyle(row.preferredText == nil ? Theme.secondary : Theme.ink)
                    }
                }
                .font(Theme.reading)
                .lineSpacing(5)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(isOpen ? "Open" : "Closed")
            if isOpen { details }
        }
        .onChange(of: isOpen) { _, open in
            if !open { player?.stop(); fixing = false; message = nil }
        }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(note).font(Theme.label).foregroundStyle(Theme.secondary).help(timings)
            HStack(spacing: 20) {
                Button("Type it again") {
                    if model.previewMode { message = "The preview does not type." } else { model.insert(row: row) }
                }
                Button("Copy") { copy(row.preferredText) }
                if row.appBundleID != nil, !isCommand {
                    Button("Fix a word") { fixing.toggle(); message = nil }
                }
                if row.audioPath != nil {
                    Button(player?.isPlaying == true ? "Stop" : "Play") { play() }
                }
                Button("Delete") { confirmDelete = true }
                    .buttonStyle(TextButtonStyle(color: Theme.secondary))
            }
            .buttonStyle(TextButtonStyle())
            .disabled(row.preferredText == nil && row.audioPath == nil)
            if fixing { fixForm }
            if let message { Text(message).font(Theme.label).foregroundStyle(Theme.secondary) }
        }
        .contextMenu {
            Button("Copy exactly what I said") { copy(row.rawText) }
        }
        .confirmationDialog("Delete this from your Timeline?", isPresented: $confirmDelete) {
            Button("Delete", role: .destructive) { Task { await onDelete() } }
        } message: {
            Text("The text is removed for good. The recording file stays on this Mac.")
        }
    }

    private var fixForm: some View {
        HStack(spacing: 12) {
            TextField("It wrote", text: $heard).frame(maxWidth: 180)
            Image(systemName: "arrow.right").foregroundStyle(Theme.secondary).accessibilityLabel("becomes")
            TextField("It should be", text: $right).frame(maxWidth: 180).onSubmit(saveFix)
            Button("Always fix this", action: saveFix)
                .buttonStyle(TextButtonStyle())
                .disabled(trimmed(heard).isEmpty || trimmed(right).isEmpty || trimmed(heard) == trimmed(right))
        }
        .textFieldStyle(.plain)
        .font(Theme.body)
        .padding(.horizontal, 14)
        .frame(height: 40)
        .background(Theme.fill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .padding(.vertical, 4)
    }

    private var note: String {
        let app = row.appBundleID.map {
            model.previewMode ? ToneCatalog.fallbackName(for: $0) : (ToneCatalog.appName(for: $0) ?? $0)
        }
        let place = app.map { " \u{00B7} typed in \($0)" } ?? ""
        if isCommand {
            return (row.instructionText.map { "You asked: \($0)" } ?? "You asked for a rewrite") + place
        }
        if row.guardFired == true { return "Kept as you said it" + place }
        let parts = RemovedWords.parts(raw: row.rawText ?? "", cleaned: row.preferredText ?? "")
        return (RemovedWords.removedAny(parts) ? "Crossed-out words were left out" : "Nothing was left out") + place
    }

    private var timings: String {
        "Speech to text \(TimeText.duration(milliseconds: row.sttMS ?? 0)), cleanup \(TimeText.duration(milliseconds: row.llmMS ?? 0)), typing \(TimeText.duration(milliseconds: row.insertMS ?? 0)). Model: \(row.model ?? "none")."
    }

    private func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func copy(_ text: String?) {
        guard let text, !trimmed(text).isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        message = "Copied."
    }

    private func play() {
        if player?.isPlaying == true {
            player?.stop()
            player = nil
            return
        }
        guard let path = row.audioPath else { return }
        do {
            player = try AVAudioPlayer(contentsOf: URL(fileURLWithPath: path))
            player?.play()
        } catch {
            message = "That recording can\u{2019}t be played: \(error.localizedDescription)"
        }
    }

    private func saveFix() {
        let produced = trimmed(heard), replacement = trimmed(right)
        guard !produced.isEmpty, !replacement.isEmpty, produced != replacement else { return }
        guard !model.previewMode else { message = "The preview does not save fixes."; return }
        Task {
            do {
                let learned = try await model.learnFix(from: produced, to: replacement, row: row)
                message = learned ? "Got it. \u{201C}\(replacement)\u{201D} from now on."
                    : "Undertone already has an answer for \u{201C}\(produced)\u{201D}. Look on the Words page."
                if learned { fixing = false; heard = ""; right = "" }
            } catch {
                message = error.localizedDescription
            }
        }
    }
}

/// The cleaned text with the removed words crossed out where they were said.
/// A view of its own, so the comparison runs only when the text changes.
struct SpokenText: View {
    let raw: String
    let cleaned: String

    var body: some View {
        Text(Self.attributed(RemovedWords.parts(raw: raw, cleaned: cleaned)))
    }

    static func attributed(_ parts: [RemovedWords.Part]) -> AttributedString {
        parts.reduce(into: AttributedString()) { result, part in
            guard part.removed else {
                result.append(AttributedString(part.text))
                return
            }
            // The line covers the words, not the space after them.
            var words = AttributedString(part.text.trimmingCharacters(in: .whitespaces))
            words.foregroundColor = Theme.cut
            words.strikethroughStyle = .single
            result.append(words)
            result.append(AttributedString(" "))
        }
    }
}

/// The meeting in progress, above the Timeline.
struct RecordingStrip: View {
    @ObservedObject var meetings: MeetingModel
    let stop: (String?) -> Void

    var body: some View {
        HStack(spacing: 14) {
            Circle().fill(meetings.isPaused ? Theme.secondary : Theme.recording).frame(width: 9, height: 9).accessibilityHidden(true)
            Text(title).font(.system(size: 14, weight: .semibold))
            if meetings.state == .recording {
                SwiftUI.TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text(Self.elapsed(since: meetings.recordingStartedAt, now: meetings.clock(at: context.date)))
                        .monospacedDigit()
                        .foregroundStyle(Theme.secondary)
                }
                LevelBars(level: meetings.microphoneLevel, color: Theme.accent)
                LevelBars(level: meetings.systemAudioLevel, color: Theme.others)
                Text(meetings.isPaused ? "Nothing is being recorded" : "You and others, saved on this Mac").font(Theme.label).foregroundStyle(Theme.secondary)
            }
            Spacer(minLength: 0)
            if meetings.state == .recording {
                Button("Stop and write notes") { stop(meetings.currentSession?.sessionID) }
                    .buttonStyle(PrimaryButtonStyle())
            }
        }
        .padding(.leading, 20)
        .padding(.trailing, 10)
        .frame(minHeight: 52)
        .background(Theme.fill, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var title: String {
        switch meetings.state {
        case .starting: return "Getting ready to record"
        case .stopping: return "Saving the recording"
        case .summarizing: return "Writing your notes"
        default: return meetings.isPaused ? "Paused" : "Recording"
        }
    }

    static func elapsed(since start: Date?, now: Date) -> String {
        guard let start else { return "0:00" }
        let seconds = max(0, Int(now.timeIntervalSince(start)))
        let minutes = seconds / 60 % 60, rest = seconds % 60
        return seconds >= 3600 ? String(format: "%d:%02d:%02d", seconds / 3600, minutes, rest)
            : String(format: "%d:%02d", minutes, rest)
    }
}

/// Six bars that rise with one sound source.
struct LevelBars: View {
    let level: Double
    let color: Color
    private static let shape: [Double] = [0.45, 0.8, 1, 0.65, 0.85, 0.5]

    var body: some View {
        let height = MeterScale.visual(level)
        HStack(spacing: 2) {
            ForEach(Array(Self.shape.enumerated()), id: \.offset) { _, scale in
                Capsule().fill(color).frame(width: 3, height: max(3, 20 * scale * height))
            }
        }
        .frame(height: 20)
        .animation(.easeOut(duration: 0.12), value: height)
        .accessibilityHidden(true)
    }
}
