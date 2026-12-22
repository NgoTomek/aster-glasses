// Lens send metrics for the hardware check (STABILITY_SPEC §6.2; Build A A16/A20). Owner: L.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). LensController feeds it every send,
// skip and on-screen time, and logs one `lens_metrics` line per 60 s window while a conversation is
// live, plus a `cumulative: true` line at the end. Counts, ids and milliseconds only: never text.
// tools/lens_log_metrics.py computes the same numbers from a probe log (also from old logs).

import Foundation

/// One frame as the metrics see it (no text).
struct LensMetricsFrame: Equatable, Sendable {
    var id: String
    /// Rail word (nil = no rail).
    var word: StateWord?
    var hasContent: Bool

    init(id: String, word: StateWord?, hasContent: Bool) {
        self.id = id
        self.word = word
        self.hasContent = hasContent
    }

    init(_ f: LensFrame) {
        self.init(id: f.id, word: f.rail?.word, hasContent: f.content != nil)
    }

    var isBanner: Bool { id == LensFrames.workingCardId }
    /// A card the app or the model installed (not a state frame, not the banner).
    var isCard: Bool { hasContent && !id.hasPrefix("state:") && !id.hasPrefix("problem:") }
}

/// The §6.2 counters for one window (or the whole conversation).
struct LensMetricsWindow: Equatable, Sendable {
    var windowS: Double = 0
    var sends = 0
    var contentSends = 0
    var micSends = 0
    var stopEntrySends = 0
    var railSends = 0
    var cosmeticSends = 0
    var resendSends = 0
    var skippedIdentical = 0
    var skippedCosmeticShort = 0
    var coalesced = 0
    /// On-screen times of frames replaced in the window, excluding replacements by mic / stop entry.
    var onScreenMs: [Double] = []
    var onScreenMsAll: [Double] = []
    var shortFrames = 0
    var speakingFlaps = 0
    var speakingBridges = 0
    var bannerGaps = 0
    var cardsShown = 0
    var cardFallbacks = 0
    var cardsMissing = 0
    var textCuts = 0

    var sendsPerMin: Double { windowS > 0 ? Double(sends) / windowS * 60 : 0 }
    var minOnScreenMs: Double? { onScreenMs.min() }
    var minOnScreenMsAll: Double? { onScreenMsAll.min() }
    var p10OnScreenMs: Double? {
        guard !onScreenMs.isEmpty else { return nil }
        let s = onScreenMs.sorted()
        return s[min(s.count - 1, Int((Double(s.count - 1) * 0.1).rounded(.down)))]
    }

    /// The `lens_metrics` fields (numbers only).
    func fields(cumulative: Bool) -> [(String, Double?)] {
        [("window_s", windowS), ("sends", Double(sends)), ("sends_per_min", (sendsPerMin * 10).rounded() / 10),
         ("content_sends", Double(contentSends)), ("mic_sends", Double(micSends)),
         ("stop_entry_sends", Double(stopEntrySends)), ("rail_sends", Double(railSends)),
         ("cosmetic_sends", Double(cosmeticSends)), ("resend_sends", Double(resendSends)),
         ("skipped_identical", Double(skippedIdentical)), ("skipped_cosmetic_short", Double(skippedCosmeticShort)),
         ("coalesced", Double(coalesced)), ("min_on_screen_ms", minOnScreenMs), ("p10_on_screen_ms", p10OnScreenMs),
         ("min_on_screen_ms_all", minOnScreenMsAll), ("short_frames", Double(shortFrames)),
         ("speaking_flaps", Double(speakingFlaps)), ("speaking_bridges", Double(speakingBridges)),
         ("banner_gaps", Double(bannerGaps)), ("cards_shown", Double(cardsShown)),
         ("card_fallbacks", Double(cardFallbacks)), ("cards_missing", Double(cardsMissing)),
         ("text_cuts", Double(textCuts)), ("cumulative", cumulative ? 1 : 0)]
    }
}

struct LensMetricsAccumulator: Equatable, Sendable {
    /// Frames shown less than this (and not replaced by mic / stop entry) count as short.
    static let shortFrameMs: Double = 700
    /// Speaking -> other -> Speaking within this is a flap; banner -> state -> card within it a gap.
    static let flapWindow: Double = 2

