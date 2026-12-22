// Tests for the discretion round (docs/DISCRETION_SPEC.md, 2026-10-01): quiet mode, whisper
// listening, lens-first private details, subtler cues and the lens wording polish.
// Pure logic only (hostless bundle). Nothing here exercises hardware or says how the lens looks.

import AVFoundation
import XCTest

final class QuietModePolicyTests: XCTestCase {
    func testQuietNeedsTheLens() {
        XCTAssertTrue(DiscretionPolicy.quietInEffect(requested: true, availability: .available))
        XCTAssertTrue(DiscretionPolicy.quietInEffect(requested: true, availability: .starting), "a card waits for the start")
        for a: LensAvailability in [.idle, .dismissed, .hidden, .lost(.lensOff), .lost(.callScreen), .cardsOff] {
            XCTAssertFalse(DiscretionPolicy.quietInEffect(requested: true, availability: a), "\(a): Aster speaks instead")
        }
        XCTAssertFalse(DiscretionPolicy.quietInEffect(requested: false, availability: .available))
        XCTAssertTrue(DiscretionPolicy.whisperInEffect(quiet: true, setting: true))
        XCTAssertFalse(DiscretionPolicy.whisperInEffect(quiet: false, setting: true), "the spoken default keeps the pin")
        XCTAssertFalse(DiscretionPolicy.whisperInEffect(quiet: true, setting: false))
    }

    func testSessionFieldsQuietWithWhisper() {
        let f = DiscretionPolicy.sessionFields(quiet: true, whisper: true, preset: .server300, halfDuplex: false)
        XCTAssertEqual(f["output_modalities"], ["text"])
        let input = f["audio"]?["input"]
        XCTAssertEqual(input?["noise_reduction"], .null, "measured: near_field hid every whisper")
        XCTAssertEqual(input?["turn_detection"]?["type"], "server_vad")
        XCTAssertEqual(input?["turn_detection"]?["threshold"], .double(0.3))
        XCTAssertEqual(input?["turn_detection"]?["silence_duration_ms"], 700)
        XCTAssertEqual(input?["turn_detection"]?["prefix_padding_ms"], 300)
        XCTAssertEqual(input?["turn_detection"]?["create_response"], true)
        XCTAssertEqual(input?["turn_detection"]?["interrupt_response"], true)
    }

    func testSessionFieldsSpokenRestoreThePin() {
        let f = DiscretionPolicy.sessionFields(quiet: false, whisper: false, preset: .server300, halfDuplex: false)
        XCTAssertEqual(f["output_modalities"], ["audio"])
        XCTAssertEqual(f["audio"]?["input"]?["noise_reduction"], ["type": "near_field"])
        XCTAssertEqual(f["audio"]?["input"]?["turn_detection"], VADPreset.server300.turnDetection())
        // Half duplex (G6 echo failed) keeps voice barge-in off whatever the mode.
        let hd = DiscretionPolicy.sessionFields(quiet: true, whisper: true, preset: .server300, halfDuplex: true)
        XCTAssertEqual(hd["audio"]?["input"]?["turn_detection"]?["interrupt_response"], false)
        XCTAssertEqual(DiscretionPolicy.turnDetection(preset: .semanticHigh, whisper: false, interruptResponse: false),
                       VADPreset.semanticHigh.turnDetection(createResponse: true, interruptResponse: false))
    }

    func testContextLines() {
        XCTAssertEqual(DiscretionPolicy.contextLines(quiet: false, privateToLens: true), [])
        XCTAssertEqual(DiscretionPolicy.contextLines(quiet: true, privateToLens: true), [DiscretionPolicy.quietContextLine])
        XCTAssertEqual(DiscretionPolicy.contextLines(quiet: false, privateToLens: false), [DiscretionPolicy.privateAloudContextLine])
        XCTAssertTrue(DiscretionPolicy.quietContextLine.hasPrefix("Output: lens only"),
                      "matches the backend # Discretion block's trigger phrase")
        XCTAssertTrue(DiscretionPolicy.quietContextLine.contains("12 words or fewer"), "self-contained for the deployed server")
    }

