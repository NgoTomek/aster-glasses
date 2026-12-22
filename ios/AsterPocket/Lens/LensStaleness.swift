// Patch M4 card staleness (docs/visuals-m4/SPEC.md §3.1 rule 3; BUILD_PLAN P1 item 4). Owner: L.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests).
//
// "Every turn shows something useful or the dashboard. Never a stale unrelated card."
// - A card stays only while it is FRESH (under `VisualLimits.cardFreshSeconds`, 60 s) and ON TOPIC. A topic change
//   is a new wearer turn whose tool call or `points` card has a different subject, or any new turn after 60 s.
// - When a card expires, Aster sends the dashboard ONCE (a cheap text send under the governor's ambient rate), so a
//   display that slept (DAT dims at 20 s, sleeps at 25 s, and has no wake event) wakes on the dashboard, never on an
//   old fact. [HW: whether a send while the display sleeps wakes it is unproven.]
// - When the lens session is re-created (M3 auto-return), the current card goes back up if it is fresh, else the
//   dashboard.
// Exempt: pinned kinds (steps, checklists, paged lists: the wearer is working through them) and the picture zoom views
// (full screen, 2x, 3x: the wearer asked for them and "close" ends them).

import Foundation

enum LensStaleness {
    enum Decision: String, Equatable, Sendable {
        /// The card on the lens stays.
        case keep
        /// The lens goes to the dashboard (next event, weather, time); never a caption, never an old unrelated fact.
        case dashboard
    }

    /// What a re-created lens session shows first.
    enum Recreate: String, Equatable, Sendable {
        case card
        case dashboard
    }

    static var freshSeconds: Double { VisualLimits.cardFreshSeconds }

    /// A turn ended (or the clock moved) with the card `cardAge` seconds old. `turnHadVisual`: this turn put its own
    /// visual up (a tool result, `points`, a picture), which replaces the card anyway. `topicChanged`: the turn's tool
    /// call or `points` card has a different subject from the card.
    static func decide(cardAge: Double, topicChanged: Bool, turnHadVisual: Bool) -> Decision {
        if turnHadVisual { return .keep }
        if topicChanged || cardAge >= freshSeconds - 1e-9 { return .dashboard }
        return .keep
    }

    /// The lens session was re-created (auto-return) with a card `cardAge` seconds old (nil = no card).
    static func onRecreate(cardAge: Double?) -> Recreate {
        guard let cardAge, cardAge < freshSeconds - 1e-9 else { return .dashboard }
        return .card
    }

    /// When a card installed at `sentAt` expires (nil = exempt).
    static func expiry(sentAt: Double, content: LensContent?, pinned: Bool) -> Double? {
        guard !exempt(content, pinned: pinned) else { return nil }
        return sentAt + freshSeconds
    }

    /// Pinned kinds and the picture zoom views never expire by age (their own rules end them).
    static func exempt(_ content: LensContent?, pinned: Bool) -> Bool {
        if case .pictureView? = content { return true }
        guard pinned else { return false }
        // A paged picture set is pinned for paging only: it still expires like any other card (SPEC §2.1 row 10).
        if case .picture? = content { return false }
        return true
    }

    /// Two subjects are the same topic when one normalised subject contains the other ("Pret prices" / "Pret").
    /// Empty subjects are unknown: never a change.
    static func topicChanged(from old: String?, to new: String?) -> Bool {
        let a = normalise(old), b = normalise(new)
        guard !a.isEmpty, !b.isEmpty else { return false }
        if a == b || a.contains(b) || b.contains(a) { return false }
        let wa = Set(a.split(separator: " ")), wb = Set(b.split(separator: " "))
        return wa.isDisjoint(with: wb)
    }

    static func normalise(_ s: String?) -> String {
        guard let s else { return "" }
        let kept = s.lowercased().unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : " " }
        return String(kept).split(separator: " ").filter { $0.count > 2 }.joined(separator: " ")
    }
}

/// The staleness clock of the card on the lens (one at a time). LensController feeds it; the expiry sends the
/// dashboard exactly once per card.
struct LensStalenessClock: Equatable, Sendable {
    private(set) var cardId: String?
    private(set) var sentAt: Double = 0
    private(set) var expiresAt: Double?
    private(set) var subject: String?
    /// The one dashboard send for this card has been made.
    private(set) var dashboardSent = false

    init() {}

    mutating func install(cardId: String, at t: Double, content: LensContent?, pinned: Bool, subject: String?) {
        self.cardId = cardId
        sentAt = t
        expiresAt = LensStaleness.expiry(sentAt: t, content: content, pinned: pinned)
        self.subject = subject
        dashboardSent = false
    }

    mutating func clear() { self = LensStalenessClock() }

    func age(at now: Double) -> Double { max(0, now - sentAt) }

    /// True once when the card's expiry has passed: the caller clears the card and sends the dashboard.
    mutating func expire(cardId id: String?, now: Double) -> Bool {
        guard let id, id == cardId, !dashboardSent, let at = expiresAt, now >= at - 1e-9 else { return false }
        dashboardSent = true
        return true
    }

    /// A new wearer turn ended with no visual of its own (`subject` = its tool call / points subject, nil = none).
    mutating func turnEnded(cardId id: String?, now: Double, subject newSubject: String?, hadVisual: Bool) -> LensStaleness.Decision {
        guard let id, id == cardId, !dashboardSent else { return .keep }
        if expiresAt == nil, !LensStaleness.topicChanged(from: subject, to: newSubject) { return .keep }
        let d = LensStaleness.decide(cardAge: age(at: now), topicChanged: LensStaleness.topicChanged(from: subject, to: newSubject),
                                     turnHadVisual: hadVisual)
        if d == .dashboard { dashboardSent = true }
        return d
    }

    /// The lens session was re-created: the card if fresh (or exempt), else the dashboard.
    func onRecreate(cardId id: String?, now: Double) -> LensStaleness.Recreate {
        guard let id, id == cardId else { return .dashboard }
        if expiresAt == nil { return .card }
        return LensStaleness.onRecreate(cardAge: age(at: now))
    }
}

/// Patch M4 review fix (SPEC §3.1 rule 3, the topic-change half): what an addressed wearer turn's own tool calls say
/// about the card on the lens, read at its `response.done`. `subject` is a structured subject only (a `show_card`
/// title, a `quick_search` / `research` label), never the wearer's words; `hadVisual` is true when the turn put up its
/// own card or picture (show_card, show_image, or the phone's weather / time card), which replaces the card anyway.
enum LensTurnSubject {
    /// Track cal: `schedule` puts the calendar frame up (its phone side), so its turn has its own visual. Wave 2 capture:
    /// so does `capture_event` (the capture card).
    static let visualTools: Set<String> = ["show_card", "show_image", "schedule", "capture_event"]
    static let labelTools: Set<String> = ["quick_search", "research"]

    /// `calls`: (tool name, JSON arguments) of the turn's completed calls, in order.
    static func of(calls: [(name: String, arguments: String)], phoneCardUp: Bool) -> (subject: String?, hadVisual: Bool) {
        var subject: String?
        var hadVisual = phoneCardUp
        for call in calls {
            if visualTools.contains(call.name) { hadVisual = true }
            guard subject == nil else { continue }
            let key: String
            if call.name == "show_card" { key = "title" } else if labelTools.contains(call.name) { key = "label" } else { continue }
            guard let data = call.arguments.data(using: .utf8),
                  let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let value = object[key] as? String else { continue }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { subject = String(trimmed.prefix(40)) }
        }
        return (subject, hadVisual)
    }
}
