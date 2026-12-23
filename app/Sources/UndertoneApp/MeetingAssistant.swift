import AppKit
import Foundation
import SwiftUI

/// Where one part of an answer came from. A line the person typed, or a note
/// with no trustworthy moment behind it, has no `seq`.
struct MeetingAnswerSource: Codable, Equatable, Sendable {
    let sessionID: String
    let title: String
    let startedAt: Double
    let seq: Int?
    let offsetS: Double?
    let speaker: MeetingSpeaker?
    let quote: String

    enum CodingKeys: String, CodingKey {
        case sessionID = "session_id", title, startedAt = "started_at", seq, offsetS = "offset_s", speaker, quote
    }

    /// "Quarterly planning, today, at 12:04". Inside one meeting its name says nothing.
    @MainActor func label(within sessionID: String?, now: Date = Date(), calendar: Calendar = .current) -> String {
        let moment = offsetS.map { "at \(MeetingClockText.position($0))" }
        if sessionID == self.sessionID { return moment.map { "\($0.prefix(1).uppercased())\($0.dropFirst())" } ?? "In the notes" }
        let day = MeetingView.dayTitle(startedAt, now: now, calendar: calendar)
        let when = ["Today", "Yesterday"].contains(day) ? day.lowercased() : day
        return [title, when, moment].compactMap { $0 }.joined(separator: ", ")
    }
}

struct MeetingAnswerPoint: Codable, Equatable, Sendable {
    let text: String
    let sources: [MeetingAnswerSource]
}

struct MeetingAnswer: Codable, Equatable, Sendable {
    let found: Bool
    let text: String
    let sources: [MeetingAnswerSource]
    let points: [MeetingAnswerPoint]
    let searched: Int
}

struct MeetingCatchUp: Codable, Equatable, Sendable {
    struct Line: Codable, Equatable, Sendable {
        let text: String
        let sources: [Int]
    }
    let lines: [Line]
    let fromS: Double?

    enum CodingKeys: String, CodingKey { case lines, fromS = "from_s" }
}

struct MeetingEmailDraft: Equatable, Sendable {
    let subject: String
    var body: String

    /// Opens a draft in the person's own mail app. They pick who gets it, and
    /// nothing is sent until they send it.
    var mailURL: URL? {
        // URLComponents leaves "+" and "&" readable as separators, so encode strictly.
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        guard let subject = subject.addingPercentEncoding(withAllowedCharacters: allowed),
              let body = body.replacingOccurrences(of: "\n", with: "\r\n")
                .addingPercentEncoding(withAllowedCharacters: allowed) else { return nil }
        return URL(string: "mailto:?subject=\(subject)&body=\(body)")
    }
}

/// Questions, catching up, and the follow-up draft. Each runs the local model
/// for up to a few minutes on its own connection, so a meeting that is still
/// recording keeps saving its audio meanwhile.
@MainActor
final class MeetingAssistant: ObservableObject {
    enum Step<Value: Equatable & Sendable>: Equatable, Sendable {
        case idle
        case working
        case ready(Value)
        case failed(String)
    }

    @Published private(set) var answer: Step<MeetingAnswer> = .idle
    /// The question on screen, and the one meeting it was about, if any.
    @Published private(set) var question = ""
    @Published private(set) var askedSessionID: String?
    @Published private(set) var catchUp: Step<MeetingCatchUp> = .idle
    @Published private(set) var email: Step<MeetingEmailDraft> = .idle

    private let engine: EngineClient
    private let previewMode: Bool
    /// Each names the newest request, so a slow older one cannot replace it.
    private var answerToken = UUID()
    private var catchUpToken = UUID()
    private var emailToken = UUID()

    init(engine: EngineClient, previewMode: Bool) {
        self.engine = engine
        self.previewMode = previewMode
    }