    func testContextBlockKeepsDiscretionLinesUnderBudgetPressure() {
        var ctx = ConversationContext(now: Date(timeIntervalSince1970: 1_790_000_000), timeZone: TimeZone(identifier: "UTC")!,
                                      unitsLine: "Units: °C, £, km, 24 h.", nearCity: nil, lensLine: "Lens: on.",
                                      micLine: "Mic: glasses.", lensShows: String(repeating: "word ", count: 60),
                                      pending: nil, memoryLines: Array(repeating: "m_1 \"a fairly long saved note here\"", count: 3),
                                      background: String(repeating: "topic ", count: 20), modeLine: "answer when addressed")
        ctx.discretionLines = DiscretionPolicy.contextLines(quiet: true, privateToLens: false)
        let text = ctx.render()
        XCTAssertTrue(text.contains(DiscretionPolicy.quietContextLine))
        XCTAssertTrue(text.contains(DiscretionPolicy.privateAloudContextLine))
        XCTAssertTrue(text.hasSuffix("Mode: answer when addressed"))
    }
}

final class QuietReplyTests: XCTestCase {
    private func parts(_ c: LensContent?) -> (String, [String])? {
        guard case .answer(let hero, let lines, let p)? = c, p == nil else { return nil }
        return (hero, lines)
    }

    func testShortReplyIsTheHero() throws {
        let (hero, lines) = try XCTUnwrap(parts(QuietReply.content(for: "Canberra.")))
        XCTAssertEqual(hero, "Canberra")
        XCTAssertEqual(lines, [])
    }

    func testFirstClauseHeroThenLines() throws {
        let (hero, lines) = try XCTUnwrap(parts(QuietReply.content(for: "Rain from 3 pm · take a coat")))
        XCTAssertEqual(hero, "Rain from 3 pm")
        XCTAssertEqual(lines, ["take a coat"])
        let (h2, l2) = try XCTUnwrap(parts(QuietReply.content(for: "Not sure. Want me to look it up?")))
        XCTAssertEqual(h2, "Not sure")
        XCTAssertEqual(l2, ["Want me to look it up?"])
    }

    func testLongReplyFitsTheBudgets() throws {
        let text = "There are 1,440 minutes in a day, which is twenty-four hours of sixty minutes each, every single day of the year."
        let (hero, lines) = try XCTUnwrap(parts(QuietReply.content(for: text)))
        XCTAssertLessThanOrEqual(LensText.visibleLength(hero), LensBudget.title)
        XCTAssertLessThanOrEqual(lines.count, LensBudget.maxLines)
        for l in lines { XCTAssertLessThanOrEqual(LensText.visibleLength(l), LensBudget.line, l) }
        XCTAssertTrue(lines.last?.hasSuffix("…") ?? false, "cut text says so")
        XCTAssertTrue((hero + " " + lines.joined(separator: " ")).contains("1,440"), "the number survives")
    }

    func testQuestionMarkKept() throws {
        let (hero, _) = try XCTUnwrap(parts(QuietReply.content(for: "Which station? The one near you")))
        XCTAssertEqual(hero, "Which station?")
    }

    func testEmptyAndMarkdownOnly() {
        XCTAssertNil(QuietReply.content(for: "   "))
        XCTAssertNil(QuietReply.content(for: "**"))
    }

    func testSkipRules() {
        let ok = QuietReply.decide(text: "Canberra.", status: "completed", bargedIn: false, hadTool: false,
                                   cardSentAt: nil, turnStartedAt: 10)
        guard case .show = ok else { return XCTFail("a plain text answer goes on the lens") }
        XCTAssertEqual(QuietReply.decide(text: "Checking.", status: "completed", bargedIn: false, hadTool: true,
                                         cardSentAt: nil, turnStartedAt: 10), .skip("tool_response"))
        XCTAssertEqual(QuietReply.decide(text: "Rain later.", status: "completed", bargedIn: false, hadTool: false,
                                         cardSentAt: 12, turnStartedAt: 10), .skip("card_answers"),
                       "a card sent during this turn (quick result) already answers")
        guard case .show = QuietReply.decide(text: "Rain later.", status: "completed", bargedIn: false, hadTool: false,
                                             cardSentAt: 5, turnStartedAt: 10) else {
            return XCTFail("an older card does not answer this turn")
        }
        XCTAssertEqual(QuietReply.decide(text: "Canberra.", status: "cancelled", bargedIn: false, hadTool: false,
                                         cardSentAt: nil, turnStartedAt: 10), .skip("response_cancelled"))
        XCTAssertEqual(QuietReply.decide(text: "Canberra.", status: "completed", bargedIn: true, hadTool: false,
                                         cardSentAt: nil, turnStartedAt: 10), .skip("barged_in"))
        XCTAssertEqual(QuietReply.decide(text: " ", status: "completed", bargedIn: false, hadTool: false,
                                         cardSentAt: nil, turnStartedAt: 10), .skip("empty"))
    }

