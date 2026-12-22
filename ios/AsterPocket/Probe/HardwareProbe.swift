// Lens-experience hardware probe: the H0-H15 tests and the G1-G10 release gates of
// LENS_EXPERIENCE.md §13, as operator steps plus the phone-side tools each step needs.
// Owner: P6.
//
// NOTHING HERE PROVES HARDWARE BEHAVIOUR. Each tool only sends, plays or logs; the
// answer to every test comes from the operator's verdicts together with the matching
// software events, read later by tools/analyze_probe.py. "Sent" never means "seen":
// a lens frame counts as seen only when its own button click comes back (PM 2, PM 28).
//
// Log contract (tools/analyze_probe.py reads these; keep in sync with INTERFACES.md):
//   probe_script        {script, steps}
//   probe_frame         {set, name, index, ok, unsupported?, error?, nonce?, frame_id, send_ms?, kind}
//   probe_dim           {phase: begin|resend|end, keep_alive}
//   probe_earcon        {name, ok}
//   probe_display_idle  {phase: begin|end, ok}
//   probe_mark          {label}
//   probe_selftest_card {index, code, frame_id, nonce?, ok, unsupported?}
//   probe_selftest_end  {sent, ok, codes[]}
//   probe_glance_shown  {kind, ok, cleared}
//   probe_glance        {kind, correct}
//   probe_glasses_battery {percent?}
// Step ids are "H<n>[suffix]" for tests (ProbeLog item 100 + n) and "G<n>[suffix]"
// for gates (item 200 + n), so they never collide with the PLAN items 1-8.

import Combine
import Foundation

// MARK: - Tools

/// A named frame the probe sends (calibration ruler, tall card, glance kind, ...).
struct ProbeNamedFrame: Sendable, Equatable {
    let name: String
    /// Glance-test kind label (G8), or the content kind for logs.
    let kind: String
    let frame: LensFrame
}

/// Frame sets used by the H/G steps. Built only from the frozen shared frame model
/// (Shared/LensFrameModel.swift), so the probe does not depend on unfinished builders.
enum HardwareFrameSet: String, CaseIterable, Sendable {
    case h1Calibration, h2Tall, h3Focus, h4Dim, h5Latency, g8Glance

    var title: String {
        switch self {
        case .h1Calibration: return "Calibration frames"
        case .h2Tall: return "Tallest cards"
        case .h3Focus: return "Two-button cards"
        case .h4Dim: return "Listening rail"
        case .h5Latency: return "Latency cards"
        case .g8Glance: return "Glance kinds"
        }
    }

    var frames: [ProbeNamedFrame] {
        switch self {
        case .h1Calibration: return ProbeFrames.h1
        case .h2Tall: return ProbeFrames.h2
        case .h3Focus: return ProbeFrames.h3
        case .h4Dim: return [ProbeFrames.listeningRail]
        case .h5Latency: return ProbeFrames.h5
        case .g8Glance: return ProbeFrames.g8
        }
    }
}

/// The phone-side tool a step offers.
enum HardwareProbeTool: Sendable, Equatable {
    /// The existing card burst (ProbeRunner.runCardBurst): a card every `interval` s for `duration` s.
    case cardBurst(interval: Double, duration: Double)
    /// Step through a frame set by hand (Send next / Resend).
    case frames(HardwareFrameSet)
    /// Send every frame of a set, `interval` s apart.
    case frameSequence(HardwareFrameSet, interval: Double)
    /// H4: send once and time the dim; or resend every 15 s for 2 min.
    case dimTimer
    /// H6/H7: play earcons through the app's cue player.
    case earcons
    /// H12: start the display and send nothing.
    case idleDisplay
    /// Operator time marks ("temple tap now").
    case marks([String])
    /// H13: record the glasses battery now.
    case battery
    /// G5: 8 nonce frames; each passes only when its "I see it" click arrives.
    case selfTest
    /// G8: show one kind for 1 s, then record the answer.
    case glance
}

