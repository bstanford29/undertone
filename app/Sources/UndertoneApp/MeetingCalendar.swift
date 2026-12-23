import EventKit
import Foundation
import SwiftUI

/// One meeting from the person's calendar that has not finished yet.
struct UpcomingMeeting: Equatable, Identifiable, Sendable {
    let id: String
    let title: String
    let startsAt: Date
    let endsAt: Date
    /// Everyone invited except the person, as their calendar names them.
    let people: [String]

    /// "In 19 minutes", "Now", or the time when it is hours away.
    func countdown(now: Date = Date()) -> String {
        let minutes = Int((startsAt.timeIntervalSince(now) / 60).rounded(.up))
        if minutes <= 0 { return "Now" }
        if minutes == 1 { return "In 1 minute" }
        if minutes < 90 { return "In \(minutes) minutes" }
        return "At \(startsAt.formatted(date: .omitted, time: .shortened))"
    }

    /// "Priya and Jordan", "Priya, Jordan and 3 others", or nil when alone.
    var peopleText: String? {
        switch people.count {
        case 0: return nil
        case 1: return people[0]
        case 2: return "\(people[0]) and \(people[1])"
        case 3: return "\(people[0]), \(people[1]) and \(people[2])"
        default: return "\(people[0]), \(people[1]) and \(people.count - 2) others"
        }
    }

    /// A calendar without a display name gives an address. The part before the
    /// "@" is enough to know who it is.
    static func personName(_ name: String?) -> String? {
        guard let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return nil }
        return name.contains("@") ? name.split(separator: "@").first.map(String.init) : name
    }

    /// What is left of today, soonest first, plus anything starting within two
    /// hours, so an evening does not hide a meeting just after midnight.
    static func remaining(_ meetings: [UpcomingMeeting], now: Date, calendar: Calendar = .current) -> [UpcomingMeeting] {
        meetings
            .filter { $0.endsAt > now }
            .filter { calendar.isDate($0.startsAt, inSameDayAs: now) || $0.startsAt.timeIntervalSince(now) < 2 * 3600 }
            .sorted { ($0.startsAt, $0.title) < ($1.startsAt, $1.title) }
    }

    /// The meeting a recording that starts now belongs to. Two at once is a
    /// guess, and a wrong title is worse than none, so that gives nothing.
    static func happening(_ meetings: [UpcomingMeeting], now: Date) -> UpcomingMeeting? {
        let current = meetings.filter { $0.startsAt.addingTimeInterval(-10 * 60) <= now && now < $0.endsAt }
        return current.count == 1 ? current[0] : nil
    }

    /// The newest finished meeting with this name. A call app may have put its
    /// own name in front, as in "Zoom · Roadmap review".
    static func lastTime(_ title: String, in sessions: [MeetingSession]) -> MeetingSession? {
        let wanted = plain(title)
        guard !wanted.isEmpty else { return nil }
        return sessions
            .filter { $0.status != "recording" && $0.endedAt != nil }
            .filter { session in
                let name = plain(session.title)
                return name == wanted || session.title.contains("·")
                    && plain(session.title.components(separatedBy: "·").dropFirst().joined(separator: "·")) == wanted
            }
            .max { $0.startedAt < $1.startedAt }
    }

    private static func plain(_ title: String) -> String {
        title.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }.joined(separator: " ")
    }
}

/// What the person wants to cover, kept in a private file until the meeting starts.
struct MeetingPlans: Codable, Equatable, Sendable {
    struct Plan: Codable, Equatable, Sendable {
        var text: String
        var endsAt: Double
    }
    private(set) var plans: [String: Plan] = [:]

    subscript(id: String) -> String { plans[id]?.text ?? "" }

    mutating func set(_ text: String, for meeting: UpcomingMeeting) {
        plans[meeting.id] = text.isEmpty ? nil : Plan(text: text, endsAt: meeting.endsAt.timeIntervalSince1970)
    }

    mutating func remove(_ id: String) { plans[id] = nil }

    /// A plan nobody used is dropped two weeks after its meeting.
    mutating func prune(now: Date) {
        plans = plans.filter { $0.value.endsAt > now.timeIntervalSince1970 - 14 * 86_400 }
    }
}