    /// Review fix (1 Oct): the hand-back card ("This'll take a minute") went up in this wearer turn;
    /// the search result arrives as a phone-created text response and must still be shown.
    func testPhoneCreatedResultIsShownWhileTheHandBackCardIsUp() {
        guard case .show = QuietReply.decide(text: "It's 4.50 at Pret.", status: "completed", bargedIn: false,
                                             hadTool: false, cardSentAt: 20, turnStartedAt: 10,
                                             wearerOrigin: false) else {
            return XCTFail("a search_result text response is new content, not this turn's answer again")
        }
        XCTAssertEqual(QuietReply.decide(text: "Rain later.", status: "completed", bargedIn: false, hadTool: false,
                                         cardSentAt: 20, turnStartedAt: 10, wearerOrigin: true), .skip("card_answers"))
    }

    func testWrap() {
        XCTAssertEqual(QuietReply.wrap("one two three", width: 26, maxLines: 2), ["one two three"])
        let w = QuietReply.wrap("aaaa bbbb cccc dddd eeee ffff gggg hhhh iiii jjjj kkkk", width: 10, maxLines: 2)
        XCTAssertEqual(w.count, 2)
        XCTAssertTrue(w[1].hasSuffix("…"))
        for l in w { XCTAssertLessThanOrEqual(LensText.visibleLength(l), 10) }
        XCTAssertEqual(QuietReply.wrap("", width: 10, maxLines: 2), [])
    }
}

final class QuietCommandTests: XCTestCase {
    func testGoQuietAndSpeakAgainPhrases() {
        for p in ["go quiet", "Aster, go quiet", "quiet mode", "lens only please", "be discreet", "stay quiet"] {
            XCTAssertEqual(VoiceCommandParser.parse(p), .goQuiet, p)
        }
        for p in ["speak again", "Aster, talk again", "voice on", "you can talk again", "quiet mode off"] {
            XCTAssertEqual(VoiceCommandParser.parse(p), .speakAgain, p)
        }
        // "quiet" / "be quiet" stay Stop (§6.3): they stop speech, they do not change where answers go.
        XCTAssertEqual(VoiceCommandParser.parse("quiet"), .stop)
        XCTAssertEqual(VoiceCommandParser.parse("be quiet"), .stop)
        XCTAssertNil(VoiceCommandParser.parse("let's go somewhere quiet for lunch"))
    }

    func testGoQuietAlwaysHonouredSpeakAgainNeedsAddressing() {
        let strict = AddressingPolicy(strict: true)
        XCTAssertTrue(strict.commandAllowed(.goQuiet, addressed: false, text: "go quiet"), "it only makes Aster quieter")
        XCTAssertFalse(strict.commandAllowed(.speakAgain, addressed: false, text: "speak again"))
        XCTAssertTrue(strict.commandAllowed(.speakAgain, addressed: false, text: "Aster, speak again"))
        let standard = AddressingPolicy(strict: false)
        XCTAssertFalse(standard.commandAllowed(.speakAgain, addressed: false, text: "speak again"))
        XCTAssertTrue(standard.commandAllowed(.speakAgain, addressed: true, text: "speak again"))
    }

    /// Review fix (1 Oct): an unaddressed "stay quiet" is session-only (no saved setting, no un-hide).
    func testUnaddressedGoQuietIsSessionOnly() {
        XCTAssertEqual(DiscretionPolicy.goQuietScope(addressed: false, text: "stay quiet"), .sessionOnly)
        XCTAssertEqual(DiscretionPolicy.goQuietScope(addressed: true, text: "stay quiet"), .saved)
        XCTAssertEqual(DiscretionPolicy.goQuietScope(addressed: false, text: "Aster, go quiet"), .saved)
        XCTAssertEqual(DiscretionPolicy.goQuietScope(addressed: false, text: "what a disaster, go quiet"), .sessionOnly)
    }
}

