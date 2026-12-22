// Wave 2 shared: the resting frame's variants, built once by leave-now L14 (docs/wave2/leave-now-design.md §6.9 with its
// critique B10, C4, E; brief-design.md §17; schedule.json shared infra #4): the idle family and its ids, the priority, one
// rail per variant (Talk primary, Done secondary), the plain frame byte for byte without a provider, no variant with
// "Show cards: Off", and what the resting frame's show does (a variant only ever swaps content on a started display). Pure
// and hostless; LensController's use of these is LeaveRestingHostTests'. Sample words only. Nothing here is
// hardware-verified.

import XCTest

final class RestingVariantTests: XCTestCase {
    private let tripKey = "0123456789abcdef"
    private let talkThenDone = LensRail(.micOff, primary: .talk, secondary: .done)

    /// The leave sample as leave-now offers it.
    private func leave(_ kind: LensLeave.Kind = .headsUp, still: Bool = false) -> RestingLeave {
        var card = LensV2Samples.leaveHeadsUpWalk()
        card.kind = kind
        return RestingLeave(card: card, tripKey: tripKey, still: still)
    }

    /// A variant of `kind` as its owner offers it (the job, meeting and morning cards come with their features: any content
    /// stands in for them here).
    private func offered(_ kind: RestingVariantKind) -> RestingVariant {
        let frame = kind == .leave ? IdleStartPolicy.leaveFrame(leave(), lift: 0)
            : IdleStartPolicy.variantFrame(id: kind.idPrefix + "k1", content: .answer(hero: "Sample", lines: [], provenance: nil),
                                           lift: 0, rail: IdleStartPolicy.variantRail(kind))
        return RestingVariant(kind: kind, frame: frame, mode: .moving)
    }

    // MARK: Priority and ids

    /// schedule.json: leave > job > meeting > morning > the plain frame. With only the leave provider set, its ids are
    /// the idle family, and once its owner ends it (Done) the plain frame is what the resting frame sends.
    func testPriorityLeaveThenMeetingThenMorning() {
        XCTAssertEqual(RestingVariantKind.allCases, [.leave, .job, .meeting, .morning])
        var on = Set(RestingVariantKind.allCases)
        func chosen() -> RestingVariantKind? {
            IdleStartPolicy.restingChoice(cardsShown: true) { on.contains($0) ? self.offered($0) : nil }?.kind
        }
        XCTAssertEqual(chosen(), .leave)
        on.remove(.leave)
        XCTAssertEqual(chosen(), .job)
        on.remove(.job)
        XCTAssertEqual(chosen(), .meeting)
        on.remove(.meeting)
        XCTAssertEqual(chosen(), .morning)
        on.remove(.morning)
        XCTAssertNil(chosen())
        on = [.morning, .leave]
        XCTAssertEqual(chosen(), .leave, "a lower variant is simply not chosen while a higher one is offered")

        // Ids: every variant is the idle family and names its kind; the plain frame is the family without a kind.
        for kind in RestingVariantKind.allCases {
            let id = offered(kind).frame.id
            XCTAssertTrue(id.hasPrefix("idle:\(kind.rawValue):"), id)
            XCTAssertTrue(IdleStartPolicy.isIdleFrameId(id), id)
            XCTAssertEqual(IdleStartPolicy.variantKind(ofFrameId: id), kind, id)
        }
        XCTAssertTrue(IdleStartPolicy.isIdleFrameId(IdleStartPolicy.frameId))
        XCTAssertNil(IdleStartPolicy.variantKind(ofFrameId: IdleStartPolicy.frameId), "the plain frame is no variant")
        for other: String? in ["a_1x2y", "c_9", "w_1", "state:listening", "nonce:4821", "selftest:1", "idle", "idle-leave:x",
                               "xidle:leave:1", nil] {
            XCTAssertFalse(IdleStartPolicy.isIdleFrameId(other), other ?? "nil")
            XCTAssertNil(IdleStartPolicy.variantKind(ofFrameId: other), other ?? "nil")
        }
        XCTAssertNil(IdleStartPolicy.variantKind(ofFrameId: "idle:leaves:1"), "the kind is a whole word")

        // Only the leave provider, as L14 wires it: its frame; once Done ends it (the owner's provider gives nil), the plain
        // frame, with no variant left in between.
        let leaveId = IdleStartPolicy.leaveFrame(leave(), lift: 0).id
        XCTAssertEqual(leaveId, "idle:leave:0123456789abcdef:heads_up")
        XCTAssertEqual(IdleStartPolicy.leaveFrameId(tripKey: tripKey, kind: .change), "idle:leave:0123456789abcdef:change")
        var leaveOffered = true
        func frame() -> LensFrame {
            IdleStartPolicy.restingFrame(IdleStartPolicy.restingChoice(cardsShown: true) {
                $0 == .leave && leaveOffered ? self.offered(.leave) : nil
            }, lift: 0)
        }
        XCTAssertEqual(frame().id, leaveId)
        XCTAssertEqual(LeaveResting.tap(.done, frameId: leaveId, slot: nil), .done(counted: false), "Done on it is leave-now's")
        leaveOffered = false
        XCTAssertEqual(frame(), IdleStartPolicy.frame(lift: 0))
    }

