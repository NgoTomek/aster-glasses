// Voice memo policy (Build A, docs/BUILD_A_PLAN.md §5 package M). Owner: M.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests): the lens state, segmenting, the
// length cap, the voice stop phrases, the transcript join, the start refusals and the recall
// wording. The level meter is `MemoLevelMeter.swift`; the pipeline is `MemoSession.swift`.
// Nothing here is hardware-verified; every constant tagged [M] is unmeasured on the glasses.

import Foundation

enum MemoPolicy {
    /// What the lens shows for a memo phase at `now` (nil = no REC dot).
    static func lensState(_ phase: MemoPhase, now: Double) -> MemoLensState? {
        guard case .recording(let since) = phase else { return nil }
        return MemoLensState(since: since, nearLimit: now - since >= MemoLimits.maxSeconds - 60)
    }

    // MARK: Segments and the cap

    /// The open segment is closed and uploaded once it holds `MemoLimits.segmentSeconds`.
    static func segmentDue(segmentSeconds: Double) -> Bool { segmentSeconds >= MemoLimits.segmentSeconds }

    /// The 30-minute cap stops the memo (trigger `.limit`).
    static func limitReached(elapsed: Double) -> Bool { elapsed >= MemoLimits.maxSeconds }

    /// No captured frame for this long while recording = the route went away (save what was
    /// captured, trigger `.interrupted`). [M]
    static let silentCaptureTimeout: Double = 8

    /// A memo shorter than this is discarded (an accidental pinch). [M]
    static let minimumSeconds: Double = 1.5

    /// Placeholder for a segment whose transcription failed twice (the transcript keeps the gap).
    static let gapMarker = "[gap]"

    // MARK: Start refusals (codes are logged and spoken by nobody)

    enum StartRefusal: String, Equatable, Sendable {
        case memoOff = "memo_off"
        case alreadyRecording = "already_recording"
        case busy = "busy"
        case noSession = "no_session"
        case noGlassesRoute = "no_glasses_route"
        case noSpeechPath = "no_speech_path"
        case vaultUnavailable = "vault_unavailable"
        case notPaired = "not_paired"
        /// Wipe fixes (fix-up, the skeptic's should-fix): Forget everything's 30 s Undo window is open on the phone.
        case forgetEverythingPending = "forget_everything_pending"
    }

    /// What a start needs (BUILD_A_PLAN D7): voice memos on, a live or warm session on the glasses
    /// HFP route (C1, never the phone mic), the app's speech-path audio device (the tap lives
    /// there), a pairing (transcription runs on aster-api) and an open vault (memos are stored
    /// only there). nil = may start.
    /// Wipe fixes (fix-up, the skeptic's should-fix): and never inside Forget everything's 30 s Undo window
    /// (`forgetEverythingPending`). The vault refuses every save inside it, and a memo still on its way when it ends is
    /// refused by its wipe fence (taken before that wipe), so every word he said after tapping was lost ("Memo not saved ·
    /// Forget everything ran"). Refused before anything is recorded, after every other fact, with its own honest line.
    static func startRefusal(enabled: Bool, phase: MemoPhase, sessionLive: Bool, glassesHFP: Bool,
                             speechPath: Bool, paired: Bool, vaultReady: Bool,
                             forgetEverythingPending: Bool = false) -> StartRefusal? {
        guard enabled else { return .memoOff }
        switch phase {
        case .recording: return .alreadyRecording
        case .processing: return .busy
        default: break
        }
        guard sessionLive else { return .noSession }
        guard glassesHFP else { return .noGlassesRoute }
        guard speechPath else { return .noSpeechPath }
        guard paired else { return .notPaired }
        guard vaultReady else { return .vaultUnavailable }
        guard !forgetEverythingPending else { return .forgetEverythingPending }
        return nil
    }

    // MARK: Patch M2 C8: a deliberate record, refused honestly (founder item a; audit voice V1, errors E8)

    /// The one phone-spoken line for a refusal (nil = say nothing: already recording).
    static func spokenLine(_ refusal: StartRefusal, memoryEnabled: Bool) -> String? {
        switch refusal {
        case .alreadyRecording: return nil
        case .busy: return "Still saving the last memo."
        case .memoOff: return "Voice memos are off on the phone."
        case .noSession: return "Start a conversation first."
        case .noGlassesRoute, .noSpeechPath: return "I can only record through the glasses mic."
        case .notPaired: return "Aster needs pairing again on the phone."
        case .forgetEverythingPending: return "I can't record yet: Forget everything is still running on the phone."
        case .vaultUnavailable:
            return memoryEnabled ? "I can't record yet: memory isn't open on the phone."
                                 : "I can't keep a recording while memory is off on the phone."
        }
    }

