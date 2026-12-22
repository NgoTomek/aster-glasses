// Pure lens frame model (LENS_EXPERIENCE.md §3, §5, §8). Owner: coordinator (frozen).
//
// PURE FILE (see ExperienceTypes.swift). The renderer that turns a `LensFrame`
// into an MWDATDisplay `FlexBox` lives in Glasses/LensCardsRenderer.swift (P1);
// the validator, budgets and height estimator live in Lens/ (P1); which frame is
// sent when lives in Glasses/ (P2). SwiftUI files (phone mirror) read these
// values directly: they never see MWDAT types.

import Foundation

// MARK: - Rail and notes (§3.1, §3.2, §5.9)

/// The rail: state glyph + state word + at most 2 buttons, exactly one primary (first).
struct LensRail: Equatable, Sendable {
    var word: StateWord
    /// Focus lands here (`.actionRole(.primary)`) [HW H3].
    var primary: LensAction
    var secondary: LensAction?
    /// Quiet mode is in effect (docs/DISCRETION_SPEC.md §1): the word reads "Listening · Quiet".
    /// The state word itself is never replaced, so the mic truth (T2) is unchanged.
    var quiet = false

    init(_ word: StateWord, primary: LensAction, secondary: LensAction? = nil, quiet: Bool = false) {
        self.word = word
        self.primary = primary
        self.secondary = secondary
        self.quiet = quiet
    }

    var buttonCount: Int { secondary == nil ? 1 : 2 }

    /// What the rail says: the state word, plus " · Quiet" while quiet mode is in effect.
    var label: String { quiet ? word.text + Self.quietSuffix : word.text }
    static let quietSuffix = " · Quiet"
}

/// One note row directly above the rail (route qualifier, paused line, chip, caption).
struct LensNote: Equatable, Sendable {
    var glyph: LensGlyph?
    /// <= 34 characters (`.meta`).
    var text: String
    var channel: NoteChannel

    init(_ glyph: LensGlyph?, _ text: String, channel: NoteChannel = .info) {
        self.glyph = glyph
        self.text = text
        self.channel = channel
    }
}

/// App-built provenance line (§5.1, §5.2, §5.8). The model cannot write or remove it.
struct LensProvenance: Equatable, Sendable {
    var glyph: LensGlyph
    var text: String
    /// The memory disclosure is never dropped by the estimator (§2.4 drop order 1).
    var isMemoryDisclosure: Bool

    /// The source alone (CRITIQUE-lens 9: "+2" said nothing; the Sources button lists them all).
    /// `more` is kept for callers and logs. Patch M2 V5: the web glyph is a MARKER (a resolved web source,
    /// `LensFrameDeriver.hasSourceProvenance`); every renderer draws this row as plain meta text, never a globe.
    static func sources(_ first: String, more: Int) -> LensProvenance {
        LensProvenance(glyph: .globeWesternHemisphere, text: first, isMemoryDisclosure: false)
    }
    static func memory(_ date: String) -> LensProvenance {
        LensProvenance(glyph: .pencil, text: "From your note · \(date)", isMemoryDisclosure: true)
    }
    static let checked = LensProvenance(glyph: .checkmarkCircle, text: "Checked on phone", isMemoryDisclosure: false)
    static let estimate = LensProvenance(glyph: .iCircle, text: "Estimate", isMemoryDisclosure: false)
}

struct CompareRow: Equatable, Sendable, Codable {
    /// <= 10 characters.
    var label: String
    /// <= 12 characters.
    var value: String
}

struct StepItem: Equatable, Sendable, Codable {
    /// <= 40 characters (`.heading`, <= 2 lines).
    var doText: String
    /// <= 26 characters, dropped first.
    var expect: String?
}

/// Memory card header variants (§5.8).
enum MemoryCardHeader: String, Equatable, Sendable {
    case offer      // "Save this?" (pencil); focus Not now
    case saved      // "Saved" (checkmarkCircle); Done · Undo
    case recalled   // "From your note" (pencil); Done · Forget
    case forgotten  // "Forgotten" (checkmarkCircle); Done · Undo
    // Memory v2 (MEMORY_SPEC §5.3; owner of the frames: M2)
    case offerPrivate // "Save this? · Private" (pencil); focus Not now · Save
    case updated      // "Updated" (checkmarkCircle); Done · Undo; meta "Was: 214 · Undo 8 s"
    case updateOffer  // "Update this?" (pencil); focus Not now · Update