final class QuietLensTests: XCTestCase {
    private func listening(quiet: Bool, toggle: Bool, card: LensCardSlot? = nil) -> LensFrame? {
        var s = LensStateSnapshot()
        s.availability = .available
        s.voice.voice = .listening
        s.voice.quiet = quiet
        s.voice.quietToggle = toggle
        s.card = card
        return LensFrameDeriver.frame(for: s)
    }

    func testRailLabelCarriesQuietAndKeepsTheStateWord() {
        XCTAssertEqual(LensRail(.listening, primary: .pause).label, "Listening")
        XCTAssertEqual(LensRail(.micOff, primary: .talk, quiet: true).label, "Mic off · Quiet")
        let f = listening(quiet: true, toggle: true)
        XCTAssertEqual(f?.rail?.word, .listening, "T2: the mic word is never replaced")
        XCTAssertEqual(f?.rail?.label, "Listening · Quiet")
        XCTAssertEqual(f?.rail?.primary, .pause, "focus stays on Pause")
        XCTAssertEqual(f?.rail?.secondary, .speak)
        XCTAssertEqual(listening(quiet: false, toggle: true)?.rail?.secondary, .goQuiet)
        XCTAssertNil(listening(quiet: false, toggle: false)?.rail?.secondary, "no toggle outside a live session")
    }

    func testQuietTagOnEveryRailIncludingCardsAndFaults() {
        var s = LensStateSnapshot()
        s.availability = .available
        s.voice.quiet = true
        for v: VoiceState in [.paused(.userPinch), .standby, .thinking, .reconnecting(attempt: 1, of: 3), .offline] {
            s.voice.voice = v
            s.voice.addressedTurn = true
            if let rail = LensFrameDeriver.frame(for: s)?.rail { XCTAssertTrue(rail.quiet, "\(v)") }
        }
        s.voice.voice = .listening
        let card = LensFrames.answer(id: "a_1", hero: "Canberra")
        s.card = LensCardSlot(card: card, sentAt: 0, pinned: false)
        XCTAssertEqual(LensFrameDeriver.frame(for: s)?.rail?.label, "Listening · Quiet")
    }

    func testRailsFitWithoutStacking() {
        // Build A (STABILITY_SPEC §4.2, §4.4, §9 "Update DiscretionTests"): quiet is an icon after the
        // word, and the quiet rails stack under the conservative table; each button row alone fits.
        let table = RailWidthTable.conservative
        var cache = RailWidthCache(widths: .conservative)
        for quiet in [false, true] {
            let rail = LensFrames.listeningRail(quietToggle: true, quiet: quiet)
            XCTAssertTrue(cache.needsStacking(rail), "two-button rails stack")
            XCTAssertLessThanOrEqual(table.buttonsRowWidth(rail), LensMetrics.railMaxWidth, rail.label)
        }
        XCTAssertFalse(cache.needsStacking(LensRail(.listening, primary: .pause)))
        // The widest state word with Cancel still fits one row.
        XCTAssertLessThanOrEqual(table.width(LensFrames.reconnectingRail), LensMetrics.railMaxWidth)
        // The width cache keys quiet separately, so a quiet rail never reuses the plain decision.
        XCTAssertNotEqual(RailWidthCache.key(LensRail(.listening, primary: .pause)),
                          RailWidthCache.key(LensRail(.listening, primary: .pause, quiet: true)))
    }

    func testToggleButtonsHaveNoIconAndShortLabels() {
        for a in [LensAction.goQuiet, .speak] {
            XCTAssertNil(a.glyph)
            XCTAssertLessThanOrEqual(a.label.count, LensBudget.button)
        }
    }

    func testSoftSpeechCardFits() {
        guard case .answer(let hero, let lines, _) = SoftSpeechMonitor.card else { return XCTFail() }
        XCTAssertLessThanOrEqual(LensText.visibleLength(hero), LensBudget.title)
        for l in lines { XCTAssertLessThanOrEqual(LensText.visibleLength(l), LensBudget.line) }
    }
}