    /// The `record` tool output: `{"status":"recording"}`, or an honest refusal the model must say.
    /// Memos are stored only in the memory vault, so with memory off the answer is `memory_off`.
    static func toolOutput(refusal: StartRefusal?, memoryEnabled: Bool) -> JSONValue {
        guard let refusal else {
            return ["status": "recording", "note": "A voice memo is recording. Say nothing. You hear nothing until it stops."]
        }
        let code: String = refusal == .vaultUnavailable && !memoryEnabled ? "memory_off" : refusal.rawValue
        var out: [String: JSONValue] = ["status": "refused", "error": .string(code),
                                        "note": "The memo did not start. Never say it is recording."]
        if let say = spokenLine(refusal, memoryEnabled: memoryEnabled) { out["say"] = .string(say) }
        return .object(out)
    }

    // MARK: Route and session facts (review fixes)

    /// The glasses HFP route really holds (glasses only): the live audio config is C1, the
    /// conversation is configured for C1, the conversation is not paused for a route loss, and the
    /// current route still carries the glasses' HFP input. `routeHolds` is read last (it asks the
    /// audio session). When the HFP input drops, `.playAndRecord` falls back to the phone's mic:
    /// this is then false and the memo stops.
    static func glassesRouteHolds(currentIsC1: Bool, configuredIsC1: Bool, pausedForRouteLoss: Bool,
                                  routeHolds: () -> Bool) -> Bool {
        guard currentIsC1, configuredIsC1, !pausedForRouteLoss else { return false }
        return routeHolds()
    }

    /// A recording memo keeps going while the call is live, reconnecting, or being swapped by a
    /// silent rotation (frames that stop for `silentCaptureTimeout` still end it).
    static func sessionAlive(live: Bool, reconnecting: Bool, rotating: Bool) -> Bool {
        live || reconnecting || rotating
    }

    // MARK: Transcript

    /// Joins segment texts in order; a failed segment leaves `[gap]`; a trailing stop phrase
    /// ("Aster, stop recording") is removed; capped at `MemoLimits.maxTranscriptChars`.
    static func joinTranscript(_ segments: [Int: String?], count: Int) -> String {
        var parts: [String] = []
        for seq in 0..<max(0, count) {
            switch segments[seq] {
            case .some(.some(let text)):
                let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty { parts.append(t) }
            default:
                parts.append(gapMarker)
            }
        }
        // Collapse runs of gaps.
        var collapsed: [String] = []
        for p in parts where !(p == gapMarker && collapsed.last == gapMarker) { collapsed.append(p) }
        return capped(trimStopPhrase(collapsed.joined(separator: " ")))
    }

    /// At most `MemoLimits.maxTranscriptChars` Unicode scalars (the server counts code points,
    /// which can exceed Swift's character count), cut on a character boundary.
    static func capped(_ text: String, limit: Int = MemoLimits.maxTranscriptChars) -> String {
        guard text.unicodeScalars.count > limit else { return text }
        var out = ""
        var used = 0
        for ch in text {
            let n = ch.unicodeScalars.count
            if used + n > limit { break }
            out.append(ch)
            used += n
        }
        return out
    }

