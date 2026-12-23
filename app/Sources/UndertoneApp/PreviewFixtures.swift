import Foundation

enum PreviewFixtures {
    private static let now = Date().timeIntervalSince1970

    static let rows: [HistoryRow] = [
        HistoryRow(
            id: 312, ts: now - 4 * 60, appBundleID: "com.openai.codex",
            rawText: "Um so hey can you uh send me the the report by Tuesday no wait Wednesday",
            cleanText: "Hey, can you send me the report by Wednesday?",
            editedText: nil, sttMS: 174, llmMS: 783, insertMS: 30, totalMS: 957,
            insertMode: "ax", audioSeconds: 15, guardFired: false, model: "qwen3.5 · medium", audioPath: nil
        ),
        HistoryRow(
            id: 311, ts: now - 2 * 60 * 60, appBundleID: "com.anthropic.claudefordesktop",
            rawText: "One of the best features I love about this thing is that it doesn't take over my clipboard",
            cleanText: "One of the best features I love about this thing is that it doesn't take over my clipboard.",
            editedText: nil, sttMS: 120, llmMS: 480, insertMS: 40, totalMS: 640,
            insertMode: "type", audioSeconds: 9, guardFired: false, model: "qwen3.5 · medium", audioPath: nil
        ),
        HistoryRow(
            id: 310, ts: now - 5 * 60 * 60, appBundleID: "com.openai.codex",
            rawText: "Okay can you tell me what you fixed because I just see a lot here right now",
            cleanText: "Okay, can you tell me what you fixed, because I just see a lot here right now?",
            editedText: nil, sttMS: 100, llmMS: 210, insertMS: 39, totalMS: 349,
            insertMode: "ax", audioSeconds: 4, guardFired: false, model: "qwen3.5 · medium", audioPath: nil
        ),
        HistoryRow(
            id: 309, ts: now - 1 * 86_400, appBundleID: "com.mitchellh.ghostty",
            rawText: "git commit dash m tidy the release notes",
            cleanText: "git commit -m tidy the release notes",
            editedText: nil, sttMS: 0, llmMS: 0, insertMS: 0, totalMS: 0,
            insertMode: "skipped", audioSeconds: 3, guardFired: true, model: nil, audioPath: nil
        ),
        HistoryRow(
            id: 308, ts: now - 2 * 86_400, appBundleID: "com.apple.MobileSMS",
            rawText: "Tell Jordan the pickup is at three not four",
            cleanText: "Tell Jordan the pickup is at three, not four.",
            editedText: nil, sttMS: 100, llmMS: 270, insertMS: 40, totalMS: 410,
            insertMode: "ax", audioSeconds: 3, guardFired: false, model: "qwen3.5 · medium", audioPath: nil
        ),
    ]

    static let terms = ["Northwind", "Obsidian", "Ollama", "Whisper"]
    static let commandSelection = "The original paragraph selected in Mail stays available while Command Mode rewrites it."
    static let commandInstruction = "Make this shorter"
    static let commandRewrite = "Command Mode keeps the selected meaning while shortening it."
    static let replacements = [
        "btw": "by the way",
        "gh": "GitHub",
        "otw": "on the way",
        "my work email": "avery@…",
        "sign off": "Thanks, Avery",
    ]
    static let corrections = [
        "Avry": "Avery",
        "north wind": "Northwind",
        "Olama": "Ollama",
    ]
    static let contextCorrections = [
        "Cash": "Kash",
    ]

    static let removedKinds = [
        RemovedKind(kind: "um_uh", count: 41, kept: false),
        RemovedKind(kind: "like", count: 28, kept: false),
        RemovedKind(kind: "you_know", count: 12, kept: false),
        RemovedKind(kind: "repeats", count: 9, kept: false),
        RemovedKind(kind: "changed_mind", count: 6, kept: false),
        RemovedKind(kind: "opening_so", count: 1, kept: true),
        RemovedKind(kind: "trailing", count: 0, kept: false),
    ]

    static let suggestions = [
        LearnedSuggestion(id: 1, produced: "Quinn", replacement: "Qwen", rowID: 312,
                          appBundleID: "com.openai.codex", createdAt: now - 90, reason: "capitalized"),
        LearnedSuggestion(id: 2, produced: "Valora", replacement: "Velora", rowID: 298,
                          appBundleID: "com.apple.mail", createdAt: now - 20_000, reason: "review"),
    ]
    static let reviewedDictation = "Morning. Can you ask Valora if the roadmap is ready before the Northwind call? Thanks."
    static let lastReview = SpeechReview(finishedAt: now - 86_400, outcome: "found", studied: 46, found: 1)

