// Patch M4 "visuals, not captions" shared types (docs/visuals-m4/SPEC.md §3-§4; BUILD_PLAN.md Step 0).
// Coordinator-frozen in Step 0: packages P1 (lens, owner L), P2 (results, owner R) and P3 (pictures, owner V) read
// these and never change them; a change goes through the integrator.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests).
//
// - `VisualKind`: the one answer type per screen (SPEC §3.1 rule 2, §3.4).
// - `VisualAnswer`: a typed visual as the server derives it (`visual {kind, hero, rows, items}` on a quick result,
//   SPEC §3.5) or as the phone builds it (show_card, phone intents). P2 adds `VisualAnswer.content(...)` in
//   Lens/VisualAnswer.swift (an extension of this type) and maps it to `LensContent`.
// - `LensOrigin`: where lens content came from. `recent` / `last` / `kept` accept only non-speech origins
//   (SPEC §3.7 S2-S4); `.speech` exists so the refusal is testable, never so speech is shown.
// - `PictureViewLevel` / `PictureViewState`: the picture zoom ladder (SPEC §4.3, §4.5).
// - `VisualLimits`: the SPEC §3.3 text caps (characters, calibrated table). The validator still measures every
//   row with `LensWidthTable.current` and shortens the label before any value (SPEC §3.3).

import Foundation

/// One answer type per screen (SPEC §3.4). Raw values are the wire names of the server's derived `visual.kind`
/// and of the lens text log (SPEC §7).
enum VisualKind: String, Codable, Sendable, CaseIterable {
    case fact, score, comparison, list, points, place, picture, steps, weather, time, definition, none
}

/// One label/value row of a visual (`points`, comparison, place, fact detail). `value` may be empty for a
/// single-fragment `points` row (SPEC §3.2: a fragment <= 28 characters).
struct VisualRow: Equatable, Codable, Sendable {
    var label: String
    var value: String

    init(label: String, value: String = "") {
        self.label = label
        self.value = value
    }
}

/// A place answer (SPEC §3.4 "place"): name plus rows such as "Open · closes 23:00", "0.4 mi · Camden High St".
/// Distance only with precise-location consent (owner R decides; never invented). No map (DAT has none).
struct VisualPlace: Equatable, Codable, Sendable {
    var name: String
    var rows: [VisualRow]

    init(name: String, rows: [VisualRow] = []) {
        self.name = name
        self.rows = rows
    }
}

/// A typed visual answer (SPEC §3.5, §3.6). Every text field is untrusted model or web text until
/// `CardValidator` has measured it; this type carries data only and enforces nothing.
struct VisualAnswer: Equatable, Codable, Sendable {
    var kind: VisualKind
    /// The information itself: a number, a name, a time, a score ("Brighton 3–0 Arsenal"). nil for list / steps.
    var hero: String?
    /// Short label/value rows (fact detail, comparison, points, place rows).
    var rows: [VisualRow]
    /// List items (<= `VisualLimits.listItems`), value first ("08:15 XY101 direct").
    var items: [String]
    /// Steps (<= `VisualLimits.step` characters each); the lens pages them.
    var steps: [String]
    /// kind place only.
    var place: VisualPlace?
    /// Ids of the search sources the visual came from (`SearchSourceRef.id`); empty = no web source.
    var sourceIds: [String]

    init(kind: VisualKind, hero: String? = nil, rows: [VisualRow] = [], items: [String] = [], steps: [String] = [],
         place: VisualPlace? = nil, sourceIds: [String] = []) {
        self.kind = kind
        self.hero = hero
        self.rows = rows
        self.items = items
        self.steps = steps
        self.place = place
        self.sourceIds = sourceIds
    }

    enum CodingKeys: String, CodingKey {
        case kind, hero, rows, items, steps, place
        case sourceIds = "source_ids"
    }

    /// Tolerant decoding of the server's `visual` object: missing arrays are empty, an unknown kind is `.none`
    /// (the phone then falls back to the facts card, SPEC §3.5).
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let rawKind = (try? c.decodeIfPresent(String.self, forKey: .kind)) ?? nil
        kind = rawKind.flatMap(VisualKind.init(rawValue:)) ?? .none
        hero = (try? c.decodeIfPresent(String.self, forKey: .hero)) ?? nil
        rows = ((try? c.decodeIfPresent([VisualRow].self, forKey: .rows)) ?? nil) ?? []
        items = ((try? c.decodeIfPresent([String].self, forKey: .items)) ?? nil) ?? []
        steps = ((try? c.decodeIfPresent([String].self, forKey: .steps)) ?? nil) ?? []
        place = (try? c.decodeIfPresent(VisualPlace.self, forKey: .place)) ?? nil
        sourceIds = ((try? c.decodeIfPresent([String].self, forKey: .sourceIds)) ?? nil) ?? []
    }
}