    /// True when the transcript holds nothing but gaps (or nothing at all).
    static func isEmptyTranscript(_ text: String) -> Bool {
        text.replacingOccurrences(of: gapMarker, with: "").trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters)).isEmpty
    }

    /// Removes a trailing voice stop phrase (the wearer said it to end the memo, not as content).
    static func trimStopPhrase(_ text: String) -> String {
        var words = text.split(separator: " ").map(String.init)
        for _ in 0..<2 {
            let norm = words.map(normalWord)
            var cut = 0
            for phrase in stopPhrases {
                let p = phrase.split(separator: " ").map(String.init)
                if norm.count >= p.count, Array(norm.suffix(p.count)) == p { cut = max(cut, p.count) }
            }
            guard cut > 0 else { break }
            words.removeLast(cut)
            // "Aster," / "okay" left in front of the phrase.
            while let last = words.last, ["aster", "ok", "okay", "hey", "please", "now"].contains(normalWord(last)) {
                words.removeLast()
            }
        }
        return words.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A summary that could not be made still leaves a usable title: the first words.
    static func fallbackTitle(transcript: String) -> String {
        let words = transcript.replacingOccurrences(of: gapMarker, with: " ").split(whereSeparator: \.isWhitespace).prefix(6)
        let title = words.joined(separator: " ")
        return title.isEmpty ? "Voice memo" : String(title.prefix(60))
    }

    // MARK: Voice stop (on-device recognizer, never sent anywhere)

    static let stopPhrases = ["stop recording", "stop the recording", "end recording", "end the recording",
                              "finish recording", "stop the memo", "end the memo", "stop memo", "aster stop"]

    static func normalWord(_ word: String) -> String {
        word.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    /// True when the last words of a running transcript are a stop phrase.
    static func endsWithStopPhrase(_ text: String) -> Bool {
        let norm = text.split(whereSeparator: { $0.isWhitespace || $0 == "," }).map { normalWord(String($0)) }.filter { !$0.isEmpty }
        for phrase in stopPhrases {
            let p = phrase.split(separator: " ").map(String.init)
            if norm.count >= p.count, Array(norm.suffix(p.count)) == p { return true }
        }
        return false
    }

    // MARK: Recall wording

    /// "today 14:05", "yesterday 09:30", "Tue 29 Sep 18:00" in the wearer's calendar.
    static func whenText(_ date: Date, now: Date, calendar: Calendar) -> String {
        let time = DateFormatter()
        time.calendar = calendar
        time.timeZone = calendar.timeZone
        time.locale = Locale(identifier: "en_GB")
        time.dateFormat = "HH:mm"
        let clock = time.string(from: date)
        if calendar.isDate(date, inSameDayAs: now) { return "today \(clock)" }
        if let y = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: y) {
            return "yesterday \(clock)"
        }
        time.dateFormat = "EEE d MMM HH:mm"
        return time.string(from: date)
    }

    /// "4 min", "45 s", "1 h 5 min".
    static func durationText(_ seconds: Double) -> String {
        let s = max(0, Int(seconds.rounded()))
        if s < 60 { return "\(s) s" }
        let m = s / 60
        if m < 60 { return "\(m) min" }
        return "\(m / 60) h \(m % 60) min"
    }
}

// MARK: - Voice stop detector

/// Decides when a recognised stop phrase really ends the memo: the phrase must be the last thing
/// said and stay last for `settleSeconds` (a phrase inside a longer sentence, "stop recording
/// expenses by hand", is followed by more words and does not stop). Pure; times are monotonic s.
struct MemoStopDetector: Equatable, Sendable {
    /// [M] unmeasured.
    var settleSeconds: Double = 1.0
    private(set) var phraseSeenAt: Double?
    private var wordsAtPhrase = 0

    init(settleSeconds: Double = 1.0) { self.settleSeconds = settleSeconds }

    /// A new (partial or final) transcript of the current recognition task.
    mutating func heard(_ text: String, at t: Double) {
        let words = text.split(whereSeparator: \.isWhitespace).count
        if MemoPolicy.endsWithStopPhrase(text) {
            if phraseSeenAt == nil || words != wordsAtPhrase { phraseSeenAt = t; wordsAtPhrase = words }
        } else {
            phraseSeenAt = nil
            wordsAtPhrase = 0
        }
    }

    /// The recognition task restarted (its text starts empty again).
    mutating func reset() {
        phraseSeenAt = nil
        wordsAtPhrase = 0
    }

    /// True once the phrase stayed last for `settleSeconds`; a final result stops at once.
    func shouldStop(at t: Double, final: Bool = false) -> Bool {
        guard let seen = phraseSeenAt else { return false }
        return final || t - seen >= settleSeconds
    }
}

// MARK: - Memo search (recall)

/// Finds memos for a recall question (title, summary, to-dos, transcript keywords). Pure.
enum MemoSearch {
    /// Words that only say "a memo" (they pick the latest memo, never score content).
    static let memoWords: Set<String> = ["memo", "memos", "recording", "recordings", "recorded", "record", "voice",
                                         "note", "notes", "todo", "todos", "to", "do", "dos", "tasks", "task", "actions",
                                         "action", "items", "summary", "summarise", "summarize", "said", "say"]
    static let stopWords: Set<String> = ["the", "a", "an", "my", "me", "i", "what", "was", "were", "is", "are", "in",
                                         "on", "of", "from", "that", "this", "it", "about", "for", "with", "did", "we",
                                         "you", "your", "and", "or", "last", "latest", "recent", "earlier", "today",
                                         "yesterday", "which", "when", "where", "who", "how", "there", "any", "have",
                                         "had", "tell", "give", "show", "read", "out", "again", "please", "aster"]

