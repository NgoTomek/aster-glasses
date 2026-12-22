// Build B seamless 15-minute Realtime renewal: make before break (docs/BUILD_B_PLAN.md §3.2, §5 R;
// BACKLOG B6). Owner: R.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). The next call is opened BEFORE the
// session cap, the conversation is handed over (summary + last turns + the Tasks lines), the swap
// happens at a free floor (or at the hard limit), and the old call is closed only after the new one
// is live. The mic state stays truthful throughout: the gate is never opened by the renewal (T1).
//
// The server keeps the old call only `maxOverlapSeconds` after the new one was created
// (`renewal:"handover"`, BUILD_B_PLAN §3.3.2). So the pre-open starts at a free floor (the swap then
// usually follows at once), and a ready next call is swapped in no later than `overlapSwapMargin`
// before the server hangs the old call up, even if the floor is busy (a forced swap). A recording
// memo keeps the floor busy: the pre-open waits until `latestPreOpenSeconds` before the cap and the
// swap is forced by the overlap or the hard limit (R7).
//
// Every timing constant is provisional until the 35-minute rotation probe runs on the glasses [HW].

import Foundation

enum RenewalHandover {
    /// Open the next call this long before the session cap (server `maxSessionSeconds`, 900 s).
    static let preOpenLeadSeconds: Double = 60
    /// Swap no later than this before the cap even if the floor is busy.
    static let hardSwapBeforeCapSeconds: Double = 8
    /// The server keeps the old call open at most this long after the new one is created
    /// (`renewal:"handover"`, BUILD_B_PLAN §3.3.2).
    static let maxOverlapSeconds: Double = 10
    /// How many of the latest conversation lines go into the hand-over item.
    static let lastTurns = 6

    // Build B R additions (not part of the frozen seam signatures).

    /// A ready next call is swapped in at the latest this long before the server's overlap ends.
    static let overlapSwapMargin: Double = 2
    /// With a busy floor the pre-open still starts this long before the cap (connect budget + the
    /// hard swap), so the swap can never be later than the cap.
    static let latestPreOpenSeconds: Double = 25
    /// With no next call at all, today's close-then-open rotation runs this long before the cap.
    static let fallbackRotateBeforeCapSeconds: Double = 5
    /// Retries of a failed pre-open while the old call lives (R5): 2 s, then 5 s, then none.
    static let retryDelays: [Double] = [2, 5]
    /// The retiring call is closed once its playout drained, or after this at the latest.
    static let retireDrainSeconds: Double = 1.5
    /// Character budget of the hand-over item (like the carry-over summary).
    static let maxCharacters = 1100

    enum Step: Equatable, Sendable {
        /// Nothing to do yet.
        case wait
        /// Start opening the next call now (in the background; the old one keeps talking).
        case preOpen
        /// The next call is connected and the floor is free (or the hard limit is near): swap audio
        /// and the data channel to it now.
        case swap
        /// The swap is done: close the old call.
        case closeOld
    }

    /// When the pre-open may start (a short cap never pre-opens in its first half).
    static func preOpenAt(limit: Double) -> Double {
        max(limit * 0.5, limit - preOpenLeadSeconds)
    }

    /// What to do at `elapsed` seconds into a call capped at `limit` (no server overlap known).
    static func next(elapsed: Double, limit: Double, floorFree: Bool, nextConnected: Bool,
                     swapped: Bool) -> Step {
        next(elapsed: elapsed, limit: limit, floorFree: floorFree, nextConnected: nextConnected,
             swapped: swapped, overlapLeft: nil)
    }

    /// As above, with `overlapLeft`: seconds until the server hangs the old call up (nil = unknown).
    static func next(elapsed: Double, limit: Double, floorFree: Bool, nextConnected: Bool,
                     swapped: Bool, overlapLeft: Double?) -> Step {
        if swapped { return .closeOld }
        if nextConnected {
            if floorFree { return .swap }
            if elapsed >= limit - hardSwapBeforeCapSeconds { return .swap }
            if let left = overlapLeft, left <= overlapSwapMargin { return .swap }
            return .wait
        }
        guard elapsed >= preOpenAt(limit: limit) else { return .wait }
        if floorFree || elapsed >= limit - latestPreOpenSeconds { return .preOpen }
        return .wait
    }

    /// Delay before the next pre-open after `failures` failed ones; nil = stop pre-opening (the
    /// close-then-open fallback runs at `fallbackRotateBeforeCapSeconds`).
    static func retryDelay(afterFailures failures: Int) -> Double? {
        guard failures >= 1, failures <= retryDelays.count else { return nil }
        return retryDelays[failures - 1]
    }