    var text: String {
        switch self {
        case .offer: return "Save this?"
        case .saved: return "Saved"
        case .recalled: return "From your note"
        case .forgotten: return "Forgotten"
        case .offerPrivate: return "Save this? · Private"
        case .updated: return "Updated"
        case .updateOffer: return "Update this?"
        }
    }

    var glyph: LensGlyph {
        switch self {
        case .offer, .recalled, .offerPrivate, .updateOffer: return .pencil
        case .saved, .forgotten, .updated: return .checkmarkCircle
        }
    }
}

// MARK: - Images (BIG_ROUND_PLAN §3, requirement 3)

/// A small image for a fact card, from the source / search result (never from model text). The
/// pixels live app-side (V's image store, keyed by `key`); the pure model only carries the
/// reference. Rules (owner V): https only, fetched and downscaled on the phone, size-capped,
/// cached per turn, never blocking speech, sent only with `ExperienceSettings.flagLensImages`.
struct LensImageRef: Equatable, Sendable {
    /// Cache key (stable per source URL within a turn).
    let key: String
    /// The https URL it came from (logged as a domain only).
    let sourceURL: String
    /// Pixel size after downscaling.
    let width: Int
    let height: Int
}

// MARK: - Content (§5)

/// Plate content of one frame. Model kinds come from `show_card` through the validator;
/// the rest are app-owned (§5.0).
enum LensContent: Equatable, Sendable {
    // Model-drawn (validated)
    case answer(hero: String, lines: [String], provenance: LensProvenance?)
    case figure(value: String, caption: String, provenance: LensProvenance)
    case compare(topic: String, rows: [CompareRow], pick: Int?, provenance: LensProvenance?)
    case list(topic: String, page: String?, items: [String])
    case checklist(current: String, next: String?, done: Int, total: Int)
    case step(n: Int, of: Int, item: StepItem)
    case sources(domains: [String], checkedAt: String)
    case memory(header: MemoryCardHeader, fact: String, meta: String?)
    /// Visual answer (founder 1 Oct, BIG_ROUND_PLAN requirement 3): one big number or fact
    /// ("£4.50"), a short label ("Flat white · Pret"), the source name, an optional small image.
    /// From `show_card` kind fact or the app-owned quick result card. Owner of the rules: V.
    case fact(value: String, label: String, provenance: LensProvenance?, image: LensImageRef?)
    /// A chart for a genuine series (CHART_SPEC). The bitmap is rendered app-side from the spec;
    /// without `flagLensCharts` (or when it does not fit) the text fallback is sent instead.
    case chart(LensChartSpec)
    // App-owned
    case working(text: String)
    /// Looking card (vision spec §9.5): "Looking at <topic>" with the eye glyph. App-owned.
    case looking(text: String)
    case problem(glyph: LensGlyph, fact: String, wayOut: String)
    /// Lens self-test / setup: passes only when this nonce's click arrives (§11.2, §11.6).
    case nonceTest(code: String)
    /// Pairing code on the lens (the phone never shows it; BIG_ROUND_PLAN requirement 2).
    case pairingCode(String)
    /// The owner typed the code on the web page: pinch Approve (or Decline) on the lens. The code
    /// is shown again so the wearer can match it. Setup frame, rail nil, buttons Approve · Decline.
    case pairingApprove(code: String)
    /// Build A choice buttons (docs/BUILD_A_PLAN.md §3.1, founder 1 Oct): Aster offered options; the
    /// wearer pinches one. From `show_card` kind choices through the validator (owner L). `options`
    /// holds 2-4 entries; the lens shows 2 per page as the rail buttons `choiceA` / `choiceB` (the
    /// rail rule: at most 2 focus targets), `page` is the 0-based page. The pinch is fed back to the
    /// model as the wearer's answer (ConversationController+Choices.swift, owner L).
    case choices(prompt: String, options: [String], page: Int)
    /// Build B Activity panel (docs/BUILD_B_PLAN.md §3.1; TASKS_RESEARCH_MEETINGS_SPEC §2.2): up to
    /// `TaskLimits.panelLines` task lines on a resting frame with no card plate (the lines take the
    /// content area, not the note row). App-owned; built by LensFrames (owner T). [HW H1]
    case activity(lines: [ActivityLine])
    /// Patch A2 X2 "show me…" picture (PATCH_A2_PLAN P3, founder 1 Oct night): a large image from
    /// Wikimedia or the top search result's page (never a URL from the model), a one-line caption and
    /// its source. App-owned; drawn on the chart's `.fill` path (Glasses/LensCardsRenderer.swift) when
    /// it fits, else as a fact-style plate with the small image. `index` is 1-based; `of` is how many
    /// pictures are in hand for this ask (Next shows only when `of > 1`). Owner of the rules: X2.
    case picture(caption: String, source: String, image: LensImageRef, index: Int, of: Int)
    /// Patch M4 (SPEC §3.2; BUILD_PLAN Step 0): `show_card kind:points` for a chat answer with content: a title
    /// (<= `VisualLimits.title`) and 2-4 rows (label <= 16 + value <= 10, or a fragment <= 28 with value "").
    /// The voice model's own assertion: the source line is "Aster", never a web source. Drawn by owner L;
    /// built by owner R's validator. Until owner L draws it, renderers show it as `legacyEquivalent`.
    case points(title: String, rows: [VisualRow])
    /// Patch M4 (SPEC §3.4 "place"): name (body, up to 2 lines) + rows ("Open · closes 23:00") + source.
    case place(VisualPlace, provenance: LensProvenance?)
    /// Patch M4 (SPEC §4.3): the full-screen and zoom picture views (552 × 438, no caption or source, frozen
    /// rail). `image` is the pre-rendered bitmap for this level (owner V); `view.level` is `.full`, `.zoom2` or
    /// `.zoom3` (`.picture` / `.card` stay on `.picture` / `.fact`). Owner L draws it.
    case pictureView(PictureViewState, image: LensImageRef)
    /// Track cal (s1023 C1): the calendar frame for "pull up my calendar" / a `schedule` answer: calendar, timetable and
    /// bookings for the asked day or week, merged and sorted, with a Now / Next hero (Lens/LensAgenda.swift). App-owned
    /// (origin `.provider`); drawn by `LensV2Composer.agenda`; v1 renderers show `legacyEquivalent` (a short list).
    case agenda(LensAgenda)
    /// Wave 2 leave-now (docs/wave2/leave-now-design.md §2): "Leave in 6 min · by 09:41 · 14 min walk" with the trip, a line
    /// status, a platform and the source (Lens/LensLeave.swift). App-owned (origin `.provider`), rail Done; drawn by
    /// `LensV2Composer.leave`; v1 renderers show `legacyEquivalent` (an answer). Lives a fixed 60 s; re-shows send
    /// `reshowForm`.
    case leave(LensLeave)
    /// Wave 2 capture (docs/wave2/capture-design.md §2.4 with its Critique M15): "Add to calendar?" with the date and time
    /// as the hero, and its reading, pick, Added, Removed and "Adds when you unlock" stages (Lens/LensCapture.swift).
    /// App-owned (origin `.provider`, an `e_` id), drawn by `LensV2Composer.capture`; v1 renderers show `legacyEquivalent`.
    /// Never Recent, Last card or Kept (`LensMemoryGate.mayKeep`). Nothing presents it yet (C8).
    case capture(CaptureCard)