    static func tokens(_ text: String) -> [String] {
        text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
    }

    /// True when the question is about memos / recordings / to-dos at all.
    static func asksAboutMemos(_ query: String) -> Bool {
        let t = Set(tokens(query))
        if !t.isDisjoint(with: ["memo", "memos", "recording", "recordings", "recorded"]) { return true }
        let q = query.lowercased()
        return q.contains("to-do") || q.contains("todo") || q.contains("to do")
    }

    /// Best matches, at most `limit`, newest first among equal scores. A memo-only question with no
    /// content words returns the latest memo(s).
    static func matches(_ memos: [VoiceMemo], query: String, limit: Int = 2) -> [VoiceMemo] {
        guard !memos.isEmpty else { return [] }
        let newest = memos.sorted { $0.createdAt > $1.createdAt }
        let content = Set(tokens(query)).subtracting(stopWords).subtracting(memoWords).filter { $0.count >= 3 || $0.contains(where: \.isNumber) }
        if content.isEmpty {
            return asksAboutMemos(query) ? Array(newest.prefix(1)) : []
        }
        var scored: [(VoiceMemo, Int)] = []
        for memo in newest {
            let head = Set(tokens(memo.title + " " + memo.summary + " " + memo.todos.joined(separator: " ")))
            let body = Set(tokens(memo.transcript))
            var score = 0
            for word in content {
                if head.contains(word) || head.contains(where: { $0.hasPrefix(word) && word.count >= 4 }) { score += 3 }
                else if body.contains(word) { score += 1 }
            }
            if score > 0 { scored.append((memo, score)) }
        }
        let asksMemo = asksAboutMemos(query)
        // Without a memo word, a single transcript-only hit is too weak to bring up a memo.
        let floor = asksMemo ? 1 : 3
        return scored.filter { $0.1 >= floor }
            .sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0.createdAt > $1.0.createdAt }
            .prefix(limit).map(\.0)
    }
}

// MARK: - Memo recall (the v2 `recall` tool and the legacy recall; BUILD_A_PLAN §3.4 item 5)

/// What a recall returns for memos and the card it puts on the lens. Pure.
enum MemoRecall {
    /// The id the model sees for a memo (never the full UUID).
    static func alias(_ memo: VoiceMemo) -> String { "memo_" + String(memo.id.prefix(8)).lowercased() }

    /// The question asks for the to-dos only.
    static func wantsTodos(_ query: String) -> Bool {
        let q = query.lowercased()
        return q.contains("to-do") || q.contains("todo") || q.contains("to do") || q.contains("tasks")
            || q.contains("action items") || q.contains("actions")
    }

    /// One result item: `kind:"memo"`, when, title, summary, to-dos, and an excerpt of the
    /// transcript around the first content word of the question (keyword questions).
    /// Review fix (MEMORY_SPEC §1 rule 4, P4): everything the model sees is sealed first — codes,
    /// PINs, passwords and account numbers spoken in a memo read `[sealed]`. The raw text stays for
    /// the lens card only.
    static func item(_ memo: VoiceMemo, query: String, now: Date, calendar: Calendar) -> JSONValue {
        var o: [String: JSONValue] = [
            "memo_id": .string(alias(memo)), "kind": "memo",
            "when": .string(MemoPolicy.whenText(memo.createdAt, now: now, calendar: calendar)),
            "length": .string(MemoPolicy.durationText(memo.durationSeconds)),
            "title": .string(sealed(memo.title)), "summary": .string(sealed(memo.summary)),
            "todos": .array(memo.todos.map { .string(sealed($0)) }),
        ]
        if let excerpt = excerpt(sealed(memo.transcript), query: query) { o["excerpt"] = .string(excerpt) }
        return .object(o)
    }

    /// `text` with the memory sealer's spans replaced by `[sealed]` (the same rules as notes).
    static func sealed(_ text: String) -> String {
        MemoryMasking.masked(text, spans: MemorySealer.seal(text, askedPrivate: false))
    }