    private(set) var window = LensMetricsWindow()
    private(set) var total = LensMetricsWindow()
    private(set) var windowStart: Double?
    private(set) var conversationStart: Double?

    /// The last sent frames with their send times (newest last; at most 3 kept).
    private var recent: [(frame: LensMetricsFrame, at: Double)] = []

    init() {}

    static func == (a: LensMetricsAccumulator, b: LensMetricsAccumulator) -> Bool {
        a.window == b.window && a.total == b.total && a.windowStart == b.windowStart
    }

    mutating func start(at t: Double) {
        self = LensMetricsAccumulator()
        windowStart = t
        conversationStart = t
    }

    /// A frame was handed to the SDK successfully. `why` is `card_sent.why`; `replacedOnScreenMs` is
    /// how long the frame it replaced was on screen (nil for the first frame).
    mutating func noteSend(_ frame: LensMetricsFrame, why: String, at t: Double, replacedOnScreenMs: Double?) {
        if windowStart == nil { start(at: t) }
        func bump(_ w: inout LensMetricsWindow) {
            w.sends += 1
            switch why {
            case "content", "ruler": w.contentSends += 1
            case "mic": w.micSends += 1
            case "stop_entry": w.stopEntrySends += 1
            case "rail": w.railSends += 1
            case "cosmetic", "entry": w.cosmeticSends += 1
            default: w.resendSends += 1
            }
            if let ms = replacedOnScreenMs {
                w.onScreenMsAll.append(ms)
                // Frames replaced by mic truth, Stop entry or the A13 Thinking entry may be short.
                if why != "mic", why != "stop_entry", why != "entry" {
                    w.onScreenMs.append(ms)
                    if ms < Self.shortFrameMs { w.shortFrames += 1 }
                }
            }
            if frame.isCard, recent.last?.frame.id != frame.id { w.cardsShown += 1 }
        }
        bump(&window)
        bump(&total)
        // Flap: Speaking -> a non-Speaking frame shown <= 2 s -> Speaking (rail word).
        if frame.word == .speaking, recent.count >= 2 {
            let prev = recent[recent.count - 1], before = recent[recent.count - 2]
            if prev.frame.word != .speaking, before.frame.word == .speaking, t - prev.at <= Self.flapWindow {
                window.speakingFlaps += 1
                total.speakingFlaps += 1
            }
        }
        // Banner gap: the banner -> a non-card frame shown <= 2 s -> a card.
        if frame.isCard, recent.count >= 2 {
            let prev = recent[recent.count - 1], before = recent[recent.count - 2]
            if !prev.frame.isCard, !prev.frame.isBanner, before.frame.isBanner, t - prev.at <= Self.flapWindow {
                window.bannerGaps += 1
                total.bannerGaps += 1
            }
        }
        recent.append((frame, t))
        if recent.count > 3 { recent.removeFirst() }
    }

    /// `lens_send_skipped why:`.
    mutating func noteSkip(_ why: String) {
        switch why {
        case "identical_onscreen", "identical_inflight", "identical_waiting":
            window.skippedIdentical += 1; total.skippedIdentical += 1
        case "cosmetic_short":
            window.skippedCosmeticShort += 1; total.skippedCosmeticShort += 1
        default:
            window.coalesced += 1; total.coalesced += 1
        }
    }

    mutating func noteBridge() { window.speakingBridges += 1; total.speakingBridges += 1 }
    mutating func noteFallback() { window.cardFallbacks += 1; total.cardFallbacks += 1 }
    mutating func noteMissing() { window.cardsMissing += 1; total.cardsMissing += 1 }
    mutating func noteCut(_ n: Int = 1) { window.textCuts += n; total.textCuts += n }

    /// The window is due for its line.
    func windowDue(at t: Double) -> Bool {
        guard let s = windowStart else { return false }
        return t - s >= LensTiming.metricsWindow
    }

    /// Closes the window: returns its counters and starts the next one.
    mutating func closeWindow(at t: Double) -> LensMetricsWindow {
        var w = window
        w.windowS = ((t - (windowStart ?? t)) * 10).rounded() / 10
        window = LensMetricsWindow()
        windowStart = t
        return w
    }

    /// The whole conversation (the `cumulative: true` line).
    func cumulative(at t: Double) -> LensMetricsWindow {
        var w = total
        w.windowS = ((t - (conversationStart ?? t)) * 10).rounded() / 10
        return w
    }
}
