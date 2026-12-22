// Lens Try again and unheard result deliveries as pure, testable bookkeeping. Owner: IOS.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). ToolRouter acts on these.
//
// - RetryBook: a Try again pinch re-asks ONLY for the failure whose own problem card carried
//   that Try again (matched by frame id). A pinch on any other card (Memory full, Can't undo,
//   Search stopped, ...) never re-asks for an older failure. A look retry also expires with the
//   look freshness window (LookGuard rule 4), because a retry skips that rule: the camera opens
//   only on an explicit, current request. The book is cleared on session end / renewal, and
//   when the failed card leaves the lens (Done, dismissal, new topic).
//   Wave 2 capture C8: the capture's problem card (no date, unreadable, a failed read) offers Retry, a new photo for the
//   same ask, for CaptureTiming.retryLifetime (30 s); it still leaves with its card.
// - DeliveryBook: which response carried a quick / research result to the wearer, so a result
//   response cancelled by the wearer's own speech before any audio can be noted as unheard.
// Nothing here is hardware-verified.

import Foundation

/// What lens Try again re-asks for.
enum RetryTarget: Equatable, Sendable {
    case search(tool: String, query: String)
    case look(question: String)
    /// Wave 2 capture C8: the capture's problem card: a new photo, with what and the day and time words he asked with.
    case capture(want: CaptureWant, dayWords: String?, timeWords: String?)
}

struct RetryBook: Equatable, Sendable {
    struct Entry: Equatable, Sendable {
        let target: RetryTarget
        let at: Double
        /// The problem card that offers Try again; nil until the lens accepted it.
        var frameId: String?
    }

    private(set) var entry: Entry?
    /// A look retry skips LookGuard rule 4 (addressed, fresh turn), so it is only offered for
    /// as long as the original turn would have counted as fresh.
    static let lookRetryLifetime: Double = LookGuard.turnFreshSeconds
    /// Wave 2 capture C8: the capture's Retry is offered this long (a pinch is the deliberate act, as for a look).
    static let captureRetryLifetime: Double = CaptureTiming.retryLifetime

    /// A new failure replaces any older one (only one problem card is up at a time).
    mutating func noteFailure(_ target: RetryTarget, at t: Double) {
        entry = Entry(target: target, at: t, frameId: nil)
    }

    /// The failure's problem card was sent: only a Try again on this frame re-asks for it.
    mutating func attachCard(_ frameId: String?, to target: RetryTarget) {
        guard let frameId, var e = entry, e.target == target, e.frameId == nil else { return }
        e.frameId = frameId
        entry = e
    }

    /// Try again pinched on `frameId`: the target to re-ask for, or nil (the caller then treats
    /// the pinch as a plain Talk). Consumes the entry when it matches or has expired.
    mutating func take(frameId: String, now t: Double) -> RetryTarget? {
        guard let e = entry else { return nil }
        if case .look = e.target, t - e.at > Self.lookRetryLifetime {
            entry = nil
            return nil
        }
        if case .capture = e.target, t - e.at > Self.captureRetryLifetime {
            entry = nil
            return nil
        }
        guard let shown = e.frameId, !frameId.isEmpty, shown == frameId else { return nil }
        entry = nil
        return e.target
    }

    /// The card left the lens (Done, dismissal, new topic, timer): its Try again is gone.
    mutating func cardCleared(_ frameId: String) {
        if entry?.frameId == frameId { entry = nil }
    }

    mutating func clear() { entry = nil }

    /// The query of a pending search retry (the context / phone show it).
    var failedQuery: String? {
        if case .search(_, let q)? = entry?.target { return q }
        return nil
    }
}

/// One result handed to the wearer through a phone `response.create`.
struct ResultDelivery: Equatable, Sendable {
    enum Kind: String, Sendable {
        case quick, research
        /// Wave 2 cloud bridge (design §5.6): a machine job's result or failure, owed again like a quick result.
        case job

        /// How the injected notes name a delivery of this kind ("quick_result c1", "machine_result job1").
        var wireLabel: String {
            switch self {
            case .quick: return "quick_result"
            case .research: return "search_result"
            case .job: return "machine_result"
            }
        }
    }
    let kind: Kind
    let callId: String
    let query: String
}

/// FIFO in step with ResponseOriginBook: each create the phone SENT carries the deliveries
/// merged into it; the next `response.created` takes them. A cancelled response with no audio
/// returns them, once.
struct DeliveryBook: Equatable, Sendable {
    private struct Sent: Equatable, Sendable {
        let deliveries: [ResultDelivery]
        let at: Double
        /// r2: a scripted line's key (kept in step with `ResponseOriginBook.Owed.key`).
        var key: String? = nil
    }

    private var sent: [Sent] = []
    private(set) var byResponse: [String: [ResultDelivery]] = [:]
    private var order: [String] = []

    mutating func noteCreateSent(_ deliveries: [ResultDelivery], at t: Double, key: String? = nil) {
        sent.append(Sent(deliveries: deliveries, at: t, key: key))
    }

    /// The server refused the oldest sent create: its deliveries go back to the caller, which
    /// owes them in the re-sent create.
    @discardableResult
    mutating func noteCreateRejected() -> [ResultDelivery] {
        sent.isEmpty ? [] : sent.removeFirst().deliveries
    }

    /// r2: a refused or rejected scripted create (it carried no delivery).
    mutating func dropOwed(key: String) { sent.removeAll { $0.key == key } }

    /// `taggedKey` (r2): a response tagged as a scripted line takes that create's entry (no delivery), as
    /// `ResponseOriginBook` does.
    mutating func noteResponseCreated(id: String?, now t: Double, taggedKey: String? = nil) {
        sent.removeAll { t - $0.at > ResponseOriginBook.owedLifetime }
        if let taggedKey {
            sent.removeAll { $0.key == taggedKey }
            return
        }
        guard !sent.isEmpty else { return }   // a VAD response: carries no delivery
        let first = sent.removeFirst()
        guard let id, !first.deliveries.isEmpty else { return }
        byResponse[id] = first.deliveries
        order.append(id)
        if order.count > ResponseOriginBook.capacity { byResponse[order.removeFirst()] = nil }
    }

    /// `response.done` of `id`: the deliveries it carried when it was cancelled before any audio
    /// (the wearer spoke over it), else []. The record is dropped either way.
    mutating func responseDone(id: String?, status: String?, hadAudio: Bool) -> [ResultDelivery] {
        guard let id, let deliveries = byResponse.removeValue(forKey: id) else { return [] }
        order.removeAll { $0 == id }
        return status == "cancelled" && !hadAudio ? deliveries : []
    }

    mutating func reset() {
        sent.removeAll()
        byResponse.removeAll()
        order.removeAll()
    }
}

// MARK: - Patch M2 K9: "Lost you" only after a short drop (audit V3; FIX_PLAN D.4)

/// 94d1acfc 22:09:48: the wearer's Talk ended an 18-minute `paused(call)`; the reconnect sent the
/// scripted "Say 'Lost you for a second.' …" create and the model answered by calling `record`, the
/// last request in the carried history, 19 minutes old. A call that was down longer than
/// `maxDownSeconds` is a fresh start for the wearer: no "Lost you" create at all (PURE).
enum ReconnectLine {
    static let maxDownSeconds: Double = 60

    /// `downFor` nil = unknown (the old behaviour: say it).
    static func saysLostYou(gateOpen: Bool, hadLiveCall: Bool, downFor: Double?) -> Bool {
        guard gateOpen, hadLiveCall else { return false }
        return (downFor ?? 0) <= maxDownSeconds
    }
}