// MARK: - Frames

enum ProbeFrames {
    private static func card(_ name: String, _ kind: String, _ content: LensContent, rail: LensRail,
                             note: LensNote? = nil, lift: Double = 0) -> ProbeNamedFrame {
        ProbeNamedFrame(name: name, kind: kind,
                        frame: LensFrame(id: "probe:\(name)", cls: .content, content: content, note: note, rail: rail,
                                         lift: lift))
    }

    private static func rail(_ name: String, _ rail: LensRail, note: LensNote? = nil, stacked: Bool = false) -> ProbeNamedFrame {
        ProbeNamedFrame(name: name, kind: "state",
                        frame: LensFrame(id: "probe:\(name)", cls: .micTruth, content: nil, note: note, rail: rail,
                                         stackedRail: stacked))
    }

    static let done = LensRail(.listening, primary: .done)
    static let listeningRail = rail("h4_listening", LensRail(.listening, primary: .pause))

    /// H1: characters-per-line rulers at the v0 budgets (hero 20, body 26, meta 34), with
    /// narrow, wide and CJK glyphs; bottom anchoring; the widest two-button rail; the
    /// stacked-rail fallback; a note row. Photograph each one through the lens [HW H1].
    static let h1: [ProbeNamedFrame] = [
        rail("h1_anchor_rail", LensRail(.listening, primary: .pause)),
        card("h1_ruler_latin", "answer",
             .answer(hero: "ABCDEFGHIJKLMNOPQRST", lines: ["abcdefghijklmnopqrstuvwxyz", "Twenty six characters line"],
                     provenance: LensProvenance(glyph: .iCircle, text: "Meta ruler thirty four characters.",
                                                isMemoryDisclosure: false)),
             rail: done),
        card("h1_ruler_wide", "answer",
             .answer(hero: String(repeating: "W", count: 20), lines: [String(repeating: "M", count: 26)],
                     provenance: LensProvenance(glyph: .iCircle, text: String(repeating: "W", count: 34),
                                                isMemoryDisclosure: false)),
             rail: done),
        card("h1_ruler_narrow", "answer",
             .answer(hero: String(repeating: "i", count: 20), lines: [String(repeating: "l", count: 26)],
                     provenance: LensProvenance(glyph: .iCircle, text: String(repeating: "i", count: 34),
                                                isMemoryDisclosure: false)),
             rail: done),
        card("h1_ruler_cjk", "answer",
             .answer(hero: "東京駅から大阪駅まで", lines: ["のぞみは九時十分に東京を出"], provenance: nil),
             rail: done),
        rail("h1_rail_widest", LensRail(.reconnecting, primary: .tryAgain, secondary: .lastCard)),
        rail("h1_rail_stacked", LensRail(.reconnecting, primary: .tryAgain, secondary: .lastCard), stacked: true),
        rail("h1_note_row", LensRail(.listening, primary: .pause), note: LensNote(.iCircle, "Phone mic", channel: .status)),
    ]

    private static let maxCompare = LensContent.compare(
        topic: "Trains to Leeds · Tue 1 Oct · LNER",
        rows: [CompareRow(label: "07:40 LNER", value: "£132 · 12h05"),
               CompareRow(label: "09:10 LNER", value: "£124 · 12h10"),
               CompareRow(label: "11:00 XC 1", value: "£129 · 12h40")],
        pick: 1, provenance: .sources("nationalrail.co.uk", more: 2))
    private static let maxFact = "Sam's flat is 4B on the second floor; the buzzer is broken so call ahead"