    /// Short name for logs (`card_sent.kind`).
    var kindName: String {
        switch self {
        case .answer: return "answer"
        case .figure: return "figure"
        case .compare: return "compare"
        case .list: return "list"
        case .checklist: return "checklist"
        case .step: return "steps"
        case .sources: return "sources"
        case .memory(let h, _, _): return "memory_\(h.rawValue)"
        case .fact: return "fact"
        case .chart: return "chart"
        case .working: return "working"
        case .looking: return "looking"
        case .problem: return "problem"
        case .nonceTest: return "nonce"
        case .pairingCode: return "pairing"
        case .pairingApprove: return "pairing_approve"
        case .choices: return "choices"
        case .activity: return "activity"
        case .picture: return "picture"
        case .points: return "points"
        case .place: return "place"
        case .pictureView(let v, _): return "picture_" + v.level.rawValue
        case .agenda: return "agenda"
        case .leave: return "leave"
        case .capture: return "capture"
        }
    }

    /// Patch M4 Step 0: an existing case that carries the same information, for every switch that has no M4
    /// layout yet (renderers, estimators, mirrors). Owners replace their fallback with a real layout; the
    /// interface (the three cases above) does not change. Existing cases map to themselves.
    var legacyEquivalent: LensContent {
        switch self {
        case .points(let title, let rows):
            return .answer(hero: title, lines: rows.map { $0.value.isEmpty ? $0.label : $0.label + " · " + $0.value },
                           provenance: nil)
        case .place(let place, let provenance):
            return .answer(hero: place.name,
                           lines: place.rows.map { $0.value.isEmpty ? $0.label : $0.label + " · " + $0.value },
                           provenance: provenance)
        case .pictureView(let v, let image):
            return .picture(caption: "", source: "", image: image, index: v.index, of: v.of)
        case .agenda(let a):
            return .list(topic: LensText.cutAtWord(a.title, limit: VisualLimits.title).text, page: nil, items: a.legacyItems)
        case .leave(let l):
            return l.legacyAnswer
        case .capture(let card):
            return card.legacy
        default:
            return self
        }
    }

