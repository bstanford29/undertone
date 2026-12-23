import SwiftUI

/// The words one voice said inside a chunk. Together the parts hold every word
/// of the chunk once.
struct MeetingVoicePart: Codable, Equatable, Sendable {
    let voice: Int
    let start: Double
    let end: Double
    let text: String
    let cleanText: String?

    enum CodingKeys: String, CodingKey {
        case voice, start, end, text, cleanText = "clean_text"
    }
}

struct MeetingVoicesStatus: Codable, Equatable, Sendable {
    /// The engine has the library that tells voices apart.
    let available: Bool
    /// The two small models are on this Mac.
    let installed: Bool
}

/// Tells the other people in a finished meeting apart. It can need several
/// minutes, so it has its own connection and never holds up a recording.
@MainActor
final class MeetingVoices: ObservableObject {
    enum Step: Equatable { case idle, downloading, listening, failed(String) }

    @Published private(set) var step: Step = .idle
    @Published private(set) var status: MeetingVoicesStatus?
    /// The meeting `step` is about, so another meeting's page does not show it.
    @Published private(set) var sessionID: String?

    private let engine: EngineClient
    private let previewMode: Bool

    init(engine: EngineClient, previewMode: Bool) {
        self.engine = engine
        self.previewMode = previewMode
        if previewMode { status = MeetingVoicesStatus(available: true, installed: true) }
    }

    var isBusy: Bool { step == .downloading || step == .listening }

    func loadStatus() async {
        guard !previewMode, status?.installed != true else { return }
        // An older engine does not know the question, and then nothing is offered.
        status = try? await engine.meetingVoicesStatus().voices
    }

    /// Returns true when the meeting has new voices to show.
    func find(sessionID: String) async -> Bool {
        guard !previewMode, !isBusy else { return false }
        self.sessionID = sessionID
        if status?.installed != true {
            step = .downloading
            do {
                status = try await engine.meetingVoicesInstall().voices
            } catch {
                step = .failed("The voice models could not be downloaded. Check the internet connection and try again.")
                return false
            }
        }
        step = .listening
        do {
            _ = try await engine.meetingFindVoices(sessionID: sessionID)
            step = .idle
            return true
        } catch {
            step = .failed("The voices could not be told apart. The transcript has not changed.")
            return false
        }
    }
}

/// Above the transcript: the offer to tell voices apart, or the voices found.
struct MeetingVoicesBar: View {
    @ObservedObject var voices: MeetingVoices
    @ObservedObject var meetings: MeetingModel
    let session: MeetingSession

    private var found: [Int] {
        Set(meetings.transcript.flatMap { $0.voices ?? [] }.map(\.voice)).sorted()
    }

    /// Only a finished meeting in which somebody else said something.
    private var canFind: Bool {
        voices.status?.available == true && session.endedAt != nil && meetings.canLoadSession
            && meetings.transcript.contains { $0.speaker == .others && !($0.text ?? "").isEmpty }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if voices.sessionID == session.id, voices.isBusy {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(voices.step == .downloading ? "Getting the voice models. This happens once."
                         : "Listening for different voices. This can take a few minutes.")
                        .foregroundStyle(Theme.secondary)
                }
                .frame(minHeight: 30)
            } else if !found.isEmpty {
                HStack(spacing: 18) {
                    ForEach(found, id: \.self) { voice in
                        MeetingVoiceName(name: MeetingTurn.name(.others, voice: voice, names: session.voiceNames),
                                         given: session.voiceNames?[String(voice)] ?? "") {
                            meetings.nameVoice(sessionID: session.id, voice: voice, name: $0)
                        }
                    }
                }
                .font(.system(size: 14))
                Text((session.voiceNames ?? [:]).count < found.count
                     ? "Click a voice to give it a name. Answers, downloads and new notes will use it."
                     : "Answers, downloads and new notes use these names.")
                    .font(.system(size: 13)).foregroundStyle(Theme.secondary)
            } else if canFind {
                HStack(spacing: 14) {
                    Button("Tell voices apart") {
                        Task {
                            if await voices.find(sessionID: session.id) { await meetings.reload(sessionID: session.id) }
                        }
                    }
                    .buttonStyle(TextButtonStyle())
                    .disabled(voices.isBusy)
                    if voices.status?.installed == false {
                        Text("Downloads two small models once, 37 MB. Your recordings stay on this Mac.")
                            .font(.system(size: 13)).foregroundStyle(Theme.secondary)
                    }
                }
            }
            if voices.sessionID == session.id, case .failed(let problem) = voices.step {
                Text(problem).font(.system(size: 13)).foregroundStyle(Theme.secondary)
            }
        }
        .task { await voices.loadStatus() }
    }
}

/// A voice's name. Clicking it asks who it is.
struct MeetingVoiceName: View {
    let name: String
    let given: String
    let save: (String) -> Void
    @State private var asks = false
    @State private var draft = ""

    var body: some View {
        Button { draft = given; asks = true } label: {
            Text(name).fontWeight(.semibold).foregroundStyle(Theme.others)
        }
        .buttonStyle(.plain)
        .help("Give this voice a name")
        .accessibilityHint("Gives this voice a name")
        .popover(isPresented: $asks, arrowEdge: .bottom) {
            HStack(spacing: 12) {
                TextField("Who is this?", text: $draft)
                    .textFieldStyle(.plain)
                    .frame(width: 180)
                    .onSubmit(commit)
                Button("Save", action: commit).buttonStyle(TextButtonStyle())
            }
            .font(.system(size: 15))
            .padding(.horizontal, 16).padding(.vertical, 8)
        }
    }

    private func commit() {
        asks = false
        let name = String(draft.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
        if name != given { save(name) }
    }
}
