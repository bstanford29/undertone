import SwiftUI

struct LearnedFix: Equatable, Identifiable, Sendable {
    let heard: String
    let term: String
    let fitsSentenceOnly: Bool

    /// The two maps can hold the same heard text, so the map is part of the identity.
    var id: String { "\(fitsSentenceOnly ? "context" : "direct") \(heard)" }
}

/// What Undertone has learned: a question when it has one, the fixes it
/// picked up, and the names and shortcuts the person added.
@MainActor
struct WordsScreen: View {
    @EnvironmentObject private var model: AppModel
    @State private var terms: [String] = []
    @State private var replacements: [String: String] = [:]
    @State private var corrections: [String: String] = [:]
    @State private var contextCorrections: [String: String] = [:]
    /// Empty until the engine answers, and with an engine too old to count.
    @State private var removed: [RemovedKind] = []
    /// What the nightly review heard, by suggestion. Nil inside means the
    /// dictation is gone or does not hold the word any more.
    @State private var sentences: [Int: HeardSentence?] = [:]
    @State private var lastReview: SpeechReview?
    @State private var reviewing = false
    /// False until the engine answers, and with an engine that has no review.
    @State private var canReview = false
    @State private var newPhrase = ""
    @State private var newText = ""
    @State private var errorMessage: String?

    nonisolated static func learnedFixes(
        corrections: [String: String],
        contextCorrections: [String: String]
    ) -> [LearnedFix] {
        let direct = corrections.map { LearnedFix(heard: $0.key, term: $0.value, fitsSentenceOnly: false) }
        let contextual = contextCorrections.map { LearnedFix(heard: $0.key, term: $0.value, fitsSentenceOnly: true) }
        return (direct + contextual).sorted {
            let order = $0.heard.localizedCaseInsensitiveCompare($1.heard)
            if order != .orderedSame { return order == .orderedAscending }
            if $0.heard != $1.heard { return $0.heard < $1.heard }
            if $0.term != $1.term { return $0.term < $1.term }
            return !$0.fitsSentenceOnly && $1.fitsSentenceOnly
        }
    }

