// Wave 2 fast answers TF-1 (docs/wave2/fast-answers-design.md critique A8; plan step TF-1). Owner: fast-answers.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). Tool-first readiness on the phone: at most one earcon
// per lookup before the answer.
// - With tool-first (ASTER_TOOL_FIRST=quick, the founder's FA-D3 flip) nothing plays before a quick_search call, so the
//   turn's `awaitingReplySince` stays set until the answer's audio, and the thinking ack (`maybePlayAck`,
//   `LensTiming.ackDelay` = 1.2 s after his end of speech) plays on every lookup. For a miss, or an early search still
//   running when the model asks (FA1-5's in-flight adoption), that ack is the one earcon before the answer: it stays.
// - An answer already in hand is delivered sooner, with the result chime and its create before 1.2 s. The ack would
//   then follow the chime: two earcons, then the answer. So the ack plays only while nothing has answered the turn: no
//   result chime and no create carrying a result since his end of speech. The chime itself stays (FA-D9).
// - TF-1 follow-up (the skeptic's should-fix): an answer can be on its way before either is noted, and the ack then
//   waits (the rule is read again at the next tick). While a result delivery runs: a lens-first card is sent before
//   its chime and its create (up to `LensImagePolicy.cardWait` plus the send), and every delivery plays its chime in
//   the same step that ends it. While the turn's lookup call is not run yet: its arguments are done but its response
//   is still open, or the router is still starting that response's calls. An answer in hand (FA1-5's ready adoption)
//   lands the moment the call runs. A miss keeps its ack once the router has started its search.
// - On today's server "Checking." clears `awaitingReplySince` before 1.2 s, so nothing changes there.
// The router notes both times (`ToolRouter.lastResultEarconAt`, `lastResultCreateAt`) and says whether a delivery
// runs (`deliveryRunning`); the end of speech and the lookup call's state are the controller's
// (`fastLookupCallPending`). The controller logs each skipped ack once per turn with what stopped it (`Skip`, the
// `fast_ack_skipped` line, codes only), so V-TF and the glasses session can count them. One monotonic clock
// (ProbeClock) in seconds. Nothing here is hardware-verified.

import Foundation

enum LookupEarcons {
    /// What stopped the ack for good this turn: the `fast_ack_skipped` line's `why` (TF-1 follow-up; codes only).
    enum Skip: String, CaseIterable, Sendable {
        case resultChime = "result_chime"
        case resultCreate = "result_create"
    }

    /// May the thinking ack play for the turn whose speech ended at `endOfSpeech` (its `awaitingReplySince`)? Not once a
    /// result chime played (`lastResultEarconAt`) or a create carrying a result went out (`lastResultCreateAt`) at or
    /// after that time: an answer is on its way. Either alone is enough: r2's create gate can hold the create back after
    /// the chime (a phone line in flight), and a create can carry a result with no chime of its own (a redelivery).
    /// Earlier ones were an earlier turn's. TF-1 follow-up: not yet while an answer may be on its way before either is
    /// noted: a result delivery running (`deliveryRunning`), or the turn's lookup call not run yet
    /// (`lookupCallPending`). Both only wait: the next tick asks again.
    static func ackAllowed(endOfSpeech: Double, lastResultEarconAt: Double?, lastResultCreateAt: Double?,
                           deliveryRunning: Bool, lookupCallPending: Bool) -> Bool {
        if deliveryRunning || lookupCallPending { return false }
        return skip(endOfSpeech: endOfSpeech, lastResultEarconAt: lastResultEarconAt, lastResultCreateAt: lastResultCreateAt)
            == nil
    }

    /// Why the ack will not play this turn at all: a result chime played (`resultChime`), else a create carrying a result
    /// went out (`resultCreate`), at or after his end of speech. nil while neither has (a wait is no skip).
    static func skip(endOfSpeech: Double, lastResultEarconAt: Double?, lastResultCreateAt: Double?) -> Skip? {
        if let at = lastResultEarconAt, at >= endOfSpeech { return .resultChime }
        if let at = lastResultCreateAt, at >= endOfSpeech { return .resultCreate }
        return nil
    }
}
