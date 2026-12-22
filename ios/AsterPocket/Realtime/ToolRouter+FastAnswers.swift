// Wave 2 fast answers FA1-5 (docs/wave2/fast-answers-design.md §5.4, critique A4, A5 and C; plan step FA1-5).
// Owner: fast-answers.
//
// The router's seams for speculative quick searches: what the controller (FA1-6) hands the router when the model's
// quick_search call adopts a search it already ran, and the ToolRouterDelegate defaults that keep today's path for a
// delegate without fast answers (no claim, no adoption, no spec to cancel, today's sources call). This file holds only
// seams and defaults. The decisions are pure (`SpecInFlightRule` in Conversation/Logic/SpeculativeLookup.swift), and the
// branches that apply them live in ToolRouter.swift, which owns the private task state: startQuick (the claim, then the
// adoption with `ToolRouterFlags.fastAnswers` on), beginQuick (an answer in hand, or a search still running), deliverQuick
// (the sources' time) and cancelSearch / cancelAll (the specs end with the router's tasks). Nothing here is
// hardware-verified.

import Foundation

/// What a speculative quick search returned: its answer, or its error code. FA1-6 runs each spec as a
/// `Task<SpecOutcome, Never>`; the router awaits one that the model's call adopted while it was still running, and its
/// one fallback (the model's own query) is mapped the same way.
struct SpecOutcome: Sendable {
    let result: QuickSearchResult?
    /// AsterAPIError's code ("cancelled" when the request was cancelled), else "transport", as the router maps its own
    /// request's; nil with a result.
    let error: String?

    /// Runs one quick-route search and keeps its answer or its error code.
    static func of(_ search: @Sendable () async throws -> QuickSearchResult) async -> SpecOutcome {
        do {
            return SpecOutcome(result: try await search(), error: nil)
        } catch let error as AsterAPIError {
            return SpecOutcome(result: nil, error: error.code)
        } catch {
            return SpecOutcome(result: nil, error: "transport")
        }
    }
}

/// A speculative quick search that the model's quick_search call adopts (§5.4): its answer already in hand, or its
/// request still running. Times are monotonic seconds on the router's clock (ProbeClock, the controller's `now`).
struct SpecAdoptionHandle: Sendable {
    enum State: Sendable {
        /// The answer has been in hand since `arrivedAt`: the call uses it at once, with no banner and no status line.
        case ready(QuickSearchResult, arrivedAt: Double)
        /// The spec's own request, still running. The call waits for it, and cancelling the call's task cancels it, so
        /// a cancelled spec never looks like an error that brings a fallback search (A5).
        case inFlight(Task<SpecOutcome, Never>)
    }

    /// The book's id for the spec (fast_fallback's `spec`).
    let specId: Int
    /// What the spec searched: A4's same-key check against the model's query.
    let query: String
    /// When the spec was sent: a call that waits for it keeps the rest of its timeline (`SpecInFlightRule.deadline`).
    let firedAt: Double
    let state: State

    /// quick_start's and quick_result's `spec` code (FA0-2 writes `none` for a call that adopted nothing).
    var adoption: FastAdoption {
        switch state {
        case .ready: return .ready
        case .inFlight: return .inflight
        }
    }
}

/// W2 fast answers FA1-5: defaults, so a delegate without fast answers keeps today's path. Each is a ToolRouterDelegate
/// requirement (ToolRouter.swift), so the controller's own versions (FA1-6) are the ones the router calls.
extension ToolRouterDelegate {
    /// The item that `responseId` answers now has the model's lookup: a later transcript of it fires no spec (§5.2
    /// "claimed turn"). Nothing by default.
    func toolRouterSpecClaim(responseId: String?) {}

    /// The speculative search that this call adopts, or nil: today's search. The router asks only with
    /// `ToolRouterFlags.fastAnswers` on.
    func toolRouterSpecAdopt(callId: String, query: String, responseId: String?) -> SpecAdoptionHandle? { nil }

    /// Speculative searches end with the router's: `.cancelCommand` ends every unadopted one (cancelSearch: "cancel that"
    /// or Cancel on the lens, not a machine job's own Cancel; Stop, cancel_task and the phone Now row's Cancel never
    /// send it: design §5.2), `.end` every one (the router's tasks all ended). Nothing by default.
    func toolRouterSpecCancelAll(reason: SpecCancelReason) {}

    /// An adopted search's sources, with `checkedAt` the time its answer arrived (critique C: the sources line shows when
    /// the lookup ran, not when it was delivered). By default today's call, which stamps the delivery's own time.
    func toolRouterSourcesUpdated(_ refs: [SearchSourceRef], links: [HistorySourceLink], checkedAt: Date) {
        toolRouterSourcesUpdated(refs, links: links)
    }
}