    /// Wave 2 leave-now (critique B8): what a re-show sends ("show that again", a restored Kept card). A leave card's
    /// relative hero ("Leave in 5 min") may be minutes old, so it comes back as the clock ("Leave by 09:41"). Every other
    /// card is re-sent as it was (later content cases need no line here).
    var reshowForm: LensContent {
        switch self {
        case .leave(let l): return .leave(l.reshowed)
        default: return self
        }
    }

    /// Pinned kinds are exempt from TTL and left to sleep between inputs (§9.1).
    var isPinnedKind: Bool {
        switch self {
        case .checklist, .step: return true
        case .list(_, let page, _): return page != nil
        default: return false
        }
    }
}

// MARK: - Frame (§3.1)

/// Everything one `Display.send()` carries. Built by `LensFrames` (P1), chosen by the
/// lens state model (P2), rendered by `LensFrameRenderer` (P1, DAT).
struct LensFrame: Equatable, Sendable, Identifiable {
    /// Stable id of the logical card (same across re-sends of one card; new for a new card).
    /// State frames use "state:<word>". Never shown on the lens.
    var id: String
    var cls: FrameClass
    var content: LensContent?
    /// At most one note row (route qualifier, paused line, chip, caption).
    var note: LensNote?
    /// nil only for frames sent outside a voice session (nonce test, pairing).
    var rail: LensRail?
    /// Lens position lift in px (§12): 0 or 48.
    var lift: Double = 0
    /// Width fallback: the state cluster moved into the note row (§3.2) [HW H1]. Cached per (word, buttons).
    var stackedRail = false
    /// Lens v2 (design/lens-v2/LENS_V2_SPEC.md; `flagLensV2`): the dense, Jarvis-style layout of THIS frame
    /// (Lens/LensV2Composer.swift), composed by LensController from the frame and its context. When set, the
    /// renderer and the phone mirror draw it instead of the v1 plate; the rail is the same.
    var v2: LV2Frame?

    /// The same frame without its v2 layer (the governor compares the v1 look first).
    var withoutV2: LensFrame {
        var f = self
        f.v2 = nil
        return f
    }

    var kindName: String { content?.kindName ?? "state" }
    var railOnly: Bool { content == nil }
    var buttonCount: Int {
        if case .nonceTest = content { return 1 }
        if case .pairingApprove = content { return 2 }
        return rail?.buttonCount ?? 0
    }
}

/// A lens button click that came back from the glasses (frame-model path).
/// `onClick` arrival is the only in-band evidence a frame rendered (PM 2).
struct LensActionTap: Equatable, Sendable {
    let action: LensAction
    /// `LensFrame.id` of the frame the button belonged to.
    let frameId: String
    /// Per-send nonce (never shown on the lens except on the nonce test card).
    let nonce: String
    let monoNs: UInt64
    let sinceSendMs: Double?
}

// MARK: - show_card contract (§8.1, §8.3, §8.5)

/// `show_card.kind` (§8.1).
enum ShowCardKind: String, Codable, Sendable, CaseIterable {
    case answer, figure, compare, list, checklist, steps, sources, memory
    /// BIG_ROUND_PLAN §3: a big fact with its source (and the source's image when one exists).
    case fact
    /// CHART_SPEC §6: a genuine series (trend, bar, compare, progress, spark).
    case chart
    /// Build A (BUILD_A_PLAN §3.1): 2-4 pinchable options (`options`), `title` = the short prompt.
    case choices
    /// Patch M4 (SPEC §3.2): 2-4 short rows for a chat answer, in the same response as the audio. Owner R
    /// validates (refuses filler openers and caption-like rows); owner L draws `LensContent.points`.
    case points
}

