import Foundation

enum JSONValue: Codable, Equatable, Sendable {
    case string(String), number(Double), bool(Bool), object([String: JSONValue]), array([JSONValue]), null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(Double.self) { self = .number(value) }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else if let value = try? container.decode([String: JSONValue].self) { self = .object(value) }
        else { self = .array(try container.decode([JSONValue].self)) }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .bool(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .null: try container.encodeNil()
        }
    }
}

struct EngineError: Codable, Equatable, Sendable {
    let code: String
    let message: String
}

struct LearnedSuggestion: Codable, Identifiable, Equatable, Sendable {
    let id: Int
    let produced: String
    let replacement: String
    let rowID: Int?
    let appBundleID: String?
    let createdAt: Double?
    let reason: String?

    enum CodingKeys: String, CodingKey {
        case id, produced, replacement, rowID = "row_id", appBundleID = "app_bundle_id"
        case createdAt = "created_at", reason
    }

    /// Found by the nightly review, not by a fix the person typed.
    var isFromReview: Bool { reason == "review" }
}

struct HistoryRow: Codable, Identifiable, Equatable, Sendable {
    let id: Int
    var rowID: Int?
    var ts: Double?
    var appBundleID: String?
    var rawText: String?
    var cleanText: String?
    var editedText: String?
    var sttMS: Double?
    var llmMS: Double?
    var insertMS: Double?
    var totalMS: Double?
    var insertMode: String?
    var audioSeconds: Double?
    var guardFired: Bool?
    var model: String?
    var audioPath: String?
    var kind: String?
    var instructionText: String?
    var preferredText: String? {
        [cleanText, rawText].compactMap { $0 }.first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    enum CodingKeys: String, CodingKey {
        case id, rowID = "row_id", ts
        case appBundleID = "app_bundle_id", rawText = "raw_text", cleanText = "clean_text"
        case editedText = "edited_text", sttMS = "stt_ms", llmMS = "llm_ms", insertMS = "insert_ms"
        case totalMS = "total_ms", insertMode = "insert_mode", audioSeconds = "audio_seconds"
        case guardFired = "guard_fired", model, audioPath = "audio_path", kind, instructionText = "instruction_text"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(Int.self, forKey: .id) ?? c.decode(Int.self, forKey: .rowID)
        rowID = try c.decodeIfPresent(Int.self, forKey: .rowID)
        ts = try c.decodeIfPresent(Double.self, forKey: .ts)
        appBundleID = try c.decodeIfPresent(String.self, forKey: .appBundleID)
        rawText = try c.decodeIfPresent(String.self, forKey: .rawText); cleanText = try c.decodeIfPresent(String.self, forKey: .cleanText)
        editedText = try c.decodeIfPresent(String.self, forKey: .editedText)
        sttMS = try c.decodeIfPresent(Double.self, forKey: .sttMS); llmMS = try c.decodeIfPresent(Double.self, forKey: .llmMS)
        insertMS = try c.decodeIfPresent(Double.self, forKey: .insertMS); totalMS = try c.decodeIfPresent(Double.self, forKey: .totalMS)
        insertMode = try c.decodeIfPresent(String.self, forKey: .insertMode); audioSeconds = try c.decodeIfPresent(Double.self, forKey: .audioSeconds)
        guardFired = try Self.decodeBoolOrInteger(c, forKey: .guardFired); model = try c.decodeIfPresent(String.self, forKey: .model)
        audioPath = try c.decodeIfPresent(String.self, forKey: .audioPath)
        kind = try c.decodeIfPresent(String.self, forKey: .kind)
        instructionText = try c.decodeIfPresent(String.self, forKey: .instructionText)
    }

    private static func decodeBoolOrInteger(
        _ container: KeyedDecodingContainer<CodingKeys>, forKey key: CodingKeys
    ) throws -> Bool? {
        guard container.contains(key), try !container.decodeNil(forKey: key) else { return nil }
        if let value = try? container.decode(Bool.self, forKey: key) { return value }
        let value = try container.decode(Int.self, forKey: key)
        guard value == 0 || value == 1 else {
            throw DecodingError.dataCorruptedError(forKey: key, in: container,
                                                   debugDescription: "Expected a boolean or 0/1 integer")
        }
        return value == 1
    }
}

struct MeetingChunkRecord: Codable, Identifiable, Equatable, Sendable {
    let seq: Int
    let offsetS: Double
    let durationS: Double
    let speaker: MeetingSpeaker
    let status: String
    let text: String?
    let sttMS: Double?
    let errorCode: String?
    let retainedPath: String?
    let sourcePath: String?
    let voiceActivity: Bool?
    /// The same words without um and uh. An older engine does not send it.
    let cleanText: String?
    /// Which of the other people said which words, once voices were told apart.
    var voices: [MeetingVoicePart]?
    /// Set only on a piece of a chunk that belongs to one voice; see `pieces`.
    var voice: Int?
    var piece = 0
    /// Where this piece begins in the chunk's audio file.
    var startInFile = 0.0

