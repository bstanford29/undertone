import AVFoundation
import Foundation

// The rules behind the meeting page: how typed lines and filled-in lines sit
// together, how chunks read as a conversation, and how a transcript is saved
// and played. No views here, so each rule can be tested on its own.

/// Typed lines with the filled-in lines that belong under them.
struct MeetingNotesLayout: Equatable, Sendable {
    struct Line: Equatable, Sendable {
        let text: String
        let sources: [Int]
    }

    struct Block: Equatable, Sendable {
        /// The person's own words, exactly as typed.
        var typed: [String] = []
        /// Shown above lines that answer nothing the person typed.
        var heading: String?
        var lines: [Line] = []
    }

    /// Plain sentences ahead of the first heading.
    var lead: [String] = []
    var blocks: [Block] = []

    static let todoSection = "action items"

    /// `showsTodos` is true when the page lists action items on their own, so
    /// they are left out here. An older engine sends none, and then they stay.
    static func build(notes: String, summary: String, links: [MeetingNoteLink], showsTodos: Bool) -> MeetingNotesLayout {
        let typed = notes.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        var layout = MeetingNotesLayout()
        var filled: [String: [Line]] = [:]
        var loose: [Block] = []
        var section = ""

        func addLoose(_ line: Line) {
            let heading = section.isEmpty ? nil
                : (!typed.isEmpty && section.lowercased() == "key points" ? "Also came up" : section)
            if let last = loose.indices.last, loose[last].heading == heading {
                loose[last].lines.append(line)
            } else {
                loose.append(Block(heading: heading, lines: [line]))
            }
        }

        for block in MeetingSummaryMarkdown.blocks(summary) {
            switch block {
            case .heading(let text):
                section = text
            case .paragraph(let text):
                if section.isEmpty { layout.lead.append(text) } else { addLoose(Line(text: text, sources: [])) }
            case .bullet(let text):
                if showsTodos, section.lowercased() == todoSection { continue }
                if isNothing(text) { continue }
                // The text is the key. A line the person has since edited keeps
                // its words but no longer claims a source.
                let link = links.first { $0.text == text && $0.section == section }
                let line = Line(text: text, sources: link?.sources ?? [])
                if let note = link?.note, typed.contains(note) {
                    filled[note, default: []].append(line)
                } else {
                    addLoose(line)
                }
            }
        }

        var open = Block()
        for line in typed {
            open.typed.append(line)
            if let lines = filled.removeValue(forKey: line) {
                open.lines = lines
                layout.blocks.append(open)
                open = Block()
            }
        }
        if !open.typed.isEmpty { layout.blocks.append(open) }
        layout.blocks += loose
        return layout
    }

    static func isNothing(_ text: String) -> Bool {
        ["none noted", "none"].contains(text.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: " .")))
    }
}

/// One speaker's uninterrupted stretch of the transcript.
struct MeetingTurn: Equatable, Identifiable, Sendable {
    let speaker: MeetingSpeaker
    var chunks: [MeetingChunkRecord]
    /// Which of the others, once voices were told apart.
    var voice: Int? { chunks[0].voice }

    /// The first chunk names the turn, so its place holds while words arrive.
    /// Two voices can share a chunk, so later pieces count far above any chunk.
    var id: Int { chunks[0].seq + chunks[0].piece * 100_000 }
    var start: Double { chunks[0].offsetS }
    var end: Double { chunks[chunks.count - 1].offsetS + chunks[chunks.count - 1].durationS }
    var isWaiting: Bool { chunks[0].status == "pending" }
    var hasFailed: Bool { chunks[0].status == "error" }

    func text(exact: Bool) -> String {
        chunks.map { MeetingTurn.words($0, exact: exact) }.filter { !$0.isEmpty }.joined(separator: " ")
    }

    static let longestGap = 2.0
    static let longestTurn = 60.0

    /// The name a voice was given, else "Voice 2", else Me or Others.
    static func name(_ speaker: MeetingSpeaker, voice: Int?, names: [String: String]?) -> String {
        guard speaker == .others else { return "Me" }
        guard let voice else { return "Others" }
        return names?[String(voice)] ?? "Voice \(voice)"
    }

    /// Everyone heard in one whole chunk, in order: "Priya and Voice 2".
    static func people(_ chunk: MeetingChunkRecord, names: [String: String]?) -> String {
        var found: [String] = []
        for piece in chunk.pieces {
            let name = name(chunk.speaker, voice: piece.voice, names: names)
            if !found.contains(name) { found.append(name) }
        }
        return found.formatted(.list(type: .and).locale(Locale(identifier: "en_US")))
    }