    /// The sealed values in a memo's model-facing fields (for the MG2 send audit).
    static func sealedValues(_ memo: VoiceMemo) -> [String] {
        ([memo.title, memo.summary, memo.transcript] + memo.todos).flatMap { text in
            MemoryMasking.sealedValues(text, spans: MemorySealer.seal(text, askedPrivate: false))
        }
    }

    /// Up to `limit` characters of the transcript around the first content word of the query.
    /// Crash fix (24 Oct): the hit is found in `transcript` itself (case-insensitively) and counted in its own characters.
    /// Counted in `transcript.lowercased()` it could pass the end: a lowercase can hold more characters ("Ⓜ" + ZWJ + emoji
    /// is one character, but its lowercase "ⓜ" is not an emoji and splits off).
    static func excerpt(_ transcript: String, query: String, limit: Int = 400) -> String? {
        let words = Set(MemoSearch.tokens(query)).subtracting(MemoSearch.stopWords).subtracting(MemoSearch.memoWords)
            .filter { $0.count >= 3 }
        guard let hit = words.compactMap({ transcript.range(of: $0, options: .caseInsensitive) })
            .min(by: { $0.lowerBound < $1.lowerBound }) else { return nil }
        let center = transcript.distance(from: transcript.startIndex, to: hit.lowerBound)
        let start = max(0, center - limit / 2)
        let chars = Array(transcript)
        let end = min(chars.count, start + limit)
        return String(chars[start..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The lens card for the top memo: the to-dos as a list when asked for (or when there is no
    /// summary), otherwise the title and summary with "Memo · <when>".
    static func card(_ memo: VoiceMemo, query: String, now: Date, calendar: Calendar) -> LensContent {
        let when = MemoPolicy.whenText(memo.createdAt, now: now, calendar: calendar)
        if !memo.todos.isEmpty, wantsTodos(query) || memo.summary.isEmpty {
            let topic = LensText.cutAtWord("To-dos · " + memo.title, limit: LensBudget.listTopic).text
            let items = memo.todos.prefix(LensBudget.maxListItems).map { LensText.cutAtWord($0, limit: LensBudget.line).text }
            return .list(topic: topic, page: nil, items: Array(items))
        }
        let hero = LensText.cutAtWord(memo.title, limit: LensBudget.title).text
        let body = memo.summary.isEmpty ? "No summary" : memo.summary
        let lines = lineSplit(body, width: LensBudget.line, maxLines: LensBudget.maxLines)
        let provenance = LensProvenance(glyph: .pencil, text: LensText.cutAtWord("Memo · " + when, limit: LensBudget.meta).text,
                                        isMemoryDisclosure: true)
        return .answer(hero: hero, lines: lines, provenance: provenance)
    }

    /// Word-wrapped lines of at most `width`; the last line is cut at a word if there is more.
    static func lineSplit(_ text: String, width: Int, maxLines: Int) -> [String] {
        var lines: [String] = []
        var current = ""
        for word in text.split(whereSeparator: \.isWhitespace).map(String.init) {
            let candidate = current.isEmpty ? word : current + " " + word
            if candidate.count <= width {
                current = candidate
            } else {
                if !current.isEmpty { lines.append(current) }
                current = String(word.prefix(width))
                if lines.count == maxLines { break }
            }
        }
        if !current.isEmpty, lines.count < maxLines { lines.append(current) }
        return Array(lines.prefix(maxLines))
    }

    /// The model note for a memo answer (§3.4 item 5: the summary, or only the to-dos if asked,
    /// and when it was recorded; one or two sentences; the card has the list).
    static func note(cardShown: Bool) -> String {
        "A voice memo the wearer recorded. Give its summary, or only the to-dos if asked, in one or two sentences, "
            + "and say when it was recorded." + (cardShown ? " The lens shows it." : "")
    }
}

// MARK: - Raw segment files (review fix)

/// Raw memo segments live in tmp/memo only until uploaded. Files a crash or jetsam left behind are
/// deleted before any new recording (MemoController init). Pure (Foundation only).
enum MemoFiles {
    /// Deletes every file in `dir`; returns how many were removed (0 when the folder is missing).
    @discardableResult
    static func sweep(_ dir: URL) -> Int {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return 0 }
        var removed = 0
        for item in items where (try? fm.removeItem(at: item)) != nil { removed += 1 }
        return removed
    }
}