    func ask(_ text: String, sessionID: String? = nil) async {
        let asked = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(500))
        guard !asked.isEmpty else { return }
        let token = UUID()
        answerToken = token
        question = asked
        askedSessionID = sessionID
        guard !previewMode else {
            answer = .ready(sessionID == nil ? PreviewFixtures.meetingAnswer : PreviewFixtures.oneMeetingAnswer)
            return
        }
        answer = .working
        let result: Step<MeetingAnswer>
        do {
            let response = try await engine.meetingAsk(question: asked, sessionID: sessionID)
            result = response.answer.map { .ready($0) } ?? .failed(Self.problem)
        } catch { result = .failed(Self.problem) }
        if answerToken == token { answer = result }
    }

    func clearAnswer() {
        answerToken = UUID()
        answer = .idle
        question = ""
        askedSessionID = nil
    }

    func readCatchUp(sessionID: String) async {
        let token = UUID()
        catchUpToken = token
        guard !previewMode else { catchUp = .ready(PreviewFixtures.meetingCatchUp); return }
        catchUp = .working
        let result: Step<MeetingCatchUp>
        do {
            let response = try await engine.meetingCatchUp(sessionID: sessionID)
            result = response.catchUp.map { .ready($0) } ?? .failed(Self.problem)
        } catch { result = .failed(Self.problem) }
        if catchUpToken == token { catchUp = result }
    }

    func clearCatchUp() {
        catchUpToken = UUID()
        catchUp = .idle
    }

    func writeEmail(sessionID: String) async {
        let token = UUID()
        emailToken = token
        guard !previewMode else { email = .ready(PreviewFixtures.meetingEmail); return }
        email = .working
        let result: Step<MeetingEmailDraft>
        do {
            let response = try await engine.meetingFollowUp(sessionID: sessionID)
            if let subject = response.title, let body = response.text {
                result = .ready(MeetingEmailDraft(subject: subject, body: body))
            } else {
                result = .failed(Self.problem)
            }
        } catch { result = .failed(Self.problem) }
        if emailToken == token { email = result }
    }

    /// Keeps what the person changed in the draft while the page is open.
    func editEmail(_ body: String) {
        guard case .ready(var draft) = email else { return }
        draft.body = body
        email = .ready(draft)
    }

    func clearEmail() {
        emailToken = UUID()
        email = .idle
    }

    /// Clears what belongs to one meeting's page. An answer about every meeting
    /// stays, so going back from one of its sources returns to it.
    func clearPage() {
        if askedSessionID != nil { clearAnswer() }
        clearCatchUp()
        clearEmail()
    }

    /// The list of meetings shows an answer only while its question is still in
    /// the search box. Typing something else goes back to searching.
    nonisolated static func showsAnswer(_ answer: Step<MeetingAnswer>, question: String, query: String,
                                        askedSessionID: String?) -> Bool {
        answer != .idle && askedSessionID == nil
            && query.trimmingCharacters(in: .whitespacesAndNewlines) == question
    }

    private static let problem = "The local model did not answer. Try again."
}

/// A soft panel that opens inside a meeting page, with its own way to close.
private struct AssistantPanel<Content: View>: View {
    let title: String
    let close: () -> Void
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(title).font(.system(size: 14, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Close", action: close).buttonStyle(TextButtonStyle(color: Theme.secondary))
            }
            content
        }
        .padding(.horizontal, 20).padding(.top, 10).padding(.bottom, 16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.fill, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

private struct WorkingLine: View {
    let text: String
    var body: some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.small)
            Text(text).foregroundStyle(Theme.secondary)
        }
    }
}

