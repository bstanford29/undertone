import SwiftUI

/// The Meetings tab: a list of meetings, and one page per meeting that is a
/// notepad while it records and finished notes afterwards.
struct MeetingView: View {
    enum Tab: String, CaseIterable { case notes = "Notes", transcript = "Transcript" }
    private enum Editing: Equatable { case none, typed, filled }

    @EnvironmentObject private var model: AppModel
    @StateObject private var player = MeetingPlayer()
    /// Nil shows the list of meetings.
    @State private var selectedSessionID: String?
    @State private var tab = Tab.notes
    @State private var titleDraft = ""
    @State private var notesDraft = ""
    @State private var summaryDraft = ""
    @State private var editing = Editing.none
    @State private var confirmRegenerate = false
    @State private var onlyMine = false
    @State private var openLine: String?
    @State private var showsLiveWords = true
    @State private var exactWords = false
    @State private var transcriptQuery = ""
    @State private var scrollToChunk: Int?
    @State private var showsDownload = false
    @State private var downloadFormat = MeetingTranscriptFormat.text
    @State private var downloadExact = false
    @State private var pageQuestion = ""
    /// The calendar meeting whose page is open before it starts.
    @State private var preparing: UpcomingMeeting?
    /// The moment to show once the meeting an answer points at has loaded.
    @State private var pendingJump: MeetingAnswerSource?
    @FocusState private var searchFocused: Bool
    @FocusState private var titleFocused: Bool

    private var meetings: MeetingModel { model.meetings }
    private var assistant: MeetingAssistant { model.meetings.assistant }

    /// The detail column edits the fully loaded session only. A list row holds
    /// shortened previews, so typing against one could truncate real text.
    /// While session switching is blocked (live capture or pending recovery),
    /// always show the active/affected session so recovery controls stay reachable.
    static func resolvedDetailSession(
        current: MeetingSession?,
        selectedSessionID: String?,
        canLoadSession: Bool,
        needsRecovery: Bool = false
    ) -> MeetingSession? {
        guard let current else { return nil }
        if !canLoadSession || needsRecovery { return current }
        guard let selected = selectedSessionID else { return current }
        return current.sessionID == selected ? current : nil
    }

    /// The row the list should select: the session Open Meetings asked for,
    /// else the active session while switching is blocked or it still needs
    /// recovery, else the user's own pick.
    static func syncedSelectionID(
        selectedSessionID: String?,
        focusSessionID: String?,
        currentSession: MeetingSession?,
        canLoadSession: Bool,
        needsRecovery: Bool
    ) -> String? {
        if let focusSessionID { return focusSessionID }
        if (!canLoadSession || needsRecovery), let current = currentSession {
            return current.id
        }
        return selectedSessionID ?? currentSession?.id
    }

    private var detailSession: MeetingSession? {
        guard selectedSessionID != nil else { return nil }
        return Self.resolvedDetailSession(
            current: meetings.currentSession,
            selectedSessionID: selectedSessionID,
            canLoadSession: meetings.canLoadSession,
            needsRecovery: meetings.needsRecovery
        )
    }