    static let meetingTranscript = [
        MeetingChunkRecord(seq: 0, offsetS: 0, durationS: 10, speaker: .others,
                           status: "complete", text: "We can make the changes at the end once the latest version is confirmed.",
                           sttMS: 172, errorCode: nil, retainedPath: nil),
        MeetingChunkRecord(seq: 1, offsetS: 10, durationS: 10, speaker: .me,
                           status: "complete", text: "Agreed. Let us send the v4 before the next call.",
                           sttMS: 166, errorCode: nil, retainedPath: nil),
        MeetingChunkRecord(seq: 2, offsetS: 20, durationS: 10, speaker: .others,
                           status: "pending", text: nil, sttMS: nil, errorCode: nil, retainedPath: nil),
    ]

    static let finishedTranscript = [
        MeetingChunkRecord(seq: 0, offsetS: 0, durationS: 10, speaker: .others, status: "complete",
                           text: "Um, so the v4 plan is confirmed, and it replaces the v3 diagram.",
                           sttMS: 172, errorCode: nil, retainedPath: nil,
                           cleanText: "So the v4 plan is confirmed, and it replaces the v3 diagram."),
        MeetingChunkRecord(seq: 1, offsetS: 10, durationS: 10, speaker: .me, status: "complete",
                           text: "Good. I will uh send v4 to Priya on Tuesday, before the next call.",
                           sttMS: 166, errorCode: nil, retainedPath: nil,
                           cleanText: "Good. I will send v4 to Priya on Tuesday, before the next call."),
        MeetingChunkRecord(seq: 2, offsetS: 20, durationS: 10, speaker: .others, status: "complete",
                           text: "Please do. Northwind needs the roadmap before their next review.",
                           sttMS: 170, errorCode: nil, retainedPath: nil,
                           cleanText: "Please do. Northwind needs the roadmap before their next review."),
        MeetingChunkRecord(seq: 3, offsetS: 30, durationS: 10, speaker: .others, status: "complete",
                           text: "And um let us keep the old diagram up for one more week.",
                           sttMS: 168, errorCode: nil, retainedPath: nil,
                           cleanText: "And let us keep the old diagram up for one more week."),
        MeetingChunkRecord(seq: 4, offsetS: 42, durationS: 10, speaker: .me, status: "complete",
                           text: "Two fields in the intake form still have no name.",
                           sttMS: 160, errorCode: nil, retainedPath: nil,
                           cleanText: "Two fields in the intake form still have no name."),
    ]

    /// The same meeting after its voices were told apart. The first part has two.
    static let voicedTranscript = finishedTranscript.map { chunk in
        guard chunk.speaker == .others, let text = chunk.text else { return chunk }
        var voiced = chunk
        voiced.voices = chunk.seq == 0
            ? [MeetingVoicePart(voice: 1, start: 0, end: 5, text: "Um, so the v4 plan is confirmed,",
                                cleanText: "So the v4 plan is confirmed,"),
               MeetingVoicePart(voice: 2, start: 5, end: 10, text: "and it replaces the v3 diagram.",
                                cleanText: "and it replaces the v3 diagram.")]
            : [MeetingVoicePart(voice: chunk.seq == 2 ? 1 : 2, start: 0, end: chunk.durationS, text: text,
                                cleanText: chunk.cleanText)]
        return voiced
    }

    static let meetingLinks = [
        MeetingNoteLink(section: "Key points", text: "The v4 sprint plan is confirmed and replaces the v3 diagram.",
                        note: "is v4 final?", sources: [0]),
        MeetingNoteLink(section: "Key points", text: "Northwind needs the roadmap before their next review.",
                        note: "roadmap, who is waiting", sources: [2]),
        MeetingNoteLink(section: "Key points", text: "Two fields in the intake form still have no name.",
                        note: nil, sources: [4]),
        MeetingNoteLink(section: "Decisions", text: "Keep the old diagram available for one more week.",
                        note: "is v4 final?", sources: [3]),
        MeetingNoteLink(section: "Action items", text: "You send v4 to Priya on Tuesday.", note: nil, sources: [1]),
    ]

    private static func answerSource(_ title: String, _ session: String, daysAgo: Double, seq: Int, at offset: Double,
                                     _ speaker: MeetingSpeaker, _ quote: String) -> MeetingAnswerSource {
        MeetingAnswerSource(sessionID: session, title: title, startedAt: now - daysAgo * 86_400, seq: seq,
                            offsetS: offset, speaker: speaker, quote: quote)
    }