/// An answer, and under each part the moment it came from.
struct MeetingAnswerView: View {
    @ObservedObject var assistant: MeetingAssistant
    /// The meeting on this page, or nil on the list of meetings.
    let sessionID: String?
    let canOpen: (MeetingAnswerSource) -> Bool
    let open: (MeetingAnswerSource) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch assistant.answer {
            case .idle: EmptyView()
            case .working:
                WorkingLine(text: sessionID == nil ? "Reading your meetings on this Mac…" : "Reading this meeting on this Mac…")
            case .failed(let message): Text(message).foregroundStyle(Theme.secondary)
            case .ready(let answer):
                if answer.found {
                    if !answer.text.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(answer.text).font(.system(size: 19)).lineSpacing(5).textSelection(.enabled)
                            // With points below, those carry the sources.
                            if answer.points.isEmpty { sources(answer.sources) }
                        }
                    }
                    ForEach(Array(answer.points.enumerated()), id: \.offset) { index, point in
                        // The search box already draws a line above the first part.
                        if index > 0 || !answer.text.isEmpty { ThemeDivider() }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(point.text).font(.system(size: 16)).lineSpacing(4).textSelection(.enabled)
                            sources(point.sources)
                        }
                    }
                } else {
                    Text(sessionID == nil ? "I could not find that in your meetings." : "I could not find that in this meeting.")
                        .font(.system(size: 16))
                }
                if sessionID == nil {
                    Text("Answered on this Mac from \(answer.searched == 1 ? "1 meeting" : "\(answer.searched) meetings").")
                        .font(.system(size: 13)).foregroundStyle(Theme.secondary).padding(.top, 6)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func sources(_ sources: [MeetingAnswerSource]) -> some View {
        ForEach(Array(sources.enumerated()), id: \.offset) { _, source in
            Button { open(source) } label: {
                Text(source.label(within: sessionID))
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.accent)
                    .multilineTextAlignment(.leading)
                    .frame(minHeight: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canOpen(source))
            .help("\u{201C}\(source.quote)\u{201D}")
            .accessibilityHint("Shows where this came from")
        }
    }
}

struct MeetingCatchUpPanel: View {
    @ObservedObject var assistant: MeetingAssistant
    let transcript: [MeetingChunkRecord]
    let retry: () -> Void

    var body: some View {
        AssistantPanel(title: "What you missed", close: { assistant.clearCatchUp() }) {
            switch assistant.catchUp {
            case .idle: EmptyView()
            case .working: WorkingLine(text: "Reading the last few minutes…")
            case .failed(let message):
                HStack(spacing: 14) {
                    Text(message).foregroundStyle(Theme.secondary)
                    Button("Try again", action: retry).buttonStyle(TextButtonStyle())
                }
            case .ready(let found):
                if found.lines.isEmpty {
                    Text("Nothing has been said yet.").foregroundStyle(Theme.secondary)
                }
                ForEach(Array(found.lines.enumerated()), id: \.offset) { _, line in
                    HStack(alignment: .firstTextBaseline, spacing: 0) {
                        Text(time(of: line)).font(.system(size: 12).monospacedDigit())
                            .foregroundStyle(Theme.secondary)
                            .frame(width: 56, alignment: .leading)
                        Text(line.text).font(.system(size: 15)).lineSpacing(3).textSelection(.enabled)
                    }
                }
            }
        }
    }

    private func time(of line: MeetingCatchUp.Line) -> String {
        guard let seq = line.sources.first, let chunk = transcript.first(where: { $0.seq == seq }) else { return "" }
        return MeetingClockText.position(chunk.offsetS)
    }
}

struct MeetingEmailPanel: View {
    @ObservedObject var assistant: MeetingAssistant
    let retry: () -> Void
    @State private var copied = false

    var body: some View {
        AssistantPanel(title: "Follow-up email", close: { assistant.clearEmail() }) {
            switch assistant.email {
            case .idle: EmptyView()
            case .working: WorkingLine(text: "Writing a draft from your notes…")
            case .failed(let message):
                HStack(spacing: 14) {
                    Text(message).foregroundStyle(Theme.secondary)
                    Button("Try again", action: retry).buttonStyle(TextButtonStyle())
                }
            case .ready(let draft):
                TextEditor(text: Binding(get: { draft.body }, set: { assistant.editEmail($0); copied = false }))
                    .font(.system(size: 15))
                    .lineSpacing(4)
                    .scrollContentBackground(.hidden)
                    .frame(minHeight: 160)
                    // The text view insets its text by 5 points.
                    .padding(.leading, -5)
                    .accessibilityLabel("Follow-up email draft")
                HStack(spacing: 20) {
                    Button("Open in Mail") {
                        if let url = draft.mailURL { NSWorkspace.shared.open(url) }
                    }
                    .buttonStyle(TextButtonStyle())
                    Button(copied ? "Copied" : "Copy") {
                        NSPasteboard.general.clearContents()
                        copied = NSPasteboard.general.setString(draft.body, forType: .string)
                    }
                    .buttonStyle(TextButtonStyle())
                    Text("Nothing is sent until you send it.")
                        .font(.system(size: 13)).foregroundStyle(Theme.secondary)
                }
            }
        }
    }
}