/// Reads the calendars already on this Mac. Nothing is written to them, and
/// nothing about them is sent anywhere.
@MainActor
final class MeetingCalendar: ObservableObject {
    enum Access: Equatable { case notAsked, allowed, refused }

    @Published private(set) var access: Access
    @Published private(set) var meetings: [UpcomingMeeting] = []
    @Published private(set) var plans = MeetingPlans()
    @Published var hidesOffer: Bool {
        didSet { if !previewMode { UserDefaults.standard.set(hidesOffer, forKey: Self.hidesOfferKey) } }
    }

    private static let hidesOfferKey = "meetingCalendarOfferHidden"
    private let previewMode: Bool
    private let plansURL: URL
    private lazy var store = EKEventStore()
    private var observer: NSObjectProtocol?

    init(previewMode: Bool, plansURL: URL? = nil) {
        self.previewMode = previewMode
        self.plansURL = plansURL ?? URL(fileURLWithPath: NSString(string: "~/.undertone/meetings/plans.json").expandingTildeInPath)
        hidesOffer = !previewMode && UserDefaults.standard.bool(forKey: Self.hidesOfferKey)
        access = previewMode ? .allowed : Self.currentAccess()
        if previewMode {
            meetings = PreviewFixtures.upcomingMeetings
            plans.set("Can the roadmap move up a week?\nWho names the last two intake fields?", for: meetings[0])
        } else if let data = try? Data(contentsOf: self.plansURL),
                  let saved = try? JSONDecoder().decode(MeetingPlans.self, from: data) {
            plans = saved
        }
    }

    private static func currentAccess() -> Access {
        switch EKEventStore.authorizationStatus(for: .event) {
        case .notDetermined: return .notAsked
        case .fullAccess: return .allowed
        default: return .refused
        }
    }

    /// Shows the system's own question. Only a press of the button calls this.
    func requestAccess() async {
        guard !previewMode else { return }
        let store = store
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            store.requestFullAccessToEvents { @Sendable _, _ in done.resume() }
        }
        access = Self.currentAccess()
        refresh()
    }

    func refresh(now: Date = Date()) {
        guard !previewMode else { return }
        var kept = plans
        kept.prune(now: now)
        if kept != plans { plans = kept; savePlans() }
        if access != Self.currentAccess() { access = Self.currentAccess() }
        guard access == .allowed else { if !meetings.isEmpty { meetings = [] }; return }
        if observer == nil {
            observer = NotificationCenter.default.addObserver(
                forName: .EKEventStoreChanged, object: store, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.refresh() }
                }
        }
        let range = store.predicateForEvents(withStart: now.addingTimeInterval(-12 * 3600),
                                             end: now.addingTimeInterval(26 * 3600), calendars: nil)
        let found = store.events(matching: range).compactMap(Self.meeting)
        let remaining = UpcomingMeeting.remaining(found, now: now)
        if remaining != meetings { meetings = remaining }
    }

    private static func meeting(_ event: EKEvent) -> UpcomingMeeting? {
        guard !event.isAllDay, event.status != .canceled, let start = event.startDate, let end = event.endDate else { return nil }
        let attendees = event.attendees ?? []
        if attendees.contains(where: { $0.isCurrentUser && $0.participantStatus == .declined }) { return nil }
        let people = attendees
            .filter { !$0.isCurrentUser && $0.participantType != .room && $0.participantType != .resource }
            .compactMap { UpcomingMeeting.personName($0.name) }
        let title = event.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return UpcomingMeeting(id: "\(event.calendarItemIdentifier)-\(Int(start.timeIntervalSince1970))",
                               title: title.isEmpty ? "Meeting" : String(title.prefix(200)),
                               startsAt: start, endsAt: end, people: people)
    }

    // MARK: What to cover

    func setPlan(_ text: String, for meeting: UpcomingMeeting) {
        plans.set(text, for: meeting)
        savePlans()
    }

    func removePlan(_ id: String) {
        plans.remove(id)
        savePlans()
    }

    private func savePlans() {
        guard !previewMode else { return }
        let files = FileManager.default
        try? files.createDirectory(at: plansURL.deletingLastPathComponent(), withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
        guard let data = try? JSONEncoder().encode(plans), (try? data.write(to: plansURL, options: .atomic)) != nil else { return }
        try? files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: plansURL.path)
    }

    /// The calendar meeting a new recording belongs to, with its plan.
    func current(now: Date = Date()) -> (meeting: UpcomingMeeting, plan: String)? {
        refresh(now: now)
        return UpcomingMeeting.happening(meetings, now: now).map { ($0, plans[$0.id]) }
    }
}