final class SoftSpeechMonitorTests: XCTestCase {
    private func turn(_ m: inout SoftSpeechMonitor, peak: Float?, enabled: Bool = true, quiet: Bool = false) -> Bool {
        m.beginTurn()
        if let peak { m.noteLevel(peak / 2); m.noteLevel(peak) }
        return m.endAddressedTurn(enabled: enabled, quietRequested: quiet)
    }

    func testOffersOnceAfterTwoSoftTurns() {
        var m = SoftSpeechMonitor()
        XCTAssertFalse(turn(&m, peak: 0.02))
        XCTAssertTrue(turn(&m, peak: 0.03))
        XCTAssertFalse(turn(&m, peak: 0.02), "once per wear")
        m.resetWear()
        XCTAssertFalse(turn(&m, peak: 0.02))
        XCTAssertTrue(turn(&m, peak: 0.02))
    }

    func testLoudTurnResetsAndNoEvidenceClaimsNothing() {
        var m = SoftSpeechMonitor()
        XCTAssertFalse(turn(&m, peak: 0.02))
        XCTAssertFalse(turn(&m, peak: 0.4))
        XCTAssertFalse(turn(&m, peak: 0.02))
        XCTAssertFalse(turn(&m, peak: nil), "no level reading: no claim, streak unchanged")
        XCTAssertTrue(turn(&m, peak: 0.02))
    }

    func testDisabledOrAlreadyQuiet() {
        var m = SoftSpeechMonitor()
        _ = turn(&m, peak: 0.02, enabled: false)
        XCTAssertFalse(turn(&m, peak: 0.02, enabled: false))
        XCTAssertFalse(turn(&m, peak: 0.02, quiet: true))
        XCTAssertTrue(turn(&m, peak: 0.02), "the streak counted while it could not offer")
        m.noteLevel(.nan)
        XCTAssertNil(m.turnPeak)
    }
}

final class PrivateDeliveryTests: XCTestCase {
    func testRecallHint() {
        XCTAssertEqual(PrivateDelivery.recallHint(privateToLens: true, lensAvailable: true, wearerAskedAloud: false)["delivery"],
                       "lens_first")
        XCTAssertEqual(PrivateDelivery.recallHint(privateToLens: true, lensAvailable: false, wearerAskedAloud: false)["delivery"],
                       "ask_first")
        XCTAssertEqual(PrivateDelivery.recallHint(privateToLens: true, lensAvailable: true, wearerAskedAloud: true)["delivery"],
                       "aloud_ok")
        XCTAssertEqual(PrivateDelivery.recallHint(privateToLens: false, lensAvailable: true, wearerAskedAloud: false)["delivery"],
                       "aloud_ok")
        let note = PrivateDelivery.recallHint(privateToLens: true, lensAvailable: true, wearerAskedAloud: false)["note"]?.stringValue
        XCTAssertTrue(note?.contains("show_card kind memory") ?? false)
    }

    func testAsksAloud() {
        XCTAssertTrue(PrivateDelivery.asksAloud("Read it out loud, please."))
        XCTAssertTrue(PrivateDelivery.asksAloud("What's my locker code? Say it."))
        XCTAssertTrue(PrivateDelivery.asksAloud("say it again"))
        XCTAssertTrue(PrivateDelivery.asksAloud("Tell me my PIN out loud"))
        XCTAssertTrue(PrivateDelivery.asksAloud("No one's around, say it out loud"), "a negation in another clause")
        XCTAssertTrue(PrivateDelivery.asksAloud("No, read it to me"))
        XCTAssertFalse(PrivateDelivery.asksAloud("What's my locker code?"))
        XCTAssertFalse(PrivateDelivery.asksAloud(nil))
    }