    /// H2: the tallest cards at max content, Low and Middle, with a route note row [HW H1, H2].
    static let h2: [ProbeNamedFrame] = [
        card("h2_compare_max", "compare", maxCompare, rail: done, note: LensNote(.iCircle, "Phone mic", channel: .status)),
        card("h2_compare_max_middle", "compare", maxCompare, rail: done,
             note: LensNote(.iCircle, "Phone mic", channel: .status), lift: LensPosition.middle.lift),
        card("h2_memory_3line", "memory", .memory(header: .recalled, fact: maxFact, meta: "Saved 24 Sep"),
             rail: LensRail(.listening, primary: .done, secondary: .forget)),
        card("h2_memory_3line_middle", "memory", .memory(header: .recalled, fact: maxFact, meta: "Saved 24 Sep"),
             rail: LensRail(.listening, primary: .done, secondary: .forget), lift: LensPosition.middle.lift),
        card("h2_list_page", "list",
             .list(topic: "Packing for Leeds trip", page: "1 / 3",
                   items: ["Rail card and both tickets", "Umbrella and a warm jumper", "Phone charger and adapter"]),
             rail: LensRail(.listening, primary: .more)),
    ]

    /// H3: two-button cards. Focus must land on the first (primary) button [HW H3].
    static let h3: [ProbeNamedFrame] = [
        card("h3_saved_done_undo", "memory", .memory(header: .saved, fact: "Locker 214, 2nd floor", meta: "Undo for 8 s"),
             rail: LensRail(.listening, primary: .done, secondary: .undo)),
        card("h3_offer_notnow_save", "memory", .memory(header: .offer, fact: "Sam's flat is 4B", meta: nil),
             rail: LensRail(.listening, primary: .notNow, secondary: .save)),
    ]

    /// H5: ten distinct answer cards, so none is a duplicate of the last.
    static let h5: [ProbeNamedFrame] = (1...10).map { n in
        card("h5_card_\(n)", "answer", .answer(hero: "Latency card \(n)", lines: ["Note when it appears"], provenance: nil),
             rail: done)
    }

    /// G8: one frame per card kind, plus the bare rail in both mic states (§13.2 G8).
    static let g8: [ProbeNamedFrame] = [
        card("g8_answer", "answer", .answer(hero: "Rain from 3 pm", lines: ["Dry until then · 14°"],
                                            provenance: .sources("metoffice.gov.uk", more: 2)), rail: done),
        card("g8_figure", "figure", .figure(value: "£32.40 each", caption: "£86.40 + 12.5% ÷ 3", provenance: .checked),
             rail: done),
        card("g8_compare", "compare",
             .compare(topic: "Trains to Leeds · Tue",
                      rows: [CompareRow(label: "07:40", value: "£32 · 2h05"), CompareRow(label: "09:10", value: "£24 · 2h10"),
                             CompareRow(label: "11:00", value: "£29 · 2h40")], pick: 1, provenance: nil), rail: done),
        card("g8_list", "list", .list(topic: "Shopping", page: "1 / 2", items: ["Milk", "Eggs", "Basil"]),
             rail: LensRail(.listening, primary: .more)),
        card("g8_checklist", "checklist", .checklist(current: "Rail card", next: "Umbrella", done: 2, total: 5),
             rail: LensRail(.listening, primary: .gotIt, secondary: .endList)),
        card("g8_steps", "steps", .step(n: 2, of: 5, item: StepItem(doText: "Hold reset 10 s", expect: "Light blinks blue")),
             rail: LensRail(.listening, primary: .next, secondary: .done)),
        card("g8_sources", "sources", .sources(domains: ["nationalrail.co.uk", "lner.co.uk", "bbc.co.uk"], checkedAt: "14:02"),
             rail: done),
        card("g8_memory", "memory", .memory(header: .recalled, fact: "Sam's flat is 4B", meta: "Saved 24 Sep"),
             rail: LensRail(.listening, primary: .done, secondary: .forget)),
        rail("g8_rail_listening", LensRail(.listening, primary: .pause)),
        rail("g8_rail_mic_off", LensRail(.micOff, primary: .talk)),
    ]