/// Raw `show_card` arguments exactly as the model sent them (schema lengths are advice only;
/// the phone validator is the authority). Unknown keys are ignored.
struct ShowCardArgs: Decodable, Equatable, Sendable {
    var kind: String
    var title: String
    var lines: [String]?
    var expression: String?
    var rows: [CompareRow]?
    var pick: Int?
    var items: [String]?
    var steps: [StepArg]?
    var sourceIds: [String]?
    var memoryIds: [String]?
    // kind fact (BIG_ROUND_PLAN §3.2): title = the big fact ("£4.50"), label = what it is.
    var label: String?
    /// kind fact: false = no image even when the cited source has one. Default (nil) = image if any.
    var image: Bool?
    // kind chart (CHART_SPEC §6). `series` values are plain numbers from a tool result / the user.
    var chartType: String?
    var takeaway: String?
    var series: [LensChartPoint]?
    var unit: String?
    var target: Double?
    var highlight: Int?
    // Build A (BUILD_A_PLAN §3.1, §3.4 model contract)
    /// kind choices: 2-4 short options, in the order spoken.
    var options: [String]?
    /// kind fact / answer: a Wikipedia article title for a "what is X" picture (https, small, fetched
    /// by the phone from the Wikimedia REST summary; never a URL from the model). Owner L.
    var picture: String?
    /// Patch M4 (SPEC §6.4): optional entity name (<= `VisualLimits.entity`) for a "who is / what is" answer; the
    /// phone starts `PictureLookup.prefetchEntity(_:)` in parallel without awaiting it. Never a URL.
    var entity: String?
    /// Track cal (C3): the fixes `ShowCardLenient` made to arguments the strict decoder refused (change codes for
    /// `card_normalised`; never text). Empty for every shape that decodes strictly.
    var lenientChanges: [String] = []

    struct StepArg: Decodable, Equatable, Sendable {
        var `do`: String
        var expect: String?
    }

    enum CodingKeys: String, CodingKey {
        case kind, title, lines, expression, rows, pick, items, steps
        case sourceIds = "source_ids"
        case memoryIds = "memory_ids"
        case label, image
        case chartType = "chart_type"
        case takeaway, series, unit, target, highlight
        case options, picture
        case entity
    }

    init(kind: String, title: String, lines: [String]? = nil, expression: String? = nil, rows: [CompareRow]? = nil,
         pick: Int? = nil, items: [String]? = nil, steps: [StepArg]? = nil, sourceIds: [String]? = nil,
         memoryIds: [String]? = nil, label: String? = nil, image: Bool? = nil, chartType: String? = nil,
         takeaway: String? = nil, series: [LensChartPoint]? = nil, unit: String? = nil, target: Double? = nil,
         highlight: Int? = nil, options: [String]? = nil, picture: String? = nil, entity: String? = nil) {
        self.kind = kind; self.title = title; self.lines = lines; self.expression = expression; self.rows = rows
        self.pick = pick; self.items = items; self.steps = steps; self.sourceIds = sourceIds; self.memoryIds = memoryIds
        self.label = label; self.image = image; self.chartType = chartType; self.takeaway = takeaway
        self.series = series; self.unit = unit; self.target = target; self.highlight = highlight
        self.options = options; self.picture = picture; self.entity = entity
    }

    /// The chart fields in the validator's decode shape (Lens/LensChartModel.swift).
    var chartArgs: ShowChartArgs {
        ShowChartArgs(chart_type: chartType, title: title, takeaway: takeaway, series: series, unit: unit,
                      target: target, highlight: highlight)
    }

    /// Decodes the raw `arguments` JSON string of a function call; nil when invalid. Track cal (C3): the strict decoder
    /// first (every shape that decoded before decodes identically), then the lenient mapping (`ShowCardLenient`).
    static func decode(_ arguments: String) -> ShowCardArgs? {
        if let strict = try? JSONDecoder().decode(ShowCardArgs.self, from: Data(arguments.utf8)) { return strict }
        return ShowCardLenient.decode(arguments)
    }
}