    /// Whether this page is the notepad for a meeting still being captured.
    private func isLive(_ session: MeetingSession) -> Bool {
        if model.previewMode { return session.status == "recording" }
        return session.id == meetings.currentSession?.id && meetings.state.isRecording
    }

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    problemBanner
                    if let session = detailSession {
                        if isLive(session) { livePage(session) } else { finishedPage(session) }
                    } else if let preparing {
                        MeetingBeforePage(calendar: meetings.calendar, meetings: meetings, meeting: preparing,
                                          back: { self.preparing = nil },
                                          openSession: { self.preparing = nil; open($0) })
                            .id(preparing.id)
                    } else if selectedSessionID != nil {
                        backButton
                        Text("Opening meeting…").foregroundStyle(Theme.secondary).padding(.top, 12)
                    } else {
                        home
                    }
                }
                .font(.system(size: 14))
                .foregroundStyle(Theme.ink)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 20)
                .padding(.bottom, 48)
                .themeColumn()
            }
            .onChange(of: scrollToChunk) { _, chunk in
                guard let chunk else { return }
                // The transcript has to be laid out before it can scroll.
                DispatchQueue.main.async {
                    if let turn = turns.first(where: { $0.chunks.contains { $0.seq == chunk } }) {
                        withAnimation { scroll.scrollTo("turn-\(turn.id)", anchor: .center) }
                    }
                }
            }
        }
        .frame(minWidth: 560, minHeight: 300)
        .background(findShortcut)
        .task {
            syncSelection()
            meetings.calendar.refresh()
            await meetings.loadSessions()
            if model.previewMode { showPreviewPage() }
            syncDrafts()
        }
        .onChange(of: model.meetingFocusSessionID) { _, focus in
            guard focus != nil else { return }
            syncSelection()
        }
        .onChange(of: meetings.currentSession?.id) { _, _ in syncSelection() }
        .onChange(of: meetings.canLoadSession) { _, _ in syncSelection() }
        .onChange(of: meetings.needsRecovery) { _, _ in syncSelection() }
        .onChange(of: detailSession?.id) { _, id in
            if id != nil { preparing = nil }
            resetPage(); syncDrafts(); finishJump()
        }
        .onChange(of: detailSession?.title) { _, title in
            if !titleFocused, let title { titleDraft = title }
        }
        .onChange(of: detailSession?.summary) { _, summary in
            if editing != .filled { summaryDraft = summary ?? "" }
        }
        .onDisappear {
            meetings.flushEdits()
            player.stop()
        }
    }

    // MARK: Problems

    /// What the banner says. Audio that still needs transcribing keeps the
    /// banner up after its error is dismissed, because it holds the only retry.
    /// While capture runs, waiting audio is normal and says nothing.
    static func problemText(error: String?, pendingCount: Int, isBusy: Bool) -> String? {
        if let error { return error }
        guard pendingCount > 0, !isBusy else { return nil }
        return "Some of this meeting's audio is not transcribed yet."
    }

    @ViewBuilder
    private var problemBanner: some View {
        if let message = Self.problemText(error: meetings.errorMessage, pendingCount: meetings.pendingCount,
                                          isBusy: meetings.state.isBusy) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Label(message, systemImage: "exclamationmark.triangle")
                    .frame(maxWidth: .infinity, alignment: .leading)
                if meetings.pendingCount > 0 {
                    Button("Try again") { meetings.retryFailed() }
                        .buttonStyle(TextButtonStyle())
                        .disabled(model.previewMode || meetings.state.isBusy)
                }
                if meetings.errorMessage != nil {
                    Button("Dismiss") { meetings.errorMessage = nil }
                        .buttonStyle(TextButtonStyle(color: Theme.secondary))
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
            .background(Theme.fill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .padding(.bottom, 18)
        }
    }

    // MARK: Home

    private var home: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundStyle(Theme.secondary)
                TextField("Search or ask about any meeting", text: Binding(
                    get: { meetings.searchQuery }, set: { meetings.searchQuery = $0 }))
                    .textFieldStyle(.plain)
                    .font(.system(size: 15))
                    .focused($searchFocused)
                    .onSubmit { askEverywhere() }
                if !meetings.searchQuery.isEmpty {
                    Button("Ask") { askEverywhere() }
                        .buttonStyle(TextButtonStyle())
                    Button { meetings.searchQuery = ""; assistant.clearAnswer() } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search")
                }
                Button("Record now") { meetings.start() }
                    .buttonStyle(PrimaryButtonStyle())
                    .disabled(model.previewMode || meetings.state.isBusy || meetings.hasPendingRecovery)
            }
            .padding(.bottom, 10)
            ThemeDivider()

            HomeAnswer(assistant: assistant, query: meetings.searchQuery,
                       canOpen: canOpen, open: openSource) { meetingList }
        }
    }

    /// Everything under the search box, unless an answer is showing there.
    private var meetingList: some View {
        VStack(alignment: .leading, spacing: 0) {
            if meetings.searchQuery.isEmpty {
                UpcomingMeetingsSection(calendar: meetings.calendar, open: { preparing = $0 })
            }
            if meetings.searchQuery.isEmpty, !meetings.openTodos.isEmpty {
                heading("You said you would").padding(.top, 28)
                ForEach(meetings.openTodos) { todo in
                    todoRow(todo, sessionID: todo.sessionID ?? "", detail: todo.title)
                }
            }

            if meetings.filteredSessions.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text(meetings.searchQuery.isEmpty ? "No meetings yet" : "No meetings match that search")
                        .font(.system(size: 16, weight: .semibold))
                    if meetings.searchQuery.isEmpty {
                        Text("Undertone offers to record when a call starts. You can also press Record now.")
                            .foregroundStyle(Theme.secondary)
                    }
                }
                .padding(.top, 32)
            }
            ForEach(Self.days(meetings.filteredSessions)) { day in
                heading(day.title).padding(.top, 28)
                ForEach(day.sessions) { sessionRow($0) }
            }
        }
    }

    struct Day: Identifiable {
        let title: String
        var sessions: [MeetingSession]
        var id: String { title }
    }

    /// Meetings under the day they happened, in the order they came.
    static func days(_ sessions: [MeetingSession], now: Date = Date(),
                     calendar: Calendar = .current) -> [Day] {
        var days: [Day] = []
        for session in sessions {
            let title = session.status == "recording" ? "Now" : dayTitle(session.startedAt, now: now, calendar: calendar)
            if let index = days.firstIndex(where: { $0.title == title }) {
                days[index].sessions.append(session)
            } else {
                days.append(Day(title: title, sessions: [session]))
            }
        }
        return days
    }

    static func dayTitle(_ startedAt: Double, now: Date = Date(), calendar: Calendar = .current) -> String {
        let date = Date(timeIntervalSince1970: startedAt)
        if calendar.isDate(date, inSameDayAs: now) { return "Today" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday) { return "Yesterday" }
        let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: now)
        return sameYear ? date.formatted(.dateTime.weekday(.wide).month(.wide).day())
                        : date.formatted(.dateTime.month(.wide).day().year())
    }

    private func sessionRow(_ session: MeetingSession) -> some View {
        Button { open(session.id) } label: {
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                Text(Date(timeIntervalSince1970: session.startedAt).formatted(date: .omitted, time: .shortened))
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(Theme.secondary)
                    .frame(width: Theme.timeWidth, alignment: .leading)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 7) {
                        if session.status == "recording" {
                            Circle().fill(Theme.recording).frame(width: 7, height: 7)
                        }
                        Text(session.title).font(.system(size: 16, weight: .semibold)).lineLimit(1)
                    }
                    Text(rowDetail(session))
                        .foregroundStyle(Theme.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 9)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!meetings.canLoadSession && session.id != meetings.currentSession?.id)
    }

    private func rowDetail(_ session: MeetingSession) -> String {
        if session.status == "recording" { return "Recording" }
        for block in MeetingSummaryMarkdown.blocks(session.summary ?? "") {
            switch block {
            case .bullet(let text), .paragraph(let text):
                if !MeetingNotesLayout.isNothing(text) { return "\(durationLabel(session)). \(text)" }
            case .heading: continue
            }
        }
        return "\(durationLabel(session)). No notes yet"
    }

    // MARK: During the meeting

    private func livePage(_ session: MeetingSession) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 14) {
                backButton
                Spacer()
                recordingClock(session)
                Button(meetings.isPaused ? "Resume" : "Pause") { meetings.togglePause() }
                    .buttonStyle(TextButtonStyle(color: Theme.secondary))
                    .disabled(meetings.state != .recording)
                Button("Stop") { meetings.stop() }
                    .buttonStyle(PrimaryButtonStyle())
                    .disabled(meetings.state != .recording)
            }
            titleField.padding(.top, 14)
            notesEditor(placeholder: "Jot anything. Undertone fills in the rest.", minHeight: 190)
                .padding(.top, 12)
            ThemeDivider().padding(.top, 16)
            LiveTools(assistant: assistant, transcript: meetings.transcript, showsLiveWords: $showsLiveWords) {
                Task { await assistant.readCatchUp(sessionID: session.id) }
            }
            .padding(.top, 6)
            if showsLiveWords {
                let recent = Array(MeetingTurn.build(meetings.transcript, exact: false).suffix(6))
                VStack(alignment: .leading, spacing: 10) {
                    if recent.isEmpty {
                        Text("Words appear here every few seconds.").foregroundStyle(Theme.secondary)
                    }
                    ForEach(recent) { turn in
                        HStack(alignment: .firstTextBaseline, spacing: 0) {
                            speakerName(turn.speaker).frame(width: Theme.timeWidth, alignment: .leading)
                            Text(turnText(turn, exact: false)).lineSpacing(3)
                                .foregroundStyle(turn.isWaiting || turn.hasFailed ? Theme.secondary : Theme.ink)
                        }
                    }
                }
                .padding(.top, 6)
            }
        }
    }

    private func recordingClock(_ session: MeetingSession) -> some View {
        TimelineView(.periodic(from: Date(), by: 1)) { context in
            HStack(spacing: 10) {
                Circle()
                    .fill(meetings.isPaused ? Theme.secondary : Theme.recording)
                    .frame(width: 8, height: 8)
                Text(liveLabel(session, now: context.date))
                    .font(.system(size: 14, weight: .semibold).monospacedDigit())
                if !meetings.isPaused {
                    LevelBars(level: meetings.microphoneLevel, color: Theme.accent)
                    LevelBars(level: meetings.systemAudioLevel, color: Theme.others)
                }
            }
        }
    }

    private func liveLabel(_ session: MeetingSession, now: Date) -> String {
        switch meetings.state {
        case .starting: return "Starting"
        case .stopping: return "Saving audio"
        default:
            let start = meetings.recordingStartedAt ?? Date(timeIntervalSince1970: session.startedAt)
            let elapsed = MeetingClockText.position(meetings.clock(at: now).timeIntervalSince(start))
            return meetings.isPaused ? "Paused at \(elapsed)" : elapsed
        }
    }

    // MARK: After the meeting

    private func finishedPage(_ session: MeetingSession) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            backButton
            titleField.padding(.top, 6)
            HStack(spacing: 10) {
                Text(metaLine(session)).foregroundStyle(Theme.secondary)
                Spacer()
                if !(session.summary ?? "").isEmpty {
                    Button("Write the follow-up") { writeEmail(session) }
                        .buttonStyle(TextButtonStyle())
                        .disabled(meetings.state.isBusy)
                }
                moreMenu(session)
            }
            .padding(.top, 2)
            tabBar.padding(.top, 14)
            if showsDownload { downloadPanel.padding(.top, 18) }
            EmailSlot(assistant: assistant) { writeEmail(session) }
            if editing == .none { askBox(session) }
            switch tab {
            case .notes: notesTab(session)
            case .transcript: transcriptTab
            }
        }
        .confirmationDialog("Replace the notes you edited?", isPresented: $confirmRegenerate, titleVisibility: .visible) {
            Button("Write them again", role: .destructive) { regenerate() }
            Button("Keep mine", role: .cancel) {}
        } message: {
            Text("The filled-in lines are written again from the transcript. What you typed stays as it is.")
        }
    }

    /// Asks about the meeting on this page only.
    private func askBox(_ session: MeetingSession) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "text.bubble").foregroundStyle(Theme.secondary)
                TextField("Ask about this meeting", text: $pageQuestion)
                    .textFieldStyle(.plain)
                    .font(.system(size: 15))
                    .onSubmit { askHere(session) }
                if !pageQuestion.isEmpty {
                    Button("Ask") { askHere(session) }.buttonStyle(TextButtonStyle())
                }
            }
            .frame(minHeight: 44)
            .disabled(turns.isEmpty && (session.summary ?? "").isEmpty)
            PageAnswer(assistant: assistant, sessionID: session.id, canOpen: canOpen, open: openSource) {
                pageQuestion = ""
                assistant.clearAnswer()
            }
        }
        .padding(.top, 10)
    }

    private func askHere(_ session: MeetingSession) {
        let question = pageQuestion
        Task {
            await meetings.settleEdits()
            await assistant.ask(question, sessionID: session.id)
        }
    }

    private func askEverywhere() {
        let question = meetings.searchQuery
        Task {
            await meetings.settleEdits()
            await assistant.ask(question)
        }
    }

    private func writeEmail(_ session: MeetingSession) {
        Task {
            await meetings.settleEdits()
            await assistant.writeEmail(sessionID: session.id)
        }
    }

    private func canOpen(_ source: MeetingAnswerSource) -> Bool {
        source.sessionID == detailSession?.id || meetings.canLoadSession
    }

    /// Goes to the moment an answer came from, in whichever meeting that was.
    private func openSource(_ source: MeetingAnswerSource) {
        pendingJump = source
        if source.sessionID == detailSession?.id { finishJump() } else { open(source.sessionID) }
    }

    /// Runs again when a meeting finishes loading, because opening one resets the page.
    private func finishJump() {
        guard let source = pendingJump, source.sessionID == detailSession?.id else { return }
        pendingJump = nil
        guard let seq = source.seq else { tab = .notes; return }
        showInTranscript(seq)
    }

    private func showInTranscript(_ seq: Int) {
        transcriptQuery = ""
        tab = .transcript
        scrollToChunk = nil
        DispatchQueue.main.async { scrollToChunk = seq }
    }

    private var backButton: some View {
        Button { goHome() } label: { Label("Meetings", systemImage: "chevron.left") }
            .buttonStyle(TextButtonStyle(color: Theme.secondary))
    }

    private var titleField: some View {
        TextField("Meeting title", text: $titleDraft)
            .textFieldStyle(.plain)
            .font(.system(size: 26, weight: .semibold))
            .focused($titleFocused)
            .onSubmit { commitTitle() }
            .onChange(of: titleFocused) { _, focused in if !focused { commitTitle() } }
    }

    private func moreMenu(_ session: MeetingSession) -> some View {
        Menu("Edit") {
            Button("Edit what you typed") { startEditing(.typed, session) }
            Button("Edit the filled-in lines") { startEditing(.filled, session) }
            Divider()
            Button("Write the notes again") {
                if session.summaryEdited == true { confirmRegenerate = true } else { regenerate() }
            }
            .disabled(model.previewMode || meetings.state.isBusy)
            if session.status != "ended" {
                Button("Save to Obsidian") { meetings.exportCurrent() }
                    .disabled(model.previewMode || !meetings.canExportCurrent)
            }
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    private var tabBar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 22) {
                ForEach(Tab.allCases, id: \.self) { item in
                    Button { tab = item } label: {
                        Text(item.rawValue)
                            .font(.system(size: 14, weight: tab == item ? .semibold : .regular))
                            .foregroundStyle(tab == item ? Theme.ink : Theme.secondary)
                            .frame(minHeight: 36)
                            .overlay(alignment: .bottom) {
                                Rectangle().fill(tab == item ? Theme.accent : .clear).frame(height: 2)
                            }
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(tab == item ? .isSelected : [])
                }
                Spacer()
                Button {
                    showsDownload.toggle()
                    meetings.clearDownload()
                } label: { Label("Download transcript", systemImage: "arrow.down.to.line") }
                    .buttonStyle(TextButtonStyle())
                    .disabled(turns.isEmpty)
            }
            ThemeDivider()
        }
    }

    // MARK: Notes

    @ViewBuilder
    private func notesTab(_ session: MeetingSession) -> some View {
        let todos = session.todos ?? []
        let layout = MeetingNotesLayout.build(notes: session.notes ?? "", summary: session.summary ?? "",
                                              links: session.links ?? [], showsTodos: session.todos != nil)
        VStack(alignment: .leading, spacing: 0) {
            if editing != .none {
                editorPanel
            } else if meetings.state == .summarizing, session.id == meetings.currentSession?.id {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Writing your notes on this Mac…").foregroundStyle(Theme.secondary)
                }
                .padding(.top, 24)
                typedOnly(session)
            } else {
                if (session.summary ?? "").isEmpty { unfinished(session) }
                ForEach(Array(layout.lead.enumerated()), id: \.offset) { _, text in
                    Text(text).font(.system(size: 19)).lineSpacing(5).textSelection(.enabled).padding(.top, 24)
                }
                if !todos.isEmpty, !onlyMine {
                    heading("To do").padding(.top, 28)
                    ForEach(todos) { todoRow($0, sessionID: session.id, detail: nil) }
                }
                if !layout.blocks.isEmpty {
                    HStack {
                        heading("Notes")
                        Spacer()
                        if layout.blocks.contains(where: { !$0.typed.isEmpty }), layout.blocks.contains(where: { !$0.lines.isEmpty }) {
                            Button(onlyMine ? "Show everything" : "Show only mine") { onlyMine.toggle() }
                                .buttonStyle(TextButtonStyle())
                        }
                    }
                    .padding(.top, 28)
                    ForEach(Array(layout.blocks.enumerated()), id: \.offset) { index, block in
                        if !onlyMine || !block.typed.isEmpty { notesBlock(block, index: index) }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func typedOnly(_ session: MeetingSession) -> some View {
        if let notes = session.notes, !notes.isEmpty {
            Text(notes).font(.system(size: 16, weight: .semibold)).lineSpacing(5).padding(.top, 18)
        }
    }

    private func unfinished(_ session: MeetingSession) -> some View {
        HStack(spacing: 14) {
            Text("The notes for this meeting have not been written yet.")
                .foregroundStyle(Theme.secondary)
            Button("Write them now") { meetings.exportCurrent() }
                .buttonStyle(TextButtonStyle())
                .disabled(model.previewMode || !meetings.canExportCurrent)
        }
        .padding(.top, 24)
    }

    private func notesBlock(_ block: MeetingNotesLayout.Block, index: Int) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let title = block.heading {
                Text(title).font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.secondary).padding(.top, 6)
            }
            ForEach(Array(block.typed.enumerated()), id: \.offset) { _, line in
                Text(line).font(.system(size: 16, weight: .semibold)).textSelection(.enabled)
            }
            if !onlyMine {
                ForEach(Array(block.lines.enumerated()), id: \.offset) { lineIndex, line in
                    filledLine(line, id: "\(index)-\(lineIndex)")
                }
            }
        }
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private func filledLine(_ line: MeetingNotesLayout.Line, id: String) -> some View {
        let chunks = line.sources.compactMap { seq in meetings.transcript.first { $0.seq == seq } }
        if chunks.isEmpty {
            Text(line.text).font(.system(size: 16)).lineSpacing(4).textSelection(.enabled).padding(.vertical, 4)
        } else {
            Button { player.stop(); openLine = openLine == id ? nil : id } label: {
                Text(line.text).font(.system(size: 16)).lineSpacing(4)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Show where this came from")
            .accessibilityHint("Shows where this came from")
            if openLine == id {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(chunks) { chunk in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 5) {
                                personName(chunk.speaker, MeetingTurn.people(chunk, names: detailSession?.voiceNames))
                                Text("at \(MeetingClockText.position(chunk.offsetS))")
                                    .foregroundStyle(Theme.secondary)
                            }
                            .font(.system(size: 13))
                            Text("\u{201C}\(MeetingTurn.words(chunk, exact: false))\u{201D}")
                                .font(.system(size: 15)).lineSpacing(3).textSelection(.enabled)
                        }
                    }
                    HStack(spacing: 20) {
                        playButton(id: "line-\(id)", chunks: chunks)
                        Button("See it in the transcript") { showInTranscript(chunks[0].seq) }
                        .buttonStyle(TextButtonStyle())
                    }
                    playerProblem
                }
                .padding(.horizontal, 18).padding(.top, 14).padding(.bottom, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.fill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .padding(.bottom, 8)
            }
        }
    }

    private func todoRow(_ todo: MeetingTodo, sessionID: String, detail: String?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Button { meetings.setTodo(sessionID: sessionID, text: todo.text, done: !todo.done) } label: {
                Image(systemName: todo.done ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 17))
                    .foregroundStyle(todo.done ? Theme.accent : Theme.secondary)
                    .frame(width: 24, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(detail == nil ? todo.text : todo.promise)
            .accessibilityValue(todo.done ? "Done" : "Not done")
            VStack(alignment: .leading, spacing: 1) {
                Text(detail == nil ? todo.text : todo.promise)
                    .font(.system(size: 16))
                    .strikethrough(todo.done)
                    .foregroundStyle(todo.done ? Theme.secondary : Theme.ink)
                    .textSelection(.enabled)
                    .accessibilityHidden(true)
                if let detail {
                    Button(detail) { open(sessionID) }
                        .buttonStyle(.plain)
                        .font(.system(size: 13))
                        .foregroundStyle(Theme.secondary)
                        .disabled(!meetings.canLoadSession)
                }
            }
        }
        .padding(.vertical, 3)
    }

    // MARK: Editing

    private var editorPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                heading(editing == .typed ? "What you typed" : "Filled-in lines")
                Spacer()
                Button("Done") { finishEditing() }.buttonStyle(PrimaryButtonStyle())
            }
            if editing == .typed {
                notesEditor(placeholder: "Your own words. Undertone never rewrites them.", minHeight: 260)
            } else {
                TextEditor(text: $summaryDraft)
                    .font(.system(size: 14, design: .monospaced))
                    .scrollContentBackground(.hidden)
                    .frame(minHeight: 320)
                    .onChange(of: summaryDraft) { _, value in
                        if editing == .filled { meetings.updateSummary(value) }
                    }
            }
        }
        .padding(.top, 24)
    }

    private func notesEditor(placeholder: String, minHeight: CGFloat) -> some View {
        ZStack(alignment: .topLeading) {
            if notesDraft.isEmpty {
                Text(placeholder)
                    .foregroundStyle(Theme.secondary)
                    .padding(.leading, 5)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            TextEditor(text: $notesDraft)
                .scrollContentBackground(.hidden)
                .lineSpacing(6)
                .frame(minHeight: minHeight)
                .accessibilityLabel("Your notes")
                .onChange(of: notesDraft) { _, value in meetings.updateNotes(value) }
        }
        .font(.system(size: 17))
        // The text view insets its text by 5 points. This lines it up with the title.
        .padding(.leading, -5)
    }

    private func startEditing(_ target: Editing, _ session: MeetingSession) {
        tab = .notes
        notesDraft = session.notes ?? ""
        summaryDraft = session.summary ?? ""
        editing = target
    }

    private func finishEditing() {
        meetings.flushEdits()
        editing = .none
    }

    private func regenerate() {
        editing = .none
        tab = .notes
        meetings.regenerateSummary()
    }

    // MARK: Transcript

    private var turns: [MeetingTurn] { MeetingTurn.build(meetings.transcript, exact: exactWords) }

    private var transcriptTab: some View {
        let shown = MeetingTurn.matching(turns, query: transcriptQuery, exact: exactWords)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundStyle(Theme.secondary)
                TextField("Find in this transcript", text: $transcriptQuery)
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
                Button(exactWords ? "Hide ums" : "Show every word") { exactWords.toggle() }
                    .buttonStyle(TextButtonStyle())
            }
            .padding(.top, 14)
            if let session = detailSession {
                MeetingVoicesBar(voices: meetings.voices, meetings: meetings, session: session)
                    .padding(.top, 8)
            }
            playerProblem
            if shown.isEmpty {
                Text(transcriptQuery.isEmpty ? "Nothing was said in this recording." : "Nothing matches that.")
                    .foregroundStyle(Theme.secondary)
                    .padding(.top, 18)
            }
            LazyVStack(alignment: .leading, spacing: 16) {
                ForEach(shown) { turn in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 8) {
                            turnName(turn)
                            Text(MeetingClockText.position(turn.start))
                                .monospacedDigit().foregroundStyle(Theme.secondary)
                            playButton(id: "turn-\(turn.id)", chunks: turn.chunks)
                        }
                        .font(.system(size: 13))
                        Text(turnText(turn, exact: exactWords))
                            .font(.system(size: 16)).lineSpacing(4).textSelection(.enabled)
                            .foregroundStyle(turn.isWaiting || turn.hasFailed ? Theme.secondary : Theme.ink)
                    }
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(turn.chunks.contains { $0.seq == scrollToChunk } ? Theme.accentSoft : .clear,
                                in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .padding(.horizontal, -12)
                    .id("turn-\(turn.id)")
                }
            }
            .padding(.top, 16)
        }
    }

    private func turnText(_ turn: MeetingTurn, exact: Bool) -> String {
        if turn.isWaiting { return "Writing this down…" }
        if turn.hasFailed { return "The audio is saved, but these words could not be written down." }
        return turn.text(exact: exact)
    }

    /// A voice can be named right where it speaks.
    @ViewBuilder
    private func turnName(_ turn: MeetingTurn) -> some View {
        if let voice = turn.voice, let session = detailSession {
            MeetingVoiceName(name: MeetingTurn.name(turn.speaker, voice: voice, names: session.voiceNames),
                             given: session.voiceNames?[String(voice)] ?? "") {
                meetings.nameVoice(sessionID: session.id, voice: voice, name: $0)
            }
        } else {
            speakerName(turn.speaker)
        }
    }

    private func speakerName(_ speaker: MeetingSpeaker) -> some View {
        personName(speaker, MeetingTurn.name(speaker, voice: nil, names: nil))
    }

    private func personName(_ speaker: MeetingSpeaker, _ name: String) -> some View {
        Text(name)
            .fontWeight(.semibold)
            .foregroundStyle(speaker == .me ? Theme.accent : Theme.others)
    }

    private func playButton(id: String, chunks: [MeetingChunkRecord]) -> some View {
        let playing = player.playingID == id
        return Button { player.toggle(id: id, chunks: chunks) } label: {
            Label(playing ? "Stop" : "Play", systemImage: playing ? "stop.fill" : "play.fill")
        }
        .buttonStyle(TextButtonStyle())
        .disabled(meetings.state.isRecording)
    }

    @ViewBuilder
    private var playerProblem: some View {
        if let problem = player.problem {
            Text(problem).font(.system(size: 13)).foregroundStyle(Theme.secondary)
        }
    }

    // MARK: Download

    private var downloadPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Download transcript").font(.system(size: 14, weight: .semibold))
            HStack(spacing: 16) {
                ThemeSegments(label: "File type",
                              options: MeetingTranscriptFormat.allCases.map { (value: $0, title: $0.label) },
                              selection: downloadFormat, select: { downloadFormat = $0 })
                Toggle("Keep every um and uh", isOn: $downloadExact)
                Spacer(minLength: 0)
                Button("Download") {
                    Task { await meetings.downloadTranscript(format: downloadFormat, exact: downloadExact) }
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(meetings.download == .saving)
            }
            HStack(spacing: 14) {
                switch meetings.download {
                case .idle: Text(downloadFormat.detail)
                case .saving: Text("Saving…")
                case .failed(let message): Text(message)
                case .saved(let url):
                    Text("Saved to Downloads as \(url.lastPathComponent)")
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                        .buttonStyle(TextButtonStyle())
                }
            }
            .font(.system(size: 13))
            .foregroundStyle(Theme.secondary)
        }
        .padding(.horizontal, 20).padding(.vertical, 16)
        .background(Theme.fill, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .onChange(of: downloadFormat) { _, _ in meetings.clearDownload() }
        .onChange(of: downloadExact) { _, _ in meetings.clearDownload() }
    }

    // MARK: Moving around

    private func heading(_ text: String) -> some View {
        Text(text).font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.secondary)
            .accessibilityAddTraits(.isHeader)
    }

    /// Command-F goes to whichever search field is showing.
    private var findShortcut: some View {
        Button("Find") {
            if let session = detailSession, !isLive(session) { tab = .transcript }
            DispatchQueue.main.async { searchFocused = true }
        }
        .keyboardShortcut("f", modifiers: .command)
        .opacity(0)
        .frame(width: 0, height: 0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func goHome() {
        commitTitle()
        meetings.flushEdits()
        resetPage()
        pendingJump = nil
        selectedSessionID = nil
        Task { await meetings.loadSessions() }
    }

    private func open(_ sessionID: String) {
        guard selectedSessionID != sessionID else { return }
        meetings.flushEdits()
        selectedSessionID = sessionID
        guard meetings.canLoadSession,
              let session = meetings.sessions.first(where: { $0.id == sessionID }) else { return }
        Task { await meetings.load(session) }
    }

    private func resetPage() {
        player.stop()
        meetings.clearDownload()
        assistant.clearPage()
        pageQuestion = ""
        tab = .notes
        editing = .none
        onlyMine = false
        openLine = nil
        transcriptQuery = ""
        scrollToChunk = nil
        showsDownload = false
    }

    private func commitTitle() {
        guard let session = detailSession else { return }
        let trimmed = titleDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            titleDraft = session.title
            return
        }
        titleDraft = trimmed
        meetings.updateTitle(trimmed)
    }

    /// Takes the session Open Meetings asked for, once. The search clears so
    /// its row shows, and a load still in flight is dropped so it cannot
    /// replace that session when it returns.
    static func acceptFocus(model: AppModel) -> String? {
        guard let focus = model.meetingFocusSessionID else { return nil }
        model.meetings.searchQuery = ""
        model.meetings.invalidateLoads()
        model.meetingFocusSessionID = nil
        return focus
    }

    /// Opens the session Open Meetings asked for, or the active session while
    /// switching is blocked. On the list with nothing forcing a page, the list
    /// stays: a meeting that finishes in the background does not take over.
    private func syncSelection() {
        let focus = Self.acceptFocus(model: model)
        if focus == nil, selectedSessionID == nil, meetings.canLoadSession, !meetings.needsRecovery { return }
        let targetID = Self.syncedSelectionID(
            selectedSessionID: selectedSessionID,
            focusSessionID: focus,
            currentSession: meetings.currentSession,
            canLoadSession: meetings.canLoadSession,
            needsRecovery: meetings.needsRecovery
        )
        guard let targetID, selectedSessionID != targetID else { return }
        meetings.flushEdits()
        selectedSessionID = targetID
        guard meetings.currentSession?.id != targetID, meetings.canLoadSession else { return }
        Task {
            // Opened from elsewhere, the list may not be loaded yet.
            if !meetings.sessions.contains(where: { $0.id == targetID }) { await meetings.loadSessions() }
            guard selectedSessionID == targetID,
                  let session = meetings.sessions.first(where: { $0.id == targetID }) else { return }
            await meetings.load(session)
        }
    }

    private func syncDrafts() {
        guard let session = detailSession else { return }
        titleDraft = session.title
        notesDraft = session.notes ?? ""
        summaryDraft = session.summary ?? ""
    }

    /// Preview only: `--meeting` with list, before, live, catchup, notes, source,
    /// transcript, voices, download, ask, email or answer opens one page, so each can be captured in light and dark.
    private func showPreviewPage() {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "--meeting"), arguments.indices.contains(index + 1) else { return }
        let page = arguments[index + 1]
        if page == "list" { return }
        if page == "before" { preparing = meetings.calendar.meetings.first; return }
        if page == "answer" {
            meetings.searchQuery = "What is Northwind waiting on?"
            askEverywhere()
            return
        }
        open(["live", "catchup"].contains(page) ? "preview-sprint-plan" : "preview-quarterly")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            switch page {
            case "source": openLine = "0-0"
            case "transcript": tab = .transcript
            case "voices": tab = .transcript; meetings.showPreviewVoices()
            case "download": showsDownload = true
            case "catchup": Task { await assistant.readCatchUp(sessionID: "preview-sprint-plan") }
            case "email": Task { await assistant.writeEmail(sessionID: "preview-quarterly") }
            case "ask":
                pageQuestion = "What did I promise Priya?"
                Task { await assistant.ask(pageQuestion, sessionID: "preview-quarterly") }
            default: break
            }
        }
    }

    // MARK: Labels

    private func metaLine(_ session: MeetingSession) -> String {
        let date = Date(timeIntervalSince1970: session.startedAt)
        var line = "\(Self.dayTitle(session.startedAt)) at \(date.formatted(date: .omitted, time: .shortened)), "
        line += durationLabel(session)
        if session.notePath != nil { line += ". In Obsidian" }
        if session.summaryEdited == true { line += ". Edited by you" }
        return line
    }

    private func durationLabel(_ session: MeetingSession) -> String {
        guard let endedAt = session.endedAt else { return "Not finished" }
        let minutes = Int((endedAt - session.startedAt) / 60)
        if minutes < 1 { return "Under a minute" }
        return minutes < 60 ? "\(minutes) min" : "\(minutes / 60) h \(minutes % 60) min"
    }
}