    /// Review fix (1 Oct): a request for discretion must never read as a request to speak.
    func testAsksAloudRejectsNegationsAndPartialWords() {
        XCTAssertFalse(PrivateDelivery.asksAloud("what's my PIN, don't say it out loud"))
        XCTAssertFalse(PrivateDelivery.asksAloud("Don’t read it out"))
        XCTAssertFalse(PrivateDelivery.asksAloud("do not say it"))
        XCTAssertFalse(PrivateDelivery.asksAloud("not aloud"))
        XCTAssertFalse(PrivateDelivery.asksAloud("show me my door code without saying it"))
        XCTAssertFalse(PrivateDelivery.asksAloud("no need to say it"))
        XCTAssertFalse(PrivateDelivery.asksAloud("never say that out loud"))
        XCTAssertFalse(PrivateDelivery.asksAloud("please don't you dare say it out loud"))
        XCTAssertFalse(PrivateDelivery.asksAloud("say items on my list"), "\"say items\" is not \"say it\"")
        XCTAssertFalse(PrivateDelivery.asksAloud("they say that it's closed on Sundays"))
        XCTAssertFalse(PrivateDelivery.asksAloud("what's the saying about it"))
    }

    /// Review fix (1 Oct): only the current turn's own transcript counts for "asked aloud".
    func testCurrentTurnTextIgnoresStaleLateAndSideTalkLines() {
        let side: [String] = ["item_side"]
        // The previous turn's "read it out" (before this turn started) does not count.
        XCTAssertNil(PrivateDelivery.currentTurnText(utterance: ("read it out", 5, "item_1"), turnStartedAt: 10,
                                                     currentItemId: "item_2", sideTalkItemIds: side))
        // A transcript of another item (late, from an earlier turn) does not count.
        XCTAssertNil(PrivateDelivery.currentTurnText(utterance: ("read it out", 12, "item_1"), turnStartedAt: 10,
                                                     currentItemId: "item_2", sideTalkItemIds: side))
        // Side talk does not count, even as the current item.
        XCTAssertNil(PrivateDelivery.currentTurnText(utterance: ("say it", 12, "item_side"), turnStartedAt: 10,
                                                     currentItemId: "item_side", sideTalkItemIds: side))
        XCTAssertNil(PrivateDelivery.currentTurnText(utterance: nil, turnStartedAt: 10, currentItemId: "item_2",
                                                     sideTalkItemIds: side))
        XCTAssertEqual(PrivateDelivery.currentTurnText(utterance: ("say it", 12, "item_2"), turnStartedAt: 10,
                                                       currentItemId: "item_2", sideTalkItemIds: side), "say it")
        // Typed / C2 lines carry no item id: current when not older than the turn.
        XCTAssertEqual(PrivateDelivery.currentTurnText(utterance: ("say it", 3, nil), turnStartedAt: nil,
                                                       currentItemId: nil, sideTalkItemIds: []), "say it")
        // Stale + asked aloud => the private hint stays lens-first.
        let stale = PrivateDelivery.currentTurnText(utterance: ("read it out loud", 5, "item_1"), turnStartedAt: 10,
                                                    currentItemId: "item_2", sideTalkItemIds: [])
        XCTAssertEqual(PrivateDelivery.recallHint(privateToLens: true, lensAvailable: true,
                                                  wearerAskedAloud: PrivateDelivery.asksAloud(stale))["delivery"], "lens_first")
    }

    func testFallbackAskLineNeverCarriesTheDetail() {
        XCTAssertTrue(PrivateDelivery.fallbackAskLine.hasSuffix("Say it out loud?"))
        XCTAssertFalse(PrivateDelivery.fallbackAskLine.contains(where: \.isNumber))
    }
}

final class SubtleEarconTests: XCTestCase {
    private func peak(_ e: Earcon, _ style: EarconStyle) throws -> (Float, Double) {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let buffer = try XCTUnwrap(renderEarcon(e, format: format, style: style))
        let ch = try XCTUnwrap(buffer.floatChannelData?[0])
        var p: Float = 0
        for i in 0..<Int(buffer.frameLength) { p = max(p, abs(ch[i])) }
        return (p, Double(buffer.frameLength) / 48_000)
    }

    func testSubtleIsSixDecibelsQuieterAndShorterWithTheSameContour() throws {
        for e in Earcon.allCases {
            let (ps, ds) = try peak(e, .subtle)
            let (pn, dn) = try peak(e, .standard)
            XCTAssertEqual(Double(ps / pn), 0.5, accuracy: 0.05, "\(e) −6 dB")
            XCTAssertLessThan(ds, dn, "\(e) shorter")
            XCTAssertEqual(e.duration(.subtle), e.duration * Earcon.subtleTimeScale, accuracy: 1e-9)
            XCTAssertEqual(e.tones(.subtle).map(\.hz), e.tones.map(\.hz), "same pitches: the contour is kept")
            XCTAssertGreaterThan(ps, e.peak(.subtle) * 0.5, "\(e) is not near-silent")
        }
        XCTAssertEqual(ExperienceSettings().cueStyle, .subtle, "subtle by default")
    }