    /// G5 / setup: a nonce frame. It passes only when its "I see it" click arrives.
    static func nonce(code: String) -> LensFrame {
        LensFrame(id: "nonce:\(code)", cls: .content, content: .nonceTest(code: code), note: nil, rail: nil)
    }

    /// Short readable nonce code ("K7"): no 0/O, 1/I.
    static func makeCode() -> String {
        let letters = Array("ABCDEFGHJKLMNPQRSTUVWXYZ"), digits = Array("23456789")
        return String(letters.randomElement()!) + String(digits.randomElement()!)
    }
}

// MARK: - Script

/// LENS_EXPERIENCE.md §13.1 tests in order (H0 first, before any lens result is trusted),
/// then the §13.2 gates that need their own run. G1 reads the H0 steps, G4 reads H10 and
/// G6 reads H6, so they have no separate step.
enum HardwareProbeScript {
    static func item(forTest test: String) -> Int {
        let n = Int(test.dropFirst()) ?? 0
        return test.hasPrefix("G") ? 200 + n : 100 + n
    }

    private static func step(_ id: String, _ test: String, _ title: String, _ instructions: String,
                             _ verdicts: [ProbeVerdict] = [], tool: HardwareProbeTool? = nil,
                             usesCardBurst: Bool = false) -> ProbeStep {
        ProbeStep(id: id, item: item(forTest: test), title: title, instructions: instructions, verdicts: verdicts,
                  usesCardBurst: usesCardBurst, atMinute: nil, test: test, tool: tool)
    }

    private static let h0Burst = HardwareProbeTool.cardBurst(interval: 3, duration: 600)