// These small views watch the assistant themselves. The page watches the app
// model, which does not change when an answer arrives.

/// The answer in place of the list while its question is still in the box.
private struct HomeAnswer<Meetings: View>: View {
    @ObservedObject var assistant: MeetingAssistant
    let query: String
    let canOpen: (MeetingAnswerSource) -> Bool
    let open: (MeetingAnswerSource) -> Void
    @ViewBuilder let list: Meetings

    var body: some View {
        if MeetingAssistant.showsAnswer(assistant.answer, question: assistant.question, query: query,
                                        askedSessionID: assistant.askedSessionID) {
            MeetingAnswerView(assistant: assistant, sessionID: nil, canOpen: canOpen, open: open)
                .padding(.top, 28)
        } else {
            list
        }
    }
}

private struct PageAnswer: View {
    @ObservedObject var assistant: MeetingAssistant
    let sessionID: String
    let canOpen: (MeetingAnswerSource) -> Bool
    let open: (MeetingAnswerSource) -> Void
    let close: () -> Void

    var body: some View {
        if assistant.answer != .idle, assistant.askedSessionID == sessionID {
            HStack(alignment: .firstTextBaseline, spacing: 14) {
                MeetingAnswerView(assistant: assistant, sessionID: sessionID, canOpen: canOpen, open: open)
                Button("Close", action: close).buttonStyle(TextButtonStyle(color: Theme.secondary))
            }
            .padding(.horizontal, 20).padding(.vertical, 14)
            .background(Theme.fill, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .padding(.bottom, 8)
        }
    }
}

private struct EmailSlot: View {
    @ObservedObject var assistant: MeetingAssistant
    let retry: () -> Void

    var body: some View {
        if assistant.email != .idle {
            MeetingEmailPanel(assistant: assistant, retry: retry).padding(.top, 18)
        }
    }
}

private struct LiveTools: View {
    @ObservedObject var assistant: MeetingAssistant
    let transcript: [MeetingChunkRecord]
    @Binding var showsLiveWords: Bool
    let catchUp: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 20) {
                Button(showsLiveWords ? "Hide live words" : "Show live words") { showsLiveWords.toggle() }
                    .buttonStyle(TextButtonStyle(color: Theme.secondary))
                Spacer()
                Button("Catch me up", action: catchUp)
                    .buttonStyle(TextButtonStyle())
                    .disabled(assistant.catchUp == .working || !transcript.contains { !($0.text ?? "").isEmpty })
            }
            if assistant.catchUp != .idle {
                MeetingCatchUpPanel(assistant: assistant, transcript: transcript, retry: catchUp)
                    .padding(.bottom, 14)
            }
        }
    }
}