    func testOffStillNeedsConfirmationForMicCues() {
        XCTAssertTrue(EarconPolicy.shouldPlay(.micOpen, sounds: .off, offConfirmed: false), "T3")
        XCTAssertFalse(EarconPolicy.shouldPlay(.micOpen, sounds: .off, offConfirmed: true))
        XCTAssertTrue(SettingsCopy.soundsOffMessage.contains("lens word"))
    }
}

final class LensPolishTests: XCTestCase {
    func testFactWayOutWording() {
        guard case .problem(_, let fact, let way)? = LensFrames.micLost().content else { return XCTFail() }
        XCTAssertEqual(fact, "Mic stopped")
        XCTAssertEqual(way, "Pinch to retry")
        XCTAssertEqual(LensFrames.micLost().rail?.word, .micOff, "T2 unchanged")
        guard case .problem(_, _, let timeoutWay)? = LensFrames.searchTimedOut().content,
              case .problem(_, _, let notSavedWay)? = LensFrames.notSaved().content else { return XCTFail() }
        XCTAssertEqual(timeoutWay, "The site was too slow")
        XCTAssertEqual(notSavedWay, "Nothing was stored")
        for w in [timeoutWay, notSavedWay] { XCTAssertFalse(w.lowercased().contains("try again"), "not the button again") }
    }

    func testIcons() {
        XCTAssertNil(LensAction.talk.glyph, "the Listening bubble no longer sits on Talk")
        XCTAssertNil(LensAction.stop.glyph, "✕ read as close card")
        XCTAssertEqual(LensAction.save.glyph, .pencil)
        XCTAssertNil(LensAction.confirmSeen.glyph)
        let checks = LensAction.allCases.filter { $0.glyph == .checkmark }
        XCTAssertEqual(Set(checks), [.done, .gotIt])
    }

    func testProvenanceWording() {
        XCTAssertEqual(LensProvenance.sources("metoffice.gov.uk", more: 2).text, "metoffice.gov.uk")
        XCTAssertEqual(LensProvenance.checked.text, "Checked on phone")
    }

    func testOldStoredSettingsKeepDiscretionDefaults() throws {
        let old = #"{"micWindow":"untilPause","sounds":"all"}"#
        let e = try JSONDecoder().decode(ExperienceSettings.self, from: Data(old.utf8))
        XCTAssertFalse(e.quietMode)
        XCTAssertTrue(e.privateToLens)
        XCTAssertTrue(e.suggestQuiet)
        XCTAssertTrue(e.whisperListening)
        XCTAssertEqual(e.cueStyle, .subtle)
        var q = ExperienceSettings()
        q.quietMode = true
        q.cueStyle = .standard
        let round = try JSONDecoder().decode(ExperienceSettings.self, from: JSONEncoder().encode(q))
        XCTAssertEqual(round, q)
    }
}

final class NowQuietTests: XCTestCase {
    func testQuietNote() {
        var i = NowInput()
        i.voice = .listening
        XCTAssertNil(NowPresentation.make(i).quietNote)
        i.quietRequested = true
        i.quietInEffect = true
        XCTAssertEqual(NowPresentation.make(i).quietNote, "Quiet: answers on the lens")
        XCTAssertTrue(NowPresentation.make(i).quietOn)
        i.quietInEffect = false
        XCTAssertEqual(NowPresentation.make(i).quietNote, "Quiet paused: the lens is off, so Aster speaks")
        i.voice = .off
        XCTAssertEqual(NowPresentation.make(i).quietNote, "Quiet: answers on the lens", "the choice, before a session")
    }

    func testSettingsSectionOrder() {
        let s = SettingsCopy.sections(developerMode: false)
        XCTAssertEqual(Array(s.prefix(3)), [.pairing, .listening, .discretion])
    }
}