    static let steps: [ProbeStep] = [
        step("H0r1", "H0", "Glasses mic + lens, session 1 of 3",
             "Config C1 (glasses mic). Start voice and ask for a long answer, then tap Start card burst: a card every 3 s for 10 min. Talk to Aster now and then. Pinch Seen on every card you can see. Note any call screen at once.",
             [.callScreenVisible, .cardVisible, .heardInGlasses], tool: h0Burst, usesCardBurst: true),
        step("H0r2", "H0", "Glasses mic + lens, session 2 of 3",
             "End voice. Fold the glasses for 10 s, unfold, reconnect, start voice again. Then run the 10-min burst again.",
             [.callScreenVisible, .cardVisible, .heardInGlasses], tool: h0Burst, usesCardBurst: true),
        step("H0r3", "H0", "Glasses mic + lens, session 3 of 3",
             "Restart once more the same way and run the last 10-min burst.",
             [.callScreenVisible, .cardVisible, .heardInGlasses], tool: h0Burst, usesCardBurst: true),
        step("H1", "H1", "Type, anchoring and rail width",
             "First compare these frames in MockDisplayKit if available. Then send each frame to the lens and photograph it through the lens. Each ruler line should fit exactly one line. Content must sit at the bottom; the upper 40% must stay black.",
             [.rootBottomAnchored, .rulerFitsOneLine, .plateVisible, .railFitsOneRow, .nothingInUpperZone],
             tool: .frames(.h1Calibration)),
        step("H2", "H2", "Tallest cards",
             "Send each tall card (Low and Middle). Photograph. Check that every row shows and nothing reaches the upper 40%.",
             [.allRowsVisible, .nothingInUpperZone], tool: .frames(.h2Tall)),
        step("H3", "H3", "Focus and swipe",
             "Send a two-button card. Before touching anything: is the first button focused? Swipe once: does focus move? Is the ring visible outdoors? Tap Resend while focus is on the second button: does it jump back? Try a touchpad double tap.",
             [.focusOnPrimaryAtRender, .swipeMovesFocus, .focusRingVisible, .focusResetAfterSend, .doubleTapSelects],
             tool: .frames(.h3Focus)),
        step("H4", "H4", "Dim, sleep and wake",
             "Tap Send once and watch the lens without touching it: note when it dims and sleeps. Then tap Keep-alive (resend every 15 s for 2 min): does it stay lit? Finally let it sleep and pinch: does it wake and hit the button?",
             [.dimmedBy25s, .resendKeptLit, .pinchWokeAndHit], tool: .dimTimer),
        step("H5", "H5", "Send-to-visible latency",
             "Film the lens and the phone screen together. Tap Send all (one card every 4 s). Then ask Aster 10 questions that get a card (\"compare three trains to Leeds\") so card arrival can be compared with first audio.",
             [.cardVisible], tool: .frameSequence(.h5Latency, interval: 4)),
        step("H6", "H6", "Echo on this route",
             "Volume at maximum. Ask for 20 long replies in a row and stay silent while Aster talks. During replies tap Play all sounds. Note every time Aster cuts itself off. Repeat per route (C1, C4).",
             [.wearerSilent, .asterSelfInterrupted, .halfDuplexLabelled], tool: .earcons),
        step("H7", "H7", "Sounds audible, onsets intact",
             "Play each sound on its own, on HFP (C1) and on A2DP (C4). Is each one clearly audible? Is the start of any sound cut off?",
             [.earconsAudible, .earconOnsetClipped], tool: .earcons),
        step("H8", "H8", "Temple tap and system pauses",
             "With a rail frame on the lens, single-tap the temple and tap Mark. Repeat with a cleared lens. Then have someone message you and tap Mark; then say \"Hey Meta, what time is it?\" and tap Mark. Note how long each pause lasts.",
             [.tapPausedSession, .notificationPausedSession, .heyMetaPausedSession],
             tool: .marks(["temple_tap", "notification", "hey_meta"])),
        step("H9", "H9", "Bitmap colour",
             "Needs the bitmap path (flag asterBitmapHero), which this build does not send. Leave as not run unless a bitmap build is installed.",
             [.starColourVisible]),
        step("H10", "H10", "Locked walk and cold start",
             "30-min walk with the phone locked in a pocket, on Wi-Fi then cellular; talk to Aster every few minutes. Then, with the app suspended and the phone locked, start Aster with the Action Button or Siri (iOS 17 and 18 if possible). Mark each.",
             [.intentStartedLocked, .heardInGlasses, .cardVisible], tool: .marks(["locked", "cold_intent"])),
        step("H11", "H11", "Back gesture",
             "With a card on the lens, do a two-finger temple tap and tap Mark. Then ask for another card. Repeat with the band's back gesture if it has one. Did Back clear the lens? Did \"Experience started\" play again on restart?",
             [.backClearedLens, .startLineReplayed], tool: .marks(["back_two_finger", "band_back"])),
        step("H12", "H12", "Idle started display",
             "Tap Start idle display (nothing is sent). For 10 min: get a message, ask Meta AI something, open a glasses app. Do they still appear? Then tap Stop. Note the start line's wording.",
             [.systemUIReachedDisplay, .startLineReplayed], tool: .idleDisplay),
        step("H13", "H13", "Glasses battery over 1 h",
             "Record the battery, then 1 h of use: 10 conversations, about 4 cards each. Record again. Do one run with keep-alive on and one with it off (separate runs).",
             [], tool: .battery),
        step("H14", "H14", "Mic light",
             "With Aster's mic open (Listening), ask someone to look at the glasses from the front and side. Does any LED light?",
             [.ledOnDuringMic]),
        step("H15", "H15", "\"Hey Meta, start Aster\"",
             "Only after Meta approved Aster's Voice Invocation in the Developer Center (docs/GLASSES_START.md F-B1) and both switches in Settings › Start from the glasses are on. Say \"Hey Meta, start Aster\" and tap Mark as you finish the phrase. Note what Meta AI says or shows, and whether Aster's mic opens.",
             [.metaAIHandOffHeard, .micOpenedAfterLaunch], tool: .marks(["said_hey_meta"])),
        step("G2", "G2", "Gate: pause honesty",
             "Pause six ways: pinch, say \"pause\", phone, Live Activity, temple tap, a phone call. Tap the matching Mark first. After each pause, speak for 5 s: Aster must not answer. Then Talk.",
             [.repliedWhilePaused, .micCloseHeard, .resumedIntoPaused, .indicatorsAgree],
             tool: .marks(["pause_pinch", "pause_voice", "pause_phone", "pause_live_activity", "pause_temple_tap", "pause_call"])),
        step("G3v", "G3", "Gate: stop by voice (20×)",
             "20 times: ask for a long answer with a card, then interrupt by voice.",
             [.replyStopped, .cardSurvived]),
        step("G3p", "G3", "Gate: stop by pinch (20×)",
             "20 times: ask for a long answer with a card, then pinch Stop.",
             [.replyStopped, .cardSurvived]),
        step("G5", "G5", "Gate: lens self-test",
             "After a glasses update: tap Run self-test. Pinch \"I see it\" on each of the 8 cards.",
             [], tool: .selfTest),
        step("G7", "G7", "Gate: memory consent",
             "Ask Aster to remember something; accept an offer; tap Mark, then pinch the offer once without swiping; recall; forget; an ambiguous forget; Undo; then turn Memory off and try again.",
             [.storedTextMatchesLens, .strayPinchSavedNothing, .ambiguousForgetAsked, .memoryOffRemovedTools],
             tool: .marks(["stray_pinch_on_offer"])),
        step("G8", "G8", "Gate: 1-second glance",
             "10 people (3 or more with prescription lenses), walking outdoors. Show each kind for 1 s and ask \"what's the answer?\" (for the rails: \"is the mic on?\"). Record each answer.",
             [], tool: .glance),
        step("G9", "G9", "Gate: putting the glasses on",
             "App running, no conversation: put the glasses on 10 times (Mark each). Then in a conversation: 5 brief doffs under 10 s (Mark each).",
             [.lensStayedBlack, .doffPausedNotEnded], tool: .marks(["don", "doff"])),
        step("G10", "G10", "Gate: side talk",
             "Default mode, mic open: talk with another person for 10 min, not to Aster. Mark the start and end.",
             [.asterSpokeUnprompted, .lensChangedDuringSideTalk], tool: .marks(["side_talk_begin", "side_talk_end"])),
    ]
}