// MARK: - The list of meetings

/// What is next today, above the to-dos.
struct UpcomingMeetingsSection: View {
    @ObservedObject var calendar: MeetingCalendar
    let open: (UpcomingMeeting) -> Void

    var body: some View {
        // Redrawn each minute, so the countdown and finished meetings stay right.
        TimelineView(.periodic(from: Date(), by: 60)) { context in
            let left = UpcomingMeeting.remaining(calendar.meetings, now: context.date)
            VStack(alignment: .leading, spacing: 0) {
                if let next = left.first {
                    HStack(spacing: 24) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(next.countdown(now: context.date)).foregroundStyle(Theme.secondary)
                            Text(next.title).font(.system(size: 20, weight: .semibold)).lineLimit(2)
                            if let people = next.peopleText { Text(people).foregroundStyle(Theme.secondary) }
                        }
                        Spacer(minLength: 0)
                        Button("Get ready") { open(next) }.buttonStyle(PrimaryButtonStyle())
                    }
                    .padding(.horizontal, 22).padding(.vertical, 18)
                    .background(Theme.accentSoft, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    ForEach(left.dropFirst().prefix(4)) { meeting in
                        Button { open(meeting) } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 0) {
                                Text(meeting.startsAt.formatted(date: .omitted, time: .shortened))
                                    .font(.system(size: 12).monospacedDigit())
                                    .foregroundStyle(Theme.secondary)
                                    .frame(width: Theme.timeWidth, alignment: .leading)
                                Text(meeting.title).font(.system(size: 15))
                                if let people = meeting.peopleText {
                                    Text("  with \(people)").foregroundStyle(Theme.secondary).lineLimit(1)
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(.vertical, 8)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.top, 6)
                } else if calendar.access == .notAsked, !calendar.hidesOffer {
                    HStack(spacing: 18) {
                        Text("See your next meeting here. Undertone only reads the calendar on this Mac.")
                            .foregroundStyle(Theme.secondary)
                        Spacer(minLength: 0)
                        Button("Show my calendar") { Task { await calendar.requestAccess() } }
                            .buttonStyle(TextButtonStyle())
                        Button("Not now") { calendar.hidesOffer = true }
                            .buttonStyle(TextButtonStyle(color: Theme.secondary))
                    }
                }
            }
            // Reads the calendar again, so a page left open overnight shows the new day.
            .onChange(of: context.date) { _, now in calendar.refresh(now: now) }
            .padding(.top, left.isEmpty && (calendar.access != .notAsked || calendar.hidesOffer) ? 0 : 24)
        }
    }
}

// MARK: - One meeting, before it starts