    var id: Int { seq }

    /// The chunk cut where the voice changes, or the chunk itself.
    var pieces: [MeetingChunkRecord] {
        guard let voices, !voices.isEmpty else { return [self] }
        return voices.enumerated().map { index, part in
            var piece = MeetingChunkRecord(
                seq: seq, offsetS: offsetS + part.start, durationS: part.end - part.start, speaker: speaker,
                status: status, text: part.text, sttMS: sttMS, errorCode: errorCode, retainedPath: retainedPath,
                sourcePath: sourcePath, voiceActivity: voiceActivity, cleanText: part.cleanText)
            piece.voice = part.voice
            piece.piece = index
            piece.startInFile = part.start
            return piece
        }
    }

    enum CodingKeys: String, CodingKey {
        case seq, offsetS = "offset_s", durationS = "duration_s", speaker, status, text
        case sttMS = "stt_ms", errorCode = "error_code", retainedPath = "retained_path"
        case sourcePath = "source_path", voiceActivity = "voice_activity"
        case cleanText = "clean_text", voices
    }

    init(seq: Int, offsetS: Double, durationS: Double, speaker: MeetingSpeaker,
         status: String, text: String?, sttMS: Double?, errorCode: String?,
         retainedPath: String?, sourcePath: String? = nil, voiceActivity: Bool? = nil,
         cleanText: String? = nil) {
        self.seq = seq
        self.offsetS = offsetS
        self.durationS = durationS
        self.speaker = speaker
        self.status = status
        self.text = text
        self.sttMS = sttMS
        self.errorCode = errorCode
        self.retainedPath = retainedPath
        self.sourcePath = sourcePath
        self.voiceActivity = voiceActivity
        self.cleanText = cleanText
    }
}

/// Where one filled-in line came from: the typed line it belongs to, if any,
/// and the transcript chunks that back it.
struct MeetingNoteLink: Codable, Equatable, Sendable {
    let section: String
    let text: String
    let note: String?
    let sources: [Int]
}

/// One action item. The session fields are present only in the list gathered
/// across meetings.
struct MeetingTodo: Codable, Equatable, Identifiable, Sendable {
    let text: String
    var done: Bool
    let mine: Bool
    var sessionID: String?
    var title: String?
    var startedAt: Double?

    var id: String { (sessionID ?? "") + "\n" + text }

    /// For the list headed "You said you would": "You will send v4" reads as
    /// "Send v4". Only the wording on screen changes, never the stored text.
    var promise: String {
        guard mine, let opening = text.range(
            of: #"^you\s+(?:(?:will|need to|have to|agreed to|offered to|promised to|said you would)\s+)?"#,
            options: [.regularExpression, .caseInsensitive]) else { return text }
        let rest = text[opening.upperBound...]
        guard let first = rest.first else { return text }
        return first.uppercased() + rest.dropFirst()
    }

    enum CodingKeys: String, CodingKey {
        case text, done, mine, sessionID = "session_id", title, startedAt = "started_at"
    }
}

struct MeetingSession: Codable, Identifiable, Equatable, Sendable {
    let sessionID: String
    var title: String
    let startedAt: Double
    let endedAt: Double?
    let status: String
    var summary: String?
    let notePath: String?
    let transcriptPath: String?
    let chunkCount: Int
    let chunks: [MeetingChunkRecord]?
    /// Fields an older engine does not send. Each one decodes as absent.
    var notes: String?
    var titleSource: String?
    var summaryEdited: Bool?
    var updatedAt: Double?
    var searchText: String?
    var links: [MeetingNoteLink]?
    var todos: [MeetingTodo]?
    /// Names given to voices, by voice number.
    var voiceNames: [String: String]?

    var id: String { sessionID }

    init(sessionID: String, title: String, startedAt: Double, endedAt: Double? = nil,
         status: String, summary: String? = nil, notePath: String? = nil,
         transcriptPath: String? = nil, chunkCount: Int = 0, chunks: [MeetingChunkRecord]? = nil,
         notes: String? = nil, titleSource: String? = nil, summaryEdited: Bool? = nil,
         updatedAt: Double? = nil, searchText: String? = nil,
         links: [MeetingNoteLink]? = nil, todos: [MeetingTodo]? = nil) {
        self.sessionID = sessionID
        self.title = title
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.status = status
        self.summary = summary
        self.notePath = notePath
        self.transcriptPath = transcriptPath
        self.chunkCount = chunkCount
        self.chunks = chunks
        self.notes = notes
        self.titleSource = titleSource
        self.summaryEdited = summaryEdited
        self.updatedAt = updatedAt
        self.searchText = searchText
        self.links = links
        self.todos = todos
    }