// MARK: - Runner tools

@MainActor
final class HardwareProbe: ObservableObject {
    /// Set by ProbeRunner (its weak host).
    var hostProvider: () -> ProbeHost? = { nil }
    @Published private(set) var frameIndex: [HardwareFrameSet: Int] = [:]
    @Published private(set) var isBusy = false
    @Published private(set) var status: String?
    @Published private(set) var dimStartedAt: Date?
    @Published private(set) var idleDisplayOn = false
    @Published private(set) var selfTestCodes: [String] = []
    /// G8 tallies per kind: (correct, asked).
    @Published private(set) var glance: [String: (correct: Int, asked: Int)] = [:]
    @Published private(set) var lastGlanceKind: String?
    @Published private(set) var marks: [String: Int] = [:]

    /// Keep-alive cadence and limit (§9.3) [HW H4].
    var keepAliveInterval: Double = LensTiming.keepAlive
    var keepAliveDuration: Double = LensTiming.keepAlivePinnedMax
    var selfTestInterval: Double = 6
    var glanceDwell: Double = 1

    private let log: ProbeLog
    private var task: Task<Void, Never>?

    init(log: ProbeLog) { self.log = log }

    private var host: ProbeHost? { hostProvider() }

    func stopAll() {
        task?.cancel()
        task = nil
        isBusy = false
        dimStartedAt = nil
        if idleDisplayOn { stopIdleDisplay() }
    }

    // MARK: Frames

