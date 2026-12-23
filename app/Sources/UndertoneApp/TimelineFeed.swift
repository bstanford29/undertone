import Foundation

/// One thing on the Timeline: something dictated, or a meeting.
enum TimelineEntry: Identifiable, Equatable {
    case dictation(HistoryRow)
    case meeting(MeetingSession)

    var id: String {
        switch self {
        case .dictation(let row): return Self.dictationID(row.id)
        case .meeting(let session): return "meeting \(session.sessionID)"
        }
    }

    var timestamp: Double {
        switch self {
        case .dictation(let row): return row.ts ?? 0
        case .meeting(let session): return session.startedAt
        }
    }

    static func dictationID(_ rowID: Int) -> String { "dictation \(rowID)" }
}

struct TimelineDay: Identifiable, Equatable {
    let start: Date
    let name: String
    let entries: [TimelineEntry]
    var id: Date { start }
}

enum TimelineFilter: String, CaseIterable, Identifiable {
    case everything = "Everything"
    case dictation = "Dictation"
    case meetings = "Meetings"
    var id: String { rawValue }
}

/// Merges dictations and meetings into days, newest first.
enum TimelineFeed {
    /// `hasEarlierRows` is true while older dictations are still unloaded.
    /// Meetings older than the last loaded dictation wait with them, so the
    /// list never shows a stretch of days with the dictations missing.
    @MainActor static func days(rows: [HistoryRow], meetings: [MeetingSession], filter: TimelineFilter,
                     query: String, hasEarlierRows: Bool, now: Date = Date(),
                     calendar: Calendar = .current) -> [TimelineDay] {
        var entries: [TimelineEntry] = []
        if filter != .meetings { entries += rows.map(TimelineEntry.dictation) }
        if filter != .dictation {
            var matching = meetings.filter { MeetingModel.matches(session: $0, query: query) }
            if filter == .everything, hasEarlierRows, let oldest = rows.compactMap(\.ts).min() {
                matching.removeAll { $0.startedAt < oldest }
            }
            entries += matching.map(TimelineEntry.meeting)
        }
        let grouped = Dictionary(grouping: entries) {
            calendar.startOfDay(for: Date(timeIntervalSince1970: $0.timestamp))
        }
        return grouped.keys.sorted(by: >).map { day in
            TimelineDay(start: day, name: dayName(day, now: now, calendar: calendar),
                        entries: (grouped[day] ?? []).sorted { $0.timestamp > $1.timestamp })
        }
    }

    /// "Today", "Yesterday", a weekday for the last week, then a date.
    static func dayName(_ day: Date, now: Date, calendar: Calendar = .current) -> String {
        let distance = calendar.dateComponents([.day], from: calendar.startOfDay(for: day),
                                               to: calendar.startOfDay(for: now)).day ?? 0
        switch distance {
        case 0: return "Today"
        case 1: return "Yesterday"
        case 2...6: return day.formatted(.dateTime.weekday(.wide))
        default:
            let sameYear = calendar.component(.year, from: day) == calendar.component(.year, from: now)
            return sameYear ? day.formatted(.dateTime.month(.wide).day())
                : day.formatted(.dateTime.month(.wide).day().year())
        }
    }

    /// "40 min. The v4 sprint plan is confirmed." The first real point of the
    /// summary, with its length in front.
    static func meetingLine(_ session: MeetingSession) -> String {
        if session.status == "recording" { return "Recording now" }
        var parts: [String] = []
        if let ended = session.endedAt, ended > session.startedAt {
            parts.append("\(max(1, Int(((ended - session.startedAt) / 60).rounded()))) min.")
        }
        parts.append(firstPoint(session.summary) ?? "No summary yet.")
        return parts.joined(separator: " ")
    }

    static func firstPoint(_ summary: String?) -> String? {
        for line in (summary ?? "").split(whereSeparator: \.isNewline) {
            let text = line.trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty, !text.hasPrefix("#") else { continue }
            let point = text.hasPrefix("- ") || text.hasPrefix("* ") ? String(text.dropFirst(2)) : text
            guard !point.isEmpty, point.lowercased() != "none noted." else { continue }
            return point
        }
        return nil
    }
}

/// What cleanup took out, worked out from the two texts History keeps.
enum RemovedWords {
    struct Part: Equatable {
        var text: String
        let removed: Bool
    }

    /// The cleaned text with every spoken word that did not survive put back
    /// where it was said, marked as removed. Case and punctuation are ignored
    /// when matching, so "Hey," still counts as the "hey" that was spoken.
    static func parts(raw: String, cleaned: String) -> [Part] {
        let spoken = raw.split(whereSeparator: \.isWhitespace).map(String.init)
        let kept = tokens(cleaned)
        let difference = kept.map { key($0.word) }.difference(from: spoken.map(key))
        var removed = Set<Int>(), inserted = Set<Int>()
        for change in difference {
            switch change {
            case .remove(let offset, _, _): removed.insert(offset)
            case .insert(let offset, _, _): inserted.insert(offset)
            }
        }
        var parts: [Part] = []
        func append(_ text: String, removed: Bool) {
            if let last = parts.indices.last, parts[last].removed == removed { parts[last].text += text }
            else { parts.append(Part(text: text, removed: removed)) }
        }
        var i = 0, j = 0
        while i < spoken.count || j < kept.count {
            if i < spoken.count, removed.contains(i) {
                if let last = parts.last?.text.last, !last.isWhitespace { append(" ", removed: false) }
                append(spoken[i] + " ", removed: true)
                i += 1
            } else if j < kept.count {
                append(kept[j].word + kept[j].gap, removed: false)
                if !inserted.contains(j) { i += 1 }
                j += 1
            } else {
                break
            }
        }
        return parts
    }

    static func removedAny(_ parts: [Part]) -> Bool { parts.contains(where: \.removed) }

    private static func key(_ word: String) -> String {
        let letters = word.lowercased().filter { $0.isLetter || $0.isNumber }
        return letters.isEmpty ? word : letters
    }

    /// Words with the whitespace after each one, so paragraphs survive.
    private static func tokens(_ text: String) -> [(word: String, gap: String)] {
        var result: [(word: String, gap: String)] = []
        for character in text {
            if character.isWhitespace {
                if !result.isEmpty { result[result.count - 1].gap.append(character) }
            } else if let last = result.last, last.gap.isEmpty {
                result[result.count - 1].word.append(character)
            } else {
                result.append((String(character), ""))
            }
        }
        return result
    }
}