    var body: some View {
        let fixes = Self.learnedFixes(corrections: corrections, contextCorrections: contextCorrections)
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text("What Undertone has learned from you")
                    .font(Theme.title)
                    .accessibilityAddTraits(.isHeader)
                if let errorMessage {
                    Text(errorMessage).foregroundStyle(Theme.cut).padding(.top, 12)
                }
                ForEach(model.learnedSuggestions) { suggestion in
                    question(suggestion).padding(.top, 20)
                }
                if !removed.isEmpty {
                    section("What it leaves out", model.tidySpeech
                            ? "Said in the last week, and not typed. Turn one off to keep it."
                            : "To choose these, turn on \u{201C}Sort out how I think out loud\u{201D} in Settings.") {
                        ForEach(removed) { kind in removedRow(kind) }
                    }
                }
                section("Fixes it picked up", "From words you corrected, and misheard names you said yes to.") {
                    if canReview { reviewRow }
                    if fixes.isEmpty {
                        emptyRow(model.learnFromCorrections
                                 ? "None yet. Fix a word it typed, and it remembers."
                                 : "None yet. Turn on \u{201C}Learn when I fix a word\u{201D} in Settings.")
                    }
                    ForEach(fixes) { fix in fixRow(fix) }
                }
                section("Names and shortcuts",
                        "Add a name to spell it right, or a phrase that types something longer.") {
                    addRow
                    ForEach(replacements.keys.sorted(), id: \.self) { phrase in
                        row {
                            Text(phrase).fontWeight(.medium)
                            arrow
                            Text(replacements[phrase] ?? "").lineLimit(2)
                            // The engine that counts removed words is also the
                            // first that can delete a shortcut.
                            if !removed.isEmpty {
                                Spacer(minLength: 12)
                                Button("Remove") { removeReplacement(phrase) }
                                    .buttonStyle(TextButtonStyle(color: Theme.secondary))
                                    .accessibilityLabel("Remove \(phrase)")
                            }
                        }
                    }
                    ForEach(terms, id: \.self) { term in
                        row {
                            Text(term).fontWeight(.medium)
                            Spacer(minLength: 12)
                            Button("Remove") { removeTerm(term) }
                                .buttonStyle(TextButtonStyle(color: Theme.secondary))
                                .accessibilityLabel("Remove \(term)")
                        }
                    }
                }
            }
            .padding(.top, 28)
            .padding(.bottom, 56)
            .themeColumn()
        }
        .task {
            await load()
            await loadReview()
            await model.refreshLearnedSuggestions()
        }
        .task(id: model.learnedSuggestions.map(\.id)) { await loadSentences() }
        .task(id: reviewing) { await followReview() }
        // Reload when a learn, an Undo or a yes changed the dictionary while
        // this screen is open.
        .onChange(of: model.dictionaryRevision) { _, _ in Task { await load() } }
    }

    // MARK: Pieces

    private func question(_ suggestion: LearnedSuggestion) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(suggestion.isFromReview
                     ? "It wrote \u{201C}\(suggestion.produced)\u{201D}. Did you say \u{201C}\(suggestion.replacement)\u{201D}?"
                     : "You changed \u{201C}\(suggestion.produced)\u{201D} to \u{201C}\(suggestion.replacement)\u{201D}.")
                    .font(.system(size: 16, weight: .semibold))
                if suggestion.isFromReview, let sentence = sentences[suggestion.id] {
                    heardLine(sentence).padding(.vertical, 4)
                }
                Text("Write \(suggestion.replacement) from now on?").foregroundStyle(Theme.secondary)
            }
            Spacer(minLength: 12)
            Button("Not this one") { model.decideSuggestion(suggestion, action: "learned.ignore") }
                .buttonStyle(TextButtonStyle(color: Theme.secondary))
                .contextMenu {
                    Button("Never ask about \u{201C}\(suggestion.produced)\u{201D}") {
                        model.decideSuggestion(suggestion, action: "learned.never_ask")
                    }
                }
            Button("Yes, always") { model.decideSuggestion(suggestion, action: "learned.add") }
                .buttonStyle(PrimaryButtonStyle())
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 16)
        .background(Theme.accentSoft, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func heardLine(_ sentence: HeardSentence?) -> some View {
        Group {
            if let sentence {
                Text("\u{201C}\(sentence.before)\(Text(sentence.heard).fontWeight(.bold))\(sentence.after)\u{201D}")
                    .font(Theme.reading)
            } else {
                Text("The sentence it came from can\u{2019}t be shown.").foregroundStyle(Theme.secondary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var reviewRow: some View {
        row {
            Text(NightlyReview.line(last: lastReview, running: reviewing, enabled: model.nightlyReview))
                .font(Theme.body)
                .foregroundStyle(Theme.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 12)
            if reviewing {
                ProgressView().controlSize(.small)
            } else {
                Button("Check now") { checkNow() }.buttonStyle(TextButtonStyle())
            }
        }
    }

    private func section<Content: View>(_ title: String, _ detail: String,
                                        @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title).font(Theme.heading).accessibilityAddTraits(.isHeader)
            Text(detail).foregroundStyle(Theme.secondary).padding(.top, 2).padding(.bottom, 10)
            content()
        }
        .padding(.top, 40)
    }

    private func row<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: 0) {
            ThemeDivider()
            HStack(spacing: 12) { content() }
                .font(Theme.reading)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        }
    }

    private func emptyRow(_ text: String) -> some View {
        row { Text(text).font(Theme.body).foregroundStyle(Theme.secondary) }
    }

    private var arrow: some View {
        Image(systemName: "arrow.right")
            .font(.system(size: 12))
            .foregroundStyle(Theme.secondary)
            .accessibilityLabel("becomes")
    }

    private func fixRow(_ fix: LearnedFix) -> some View {
        row {
            Text(fix.heard).foregroundStyle(Theme.secondary)
            arrow
            Text(fix.term).fontWeight(.medium)
            if fix.fitsSentenceOnly {
                Text("only for the name").font(Theme.label).foregroundStyle(Theme.secondary)
            }
            Spacer(minLength: 12)
            Button("Forget") { removeCorrection(fix) }
                .buttonStyle(TextButtonStyle(color: Theme.secondary))
                .accessibilityLabel("Forget \(fix.heard)")
        }
    }

    @ViewBuilder
    private func removedRow(_ kind: RemovedKind) -> some View {
        if let name = kind.name {
            row {
                Text(name)
                Spacer(minLength: 12)
                Text(kind.countText).font(Theme.body).monospacedDigit().foregroundStyle(Theme.secondary)
                Toggle("Leave out \(name)", isOn: Binding(get: { !kind.kept }, set: { setKept(kind.kind, !$0) }))
                    .toggleStyle(ThemeSwitchStyle())
                    .disabled(!model.tidySpeech)
            }
        }
    }

    private var addRow: some View {
        row {
            TextField("Name or phrase", text: $newPhrase).frame(maxWidth: 240).onSubmit(add)
            TextField("Types this instead (optional)", text: $newText).onSubmit(add)
            Button("Add", action: add)
                .buttonStyle(TextButtonStyle())
                .disabled(trimmed(newPhrase).isEmpty)
        }
        .textFieldStyle(.plain)
    }

    private func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    // MARK: Data

    private func load() async {
        if model.previewMode {
            removed = PreviewFixtures.removedKinds
            terms = PreviewFixtures.terms
            replacements = PreviewFixtures.replacements
            corrections = PreviewFixtures.corrections
            contextCorrections = PreviewFixtures.contextCorrections
            return
        }
        // An older engine has no such operation, and the section stays away.
        removed = (try? await model.engine.request(op: "speech.removed", fields: ["days": .number(7)]))?.kinds ?? []
        do {
            apply(try await model.engine.request(op: "dictionary.list"))
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func loadReview() async {
        if model.previewMode {
            lastReview = PreviewFixtures.lastReview
            canReview = true
            return
        }
        guard let response = try? await model.engine.request(op: "review.list"),
              let running = response.running else { return }
        if canReview, response.lastReview != lastReview {
            // Its own task: a change of `reviewing` cancels the caller.
            Task { await model.refreshLearnedSuggestions() }
        }
        lastReview = response.lastReview
        canReview = true
        reviewing = running
    }

    private func checkNow() {
        guard !model.previewMode else {
            errorMessage = "The preview does not check your dictations."
            return
        }
        Task {
            do {
                // It answers the same way when a check is already running.
                _ = try await model.engine.request(op: "review.now")
                errorMessage = nil
                reviewing = true
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    /// Asks how the review is going while this page is open: often during a
    /// check, now and then otherwise, since the nightly one starts by itself.
    /// A change of `reviewing` starts this again at the other pace.
    private func followReview() async {
        guard !model.previewMode else { return }
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(reviewing ? 3 : 60))
            if Task.isCancelled { return }
            await loadReview()
        }
    }

    private func loadSentences() async {
        for suggestion in model.learnedSuggestions where suggestion.isFromReview && sentences[suggestion.id] == nil {
            var raw: String?
            if model.previewMode {
                raw = PreviewFixtures.reviewedDictation
            } else if let rowID = suggestion.rowID {
                raw = (try? await model.engine.request(
                    op: "speech.removed_row", fields: ["row_id": .number(Double(rowID))]
                ))?.segmentText
            }
            if Task.isCancelled { return }
            sentences.updateValue(raw.flatMap { HeardSentence.find(suggestion.produced, in: $0) }, forKey: suggestion.id)
        }
    }

    private func apply(_ response: EngineResponse) {
        terms = response.terms ?? terms
        replacements = response.replacements ?? replacements
        corrections = response.corrections ?? corrections
        contextCorrections = response.contextCorrections ?? contextCorrections
    }

    private func setKept(_ kind: String, _ kept: Bool) {
        guard let index = removed.firstIndex(where: { $0.kind == kind }) else { return }
        removed[index].kept = kept
        model.saveSetting("keep_spoken", .array(removed.filter(\.kept).map { .string($0.kind) }))
    }

    /// A name alone goes to the vocabulary. With a second text it becomes a
    /// shortcut that types that text.
    private func add() {
        let phrase = trimmed(newPhrase), text = trimmed(newText)
        guard !phrase.isEmpty else { return }
        // The fields empty only once the entry is saved, and only if nobody
        // has typed something else in them since.
        let clear: @MainActor () -> Void = {
            guard trimmed(newPhrase) == phrase, trimmed(newText) == text else { return }
            newPhrase = ""
            newText = ""
        }
        if text.isEmpty {
            change("dictionary.add", ["term": .string(phrase)], onSaved: clear)
        } else {
            change("dictionary.replace", ["phrase": .string(phrase), "replacement": .string(text)], onSaved: clear)
        }
    }

    private func removeTerm(_ term: String) {
        change("dictionary.remove", ["term": .string(term)])
    }

    private func removeReplacement(_ phrase: String) {
        change("dictionary.remove_replacement", ["phrase": .string(phrase)])
    }

    private func removeCorrection(_ fix: LearnedFix) {
        change("dictionary.remove_correction", ["heard": .string(fix.heard), "term": .string(fix.term)])
    }

    /// Every change answers with the whole dictionary, so one reply refreshes
    /// all four lists.
    private func change(
        _ op: String, _ fields: [String: JSONValue], onSaved: @escaping @MainActor () -> Void = {}
    ) {
        guard !model.previewMode else {
            errorMessage = "The preview does not change your words."
            return
        }
        Task {
            do {
                apply(try await model.engine.request(op: op, fields: fields))
                errorMessage = nil
                onSaved()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