    func currentFrame(_ set: HardwareFrameSet) -> ProbeNamedFrame? {
        let frames = set.frames
        guard !frames.isEmpty else { return nil }
        return frames[(frameIndex[set] ?? 0) % frames.count]
    }

    /// Sends the next frame of `set` (the first on first use).
    func sendNext(_ set: HardwareFrameSet) {
        let frames = set.frames
        guard !frames.isEmpty else { return }
        let index = frameIndex[set].map { ($0 + 1) % frames.count } ?? 0
        frameIndex[set] = index
        run { [weak self] in await self?.send(frames[index], set: set.rawValue, index: index) }
    }

    /// Sends the current frame of `set` again (H3: does focus reset to the primary?).
    func resend(_ set: HardwareFrameSet) {
        guard let named = currentFrame(set) else { return }
        let index = frameIndex[set] ?? 0
        run { [weak self] in await self?.send(named, set: set.rawValue, index: index, resend: true) }
    }

    /// Sends every frame of `set`, `interval` s apart.
    func sendAll(_ set: HardwareFrameSet, interval: Double) {
        let frames = set.frames
        run { [weak self] in
            for (index, named) in frames.enumerated() {
                guard let self, !Task.isCancelled else { return }
                await self.send(named, set: set.rawValue, index: index)
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
            }
        }
    }

    @discardableResult
    private func send(_ named: ProbeNamedFrame, set: String, index: Int, resend: Bool = false) async -> Bool {
        var data: [String: JSONValue] = ["set": .string(set), "name": .string(named.name), "index": .int(index),
                                         "frame_id": .string(named.frame.id), "kind": .string(named.kind)]
        if resend { data["resend"] = true }
        guard let host else { status = "No app host"; return false }
        guard let result = await host.probeSendFrame(named.frame) else {
            data["ok"] = false
            data["unsupported"] = true
            log.log("probe_frame", data: data)
            status = "This build cannot send frames from the probe yet."
            return false
        }
        data["ok"] = .bool(result.ok)
        data["nonce"] = .string(result.nonce)
        data["send_ms"] = .double(ProbeClock.ms(from: result.sentMonoNs, to: result.completedMonoNs))
        if let error = result.error { data["error"] = .string(error) }
        log.log("probe_frame", data: data)
        status = result.ok ? "Sent \(named.name) (sent is not seen)" : "Send failed: \(result.error ?? "unknown")"
        return result.ok
    }

    // MARK: H4 dim timer