    enum CodingKeys: String, CodingKey {
        case sessionID = "session_id", title, startedAt = "started_at", endedAt = "ended_at"
        case status, summary, notePath = "note_path", transcriptPath = "transcript_path"
        case chunkCount = "chunk_count", chunks, notes, titleSource = "title_source"
        case summaryEdited = "summary_edited", updatedAt = "updated_at", searchText = "search_text"
        case links, todos, voiceNames = "voice_names"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sessionID = try c.decode(String.self, forKey: .sessionID)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? "Meeting"
        startedAt = try c.decodeIfPresent(Double.self, forKey: .startedAt) ?? 0
        endedAt = try c.decodeIfPresent(Double.self, forKey: .endedAt)
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? "unknown"
        summary = try c.decodeIfPresent(String.self, forKey: .summary)
        notePath = try c.decodeIfPresent(String.self, forKey: .notePath)
        transcriptPath = try c.decodeIfPresent(String.self, forKey: .transcriptPath)
        chunkCount = try c.decodeIfPresent(Int.self, forKey: .chunkCount) ?? 0
        chunks = try c.decodeIfPresent([MeetingChunkRecord].self, forKey: .chunks)
        notes = try c.decodeIfPresent(String.self, forKey: .notes)
        titleSource = try c.decodeIfPresent(String.self, forKey: .titleSource)
        summaryEdited = try Self.decodeBoolOrInteger(c, forKey: .summaryEdited)
        updatedAt = try c.decodeIfPresent(Double.self, forKey: .updatedAt)
        searchText = try c.decodeIfPresent(String.self, forKey: .searchText)
        links = try c.decodeIfPresent([MeetingNoteLink].self, forKey: .links)
        todos = try c.decodeIfPresent([MeetingTodo].self, forKey: .todos)
        voiceNames = try c.decodeIfPresent([String: String].self, forKey: .voiceNames)
    }

    /// SQLite stores the edited flag as 0 or 1; a newer engine sends a boolean.
    private static func decodeBoolOrInteger(
        _ container: KeyedDecodingContainer<CodingKeys>, forKey key: CodingKeys
    ) throws -> Bool? {
        guard container.contains(key), try !container.decodeNil(forKey: key) else { return nil }
        if let value = try? container.decode(Bool.self, forKey: key) { return value }
        return try container.decode(Int.self, forKey: key) != 0
    }
}

/// One kind of spoken word cleanup takes out, and how often it did lately.
struct RemovedKind: Codable, Equatable, Identifiable, Sendable {
    let kind: String
    let count: Int
    var kept: Bool

    var id: String { kind }

    /// Nil for a kind this version of the app has no words for.
    var name: String? {
        switch kind {
        case "um_uh": return "\u{201C}Um\u{201D} and \u{201C}uh\u{201D}"
        case "like": return "\u{201C}Like\u{201D} as filler"
        case "you_know": return "\u{201C}You know\u{201D} and \u{201C}I mean\u{201D}"
        case "repeats": return "Repeated words"
        case "changed_mind": return "When I change my mind, like \u{201C}scratch that\u{201D}"
        case "opening_so": return "\u{201C}So\u{201D} at the start"
        case "trailing": return "\u{201C}Or something\u{201D} at the end"
        default: return nil
        }
    }