/// Where a lens send's content came from (SPEC §3.1 rule 1, §7). Raw values are the lens text log's `origin`.
enum LensOrigin: String, Codable, Sendable, CaseIterable {
    /// A tool result (quick_search, research, look) or a model `show_card` other than `points`.
    case tool
    /// A phone provider (weather, clock, calendar, location).
    case provider
    /// The phone picture route (show_image, entity pictures, zoom views).
    case picture
    /// A model `show_card kind:points` (the voice model's own assertion; source line "Aster").
    case points
    /// The resting dashboard (next event, weather, time).
    case dashboard
    /// A problem card (search failed, lens off, camera not allowed).
    case problem
    /// Derived from the reply transcript. Never accepted by `recent` / `last` / `kept` (SPEC §3.7).
    case speech
    /// Wave 2 cloud bridge (P8a; design §5.5, crit B2): a decision card from Aster's machine (its question, an OK before a
    /// send, the undo window). Its words are the machine's and wait for his pinch: never Recent, Last card, Kept or
    /// "show that again" once it left, and never a keep-alive repaint (crit B3).
    case machine

    /// `recent`, `last` and `kept` hold only these (SPEC §3.7 S2-S4; test 2).
    var mayBeRemembered: Bool {
        switch self {
        case .tool, .provider, .picture: return true
        case .points, .dashboard, .problem, .speech, .machine: return false
        }
    }
}

/// The picture zoom ladder (SPEC §4.3): card (half panel) → picture → full screen → 2× → 3×.
enum PictureViewLevel: String, Codable, Sendable, CaseIterable, Comparable {
    /// A fact / place card with the picture in a half panel (264 × 264).
    case card
    /// "Show me" picture: 552 × up to 400 (M3), one caption line, source, frozen rail Bigger · Next.
    case picture
    /// "Bigger": 552 × 438, no caption or source, frozen rail Zoom · Close.
    case full
    /// 2× crop (needs a >= `VisualLimits.zoom2MinSourceSide` px source), frozen rail Smaller · Close.
    case zoom2
    /// 3× crop (needs a >= `VisualLimits.zoom3MinSourceSide` px source).
    case zoom3

    private var order: Int {
        switch self {
        case .card: return 0
        case .picture: return 1
        case .full: return 2
        case .zoom2: return 3
        case .zoom3: return 4
        }
    }

    static func < (a: PictureViewLevel, b: PictureViewLevel) -> Bool { a.order < b.order }

    /// The rail is frozen on these (SPEC §4.2 rule 1): no mic-state word redraw; earcons only.
    var freezesRail: Bool { self != .card }

    /// Zoom crop factor (1 = whole picture).
    var zoomFactor: Double {
        switch self {
        case .zoom2: return 2
        case .zoom3: return 3
        case .card, .picture, .full: return 1
        }
    }
}

/// The picture view on the lens (SPEC §4.5 `picture_view {level, index, of, ...}`).
struct PictureViewState: Equatable, Codable, Sendable {
    var level: PictureViewLevel
    /// 1-based index into the picture set.
    var index: Int
    /// How many pictures are in hand for this ask.
    var of: Int
    /// Crop centre in unit coordinates of the source image (0...1, origin top-left). (0.5, 0.5) = centre; set from
    /// saliency (owner V) and moved by pan, clamped so the crop stays inside the image.
    var cropCentreX: Double
    var cropCentreY: Double

    init(level: PictureViewLevel, index: Int, of: Int, cropCentreX: Double = 0.5, cropCentreY: Double = 0.5) {
        self.level = level
        self.index = index
        self.of = of
        self.cropCentreX = cropCentreX
        self.cropCentreY = cropCentreY
    }
}

/// SPEC §3.3 caps (characters, at the calibrated width table) and the §4 picture numbers. The validator
/// measures with the active table; these are the ceilings the model and the server are told.
enum VisualLimits {
    // Text (SPEC §3.3)
    static let rowLabel = 16
    static let rowValue = 10
    /// A single-fragment `points` row (value empty), SPEC §3.2.
    static let rowFragment = 28
    static let hero = 14
    static let scoreHero = 21
    static let title = 21
    static let listItem = 28
    static let listItems = 5
    static let step = 52
    static let definition = 54
    static let source = 36
    // show_card points (SPEC §3.2)
    static let pointsMinRows = 2
    static let pointsMaxRows = 4
    /// Optional show_card `entity` (SPEC §6.4) and tool `label` (SPEC §3.5).
    static let entity = 40
    static let taskLabel = 20
    // Caption detector (SPEC §3.2 validator; §9 test 1): >= 3 consecutive reply words AND longer than 28.
    static let captionRunWords = 3
    static let captionMinCharacters = 28
    // Staleness (SPEC §3.1 rule 3)
    static let cardFreshSeconds: Double = 60
    // Pictures (SPEC §4.2, §4.3)
    static let maxImageSendsPerView = 2
    static let fullBoxWidth = 552
    static let fullBoxHeight = 438
    static let cardPanelSide = 264
    static let zoom2MinSourceSide = 1100
    static let zoom3MinSourceSide = 1600
    /// Step down a size when the rolling p50 of the last `sendTimeWindow` image sends is over this (SPEC §4.3.1).
    static let sendTimeP50StepDownSeconds = 1.5
    static let sendTimeWindow = 5
    // Additive lens (SPEC §4.3.2)
    static let darkRankDownMeanLuma = 0.25
    static let darkRefuseMeanLuma = 0.15
    // Picture race (SPEC §6.1): after Wikimedia has candidates, wait at most this much more for the product route.
    static let productRouteGraceSeconds = 1.0
    // Sibling quick searches (SPEC §3.5): calls sharing one `group_key` admitted within the device interval.
    static let groupMaxCalls = 3
    static let groupKeyMaxCharacters = 40
    // Lens text log (SPEC §7)
    static let textLogRetentionDays = 7
}