    static let meetingAnswer = MeetingAnswer(
        found: true, text: "", sources: [],
        points: [
            MeetingAnswerPoint(text: "Northwind needs the roadmap before their next review.", sources: [
                answerSource("Quarterly planning", "preview-quarterly", daysAgo: 3, seq: 2, at: 20, .others,
                             "Please do. Northwind needs the roadmap before their next review.")]),
            MeetingAnswerPoint(text: "Two fields in the intake form still have no name.", sources: [
                answerSource("Quarterly planning", "preview-quarterly", daysAgo: 3, seq: 4, at: 42, .me,
                             "Two fields in the intake form still have no name.")]),
        ], searched: 4)

    static let oneMeetingAnswer = MeetingAnswer(
        found: true, text: "You said you would send v4 to Priya on Tuesday, before the next call.", sources: [
            answerSource("Quarterly planning", "preview-quarterly", daysAgo: 3, seq: 1, at: 10, .me,
                         "Good. I will send v4 to Priya on Tuesday, before the next call.")],
        points: [], searched: 1)

    static let meetingCatchUp = MeetingCatchUp(lines: [
        .init(text: "They will make the changes at the end, once the latest version is confirmed.", sources: [0]),
        .init(text: "You agreed to send v4 before the next call.", sources: [1]),
    ], fromS: 0)

    static let meetingEmail = MeetingEmailDraft(subject: "Follow-up: Quarterly planning", body: """
    Hi all,

    The v4 sprint plan is final and replaces the v3 diagram. We will keep the old diagram available for one more week.

    I will send v4 to Priya on Tuesday. Two fields in the intake form still need names. Who can pick those?
    """)

    static let upcomingMeetings = [
        UpcomingMeeting(id: "preview-next", title: "Quarterly planning", startsAt: Date(timeIntervalSince1970: now + 19 * 60),
                        endsAt: Date(timeIntervalSince1970: now + 49 * 60), people: ["Priya", "Jordan"]),
        UpcomingMeeting(id: "preview-later", title: "Northwind check-in", startsAt: Date(timeIntervalSince1970: now + 100 * 60),
                        endsAt: Date(timeIntervalSince1970: now + 130 * 60), people: ["Sam"]),
    ]

    static let openTodos = [
        MeetingTodo(text: "You send v4 to Priya on Tuesday.", done: false, mine: true,
                    sessionID: "preview-quarterly", title: "Quarterly planning", startedAt: now - 3 * 86_400),
        MeetingTodo(text: "You share the intake checklist with Jordan.", done: false, mine: true,
                    sessionID: "preview-northwind-intake", title: "Northwind onboarding walkthrough",
                    startedAt: now - 6 * 86_400),
    ]

    static let meetingSummary = """
    The v4 plan is final, and Northwind is waiting for the roadmap.

    ## Key points
    - The v4 sprint plan is confirmed and replaces the v3 diagram.
    - Northwind needs the roadmap before their next review.
    - Two fields in the intake form still have no name.

    ## Decisions
    - Keep the old diagram available for one more week.

    ## Action items
    - You send v4 to Priya on Tuesday.
    - Priya confirms the roadmap.
    """

    static let meetingNotes = """
    is v4 final?
    roadmap, who is waiting
    """

    static let meetingSessions = [
        MeetingSession(sessionID: "preview-quarterly", title: "Quarterly planning",
                       startedAt: now - 3 * 86_400, endedAt: now - 3 * 86_400 + 2_400,
                       status: "ended", summary: meetingSummary,
                       notePath: "~/Documents/Obsidian/Meetings/2026-09-12 Quarterly planning.md",
                       chunkCount: finishedTranscript.count, chunks: finishedTranscript,
                       notes: meetingNotes, titleSource: "auto", summaryEdited: false,
                       updatedAt: now - 3 * 86_400 + 2_500,
                       searchText: (["quarterly planning", meetingSummary, meetingNotes]
                                    .joined(separator: " ")).lowercased(),
                       links: meetingLinks,
                       todos: [MeetingTodo(text: "You send v4 to Priya on Tuesday.", done: false, mine: true),
                               MeetingTodo(text: "Priya confirms the roadmap.", done: true, mine: false)]),
        MeetingSession(sessionID: "preview-sprint-plan", title: "Sprint plan review",
                       startedAt: now - 12 * 60, status: "recording", chunkCount: meetingTranscript.count,
                       chunks: meetingTranscript,
                       notes: "Live notes go here while the meeting runs.",
                       titleSource: "user", summaryEdited: false, updatedAt: now - 60,
                       searchText: "sprint plan review live notes go here while the meeting runs."),
        MeetingSession(sessionID: "preview-northwind-intake", title: "Northwind onboarding walkthrough",
                       startedAt: now - 6 * 86_400, endedAt: now - 6 * 86_400 + 1_500,
                       status: "ended",
                       summary: """
                       ## Key points
                       - The intake queue is two weeks behind.

                       ## Decisions
                       - None noted.

                       ## Action items
                       - Jordan drafts the new intake checklist.
                       """,
                       chunkCount: 5, notes: "", titleSource: "auto", summaryEdited: false,
                       updatedAt: now - 6 * 86_400 + 1_600,
                       searchText: "northwind onboarding walkthrough the intake queue is two weeks behind jordan drafts the new intake checklist"),
        MeetingSession(sessionID: "preview-vendor-renewal", title: "Vendor renewal review",
                       startedAt: now - 11 * 86_400, endedAt: now - 11 * 86_400 + 900,
                       status: "needs_vault",
                       summary: """
                       ## Key points
                       - The vendor portal needs a new login.

                       ## Decisions
                       - Renew the license this month.

                       ## Action items
                       - None noted.
                       """,
                       chunkCount: 3, notes: "The old login is retired. Ask the vendor.",
                       titleSource: "user", summaryEdited: true, updatedAt: now - 11 * 86_400 + 1_000,
                       searchText: "vendor renewal review the vendor portal needs a new login renew the license this month the old login is retired ask the vendor"),
    ]