    /// Um and uh are matched exactly; the rest are read from a comparison.
    var countText: String {
        if count == 0 { return "not lately" }
        return (kind == "um_uh" ? "" : "about ") + (count == 1 ? "once" : "\(count) times")
    }
}

struct EngineResponse: Codable, Equatable, Sendable {
    let id: Int
    let raw: String?
    let clean: String?
    let cleanText: String?
    let rewrite: String?
    let sttMS: Double?
    let llmMS: Double?
    let model: String?
    let whisper: String?
    let cleanup: String?
    let errorMessage: String?
    /// The High cleanup model: `cold` until it has run once, then `warm`.
    let high: String?
    let highModel: String?
    let keepAlive: String?
    let guardFired: Bool?
    let rowID: Int?
    let row: HistoryRow?
    let rows: [HistoryRow]?
    let terms: [String]?
    let replacements: [String: String]?
    let corrections: [String: String]?
    let contextCorrections: [String: String]?
    let config: [String: JSONValue]?
    let suggestions: [LearnedSuggestion]?
    let kinds: [RemovedKind]?
    let suggestion: LearnedSuggestion?
    let learningActionID: Int?
    let learningActionStatus: String?
    let learningClientToken: String?
    let term: String?
    let session: MeetingSession?
    let sessions: [MeetingSession]?
    let sessionID: String?
    let title: String?
    let startedAt: Double?
    let endedAt: Double?
    let summary: String?
    let notePath: String?
    let transcriptPath: String?
    let chunkCount: Int?
    let chunks: [MeetingChunkRecord]?
    let status: String?
    let text: String?
    let errorCode: String?
    let nextOffset: Int?
    let error: EngineError?
    let noSpeech: Bool?
    let reason: String?
    let chunk: String?
    let seq: Int?
    let done: Bool?
    let chunksSent: Int?
    let streamTruncated: Bool?
    let streamInterrupted: Bool?
    /// Live dictation: units cleaned, why the engine fell back to the
    /// one-shot path (nil when it did not), and the time from release to the
    /// final text as the engine measured it.
    let liveUnits: Int?
    let liveFallback: String?
    let liveReleaseMS: Double?
    /// A finished transcript file: its suggested name and its whole text.
    let filename: String?
    let content: String?
    let todos: [MeetingTodo]?
    let answer: MeetingAnswer?
    let catchUp: MeetingCatchUp?
    let voices: MeetingVoicesStatus?
    let lastReview: SpeechReview?
    let running: Bool?
    /// A dictation in pieces from `speech.removed_row`. Transcription answers
    /// with counts under the same name, so this has to accept any shape.
    let segments: JSONValue?

    /// The exact raw transcript, put back together from those pieces.
    var segmentText: String? {
        guard case .array(let pieces) = segments, !pieces.isEmpty else { return nil }
        return pieces.map { piece -> String in
            guard case .object(let fields) = piece, case .string(let text) = fields["text"] else { return "" }
            return text
        }.joined()
    }

    enum CodingKeys: String, CodingKey {
        case id, raw, clean, cleanText = "clean_text", rewrite, sttMS = "stt_ms", llmMS = "llm_ms", model, whisper, cleanup
        case errorMessage = "error_message"
        case high, highModel = "high_model", keepAlive = "keep_alive"
        case guardFired = "guard_fired", rowID = "row_id", row, rows, terms, replacements
        case corrections, contextCorrections = "context_corrections"
        case config, suggestions, suggestion, kinds
        case learningActionID = "action_id", learningActionStatus = "action_status", learningClientToken = "client_token", term
        case session, sessions, sessionID = "session_id", title, startedAt = "started_at", endedAt = "ended_at"
        case summary, notePath = "note_path", transcriptPath = "transcript_path", chunkCount = "chunk_count", chunks
        case status, text, errorCode = "error_code", nextOffset = "next_offset", error
        case noSpeech = "no_speech", reason
        case chunk, seq, done, chunksSent = "chunks_sent"
        case streamTruncated = "stream_truncated", streamInterrupted = "stream_interrupted"
        case liveUnits = "live_units", liveFallback = "live_fallback", liveReleaseMS = "live_release_ms"
        case filename, content, todos, answer, catchUp = "catch_up", voices
        case lastReview = "last_review", running, segments
    }
}

struct AppContext: Codable, Equatable {
    var before: String = ""
    var after: String = ""
    var selected: String = ""
}

/// Non-recording meeting lifecycle phases shown on the dock pill.
enum MeetingPillStatus: String, Equatable, Sendable {
    case preparing
    case savingAudio
    case writingNotes

    var label: String {
        switch self {
        case .preparing: return "Preparing meeting"
        case .savingAudio: return "Saving audio"
        case .writingNotes: return "Writing notes"
        }
    }
}

/// Every state the edge dock can settle into. Hover is deliberately absent:
/// it belongs to the view, not the model. `schedulePillReset` compares these
/// values, so each case stays cheap to compare.
enum PillState: Equatable, Sendable {
    case idle
    case listening(level: Double)
    case working
    case inserted(totalMS: Double)
    case guarded(totalMS: Double)
    case error(String)
    /// Meeting capture is running, with the seconds since it started.
    case recording(elapsed: TimeInterval)
    /// Meeting lifecycle states shown with a spinner: preparing, saving audio,
    /// and writing notes.
    case meetingStatus(MeetingPillStatus)
    /// A meeting problem with a short message and an Open Meetings button.
    case meetingError(String)
    /// A call app took the microphone and the nudge card is offering capture.
    case meetingDetected(DetectedMeeting)
    /// A short receipt: "Saved" after a Quick note, "Meeting ended" after
    /// auto-stop. One case rather than one per message.
    case notice(String)
}