    static func words(_ chunk: MeetingChunkRecord, exact: Bool) -> String {
        let text = exact ? chunk.text : (chunk.cleanText ?? chunk.text)
        return (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Joins neighbouring chunks from one speaker and leaves out silence.
    /// Audio that is still waiting, or that failed, keeps a row of its own.
    static func build(_ chunks: [MeetingChunkRecord], exact: Bool) -> [MeetingTurn] {
        let sorted = chunks.flatMap(\.pieces).sorted { $0.offsetS == $1.offsetS ? $0.seq < $1.seq : $0.offsetS < $1.offsetS }
        var turns: [MeetingTurn] = []
        for chunk in sorted {
            let unsettled = chunk.status == "pending" || chunk.status == "error"
            if !unsettled, words(chunk, exact: exact).isEmpty { continue }
            if unsettled, chunk.status == "pending", chunk.voiceActivity == false { continue }
            if let last = turns.last, !unsettled, !last.isWaiting, !last.hasFailed,
               last.speaker == chunk.speaker, last.voice == chunk.voice,
               chunk.offsetS - last.end <= longestGap,
               chunk.offsetS + chunk.durationS - last.start <= longestTurn {
                turns[turns.count - 1].chunks.append(chunk)
            } else {
                turns.append(MeetingTurn(speaker: chunk.speaker, chunks: [chunk]))
            }
        }
        return turns
    }

    static func matching(_ turns: [MeetingTurn], query: String, exact: Bool) -> [MeetingTurn] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return turns }
        return turns.filter { $0.text(exact: exact).localizedCaseInsensitiveContains(needle) }
    }
}

enum MeetingClockText {
    /// 04:05, or 1:02:03 past an hour.
    static func position(_ seconds: Double) -> String {
        let total = seconds.isFinite ? max(0, Int(seconds.rounded())) : 0
        let hours = total / 3600, minutes = total % 3600 / 60, rest = total % 60
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, rest)
                         : String(format: "%02d:%02d", minutes, rest)
    }
}

enum MeetingTranscriptFormat: String, CaseIterable, Identifiable, Sendable {
    case text = "txt"
    case markdown = "md"
    case subtitles = "srt"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .text: return "Text"
        case .markdown: return "Markdown"
        case .subtitles: return "Subtitles"
        }
    }

    var detail: String {
        switch self {
        case .text: return "Speakers, times and words. Opens anywhere."
        case .markdown: return "The same, formatted for Obsidian and Notion."
        case .subtitles: return "Timed lines that match the recording."
        }
    }
}

enum MeetingTranscriptFile {
    /// Writes a new file and never replaces one: a second download of the same
    /// meeting becomes "Name 2.txt".
    static func save(_ content: String, named filename: String, in directory: URL? = nil) throws -> URL {
        let folder = try directory ?? FileManager.default.url(for: .downloadsDirectory, in: .userDomainMask,
                                                              appropriateFor: nil, create: true)
        // The name comes over the socket. Only its last part may reach a path.
        let name = (filename as NSString).lastPathComponent
        let stem = (name as NSString).deletingPathExtension
        let suffix = (name as NSString).pathExtension
        for number in 1...999 {
            let candidate = number == 1 ? name : "\(stem) \(number).\(suffix)"
            let url = folder.appendingPathComponent(candidate, isDirectory: false)
            do {
                try Data(content.utf8).write(to: url, options: .withoutOverwriting)
                return url
            } catch CocoaError.fileWriteFileExists {
                continue
            }
        }
        throw CocoaError(.fileWriteFileExists)
    }
}

/// Plays the audio kept for a few chunks, one after another.
@MainActor
final class MeetingPlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published private(set) var playingID: String?
    @Published private(set) var problem: String?
    /// Files, each with where to start. A piece plays on to the end of its chunk.
    private var queue: [(url: URL, start: Double)] = []
    private var player: AVAudioPlayer?

    func toggle(id: String, chunks: [MeetingChunkRecord]) {
        let wasPlaying = playingID == id
        stop()
        guard !wasPlaying else { return }
        queue = chunks.compactMap { chunk in
            guard let path = chunk.retainedPath else { return nil }
            let url = URL(fileURLWithPath: NSString(string: path).expandingTildeInPath)
            return FileManager.default.fileExists(atPath: url.path) ? (url, chunk.startInFile) : nil
        }
        guard !queue.isEmpty else {
            problem = "The recording for this part is not on this Mac."
            return
        }
        playingID = id
        playNext()
    }

    func stop() {
        player?.delegate = nil
        player?.stop()
        player = nil
        queue = []
        playingID = nil
        problem = nil
    }

    private func playNext() {
        guard !queue.isEmpty else { stop(); return }
        do {
            let item = queue.removeFirst()
            let next = try AVAudioPlayer(contentsOf: item.url)
            next.currentTime = item.start
            next.delegate = self
            player = next
            guard next.play() else { throw CocoaError(.fileReadUnknown) }
        } catch {
            stop()
            problem = "This part of the recording could not be played."
        }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let finished = ObjectIdentifier(player)
        Task { @MainActor [weak self] in
            guard let self, let current = self.player, ObjectIdentifier(current) == finished else { return }
            self.playNext()
        }
    }
}