    static let config: [String: JSONValue] = [
        "cleanup_level": .string("medium"),
        "sounds": .bool(true),
        "stream_insert": .bool(true),
        "whisper_mode": .bool(false),
        "learn_from_corrections": .bool(false),
    ]

    /// Preview screenshots always show the slower-on-battery warning so the
    /// light and dark captures are repeatable whether the Mac is plugged in.
    static let slowerOnBattery = true

    /// Zoom holds the microphone, so the dock can show the nudge card.
    static let detectedMeeting = detectedZoom

    /// The fixtures carry what the detector would have filled in: the
    /// platform it settled on, the mic owner signal, and the pid it tracks.
    static let detectedZoom = DetectedMeeting(
        appName: "Zoom", suggestedTitle: "Sprint plan review", bundleID: "us.zoom.xos",
        platform: .zoom, source: .micOwner, pid: 4821
    )

    static let detectedTeams = DetectedMeeting(
        appName: "Microsoft Teams", suggestedTitle: "Northwind intake sync", bundleID: "com.microsoft.teams2",
        platform: .teams, source: .micOwner, pid: 4822
    )

    /// A browser call: Chrome holds the mic and a Meet tab is open.
    static let detectedMeetInChrome = DetectedMeeting(
        appName: "Chrome", suggestedTitle: "Meet - abc-defg-hij", bundleID: "com.google.Chrome",
        platform: .meet, source: .micOwner, pid: 4823, browserName: "Chrome"
    )

    static let detectedFaceTime = DetectedMeeting(
        appName: "FaceTime", suggestedTitle: "FaceTime call", bundleID: "com.apple.FaceTime",
        platform: .facetime, source: .micOwner, pid: 4824
    )

    static func detectedMeeting(named name: String) -> DetectedMeeting {
        switch name {
        case "teams": return detectedTeams
        case "meet", "chrome": return detectedMeetInChrome
        case "facetime": return detectedFaceTime
        default: return detectedZoom
        }
    }

    /// The engine as Settings and the ribbon see it when everything is warm.
    static let engineHealth = EngineHealth(
        reachable: true, whisper: "warm", cleanup: "warm", model: "qwen3.5:latest",
        high: "cold", highModel: "gemma4:31b", keepAlive: "60m"
    )

    /// 12 minutes and 4 seconds, the timer reading in the mockup.
    static let recordingElapsed: TimeInterval = 12 * 60 + 4
}

extension HistoryRow {
    init(
        id: Int, ts: Double, appBundleID: String?, rawText: String?, cleanText: String?,
        editedText: String?, sttMS: Double?, llmMS: Double?, insertMS: Double?, totalMS: Double?,
        insertMode: String?, audioSeconds: Double?, guardFired: Bool?, model: String?, audioPath: String?
    ) {
        self.id = id
        self.rowID = id
        self.ts = ts
        self.appBundleID = appBundleID
        self.rawText = rawText
        self.cleanText = cleanText
        self.editedText = editedText
        self.sttMS = sttMS
        self.llmMS = llmMS
        self.insertMS = insertMS
        self.totalMS = totalMS
        self.insertMode = insertMode
        self.audioSeconds = audioSeconds
        self.guardFired = guardFired
        self.model = model
        self.audioPath = audioPath
        self.kind = nil
        self.instructionText = nil
    }
}