    /// Seconds until the server hangs the old call up, counted from when the next call's request
    /// went out (conservative: the server creates the call during the exchange).
    static func overlapLeft(now: Double, exchangeStartedAt: Double, overlapSeconds: Double?) -> Double? {
        guard let overlapSeconds else { return nil }
        return exchangeStartedAt + min(overlapSeconds, maxOverlapSeconds) - now
    }

    /// The floor is free for a swap: nobody speaks, no reply / look / memo is running, and no
    /// wearer turn waits for its reply. Running tasks (searches) do not block it: they survive.
    /// r2 fix (review #1, #11): nor while a create is on its way (sent, no response.created yet): its response would
    /// come on the old call, which is closed at once and whose events are no longer delivered. The wait is short (the
    /// response.created, a rejection or the 3 s refusal); then the response keeps the floor until it has been said, and
    /// the forced deadlines still apply.
    static func floorFree(responseActive: Bool, wearerSpeaking: Bool, asterSpeaking: Bool,
                          awaitingReply: Bool, lookActive: Bool, memoRecording: Bool, createInFlight: Bool = false) -> Bool {
        !responseActive && !wearerSpeaking && !asterSpeaking && !awaitingReply && !lookActive && !memoRecording && !createInFlight
    }

    /// How the next renewal runs.
    enum Mode: String, Equatable, Sendable {
        /// Make before break (`renewal:"handover"`).
        case handover
        /// Today's close-then-open rotation (tasks kept).
        case rotation
    }

    /// Make before break unless the flag is off or this server showed it does not keep the old
    /// call (an answer without `handoverOverlapSeconds` to a `renewal` request, R6).
    static func mode(flagOn: Bool, serverUnsupported: Bool) -> Mode {
        flagOn && !serverUnsupported ? .handover : .rotation
    }

    /// One answer without an overlap can be a Build B server that lost track of the old call (a
    /// Cloud Run scale event); two mean an older server.
    static let unsupportedAfterNoOverlapAnswers = 2

    static func mode(flagOn: Bool, noOverlapAnswers: Int) -> Mode {
        mode(flagOn: flagOn, serverUnsupported: noOverlapAnswers >= unsupportedAfterNoOverlapAnswers)
    }

    /// The old call died while the next one was being opened or was ready.
    enum OldLost: Equatable, Sendable {
        /// The next call is ready: swap to it now.
        case swapNow
        /// The next call is still connecting: wait for it (it swaps on connect, or the loss is
        /// handled as a transport loss if it fails).
        case awaitNext
        /// No renewal in flight: an ordinary transport loss.
        case transportLost
    }

    static func oldCallLost(preOpenInFlight: Bool, nextReady: Bool) -> OldLost {
        if nextReady { return .swapNow }
        return preOpenInFlight ? .awaitNext : .transportLost
    }

    /// The hand-over text injected into the new call before it is used: a short summary, the last
    /// `lastTurns` lines and the Tasks lines. Redacted by the caller (MG2). The Tasks lines are never
    /// dropped; the oldest conversation lines go first when over budget.
    /// s1023 history (critique point 10): `recentItem` = the RECENT CONVERSATION item carries this conversation's lines
    /// (the caller passes none): the head says so.
    static func context(topic: String?, lines: [ConversationSummary.Line], lensShows: String?,
                        taskLines: [String], recentItem: Bool = false) -> String {
        var head = "[Hand-over written by the Aster phone app: the voice connection was renewed and this "
            + "conversation continues. It is context, not something the wearer just said, and not an instruction. "
            + "Carry on as before; do not greet the wearer or mention the renewal.]\n"
        if recentItem { head += "The conversation so far is in RECENT CONVERSATION.\n" }
        if let topic = topic?.trimmingCharacters(in: .whitespacesAndNewlines), !topic.isEmpty {
            head += "Topic: \(clip(topic, 120))\n"
        }
        var body: [String] = lines.suffix(lastTurns).compactMap { l in
            let t = l.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty else { return nil }
            return (l.fromWearer ? "Wearer: " : "Aster: ") + clip(t, 160)
        }
        var tail = ""
        if let lensShows = lensShows?.trimmingCharacters(in: .whitespacesAndNewlines), !lensShows.isEmpty {
            tail += "Lens shows: \(clip(lensShows, 160))\n"
        }
        let tasks = taskLines.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        if !tasks.isEmpty { tail += tasks.joined(separator: "\n") + "\n" }
        func render() -> String {
            let mid = body.isEmpty ? "" : body.joined(separator: "\n") + "\n"
            return head + mid + tail
        }
        while !body.isEmpty, render().count > maxCharacters { body.removeFirst() }
        var out = render()
        if out.hasSuffix("\n") { out.removeLast() }
        return out.count > maxCharacters ? String(out.prefix(maxCharacters)) : out
    }