struct MeetingBeforePage: View {
    @ObservedObject var calendar: MeetingCalendar
    @ObservedObject var meetings: MeetingModel
    let meeting: UpcomingMeeting
    let back: () -> Void
    let openSession: (String) -> Void
    @State private var plan = ""
    @State private var last: MeetingSession?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: back) { Label("Meetings", systemImage: "chevron.left") }
                .buttonStyle(TextButtonStyle(color: Theme.secondary))
            HStack(alignment: .firstTextBaseline, spacing: 24) {
                Text(meeting.title).font(.system(size: 26, weight: .semibold)).textSelection(.enabled)
                Spacer(minLength: 0)
                Button("Start notes") {
                    meetings.start(title: meeting.title, notes: plan, planID: meeting.id)
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(meetings.previewMode || meetings.state.isBusy || meetings.hasPendingRecovery)
            }
            .padding(.top, 6)
            Text(when).foregroundStyle(Theme.secondary).padding(.top, 2)

            heading("What do you want to cover?").padding(.top, 30)
            ZStack(alignment: .topLeading) {
                if plan.isEmpty {
                    Text("A question, or something not to forget.")
                        .foregroundStyle(Theme.secondary)
                        .padding(.leading, 5)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                TextEditor(text: $plan)
                    .scrollContentBackground(.hidden)
                    .lineSpacing(6)
                    .frame(minHeight: 96)
                    .accessibilityLabel("What do you want to cover?")
                    .onChange(of: plan) { _, value in
                        if value != calendar.plans[meeting.id] { calendar.setPlan(value, for: meeting) }
                    }
            }
            .font(.system(size: 16))
            .padding(.horizontal, 13).padding(.vertical, 14)
            .background(Theme.fill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .padding(.top, 8)
            Text("These become the first lines of your notes.")
                .font(.system(size: 13)).foregroundStyle(Theme.secondary).padding(.top, 6)

            if let last { lastTime(last) }
        }
        .onAppear { plan = calendar.plans[meeting.id] }
        .task(id: meeting.id) {
            guard let match = UpcomingMeeting.lastTime(meeting.title, in: meetings.sessions) else { return }
            last = await meetings.notes(of: match)
        }
    }

    private var when: String {
        let time = meeting.startsAt.formatted(date: .omitted, time: .shortened)
        let day = MeetingView.dayTitle(meeting.startsAt.timeIntervalSince1970)
        return "\(day) at \(time)" + (meeting.peopleText.map { " with \($0)" } ?? "")
    }

    @ViewBuilder
    private func lastTime(_ session: MeetingSession) -> some View {
        let open = (session.todos ?? []).enumerated().filter { !$0.element.done || ticked.contains($0.element.text) }
        if !open.isEmpty {
            heading("Still open from last time").padding(.top, 30).padding(.bottom, 6)
            ForEach(open, id: \.offset) { _, todo in
                Button { toggle(todo, session) } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Image(systemName: todo.done ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 17))
                            .foregroundStyle(todo.done ? Theme.accent : Theme.secondary)
                            .frame(width: 24, height: 28)
                        Text(todo.promise).font(.system(size: 16))
                            .strikethrough(todo.done)
                            .foregroundStyle(todo.done ? Theme.secondary : Theme.ink)
                            .multilineTextAlignment(.leading)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(todo.done ? "Done" : "Not done")
            }
        }
        let layout = MeetingNotesLayout.build(notes: "", summary: session.summary ?? "", links: [], showsTodos: true)
        let lines = layout.lead + layout.blocks.flatMap { $0.lines.map(\.text) }
        if !lines.isEmpty {
            heading("Where you left off, \(MeetingView.dayTitle(session.startedAt).lowercasedDay)").padding(.top, 30)
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(lines.prefix(4).enumerated()), id: \.offset) { _, line in
                    Text(line).font(.system(size: 16)).lineSpacing(4).textSelection(.enabled)
                }
            }
            .padding(.top, 8)
            Button("Open those notes") { openSession(session.id) }
                .buttonStyle(TextButtonStyle())
                .disabled(!meetings.canLoadSession)
                .padding(.top, 4)
        }
    }

    /// Ticked here, so it stays on the page crossed out instead of vanishing.
    @State private var ticked: Set<String> = []

    private func toggle(_ todo: MeetingTodo, _ session: MeetingSession) {
        ticked.insert(todo.text)
        if let index = last?.todos?.firstIndex(where: { $0.text == todo.text }) {
            last?.todos?[index].done.toggle()
        }
        meetings.setTodo(sessionID: session.id, text: todo.text, done: !todo.done)
    }

    private func heading(_ text: String) -> some View {
        Text(text).font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.secondary)
            .accessibilityAddTraits(.isHeader)
    }
}

private extension String {
    /// "Today" and "Yesterday" read as plain words inside a heading.
    var lowercasedDay: String { ["Today", "Yesterday"].contains(self) ? lowercased() : self }
}