    // MARK: Critique B10: the rail

    /// Talk primary (as on the plain frame), Done secondary, the mic truth word; content, no note; one rail per kind.
    func testLeaveRailIsTalkPrimaryDoneSecondary() {
        let f = IdleStartPolicy.leaveFrame(leave(), lift: 48)
        XCTAssertEqual(f.rail, talkThenDone)
        XCTAssertEqual(f.rail?.word, .micOff, "the mic IS off")
        XCTAssertEqual(f.cls, .content)
        XCTAssertNil(f.note)
        XCTAssertEqual(f.lift, 48)
        XCTAssertEqual(f.content, .leave(leave().card))
        XCTAssertEqual(f.rail?.primary, IdleStartPolicy.frame().rail?.primary, "the same primary as the plain frame")
        for kind in RestingVariantKind.allCases {
            XCTAssertEqual(IdleStartPolicy.variantRail(kind), talkThenDone, kind.rawValue)
        }
        // No clock in the id: the same card a minute later, or with newer words, is the same frame (no re-send).
        var later = leave()
        later.card.hero = "Leave in 4 min"
        XCTAssertEqual(IdleStartPolicy.leaveFrame(later, lift: 0).id, f.id)
        XCTAssertNotEqual(IdleStartPolicy.leaveFrame(leave(.change), lift: 0).id, f.id, "a follow-up is a new frame")
    }

    /// A pinch meant for the plain frame's Talk that lands right after the swap (within 1 s either way) still starts a
    /// conversation: focus is on Talk on both frames, and A20's grace changes nothing between them. Done is never what a
    /// pinch on the primary does.
    func testPinchRightAfterTheSwapStillTalks() throws {
        let plain = IdleStartPolicy.frame(lift: 0)
        let variant = IdleStartPolicy.leaveFrame(leave(), lift: 0)
        let plainRail = try XCTUnwrap(plain.rail)
        let variantRail = try XCTUnwrap(variant.rail)
        XCTAssertEqual(variantRail.primary, .talk)
        for since in [0.0, 0.3, 0.69, 0.99] {
            XCTAssertNil(PinchGrace.redirect(previous: plainRail, current: variantRail, tapped: variantRail.primary,
                                             sinceChange: since), "plain -> leave at \(since) s")
            XCTAssertNil(PinchGrace.redirect(previous: variantRail, current: plainRail, tapped: plainRail.primary,
                                             sinceChange: since), "leave -> plain at \(since) s")
        }
        // A pinch on the primary is the frame's Talk: on the variant it is leave-now's to end (not consumed), never Done.
        XCTAssertEqual(LeaveResting.tap(variantRail.primary, frameId: variant.id, slot: nil), .talk(counted: false))
    }