    func startDim(keepAlive: Bool) {
        let named = ProbeFrames.listeningRail
        let interval = keepAliveInterval, duration = keepAliveDuration
        dimStartedAt = Date()
        log.log("probe_dim", data: ["phase": "begin", "keep_alive": .bool(keepAlive)])
        run { [weak self] in
            guard let self else { return }
            await self.send(named, set: HardwareFrameSet.h4Dim.rawValue, index: 0)
            if keepAlive {
                var elapsed = 0.0
                while elapsed + interval <= duration, !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                    if Task.isCancelled { break }
                    elapsed += interval
                    self.log.log("probe_dim", data: ["phase": "resend", "keep_alive": true, "elapsed_s": .double(elapsed)])
                    await self.send(named, set: HardwareFrameSet.h4Dim.rawValue, index: 0, resend: true)
                }
            }
            self.log.log("probe_dim", data: ["phase": "end", "keep_alive": .bool(keepAlive)])
        }
    }

    // MARK: H6 / H7 earcons

    func play(_ earcon: Earcon) {
        let ok = host?.probePlayEarcon(earcon) ?? false
        log.log("probe_earcon", data: ["name": .string(earcon.rawValue), "ok": .bool(ok)])
        status = ok ? "Played \(earcon.rawValue)" : "This build cannot play sounds from the probe yet."
    }

    func playAll() {
        run { [weak self] in
            for earcon in Earcon.allCases {
                guard let self, !Task.isCancelled else { return }
                self.play(earcon)
                try? await Task.sleep(nanoseconds: 700_000_000)
            }
        }
    }

    // MARK: H12 idle display

    func startIdleDisplay() {
        run { [weak self] in
            guard let self, let host = self.host else { return }
            let ok = await host.probeStartDisplayIdle()
            self.idleDisplayOn = ok
            self.log.log("probe_display_idle", data: ["phase": "begin", "ok": .bool(ok)])
            self.status = ok ? "Display started; nothing sent" : "This build cannot start an idle display from the probe yet."
        }
    }

    func stopIdleDisplay() {
        idleDisplayOn = false
        let host = self.host
        Task { [log] in
            await host?.probeStopDisplay()
            log.log("probe_display_idle", data: ["phase": "end", "ok": true])
        }
    }

    // MARK: Marks and battery

    func mark(_ label: String) {
        marks[label, default: 0] += 1
        log.log("probe_mark", data: ["label": .string(label), "n": .int(marks[label] ?? 1)])
        status = "Marked \(label)"
    }

    func recordBattery() {
        let percent = host?.probeGlassesBatteryPercent
        log.log("probe_glasses_battery", data: percent.map { ["percent": .int($0)] } ?? ["unknown": true])
        status = percent.map { "Glasses battery \($0)%" } ?? "Glasses battery unknown"
    }

    // MARK: G5 self-test

    func runSelfTest(count: Int = 8) {
        let interval = selfTestInterval
        run { [weak self] in
            guard let self else { return }
            var codes: [JSONValue] = [], ok = 0, sent = 0
            self.selfTestCodes = []
            for index in 1...count {
                guard !Task.isCancelled, let host = self.host else { break }
                let code = ProbeFrames.makeCode()
                let frame = ProbeFrames.nonce(code: code)
                var data: [String: JSONValue] = ["index": .int(index), "code": .string(code), "frame_id": .string(frame.id)]
                if let result = await host.probeSendFrame(frame) {
                    sent += 1
                    if result.ok { ok += 1 }
                    data["ok"] = .bool(result.ok)
                    data["nonce"] = .string(result.nonce)
                    if let error = result.error { data["error"] = .string(error) }
                } else {
                    data["ok"] = false
                    data["unsupported"] = true
                }
                codes.append(.string(code))
                self.selfTestCodes.append(code)
                self.log.log("probe_selftest_card", data: data)
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
            }
            self.log.log("probe_selftest_end", data: ["sent": .int(sent), "ok": .int(ok), "codes": .array(codes)])
            self.status = "Self-test sent \(ok) of \(count). Confirmed = \"I see it\" clicks (see analyzer)."
        }
    }

    // MARK: G8 glance

    func showGlance(_ named: ProbeNamedFrame) {
        let dwell = glanceDwell
        lastGlanceKind = named.name
        run { [weak self] in
            guard let self, let host = self.host else { return }
            let ok = await self.send(named, set: HardwareFrameSet.g8Glance.rawValue,
                                     index: HardwareFrameSet.g8Glance.frames.firstIndex(of: named) ?? 0)
            try? await Task.sleep(nanoseconds: UInt64(dwell * 1_000_000_000))
            let cleared = await host.probeClearLens()
            self.log.log("probe_glance_shown", data: ["kind": .string(named.name), "ok": .bool(ok), "cleared": .bool(cleared)])
        }
    }

    func recordGlance(kind: String, correct: Bool) {
        var tally = glance[kind] ?? (0, 0)
        tally.asked += 1
        if correct { tally.correct += 1 }
        glance[kind] = tally
        log.log("probe_glance", data: ["kind": .string(kind), "correct": .bool(correct)])
    }

    // MARK: Private

    private func run(_ body: @escaping @MainActor @Sendable () async -> Void) {
        task?.cancel()
        isBusy = true
        task = Task { [weak self] in
            await body()
            if !Task.isCancelled { self?.isBusy = false }
        }
    }
}