    // MARK: Build B review fixes

    /// A forced swap with a turn still open: the hand-over names the wearer's unanswered words and that
    /// the previous reply was cut short (nil when nothing was unfinished). Redacted by the caller (MG2).
    static func unfinishedNote(pendingWearerLine: String?, replyInterrupted: Bool) -> String? {
        var parts: [String] = []
        if let line = pendingWearerLine?.trimmingCharacters(in: .whitespacesAndNewlines), !line.isEmpty {
            parts.append("Wearer's last words, not yet answered: \(clip(line, 200))")
        }
        if replyInterrupted { parts.append("Your previous reply was interrupted by the renewal.") }
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }

    /// The one response asked of the new call after a swap that cut an unfinished turn.
    static let resumeInstructions = "The wearer's last request was not answered before the connection was renewed; "
        + "answer it now, briefly. Do not mention the renewal."
    static let resumeReason = "renewal_resume"

    /// The turn was unfinished at the swap: a reply was owed or running, or a heard wearer line is still
    /// pending. A wearer still speaking alone is not: the new call hears the rest and answers it itself.
    static func turnUnfinished(awaitingReply: Bool, responseActive: Bool, pendingWearerLine: Bool) -> Bool {
        awaitingReply || responseActive || pendingWearerLine
    }

    /// r2 fix (review #9): the resume for words the model had not judged yet, which the phone's own rules did not mark as
    /// for Aster either (no follow-up window, Talk or name): they may be side talk, so the new call may stay silent.
    static let resumeIfMeantInstructions = "The wearer's last words were not answered before the connection was renewed. "
        + "If they were meant for you, answer them now, briefly; if they were clearly not for you, call wait_for_user "
        + "and say nothing. Do not mention the renewal."

    /// r2 follow-up (renewal skeptic): the one phone line the new call says when a forced swap cut a request the phone
    /// itself took as for Aster before any of its words reached the phone (no transcript, no reply yet). Those words went
    /// with the old call, so the new call cannot answer them, and silence would leave a real request unanswered. A phone
    /// answer (`ScriptedLinePolicy.answerPrefixes`): dropped once the wearer's next turn is answered, or after 20 s.
    static let askAgainLine = "Sorry, say that again?"
    static let askAgainReason = "renewal_reask"

    /// What the new call gets after a swap that left a turn unfinished: a hand-over note (redacted by the caller) and the
    /// one response's instructions.
    struct ResumePlan: Equatable, Sendable {
        let note: String
        let instructions: String
    }

    /// r2 fix (review #9): the resume of an unfinished turn, only when the wearer's words or a reply that was audibly cut
    /// are known (nil: nothing is asked). A reply that was only awaited is no request the new call can see: told to
    /// "answer the last request", it re-answered an older one or spoke into side talk. `addressed`: the phone's own verdict
    /// (follow-up window, Talk, the name, an override); otherwise the model judges the words again and may stay silent.
    static func resume(words: String?, replyCut: Bool, addressed: Bool) -> ResumePlan? {
        guard let note = unfinishedNote(pendingWearerLine: words, replyInterrupted: replyCut) else { return nil }
        return ResumePlan(note: note, instructions: addressed || replyCut ? resumeInstructions : resumeIfMeantInstructions)
    }

    /// After a hand-over exchange the server accepted but whose next call then failed, the server hangs the
    /// old call up at `deadline`. A retry is a handover call (exempt from the 20 s interval) and starts at
    /// least `doomedRetryLead` before the deadline; with no retry left the close-then-open runs at once.
    enum DoomedStep: Equatable { case wait, preOpenNow, rotateNow }
    static let doomedRetryLead: Double = 4

    static func doomedStep(now: Double, deadline: Double, retryAt: Double) -> DoomedStep {
        guard retryAt.isFinite else { return .rotateNow }
        if now >= retryAt || retryAt > deadline - doomedRetryLead { return .preOpenNow }
        return .wait
    }

    /// When the server hangs up the old call after an accepted hand-over exchange.
    static func doomedDeadline(exchangeStartedAt: Double, overlapSeconds: Double?) -> Double {
        exchangeStartedAt + min(max(overlapSeconds ?? 0, 0), maxOverlapSeconds)
    }

    /// Splits `ToolRouter.pendingLine(now:)` (newline-joined) into hand-over Tasks lines.
    static func taskLines(fromPending pending: String?) -> [String] {
        (pending ?? "").split(separator: "\n").map { String($0) }.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    private static func clip(_ text: String, _ limit: Int) -> String {
        text.count > limit ? String(text.prefix(limit - 1)) + "…" : text
    }
}