    // MARK: The plain frame without a provider

    /// No provider (or none offering): the resting frame is IdleStartPolicy.frame exactly, so the plain frame is sent as it
    /// was before variants (it carries no content, so it is never laid out in v2). IdleStartPolicyTests stays unchanged.
    func testPlainFrameByteForByteWithNoProvider() {
        for lift in [0.0, 48] {
            XCTAssertEqual(IdleStartPolicy.restingFrame(nil, lift: lift), IdleStartPolicy.frame(lift: lift))
            XCTAssertEqual(IdleStartPolicy.restingFrame(IdleStartPolicy.restingChoice(cardsShown: true) { _ in nil }, lift: lift),
                           IdleStartPolicy.frame(lift: lift))
        }
        let plain = IdleStartPolicy.frame()
        XCTAssertEqual(plain.id, "idle:start")
        XCTAssertNil(plain.content)
        XCTAssertNil(plain.v2)
        XCTAssertEqual(plain.cls, .micTruth)
        XCTAssertEqual(plain.rail, LensRail(.micOff, primary: .talk))
    }

    // MARK: Settings "Show cards: Off"

    /// "Show cards: Off" (voice only): the resting frame takes no variant, whatever is offered, so the plain rail frame is
    /// what it sends (rail frames are still sent, cards are not: ExperienceTypes' cardsOff). The briefs that join later
    /// inherit it (meeting-brief's edge table: "Cards off: no proactive brief").
    func testCardsOffOffersNoVariant() {
        for kind in RestingVariantKind.allCases {
            XCTAssertNil(IdleStartPolicy.restingChoice(cardsShown: false) { $0 == kind ? self.offered(kind) : nil },
                         kind.rawValue)
        }
        let none = IdleStartPolicy.restingChoice(cardsShown: false) { self.offered($0) }
        XCTAssertNil(none, "all four offered")
        for lift in [0.0, 48] {
            XCTAssertEqual(IdleStartPolicy.restingFrame(none, lift: lift), IdleStartPolicy.frame(lift: lift))
        }
        XCTAssertEqual(IdleStartPolicy.restingChoice(cardsShown: true) { self.offered($0) }?.kind, .leave, "cards on: as before")
    }

    // MARK: Critique E: a variant never starts the display

    /// A started display takes whatever the choice is (a content swap). Without one, a variant's own refresh (its offer,
    /// Done, expiry, withdrawal) starts nothing at all, and every other edge starts the display for the plain frame only
    /// (a variant offered meanwhile is skipped with `variant_no_start` and follows as a swap once the plain frame is up).
    func testAVariantOnlySwapsContentOnAStartedDisplay() {
        let own = ["leave", "leave_done", "leave_expired", "leave_withdrawn", "leave_off", "leave_forget", "job", "job_done",
                   "meeting", "meeting_brief_done", "morning", "morning_expired"]
        let edges = ["wear", "link_back", "lens_attached", "mirror", "availability", "settings", "session_started",
                     "conversation_ended", "phone_locked", "app_active", "wearer", "leaver", "jobs", "mornings"]
        for reason in own {
            XCTAssertTrue(IdleStartPolicy.isVariantReason(reason), reason)
            XCTAssertEqual(IdleStartPolicy.restingShow(reason: reason, displayStarted: true), .swap, reason)
            XCTAssertEqual(IdleStartPolicy.restingShow(reason: reason, displayStarted: false), .skip("variant_no_start"), reason)
        }
        for reason in edges {
            XCTAssertFalse(IdleStartPolicy.isVariantReason(reason), reason)
            XCTAssertEqual(IdleStartPolicy.restingShow(reason: reason, displayStarted: true), .swap, reason)
            XCTAssertEqual(IdleStartPolicy.restingShow(reason: reason, displayStarted: false), .startPlain, reason)
        }
        XCTAssertEqual(IdleStartPolicy.variantNoStart, "variant_no_start")
    }
}