/// Everything the validator needs besides the arguments (§8.3 steps 4-10). Built by P2/P3.
struct CardValidationContext: Equatable, Sendable {
    /// Latest search_web result's sources, by id.
    var sources: [SearchSourceRef] = []
    /// When those sources were retrieved (for "checked 14:02").
    var sourcesCheckedAt: Date?
    /// Memory items from the store, by id.
    var memory: [MemoryItem] = []
    /// MEMORY items injected into the model context this session (for the >= 60 % overlap disclosure).
    var injectedMemoryIds: [String] = []
    /// Current card on the lens (for the 5 s duplicate rule) and when it was sent (seconds, monotonic).
    var currentCardSignature: String?
    var currentCardSentAt: Double?
    var now: Double = 0
    var availability: LensAvailability = .available
    var lensPosition: LensPosition = .low
    /// Note rows that will sit under the card (route qualifier, caption) for the estimator.
    var noteRows = 0
    var locale: Locale = .current
    var timeZone: TimeZone = .current
    /// 24-hour clock per the phone setting (sources "checked" time).
    var uses24HourClock = true
    /// Lens v2 is on (`flagLensV2`): no v1 height fit and no 110-character cap at validation; the v2
    /// composer fits the frame when it is sent (and falls back to the v1 fit if it overflows).
    var lensV2 = false
}

/// A card that passed validation and is ready to frame (§8.3 output).
struct ValidatedCard: Equatable, Sendable {
    let kind: ShowCardKind
    /// First page / step / item. Further pages are in `pages` (list) or `steps` / `items`.
    let content: LensContent
    /// All pages of a list (3 items each), all steps, or all checklist items, for app-side paging.
    let pages: [LensContent]
    /// Dropped / cut field paths, e.g. ["lines[1]", "rows[2]"] (§3.4 step 6).
    let trimmed: [String]
    /// A domain or URL was stripped from model text (§8.3 step 3).
    let sourceTextRemoved: Bool
    /// Phone-computed figure value when the model's differed (§5.2); triggers a spoken correction.
    let correctedHero: String?
    /// Stable signature for the duplicate rule.
    let signature: String
    /// Visible characters on the lens (<= 110, §3.4 step 5).
    let visibleCharacters: Int
    /// Patch M4 (SPEC §3.1 rule 1, §3.7; Step 0): where the content came from. `recent` / `last` / `kept` keep
    /// only `origin.mayBeRemembered`. Default `.tool` (every pre-M4 producer is a tool or show_card).
    var origin: LensOrigin = .tool
    /// Patch M4: the answer type, when known (e.g. `.score` rides on `LensContent.fact` with a heading-style
    /// hero <= 21; SPEC §3.4, §3.6). nil = infer from `content`.
    var visual: VisualKind?
}

enum CardValidationOutcome: Equatable, Sendable {
    case valid(ValidatedCard)
    case notSent(LensNotSentReason)
}

/// `show_card` tool result (§8.5). "sent", never "shown" (PM 2).
struct LensToolResult: Equatable, Sendable {
    var sent: Bool
    var cardId: String?
    var trimmed: [String] = []
    var correctedHero: String?
    var reason: LensNotSentReason?
    /// A chart that went up as its text fallback (V, CHART_SPEC §6): `"shown_as_text": true`.
    var shownAsText = false
    /// Review fix: a plain note for the model on a not-sent result (e.g. the phone's own card is already up).
    var note: String? = nil
    /// Patch M4 review fix: the transport time of the card's own send (submit to completion), without the display
    /// start-up wait or anything before the submit. nil when not measured. Never in the wire JSON.
    var sendSeconds: Double? = nil

    static func notSent(_ reason: LensNotSentReason) -> LensToolResult {
        LensToolResult(sent: false, cardId: nil, trimmed: [], correctedHero: nil, reason: reason)
    }

    /// Wire JSON: {"lens":"sent","card_id",...,"trimmed":[...],"corrected_hero":null} or
    /// {"lens":"not_sent","reason":"...","say":"..."} (the `say` hint comes from `LensOffSpeech`:
    /// voice continues when the lens drops, FIX_PLAN §4.3; no `error` key).
    var json: JSONValue {
        if sent {
            var out: [String: JSONValue] = [
                "lens": "sent",
                "card_id": cardId.map { .string($0) } ?? .null,
                "trimmed": .array(trimmed.map { .string($0) }),
                "corrected_hero": correctedHero.map { .string($0) } ?? .null,
            ]
            if shownAsText { out["shown_as_text"] = .bool(true) }
            return .object(out)
        }
        let out = LensOffSpeech.notSentJSON(reason ?? .invalid)
        guard let note, case .object(var fields) = out else { return out }
        fields["note"] = .string(note)
        return .object(fields)
    }
}
