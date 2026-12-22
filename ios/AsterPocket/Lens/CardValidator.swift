// show_card validator (LENS_EXPERIENCE.md §8.1 "what each kind needs", §8.3 steps 1-9). Owner: P1.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests).
// Step 10 (lens unavailable / hidden / blocked) is applied by the lens controller (P2)
// from `CardValidationContext.availability` before sending; the validator returns
// `.notSent(.invalid)` / `.notSent(.duplicate)` only.
//
// Schema lengths are advice to the model; this validator is the authority. Model text is
// untrusted: it is cleaned, cut, stripped of domains, and never becomes a memory fact
// (kind `memory` renders the store's text, T6).
//
// The height fit here assumes no note row under the card: a status note is drop step 0 at
// send time (HeightEstimator.fit, applied by P2), so it never costs the card content. The lift
// from Lens position is applied.

import Foundation

/// Where a fact card's number may come from (BIG_ROUND_PLAN §2 (3): "never invented", the same
/// rule as figure): the latest quick / search result text and the wearer's own words. Built by the
/// ToolRouter delegate (owner V); `nil` evidence means no number can be checked, so a fact card
/// with a digit is refused.
struct CardEvidence: Equatable, Sendable {
    /// Result answers, facts and the wearer's latest words (plain text; only numbers are read).
    var texts: [String] = []
    /// Track cal (C3): UNSURE results' texts. A fact number found only here goes up as a guide (Patch M2 V9's marks: "≈"
    /// on a single value, " · guide" on the label), and only when it carries a currency or a unit.
    var unsureTexts: [String] = []

    init(texts: [String] = [], unsureTexts: [String] = []) {
        self.texts = texts
        self.unsureTexts = unsureTexts
    }

    /// Every number in the evidence, as exact decimals.
    var numbers: [Decimal] { Self.numbers(in: texts) }
    var unsureNumbers: [Decimal] { Self.numbers(in: unsureTexts) }

    static func numbers(in texts: [String]) -> [Decimal] {
        texts.flatMap { ArithmeticCheck.numberTokens(in: $0).compactMap(\.value) }.map { $0 < 0 ? -$0 : $0 }
    }
}

enum CardValidator {
    /// Fact card limits (BIG_ROUND_PLAN §2 (3)): the value is never cut; the label is cut at a word.
    static let factValueLimit = 12
    static let factMaxWords = 3
    static let factLabelLimit = LensBudget.line

    /// Validates and normalises model arguments into a frame-ready card (§8.3 steps 1-9).
    /// Without evidence a fact card that states a number is refused (nothing to check it against).
    static func validate(_ args: ShowCardArgs, context: CardValidationContext) -> CardValidationOutcome {
        validate(args, context: context, evidence: nil)
    }

    /// Same, with the evidence a fact card's numbers must come from.
    static func validate(_ args: ShowCardArgs, context: CardValidationContext, evidence: CardEvidence?) -> CardValidationOutcome {
        validate(args, context: context, evidence: evidence, reply: nil)
    }

    /// Patch M4 (SPEC §3.2): same, with the spoken reply of the response that called show_card (its output
    /// transcript so far). A `points` row that is a caption of it (>= 3 consecutive reply words and longer than 28
    /// characters, measured on the model's raw text) is refused. nil = no reply known (nothing is refused for it).
    static func validate(_ args: ShowCardArgs, context: CardValidationContext, evidence: CardEvidence?,
                         reply: String?) -> CardValidationOutcome {
        validateDetailed(args, context: context, evidence: evidence, reply: reply).outcome
    }

    /// Track cal (C3): the outcome plus why a card was refused (`CardRefusal`: logged as `card_refused_detail`, its note
    /// goes back to the model) and what was normalised on the way (`card_normalised`).
    static func validateDetailed(_ args: ShowCardArgs, context: CardValidationContext, evidence: CardEvidence?,
                                 reply: String?) -> CardValidation {
        func refuse(_ r: CardRefusal) -> CardValidation { CardValidation(outcome: .notSent(.invalid), refusal: r) }
        guard let requested = ShowCardKind(rawValue: args.kind) else { return refuse(.unknownKind) }
        if requested == .points { return validatePoints(args, context: context, reply: reply) }
        var w = Work(context: context)

        // Steps 2-3 for every model-authored field: clean, strip domains (cut happens per kind).
        let title = w.model(args.title, path: "title")
        let lines = (args.lines ?? []).enumerated().map { w.model($0.element, path: "lines[\($0.offset)]") }
        let items = (args.items ?? []).enumerated().map { w.model($0.element, path: "items[\($0.offset)]") }
        let rows = (args.rows ?? []).enumerated().map { i, r in
            CompareRow(label: w.model(r.label, path: "rows[\(i)].label"), value: w.model(r.value, path: "rows[\(i)].value"))
        }
        let steps = (args.steps ?? []).enumerated().map { i, s in
            StepItem(doText: w.model(s.do, path: "steps[\(i)].do"), expect: s.expect.map { w.model($0, path: "steps[\(i)].expect") })
        }

        // Step 4: resolve source ids against the latest search (unknown ids dropped).
        let sourceDomains = resolveSources(args.sourceIds ?? [], context: context)
        // Step 5: resolve memory ids against the store.
        let memoryHits = (args.memoryIds ?? []).compactMap { id in context.memory.first { $0.id == id } }

        // Step 1 (+ 6, 7): build per kind, downgrading when a required field is missing.
        var pages: [LensContent]
        var kind = requested
        switch requested {
        case .points:
            // Patch M4: handled by `validatePoints` above (never reaches here).
            return refuse(.pointsRows)
        case .answer:
            guard let c = w.answer(title: title, lines: lines) else { return refuse(.answerEmpty) }
            pages = [c]
        case .figure:
            if let caption = lines.first, !caption.isEmpty, let c = w.figure(title: title, caption: caption, expression: args.expression) {
                pages = [c]
            } else {
                w.trimmed.append("lines[0]")
                kind = .answer
                guard let c = w.answer(title: title, lines: []) else { return refuse(.answerEmpty) }
                pages = [c]
            }
        case .compare:
            if let c = w.compare(topic: title, rows: rows, pick: args.pick) {
                pages = [c]
            } else {
                // Responsive round 2 (S1031 finding 3): a comparison left with fewer than 2 rows is refused with its limits
                // (`CardRefusal.compareRowsNote`), never shown as an answer card that lost its values (13:28:56: a heading
                // and sources only). One row sent stays an answer card with its "label · value" line, while that shows.
                let usable = rows.filter { !$0.label.isEmpty && !$0.value.isEmpty }
                guard usable.count < 2 else { return refuse(.compareRows) }
                kind = .answer
                let fallback = usable.map { "\($0.label) · \($0.value)" }
                guard let c = w.answer(title: title, lines: fallback), case .answer(let hero, let shown, _) = c,
                      !shown.isEmpty || fallback.contains(hero) else { return refuse(.compareRows) }
                pages = [c]
            }
        case .list:
            guard let p = w.list(topic: title, items: items) else { return refuse(.listEmpty) }
            pages = p
        case .checklist:
            if let p = w.checklist(items: items) {
                pages = p
            } else {
                kind = .list
                guard let p = w.list(topic: title, items: items) else { return refuse(.listEmpty) }
                pages = p
            }
        case .steps:
            if let p = w.steps(steps) {
                pages = p
            } else {
                kind = .answer
                let first = steps.first.map { [$0.doText] } ?? []
                guard let c = w.answer(title: title, lines: first) else { return refuse(.answerEmpty) }
                pages = [c]
            }
        case .sources:
            let domains = sourceDomains.compactMap { LensText.visibleLength($0) <= LensBudget.iconLine ? $0 : nil }
            guard !domains.isEmpty else { return refuse(.sourcesNone) }
            if domains.count < sourceDomains.count { w.trimmed.append("source_ids") }
            pages = [.sources(domains: Array(domains.prefix(LensBudget.maxRows)), checkedAt: checkedAt(context))]
        case .memory:
            guard !memoryHits.isEmpty else { return refuse(.memoryNone) }
            pages = memoryHits.prefix(LensBudget.maxRows).enumerated().map { i, item in
                if LensFrames.lensFact(item.fact).cut { w.trimmed.append("memory_ids[\(i)].fact") }
                return LensFrames.memoryCardContent(.recalled, fact: item.fact,
                                                    meta: LensFrames.savedLabel(item.savedAt, locale: context.locale,
                                                                                timeZone: context.timeZone))
            }
        case .fact:
            // BIG_ROUND_PLAN §2 (3): one big value (never cut, never invented), a short label.
            let label = w.model(args.label ?? lines.first ?? "", path: args.label == nil ? "lines[0]" : "label")
            switch w.fact(value: title, label: label, evidence: evidence) {
            case .reject(let r):
                return refuse(r)
            case .card(let c):
                pages = [c]
            case .noLabel(let value):
                // A value with nothing saying what it is: an answer card with the value as its hero.
                w.trimmed.append("label")
                kind = .answer
                guard let c = w.answer(title: value, lines: []) else { return refuse(.answerEmpty) }
                pages = [c]
            }
        case .choices:
            // Build A A21 (BUILD_A_PLAN D9): 2-4 options, each <= 20 visible characters, never cut (an
            // option is a value: refused instead, so the model says them). The prompt is the title,
            // cut at a word. `flagChoiceButtons` is applied by the lens controller (refused when off).
            let options = (args.options ?? []).enumerated().map { w.model($0.element, path: "options[\($0.offset)]") }
            guard let c = w.choices(prompt: title, options: options) else { return refuse(.choicesCount) }
            pages = [c]
        case .chart:
            // CHART_SPEC §6: LensChartValidator is the authority, plus the two integration rules.
            var chartArgs = args.chartArgs
            let rawTakeaway = LensChartTakeaway.rewriteArrows(args.takeaway ?? "")
            let takeaway = w.model(rawTakeaway, path: "takeaway")
            chartArgs.title = title
            chartArgs.takeaway = takeaway
            guard case .success(let v) = LensChartValidator.validate(chartArgs) else { return refuse(.chart) }
            w.trimmed += v.trimmed
            if LensChartTakeaway.wouldCutANumber(takeaway) {
                // A number is never cut (LX §5.1): the text fallback, with the topic as its hero.
                w.trimmed.append("takeaway")
                let fallback = LensChartFallback.content(for: v.spec)
                if case .answer(_, let l, _) = fallback {
                    guard let hero = LensText.fit(v.spec.title, limit: LensBudget.title)?.text, !hero.isEmpty
                    else { return refuse(.chart) }
                    kind = .answer
                    pages = [.answer(hero: hero, lines: l, provenance: nil)]
                } else {
                    kind = .compare
                    pages = [fallback]
                }
            } else {
                // The caption must agree with its own chart, or the card is refused.
                guard LensChartTakeaway.numbersMatchSeries(v.spec) else { return refuse(.chart) }
                pages = [.chart(v.spec)]
            }
        }

        // Provenance on answer / compare / figure: the memory disclosure wins (T6, cannot be
        // removed); else sources. List, checklist and steps have no provenance slot: a card of
        // those kinds built from a remembered fact is shown as an answer card that carries the
        // disclosure (T6: recalled memory is always labelled), and the rest is reported trimmed.
        let disclosure = memoryDisclosure(pages: pages, memoryHits: memoryHits, context: context)
        if disclosure != nil, [.list, .checklist, .steps].contains(kind) {
            let texts: [String]
            let prefix: String
            if kind == .steps { texts = steps.map(\.doText); prefix = "steps" } else { texts = items; prefix = "items" }
            guard let c = w.disclosedAnswer(title: title, texts: texts, pathPrefix: prefix) else { return refuse(.answerEmpty) }
            kind = .answer
            pages = [c]
        }
        let factSource = factSourceName(args.sourceIds ?? [], context: context)
        pages = pages.map { attachProvenance($0, disclosure: disclosure, sourceDomains: sourceDomains, factSource: factSource) }

        // Step 8 + §3.4 step 5: height fit and the 110-character cap, per page.
        let lift = context.lensPosition.lift
        let hasSources = !sourceDomains.isEmpty
        var fitted: [LensContent] = []
        var fitTrimmed: [String] = []
        var listPageTooTall = false
        for (i, page) in pages.enumerated() {
            // Lens v2 (no 110-character cap): the v2 composer fits each frame at send
            // time with its own budget (Lens/LensV2Model.swift); the v1 height fit and cap do not apply.
            if context.lensV2 {
                fitted.append(page)
                continue
            }
            let prefix = pages.count > 1 ? pagePrefix(kind, i) : ""
            let frame = LensFrames.card(id: "validate", page,
                                        rail: LensFrames.restingRail(for: page, hasSources: hasSources), lift: lift)
            let fit = HeightEstimator.fit(frame)
            if kind == .list, fit.dropped.contains("items[2]") { listPageTooTall = true }
            let capped = capCharacters(fit.frame.content ?? page)
            fitTrimmed += (fit.dropped + capped.dropped).map { prefix + $0 }
            fitted.append(capped.content)
        }
        // A list page too tall for 3 items re-pages at 2 per page: the third item goes to the next
        // page (§2.4 drop 4), so it is not reported as dropped.
        if listPageTooTall, let repaged = w.list(topic: title, items: items, pageSize: 2) {
            fitted = repaged
            fitTrimmed.removeAll { $0.hasSuffix("items[2]") }
        }
        w.trimmed += fitTrimmed

        guard let first = fitted.first else { return refuse(.answerEmpty) }

        // Step 9: duplicate of the current card within 5 s.
        let signature = signatureOf(first)
        if let current = context.currentCardSignature, current == signature,
           let at = context.currentCardSentAt, context.now - at < LensTiming.duplicateWindow {
            return CardValidation(outcome: .notSent(.duplicate), refusal: nil, normalised: w.normalised)
        }

        var trimmed: [String] = []
        for t in w.trimmed where !trimmed.contains(t) { trimmed.append(t) }
        var card = ValidatedCard(kind: kind, content: first, pages: fitted, trimmed: trimmed,
                                 sourceTextRemoved: w.sourceTextRemoved, correctedHero: w.correctedHero,
                                 signature: signature, visibleCharacters: visibleCharacters(first))
        // Patch M4 (SPEC §3.4): the answer type, for the lens composer and the text log. A model card is `.tool`.
        card.visual = visualKind(kind)
        return CardValidation(outcome: .valid(card), refusal: nil, normalised: w.normalised)
    }

    /// Patch M4: the answer type of a validated show_card kind (nil = a plain answer card).
    static func visualKind(_ kind: ShowCardKind) -> VisualKind? {
        switch kind {
        case .fact, .figure: return .fact
        case .compare: return .comparison
        case .list, .checklist: return .list
        case .steps: return .steps
        case .points: return .points
        case .answer, .sources, .memory, .chart, .choices: return nil
        }
    }

    // MARK: Patch M4 `points` (SPEC §3.2)

    /// `show_card kind:points`: a title (<= `VisualLimits.title`) and 2-4 short rows, each `label` (<= 16) + `value`
    /// (<= 10, never cut) or one fragment (<= 28, `value` ""). Refused: a filler opener anywhere ("I'll", "Let me",
    /// "Sure,", "Checking"), or fewer than 2 usable rows. A caption-like row (`PointsRules.isCaption`) or a value
    /// that does not fit is dropped. The label is shortened (cut at a word) before anything else; a value is never
    /// cut. The source line is "Aster" (drawn by the composer); the card is the voice model's own assertion
    /// (`origin = .points`, never remembered as `recent` / `last` / `kept`).
    static func validatePoints(_ args: ShowCardArgs, context: CardValidationContext, reply: String?) -> CardValidation {
        func refuse(_ r: CardRefusal) -> CardValidation { CardValidation(outcome: .notSent(.invalid), refusal: r) }
        var w = Work(context: context)
        let rawTitle = w.model(args.title, path: "title")
        let rawRows = (args.rows ?? []).enumerated().map { i, r in
            VisualRow(label: w.model(r.label, path: "rows[\(i)].label"), value: w.model(r.value, path: "rows[\(i)].value"))
        }
        // Filler is refused outright: the card would be a caption of Aster's speech, not information.
        if PointsRules.isFiller(rawTitle) || rawRows.contains(where: { PointsRules.isFiller($0.label) || PointsRules.isFiller($0.value) }) {
            return refuse(.pointsFiller)
        }
        guard !rawTitle.isEmpty, let title = w.cut(rawTitle, VisualLimits.title, path: "title") else { return refuse(.pointsTitle) }
        var rows: [VisualRow] = []
        for (i, r) in rawRows.enumerated() {
            if rows.count == VisualLimits.pointsMaxRows { w.trimmed.append("rows[\(i)]"); continue }
            let text = r.value.isEmpty ? r.label : r.label + " " + r.value
            if let reply, PointsRules.isCaption(text, of: reply) { w.trimmed.append("rows[\(i)]"); continue }
            guard let row = PointsRules.fit(r) else { w.trimmed.append("rows[\(i)]"); continue }
            if row.label != r.label { w.trimmed.append("rows[\(i)].label") }
            rows.append(row)
        }
        guard rows.count >= VisualLimits.pointsMinRows else { return refuse(.pointsRows) }
        var content = LensContent.points(title: title, rows: rows)
        if !context.lensV2 {
            // v1: drop trailing rows (never below 2) until the 110-character cap holds.
            while visibleCharacters(content) > LensBudget.card, rows.count > VisualLimits.pointsMinRows {
                w.trimmed.append("rows[\(rows.count - 1)]")
                rows.removeLast()
                content = .points(title: title, rows: rows)
            }
        }
        let signature = signatureOf(content)
        if let current = context.currentCardSignature, current == signature,
           let at = context.currentCardSentAt, context.now - at < LensTiming.duplicateWindow {
            return CardValidation(outcome: .notSent(.duplicate), refusal: nil)
        }
        var trimmed: [String] = []
        for t in w.trimmed where !trimmed.contains(t) { trimmed.append(t) }
        var card = ValidatedCard(kind: .points, content: content, pages: [content], trimmed: trimmed,
                                 sourceTextRemoved: w.sourceTextRemoved, correctedHero: nil, signature: signature,
                                 visibleCharacters: visibleCharacters(content))
        card.origin = .points
        card.visual = .points
        return CardValidation(outcome: .valid(card), refusal: nil)
    }

    /// Stable signature of a card's visible content (duplicate rule, §8.3 step 9).
    static func signatureOf(_ content: LensContent) -> String {
        String(describing: content)
    }

    // MARK: Visible characters (§3.4 step 5)

    /// Visible characters on the lens for one content, excluding the rail and button labels.
    static func visibleCharacters(_ content: LensContent) -> Int {
        let v = LensText.visibleLength
        switch content {
        case .points(let title, let rows):
            return v(title) + rows.reduce(0) { $0 + v($1.label) + v($1.value) }
        case .place(let place, let prov):
            return v(place.name) + place.rows.reduce(0) { $0 + v($1.label) + v($1.value) } + (prov.map { v($0.text) } ?? 0)
        case .pictureView:
            // Full-screen / zoom views carry no text (SPEC §4.3).
            return 0
        case .answer(let hero, let lines, let prov):
            return v(hero) + lines.reduce(0) { $0 + v($1) } + (prov.map { v($0.text) } ?? 0)
        case .figure(let value, let caption, let prov):
            return v(value) + v(caption) + v(prov.text)
        case .compare(let topic, let rows, _, let prov):
            return v(topic) + rows.reduce(0) { $0 + v($1.label) + v($1.value) } + (prov.map { v($0.text) } ?? 0)
        case .list(let topic, let page, let items):
            return v(topic) + (page.map(v) ?? 0) + items.reduce(0) { $0 + v($1) }
        case .checklist(let current, let next, let done, let total):
            return v(current) + (next.map { v("Then: \($0)") } ?? 0) + v("\(done) of \(total) done")
        case .step(let n, let total, let item):
            return v("Step \(n) of \(total)") + v(item.doText) + (item.expect.map(v) ?? 0)
        case .sources(let domains, let checkedAt):
            return v("Sources · checked \(checkedAt)") + domains.reduce(0) { $0 + v($1) }
        case .memory(let header, let fact, let meta):
            return v(header.text) + v(fact) + (meta.map(v) ?? 0)
        case .working(let text), .looking(let text):
            return v(text)
        case .problem(_, let fact, let wayOut):
            return v(fact) + v(wayOut)
        case .nonceTest(let code):
            return v("Lens test \(code)") + v("Pinch to confirm")
        case .pairingCode:
            return LensPlateLayout.strings(for: content).reduce(0) { $0 + v($1) }
        case .fact(let value, let label, let prov, _):
            return v(value) + v(label) + (prov.map { v($0.text) } ?? 0)
        case .chart(let spec):
            // The bitmap's own labels are drawn by the phone; the lens text is title + takeaway.
            return v(spec.title) + v(spec.takeaway)
        case .pairingApprove:
            return LensPlateLayout.strings(for: content).reduce(0) { $0 + v($1) }
        case .choices(let prompt, let options, _):
            return v(prompt) + options.reduce(0) { $0 + v($1) }
        case .activity(let lines):
            return lines.reduce(0) { $0 + v($1.text) }
        // Patch A2 P3: an app-owned picture card shows its caption and the source line.
        case .picture(let caption, let source, _, let index, let total):
            return v(caption) + v(PictureSources.sourceLine(source, index: index, of: total))
        // Track cal: the calendar frame is counted as its short v1 list (the v2 composer fits the real frame).
        case .agenda:
            return visibleCharacters(content.legacyEquivalent)
        // Wave 2 leave-now: the leave card is counted as its legacy answer (the v2 composer fits the real frame).
        case .leave:
            return visibleCharacters(content.legacyEquivalent)
        // Wave 2 capture: the capture card is counted as its legacy form (the v2 composer fits the real frame).
        case .capture:
            return visibleCharacters(content.legacyEquivalent)
        }
    }

    /// Drops fields in the §2.4 order until the card is <= 110 visible characters.
    static func capCharacters(_ content: LensContent) -> (content: LensContent, dropped: [String]) {
        var c = content
        var dropped: [String] = []
        func over() -> Bool { visibleCharacters(c) > LensBudget.card }
        if over(), case .answer(let h, let l, let p?) = c, !p.isMemoryDisclosure {
            c = .answer(hero: h, lines: l, provenance: nil); dropped.append("provenance")
        }
        if over(), case .compare(let t, let r, let pk, let p?) = c, !p.isMemoryDisclosure {
            c = .compare(topic: t, rows: r, pick: pk, provenance: nil); dropped.append("provenance")
        }
        if over(), case .answer(let h, let l, let p) = c, l.count > 1 {
            c = .answer(hero: h, lines: Array(l.prefix(1)), provenance: p); dropped.append("lines[1]")
        }
        if over(), case .step(let n, let t, let item) = c, item.expect != nil {
            c = .step(n: n, of: t, item: StepItem(doText: item.doText, expect: nil)); dropped.append("expect")
        }
        if over(), case .compare(let t, var r, let pk, let p) = c, r.count > 2,
           let idx = r.indices.last(where: { $0 != pk }) {
            r.remove(at: idx)
            c = .compare(topic: t, rows: r, pick: pk.map { $0 > idx ? $0 - 1 : $0 }, provenance: p); dropped.append("rows[\(idx)]")
        }
        if over(), case .list(let t, let pg, let items) = c, items.count > 2 {
            c = .list(topic: t, page: pg, items: Array(items.prefix(2))); dropped.append("items[2]")
        }
        if over(), case .sources(let d, let at) = c, d.count > 2 {
            c = .sources(domains: Array(d.prefix(2)), checkedAt: at); dropped.append("domains[2]")
        }
        if over(), case .answer(let h, let l, let p) = c, !l.isEmpty {
            c = .answer(hero: h, lines: [], provenance: p); dropped.append("lines[0]")
        }
        return (c, dropped)
    }

    // MARK: Sources, memory, provenance

    static func resolveSources(_ ids: [String], context: CardValidationContext) -> [String] {
        var out: [String] = []
        for id in ids.prefix(LensBudget.maxRows) {
            guard let s = context.sources.first(where: { $0.id == id }) else { continue }
            let d = LensText.registrableDomain(s.domain.isEmpty ? s.url : s.domain)
            if !d.isEmpty, !out.contains(d) { out.append(d) }
        }
        return out
    }

    static func checkedAt(_ context: CardValidationContext) -> String {
        guard let at = context.sourcesCheckedAt else { return "earlier" }
        return LensFrames.clockTime(at, uses24Hour: context.uses24HourClock, locale: context.locale, timeZone: context.timeZone)
    }

    /// `✎ From your note · <date>` when the model passed memory ids, or when the card text
    /// overlaps an injected MEMORY item by >= 60 % (§5.8). nil for kind memory (the card IS the note).
    static func memoryDisclosure(pages: [LensContent], memoryHits: [MemoryItem], context: CardValidationContext) -> LensProvenance? {
        guard let first = pages.first else { return nil }
        if case .memory = first { return nil }
        let item: MemoryItem?
        if let hit = memoryHits.first {
            item = hit
        } else {
            let injected = context.memory.filter { context.injectedMemoryIds.contains($0.id) }
            let text = pages.map(cardText).joined(separator: " ")
            item = injected.first { overlap(card: text, fact: $0.fact) >= 0.6 }
        }
        guard let item else { return nil }
        guard let date = item.savedAt else {
            return LensProvenance(glyph: .pencil, text: "From your note", isMemoryDisclosure: true)
        }
        return .memory(LensFrames.shortDate(date, locale: context.locale, timeZone: context.timeZone))
    }

    /// Share of the fact's words that appear in the card text (case- and punctuation-insensitive).
    static func overlap(card: String, fact: String) -> Double {
        let factWords = words(fact)
        guard !factWords.isEmpty else { return 0 }
        let cardWords = Set(words(card))
        let hits = factWords.filter { cardWords.contains($0) }.count
        return Double(hits) / Double(factWords.count)
    }

    private static func words(_ s: String) -> [String] {
        s.lowercased()
            .split(whereSeparator: { !($0.isLetter || $0.isNumber) })
            .map(String.init)
            .filter { $0.count >= 2 || $0.first?.isNumber == true }
    }

    private static func cardText(_ c: LensContent) -> String {
        switch c {
        case .answer(let h, let l, _): return ([h] + l).joined(separator: " ")
        case .figure(let v, let cap, _): return "\(v) \(cap)"
        case .compare(let t, let r, _, _): return ([t] + r.map { "\($0.label) \($0.value)" }).joined(separator: " ")
        case .list(let t, _, let i): return ([t] + i).joined(separator: " ")
        case .checklist(let cur, let n, _, _): return [cur, n ?? ""].joined(separator: " ")
        case .step(_, _, let item): return [item.doText, item.expect ?? ""].joined(separator: " ")
        case .fact(let v, let l, _, _): return "\(v) \(l)"
        default: return ""
        }
    }

    /// The source name for a fact card (BIG_ROUND_PLAN §5 V task 1): the first resolved source's
    /// title (or its site-name segment, "Flat White | Pret A Manger" -> "Pret A Manger") when it fits
    /// one provenance line, else its registrable domain. Web text is cleaned and stripped of domains.
    static func factSourceName(_ ids: [String], context: CardValidationContext) -> String? {
        guard let id = factSourceId(ids, context: context),
              let s = context.sources.first(where: { $0.id == id }) else { return nil }
        let domain = LensText.registrableDomain(s.domain.isEmpty ? s.url : s.domain)
        return sourceName(title: s.title, fallback: domain)
    }

    /// The id of the source a fact card names (the first cited id that resolves). The card's
    /// picture may come only from this source (review fix: never another site's image).
    static func factSourceId(_ ids: [String], context: CardValidationContext) -> String? {
        ids.prefix(LensBudget.maxRows).first { id in context.sources.contains { $0.id == id } }
    }

    /// A short source name from a page title, else `fallback`. Shared with the quick fact card.
    static func sourceName(title: String, fallback: String?) -> String? {
        let limit = LensBudget.iconLine
        func usable(_ t: String) -> String? {
            let c = LensText.clean(LensText.stripDomains(LensText.clean(t)).text)
            guard !c.isEmpty, LensText.visibleLength(c) <= limit else { return nil }
            return c
        }
        if let whole = usable(title) { return whole }
        for sep in [" | ", " - ", " – ", " — ", " · ", ": "] where title.contains(sep) {
            let parts = title.components(separatedBy: sep)
            if let last = parts.last, let name = usable(last) { return name }
            if let first = parts.first, let name = usable(first) { return name }
        }
        guard let fallback, !fallback.isEmpty, LensText.visibleLength(fallback) <= limit else { return nil }
        return fallback
    }

    private static func attachProvenance(_ c: LensContent, disclosure: LensProvenance?, sourceDomains: [String],
                                         factSource: String?) -> LensContent {
        let sources = sourceDomains.first.map {
            LensProvenance.sources(LensText.cutAtWord($0, limit: LensBudget.meta - 4).text, more: sourceDomains.count - 1)
        }
        switch c {
        case .fact(let v, let l, _, let image):
            // The memory disclosure wins (T6); else the source name; else nothing (never invented).
            return .fact(value: v, label: l, provenance: disclosure ?? factSource.map { .sources($0, more: 0) }, image: image)
        case .answer(let h, let l, _):
            return .answer(hero: h, lines: l, provenance: disclosure ?? sources)
        case .compare(let t, let r, let pk, _):
            return .compare(topic: t, rows: r, pick: pk, provenance: disclosure ?? sources)
        case .figure(let v, let cap, let prov):
            // A figure keeps its checked / Estimate line unless the figure came from a note:
            // then the memory disclosure takes that slot (T6 outranks the §5.2 line).
            return .figure(value: v, caption: cap, provenance: disclosure ?? prov)
        default:
            // List, checklist and steps never reach here with a disclosure (downgraded above).
            return c
        }
    }

    private static func pagePrefix(_ kind: ShowCardKind, _ i: Int) -> String {
        switch kind {
        case .steps: return "steps[\(i)]."
        case .checklist: return "items[\(i)]."
        case .memory: return "memory_ids[\(i)]."
        default: return "pages[\(i)]."
        }
    }

    // MARK: Per-kind work

    private struct Work {
        let context: CardValidationContext
        var trimmed: [String] = []
        var sourceTextRemoved = false
        var correctedHero: String?
        /// Track cal (C3): what the fact rules normalised ("value_split", "value_guide"), for `card_normalised`.
        var normalised: [String] = []

        init(context: CardValidationContext) { self.context = context }

        /// Clean + strip domains (§8.3 steps 2-3). A field emptied by the strip is reported.
        mutating func model(_ text: String, path: String) -> String {
            let cleaned = LensText.clean(text)
            let stripped = LensText.stripDomains(cleaned)
            if stripped.removed {
                sourceTextRemoved = true
                if stripped.text.isEmpty { trimmed.append(path) }
            }
            return LensText.clean(stripped.text)
        }

        /// Cut to a limit; nil (and reported) when the field must be dropped (§3.4 rule 3).
        mutating func cut(_ text: String, _ limit: Int, path: String) -> String? {
            guard !text.isEmpty else { return nil }
            guard let r = LensText.fit(text, limit: limit) else { trimmed.append(path); return nil }
            if r.didCut { trimmed.append(path) }
            return r.text.isEmpty ? nil : r.text
        }

        /// Cut to a character limit AND a number of wrapped lines (word wrap can need more lines
        /// than characters / cpl suggests): `do` is <= 40 characters on <= 2 heading lines (§5.6).
        mutating func cutToLines(_ text: String, _ limit: Int, cpl: Int, maxLines: Int, path: String) -> String? {
            guard var out = cut(text, limit, path: path) else { return nil }
            var l = limit
            while HeightEstimator.lines(out, cpl: cpl) > maxLines {
                l -= 1
                guard l > 1, let r = LensText.fit(text, limit: l) else { trimmed.append(path); return nil }
                out = r.text
                if !trimmed.contains(path) { trimmed.append(path) }
            }
            return out
        }

        mutating func answer(title: String, lines: [String]) -> LensContent? {
            var hero = cut(title, LensBudget.title, path: "title")
            var rest = lines
            // A hero that cannot be cut safely is replaced by a shorter model field (§5.1).
            if hero == nil, let i = rest.firstIndex(where: { !$0.isEmpty && LensText.visibleLength($0) <= LensBudget.title }) {
                hero = rest.remove(at: i)
            }
            guard let hero else { return nil }
            var out: [String] = []
            for (i, l) in rest.enumerated() {
                if out.count == LensBudget.maxLines { trimmed.append("lines[\(i)]"); continue }
                if let c = cut(l, LensBudget.line, path: "lines[\(i)]") { out.append(c) }
            }
            return .answer(hero: hero, lines: out, provenance: nil)
        }

        /// An answer card standing in for a list / checklist / steps card built from a remembered
        /// fact: hero = the title (or the first item), up to two items as lines.
        mutating func disclosedAnswer(title: String, texts: [String], pathPrefix: String) -> LensContent? {
            var rest = Array(texts.enumerated())
            var hero = cut(title, LensBudget.title, path: "title")
            if hero == nil, let first = rest.first {
                rest.removeFirst()
                hero = cut(first.element, LensBudget.title, path: "\(pathPrefix)[\(first.offset)]")
            }
            guard let hero else { return nil }
            var out: [String] = []
            for (i, text) in rest {
                if out.count == LensBudget.maxLines { trimmed.append("\(pathPrefix)[\(i)]"); continue }
                if let c = cut(text, LensBudget.line, path: "\(pathPrefix)[\(i)]") { out.append(c) }
            }
            return .answer(hero: hero, lines: out, provenance: nil)
        }

        mutating func figure(title: String, caption: String, expression: String?) -> LensContent? {
            guard let cap = cut(caption, LensBudget.line, path: "lines[0]") else { return nil }
            var hero = title
            var prov = LensProvenance.estimate
            var differs = false
            if let expression, let value = ArithmeticCheck.evaluate(expression) {
                prov = .checked
                let checked = ArithmeticCheck.hero(replacingValueIn: title, with: value, locale: context.locale)
                differs = checked.differs
                hero = checked.hero
            }
            guard let h = cut(hero, LensBudget.title, path: "title") else { return nil }
            if differs { correctedHero = h }
            return .figure(value: h, caption: cap, provenance: prov)
        }

        enum FactBuild { case card(LensContent), noLabel(value: String), reject(CardRefusal) }

        /// The fact rules (BIG_ROUND_PLAN §2 (3)): `value` <= 12 visible characters, a digit or at
        /// most 3 words, never cut (too long = refused); every number in it must appear in the
        /// evidence (a result or the wearer's words); `label` <= 26, cut at a word.
        /// Track cal (C3, Critique M12): a value with digits over the budget keeps its number with its qualifier and
        /// the other words go to the front of the label (`FactValueShape`); a number found only in an UNSURE result is
        /// shown as a guide ("≈" + " · guide"), and only with a currency or a unit. A number in no evidence is refused.
        mutating func fact(value rawValue: String, label rawLabel: String, evidence: CardEvidence?) -> FactBuild {
            let shaped: FactValueShape.Shaped
            switch FactValueShape.shape(rawValue) {
            case .failure(let r): return .reject(r)
            case .success(let s): shaped = s
            }
            var value = shaped.value
            var label = FactValueShape.label(prefix: shaped.labelPrefix, model: rawLabel)
            if value != rawValue {
                trimmed.append("value")
                normalised.append("value_split")
            }
            let tokens = ArithmeticCheck.numberTokens(in: value)
            var guide = false
            if !tokens.isEmpty {
                guard let evidence else { return .reject(.numberUnchecked) }
                let known = evidence.numbers
                let unsure = evidence.unsureNumbers
                for t in tokens {
                    guard let n = t.value else { return .reject(.numberUnparsed) }
                    let magnitude = n < 0 ? -n : n
                    if known.contains(magnitude) { continue }
                    guard unsure.contains(magnitude), FactValueShape.hasCurrencyOrUnit(value) else { return .reject(.numberUnchecked) }
                    guide = true
                }
            }
            if guide {
                value = FactValueShape.approximate(value)
                label = FactValueShape.guideLabel(label)
                normalised.append("value_guide")
            }
            guard !label.isEmpty else { return .noLabel(value: value) }
            let shown: String
            if let r = LensText.fit(label, limit: CardValidator.factLabelLimit) {
                if r.didCut { trimmed.append("label") }
                shown = r.text
            } else {
                // A number would be cut: the label goes, and the value stands alone as an answer.
                return .noLabel(value: value)
            }
            guard !shown.isEmpty else { return .noLabel(value: value) }
            return .card(.fact(value: value, label: shown, provenance: nil, image: nil))
        }

        /// Choices (A21): 2-4 non-empty options <= 20 visible characters, no duplicates; the prompt is
        /// cut to one body budget (it may be empty: the voice asked the question).
        mutating func choices(prompt: String, options: [String]) -> LensContent? {
            guard (LensChoices.minOptions...LensChoices.maxOptions).contains(options.count) else { return nil }
            for o in options where o.isEmpty || LensText.visibleLength(o) > LensChoices.optionLimit { return nil }
            guard Set(options.map { $0.lowercased() }).count == options.count else { return nil }
            let p = prompt.isEmpty ? "" : (cut(prompt, LensBudget.line, path: "title") ?? "")
            return .choices(prompt: p, options: options, page: 0)
        }

        mutating func compare(topic: String, rows: [CompareRow], pick: Int?) -> LensContent? {
            var kept: [CompareRow] = []
            var newPick: Int?
            // Fix-up (the skeptic, finding 3): what the title shows, so a value's label words it repeats go unmarked.
            let shownTitle = LensText.fit(topic, limit: LensBudget.meta)?.text ?? ""
            for (i, r) in rows.enumerated() {
                if kept.count == LensBudget.maxRows { trimmed.append("rows[\(i)]"); continue }
                guard let label = cut(r.label, LensBudget.rowLabel, path: "rows[\(i)].label") else {
                    trimmed.append("rows[\(i)]"); continue
                }
                let room = min(LensBudget.rowValue, LensBudget.rowTotal - LensText.visibleLength(label))
                // Responsive round 2 (S1031 finding 3): an over-long value is shortened at a word or number boundary
                // (`CompareRowValue`), so the row stays; only a value no boundary fits goes with its row.
                guard !r.value.isEmpty else { trimmed.append("rows[\(i)]"); continue }
                guard let value = CompareRowValue.shorten(r.value, room: room, shown: [label, shownTitle]) else {
                    trimmed.append("rows[\(i)].value")
                    trimmed.append("rows[\(i)]")
                    continue
                }
                if value != LensText.clean(r.value) { trimmed.append("rows[\(i)].value") }
                if pick == i { newPick = kept.count }
                kept.append(CompareRow(label: label, value: value))
            }
            guard kept.count >= 2 else { return nil }
            let t = cut(topic, LensBudget.meta, path: "title") ?? ""
            return .compare(topic: t, rows: kept, pick: newPick, provenance: nil)
        }

        mutating func list(topic: String, items: [String], pageSize: Int = LensBudget.listPageSize) -> [LensContent]? {
            var kept: [String] = []
            for (i, it) in items.enumerated() {
                if kept.count == LensBudget.maxListItems { trimmed.append("items[\(i)]"); continue }
                if let c = cut(it, LensBudget.line, path: "items[\(i)]") { kept.append(c) }
            }
            guard !kept.isEmpty else { return nil }
            let t = cut(topic, LensBudget.listTopic, path: "title") ?? ""
            let chunks = stride(from: 0, to: kept.count, by: pageSize).map { Array(kept[$0..<min($0 + pageSize, kept.count)]) }
            return chunks.enumerated().map { i, chunk in
                .list(topic: t, page: chunks.count > 1 ? "\(i + 1) / \(chunks.count)" : nil, items: chunk)
            }
        }

        mutating func checklist(items: [String]) -> [LensContent]? {
            var kept: [String] = []
            for (i, it) in items.enumerated() {
                if kept.count == LensBudget.maxListItems { trimmed.append("items[\(i)]"); continue }
                if let c = cut(it, LensBudget.title, path: "items[\(i)]") { kept.append(c) }
            }
            guard kept.count >= 2 else { return nil }
            return kept.indices.map { i in
                let next = i + 1 < kept.count ? LensText.fit(kept[i + 1], limit: LensBudget.checklistNext)?.text : nil
                return .checklist(current: kept[i], next: next, done: i, total: kept.count)
            }
        }

        mutating func steps(_ steps: [StepItem]) -> [LensContent]? {
            var kept: [StepItem] = []
            for (i, s) in steps.enumerated() {
                if kept.count == LensBudget.maxSteps { trimmed.append("steps[\(i)]"); continue }
                guard let d = cutToLines(s.doText, LensBudget.stepDo, cpl: LensBudget.title, maxLines: 2,
                                         path: "steps[\(i)].do") else { continue }
                let e = s.expect.flatMap { cut($0, LensBudget.stepExpect, path: "steps[\(i)].expect") }
                kept.append(StepItem(doText: d, expect: e))
            }
            guard kept.count >= 2 else { return nil }
            return kept.enumerated().map { .step(n: $0.offset + 1, of: kept.count, item: $0.element) }
        }
    }
}

// MARK: - Patch M4 points rules (SPEC §3.2, §3.7; §9 test 1)

/// Pure rules shared by the `points` validator and the no-speech tests: filler openers, the caption detector, and
/// the row caps (label shortened first, value never cut).
enum PointsRules {
    /// Openers that mark Aster's speech, not information. Matched on the start of the text after straight/curly
    /// apostrophes are unified and case is folded (SPEC §1.1 item 3: "I'll", "I’ll", "Let me", "Sure,", "Checking").
    static let fillerOpeners = ["i'll ", "i will ", "let me ", "let's ", "sure,", "sure.", "sure!", "sure thing", "checking",
                                "i'm checking", "i am checking", "i'm going to ", "i'm looking", "one moment", "hang on",
                                "okay, let me", "ok, let me", "give me a ", "i can check", "i can look"]

    /// Lowercased, curly quotes unified, leading punctuation and spaces dropped.
    static func normalised(_ text: String) -> String {
        var s = text.lowercased()
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .replacingOccurrences(of: "\u{2018}", with: "'")
            .replacingOccurrences(of: "\u{201C}", with: "\"")
            .replacingOccurrences(of: "\u{201D}", with: "\"")
        while let f = s.first, f.isWhitespace || "\"'([-–—…".contains(f) { s.removeFirst() }
        return s
    }

    /// Aster talking about the lens itself (SPEC §1.1 item 3: "…then put them on your lens", "…putting simple info on
    /// your lens"): speech about the display, never information on it.
    static let fillerPhrases = ["on your lens", "on the lens", "to your lens", "onto your lens", "on your display",
                                "separate cards"]

    /// True when `text` opens with a filler opener (or is exactly "Checking"/"Sure"), or talks about the lens.
    static func isFiller(_ text: String) -> Bool {
        let s = normalised(text)
        guard !s.isEmpty else { return false }
        if fillerPhrases.contains(where: { s.contains($0) }) { return true }
        if ["sure", "checking", "okay", "ok", "one moment"].contains(s.trimmingCharacters(in: CharacterSet(charactersIn: ".!…"))) {
            return true
        }
        return fillerOpeners.contains { s.hasPrefix($0) }
    }

    /// Words for the caption check: lowercased letters / digits (apostrophes unified and kept inside a word).
    static func words(_ text: String) -> [String] {
        normalised(text).split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "'") })
            .map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: "'")) }
            .filter { !$0.isEmpty }
    }

    /// The longest run of consecutive words of `text` that also appears, in order and consecutively, in `reply`.
    static func longestSharedRun(_ text: String, _ reply: String) -> Int {
        let a = words(text), b = words(reply)
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        var best = 0
        var prev = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            var cur = [Int](repeating: 0, count: b.count + 1)
            for j in 1...b.count where a[i - 1] == b[j - 1] {
                cur[j] = prev[j - 1] + 1
                best = max(best, cur[j])
            }
            prev = cur
        }
        return best
    }

    /// SPEC §3.2 / §9 test 1: a caption is >= `VisualLimits.captionRunWords` consecutive words of the reply AND
    /// longer than `VisualLimits.captionMinCharacters` visible characters. Short shared phrases ("Km 6–8") are fine.
    static func isCaption(_ text: String, of reply: String) -> Bool {
        LensText.visibleLength(text) > VisualLimits.captionMinCharacters
            && longestSharedRun(text, reply) >= VisualLimits.captionRunWords
    }

    /// One row at the SPEC §3.3 caps, or nil (dropped): label <= 16 cut at a word (never mid-number), value <= 10
    /// never cut; a fragment (value "") <= 28, never cut.
    static func fit(_ row: VisualRow) -> VisualRow? {
        let label = row.label.trimmingCharacters(in: .whitespaces)
        let value = row.value.trimmingCharacters(in: .whitespaces)
        guard !label.isEmpty || !value.isEmpty else { return nil }
        if value.isEmpty || label.isEmpty {
            let fragment = value.isEmpty ? label : value
            guard LensText.visibleLength(fragment) <= VisualLimits.rowFragment else { return nil }
            return VisualRow(label: fragment, value: "")
        }
        guard LensText.visibleLength(value) <= VisualLimits.rowValue else { return nil }
        guard let l = LensText.fit(label, limit: VisualLimits.rowLabel), !l.text.isEmpty else { return nil }
        return VisualRow(label: l.text, value: value)
    }
}

// MARK: - Responsive round 2: a compare row keeps its value (S1031 finding 3)

/// A compare row's value over its room is shortened at a word or number boundary instead of the row being dropped. 27 Oct
/// (S1031, 13:28:56): after a 12-second comparison the model's compare card had two values of about 20 characters each.
/// `LensText.fit` cannot shorten such a value without losing a number, so both rows went, the card fell back to an answer
/// card whose "label · value" lines were cut away too, and the lens showed a heading and sources with none of the values.
/// The first of these that fits the room is used:
/// - the value as it is;
/// - its ranges, hedges and unit words written short, as NumberFirst writes a spoken value ("£4.20 to £4.60" ->
///   "£4.20-£4.60", "about £4" -> "≈£4", "14 degrees" -> "14°"; a range keeps no hedge: it is already approximate);
/// - the value side of a "label · value" text, the row having its own label ("Flat white · £3.95" -> "£3.95"): exactly
///   two parts, the first with no number (a value in the first part, "Small £3.40 · Large £3.95", "4.5 · 2,345 reviews",
///   is never swapped for the second without a mark: it goes through the word cuts below);
/// - whole words with every number kept, the rest behind the ellipsis ("£3.95 for small ones" -> "£3.95…");
/// - whole words through the first number, a later number behind the ellipsis ("£1,299 to £1,499" -> "£1,299…");
/// - fix-up (the skeptic, finding 3): the value from its first number on, when the words before that number are a label
///   (no number, bound, negation, hedge or qualifier among them: "Flat white £3.95"), shortened the same way, with "…" in
///   front unless the card already shows those words (`shown`: the row's label, the card's title): "…£3.95", "£3.95".
/// A word or a number is never cut, nothing is reworded beyond those marks, and a value none of these fit is nil (the row
/// goes, as before). Pure.
enum CompareRowValue {
    /// Single hedge words written as `NumberFirst.approxMark` in front of the number they qualify.
    static let hedges: Set<String> = ["about", "around", "roughly", "approximately", "approx", "circa", "nearly", "almost"]
    /// Words between two numbers that make them one range ("and" only after "between").
    static let rangeJoiners: Set<String> = ["to", "-", "–", "—"]
    /// Words a cut value never ends on ("£3.95 for…" reads as "£3.95…").
    static let danglingEnds: Set<String> = ["a", "an", "the", "for", "of", "to", "at", "in", "on", "per", "with", "and", "or",
                                            "from", "by", "·", "-", "–", "—", "/", "+", "&", "|"]
    /// The separators of a "label · value" text.
    static let labelSeparators = [" · ", ": ", " | ", " – ", " - "]

    /// The value as the row shows it (<= `room` visible characters), or nil when no boundary fits. `shown`: the texts the
    /// card already shows beside it (the row's label, the card's title).
    static func shorten(_ raw: String, room: Int, shown: [String] = []) -> String? {
        let text = LensText.clean(raw)
        guard !text.isEmpty, room > 1 else { return nil }
        if LensText.visibleLength(text) <= room { return text }
        let compact = compacted(text)
        if LensText.visibleLength(compact) <= room { return compact }
        // The row has its own label: the label side of "label · value" is the first to go.
        if let side = valueSide(compact), let shown = shorten(side, room: room) { return shown }
        for keepAll in [true, false] {
            for candidate in [compact, text] {
                if let cut = wordCut(candidate, room: room, keepAllNumbers: keepAll) { return cut }
            }
        }
        // Fix-up (the skeptic, finding 3, 28 Oct): label words before the number with no separator ("Flat white £3.95",
        // "Return £124.50 off-peak", 16 and 23 characters; the server's facts[0] may be 20) go next, so the row stays:
        // marked "…" in front, unless the card already shows them (nothing is lost then). Before, the row went, and with
        // both rows of that shape the comparison was refused (the phone built no card): no values on the lens.
        if let lead = leadingLabel(compact) {
            let onCard = Set(shown.flatMap(Self.keyWords))
            let marked = !Self.keyWords(lead.words.joined(separator: " ")).allSatisfy(onCard.contains)
            if let rest = shorten(lead.rest, room: marked ? room - 1 : room) { return marked ? LensText.ellipsis + rest : rest }
        }
        return nil
    }

    /// Words before a number that change what it means, so they never go as a label's words would (an old price, a
    /// saving, an add-on): with them before the number, the row goes rather than show a different figure.
    static let leadingQualifiers: Set<String> = ["was", "were", "previously", "formerly", "save", "saves", "saving", "off",
                                                 "extra", "plus", "minus", "add", "not", "no", "never", "only"]

    /// The words before the first number of `text` and the text from that number on, when those words are a label: none
    /// holds a number, and no bound ("from", "up to"), negation, hedge or `leadingQualifiers` word is among them. nil when
    /// the text starts with its number.
    static func leadingLabel(_ text: String) -> (words: [String], rest: String)? {
        let words = text.split(separator: " ").map(String.init)
        guard let first = LensText.protectedFlags(words).firstIndex(of: true), first > 0 else { return nil }
        let lead = Array(words[..<first])
        let phrase = keyWords(lead.joined(separator: " ")).joined(separator: " ")
        guard !lead.contains(where: hasNumber), !keyWords(phrase).contains(where: leadingQualifiers.contains),
              !(NumberFirst.bounds + CardFallback.negations + NumberFirst.approximate + Array(hedges))
                .contains(where: { NumberFirst.containsPhrase(phrase, $0) }) else { return nil }
        return (lead, words[first...].joined(separator: " "))
    }

    /// Lowercased words without their punctuation and without articles ("The Flat-white," -> ["flat-white"]).
    static func keyWords(_ text: String) -> [String] {
        text.lowercased().split(whereSeparator: { $0.isWhitespace }).map {
            $0.trimmingCharacters(in: .punctuationCharacters.subtracting(CharacterSet(charactersIn: "'’-")))
        }.filter { !$0.isEmpty && !["a", "an", "the"].contains($0) }
    }

    static func hasNumber(_ word: String) -> Bool { word.contains { $0.isNumber } }

    /// The value with its ranges, hedges and unit words written short; every digit kept, in order.
    static func compacted(_ text: String) -> String {
        let words = text.split(separator: " ").map(String.init)
        var out: [String] = []
        var i = 0
        while i < words.count {
            let lower = words[i].lowercased()
            if hedges.contains(lower), i + 1 < words.count, hasNumber(words[i + 1]) {
                let v = value(at: i + 1, in: words, between: false)
                out.append(v.range ? v.text : NumberFirst.approxMark + v.text)
                i += 1 + v.used
            } else if lower == "between", i + 1 < words.count, hasNumber(words[i + 1]),
                      case let v = value(at: i + 1, in: words, between: true), v.range {
                out.append(v.text)
                i += 1 + v.used
            } else if hasNumber(words[i]) {
                let v = value(at: i, in: words, between: false)
                out.append(v.text)
                i += v.used
            } else {
                out.append(words[i])
                i += 1
            }
        }
        return out.joined(separator: " ")
    }

    /// The number at `start` with what makes it one value: a second number joined by to / - / – / — (or "and" after
    /// "between") as "X-Y", then a unit word as its symbol. `used`: how many words it took.
    private static func value(at start: Int, in words: [String], between: Bool) -> (text: String, used: Int, range: Bool) {
        var text = words[start]
        var used = 1
        var range = false
        if start + 2 < words.count, hasNumber(words[start + 2]) {
            let joiner = words[start + 1].lowercased()
            if rangeJoiners.contains(joiner) || (between && joiner == "and") {
                text += "-" + words[start + 2]
                used = 3
                range = true
            }
        }
        let at = start + used
        if at < words.count {
            let unit = words[at].lowercased()
            let next = at + 1 < words.count ? words[at + 1].lowercased() : ""
            if unit == "degrees" || unit == "degree" {
                if next == "celsius" { text += "°C"; used += 2 } else { text += "°"; used += 1 }
            } else if unit == "percent" {
                text += "%"; used += 1
            } else if unit == "per", next == "cent" {
                text += "%"; used += 2
            }
        }
        return (text, used, range)
    }

    /// Whole words of `text` from its start that fit `room` with the ellipsis, or nil: no whole word fits, or a number
    /// would go behind the ellipsis (`keepAllNumbers`), or the first number would (otherwise). A word is never cut.
    static func wordCut(_ text: String, room: Int, keepAllNumbers: Bool) -> String? {
        let words = text.split(separator: " ").map(String.init)
        let numbers = LensText.protectedFlags(words)
        var kept = 0
        var length = 0
        for w in words {
            let add = (kept == 0 ? 0 : 1) + LensText.visibleLength(w)
            if length + add + 1 > room { break }   // + 1: the ellipsis
            kept += 1
            length += add
        }
        guard kept > 0, kept < words.count else { return nil }
        if keepAllNumbers {
            guard !numbers[kept...].contains(true) else { return nil }
        } else {
            guard let first = numbers.firstIndex(of: true) else { return nil }
            var end = first
            while end + 1 < numbers.count, numbers[end + 1] { end += 1 }
            guard end < kept else { return nil }
        }
        var head = Array(words[..<kept])
        while head.count > 1, let last = head.last, danglingEnds.contains(last.lowercased()) { head.removeLast() }
        guard var last = head.popLast(), !danglingEnds.contains(last.lowercased()) else { return nil }
        while let c = last.last, ",;:".contains(c) { last.removeLast() }
        guard !last.isEmpty else { return nil }
        head.append(last)
        return head.joined(separator: " ") + LensText.ellipsis
    }

    /// The value side of a "label · value" text, or nil: exactly two parts, the first a label (no number) and the second
    /// holding a number. Fix-up (the skeptic, finding 3, 28 Oct): any later part with a number was taken, so "Small £3.40 ·
    /// Large £3.95" showed "Large £3.95", "4.5 · 2,345 reviews" (a rating) "2,345…" and "Mon: 9-5, Sat: 10-4" "9-5, Sat":
    /// another number than the value, with no mark (before f8ed07f such rows were dropped).
    static func valueSide(_ text: String) -> String? {
        for sep in labelSeparators {
            let parts = text.components(separatedBy: sep)
            guard parts.count == 2, !hasNumber(parts[0]), hasNumber(parts[1]) else { continue }
            let trimmed = parts[1].trimmingCharacters(in: .whitespaces)
            return trimmed.isEmpty ? nil : trimmed
        }
        return nil
    }
}

/// Patch M4 (SPEC §6.4): the optional `show_card.entity` ("who is / what is" subject) the phone starts a picture
/// lookup for. Plain words only: <= `VisualLimits.entity` characters, at least one letter, no URL or domain.
enum ShowCardEntity {
    static func clean(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let c = LensText.clean(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !c.isEmpty, c.count <= VisualLimits.entity, c.contains(where: \.isLetter) else { return nil }
        guard !LensText.stripDomains(c).removed, !c.contains("://"), !c.contains("/") else { return nil }
        return c
    }
}

// MARK: - Arithmetic check (§5.2)

/// Bounded arithmetic grammar for `figure.expression`: + − × ÷ * / ( ), decimals,
/// <= 40 characters, no identifiers, no `%`, nesting depth <= 8.
enum ArithmeticCheck {
    static let maxLength = LensBudget.figureExpression
    static let maxDepth = 8

    /// Evaluates the expression, or nil when it does not parse (or divides by zero).
    static func evaluate(_ expression: String) -> Decimal? {
        guard expression.count <= maxLength else { return nil }
        var tokens: [Character] = []
        for ch in expression {
            switch ch {
            case " ", "\u{00A0}": continue
            case "×", "x", "X": tokens.append("*")   // "x" between numbers only; identifiers fail below
            case "÷": tokens.append("/")
            case "−", "–": tokens.append("-")
            case "0"..."9", ".", "+", "-", "*", "/", "(", ")": tokens.append(ch)
            default: return nil
            }
        }
        guard !tokens.isEmpty else { return nil }
        var p = Parser(tokens: tokens)
        guard let v = p.expression(depth: 0), p.index == tokens.count else { return nil }
        return v
    }

    private struct Parser {
        let tokens: [Character]
        var index = 0

        var peek: Character? { index < tokens.count ? tokens[index] : nil }

        mutating func expression(depth: Int) -> Decimal? {
            guard var lhs = term(depth: depth) else { return nil }
            while let op = peek, op == "+" || op == "-" {
                index += 1
                guard let rhs = term(depth: depth) else { return nil }
                lhs = op == "+" ? lhs + rhs : lhs - rhs
            }
            return lhs
        }

        mutating func term(depth: Int) -> Decimal? {
            guard var lhs = factor(depth: depth) else { return nil }
            while let op = peek, op == "*" || op == "/" {
                index += 1
                guard let rhs = factor(depth: depth) else { return nil }
                if op == "*" {
                    lhs *= rhs
                } else {
                    guard rhs != 0 else { return nil }
                    lhs /= rhs
                }
            }
            return lhs
        }

        mutating func factor(depth: Int) -> Decimal? {
            guard let c = peek else { return nil }
            if c == "-" || c == "+" {
                index += 1
                guard depth < ArithmeticCheck.maxDepth, let v = factor(depth: depth + 1) else { return nil }
                return c == "-" ? -v : v
            }
            if c == "(" {
                guard depth < ArithmeticCheck.maxDepth else { return nil }
                index += 1
                guard let v = expression(depth: depth + 1), peek == ")" else { return nil }
                index += 1
                return v
            }
            return number()
        }

        mutating func number() -> Decimal? {
            var s = ""
            while let c = peek, c.isNumber || c == "." { s.append(c); index += 1 }
            guard !s.isEmpty, s.filter({ $0 == "." }).count <= 1, s != "." else { return nil }
            return Decimal(string: s, locale: Locale(identifier: "en_US_POSIX"))
        }
    }

    // MARK: Formatting

    private static let currencySymbols: Set<Character> = ["£", "$", "€", "¥", "₹", "₩", "₽", "₺", "₪", "₫", "฿"]

    /// Formats a checked value: currency to 2 decimals in the phone's locale; other values to
    /// 3 significant figures unless the model's value has more. The integer part is never
    /// rounded away (414, 3.33, 0.125, 12,345).
    static func format(_ value: Decimal, like modelValue: String, locale: Locale) -> String {
        let tokens = numberTokens(in: modelValue)
        let model = bestToken(tokens, near: value)
        let symbol = model?.symbol ?? modelValue.first(where: { currencySymbols.contains($0) }).map(String.init)
        let f = NumberFormatter()
        f.locale = locale
        f.numberStyle = .decimal
        f.roundingMode = .halfUp
        if symbol != nil {
            f.minimumFractionDigits = 2
            f.maximumFractionDigits = 2
        } else {
            let magnitude = abs(NSDecimalNumber(decimal: value).doubleValue)
            var fraction: Int
            if magnitude >= 1 {
                fraction = max(0, 3 - (Int(log10(magnitude)) + 1))
            } else if magnitude > 0 {
                // Leading zeros after the point are not significant.
                fraction = Int((-log10(magnitude)).rounded(.down)) + 3
            } else {
                fraction = 0
            }
            if let m = model, m.significantDigits > 3 { fraction = max(fraction, m.fractionDigits) }
            f.minimumFractionDigits = 0
            f.maximumFractionDigits = min(fraction, 6)
        }
        let number = f.string(from: NSDecimalNumber(decimal: value)) ?? "\(value)"
        guard let symbol else { return number }
        if number.hasPrefix("-") { return "-\(symbol)\(number.dropFirst())" }
        return symbol + number
    }

    /// Puts the checked value into the model's hero (§5.2: the app's value is shown). The number
    /// replaced is the currency amount if there is one, else the number nearest the checked value.
    /// `differs` is true when the model's value, at its own precision, is not the checked value;
    /// the app then triggers one short spoken correction (§8.4). A hero with no number becomes
    /// the checked value followed by the model's words (no correction: the model stated no value).
    static func hero(replacingValueIn title: String, with value: Decimal, locale: Locale) -> (hero: String, differs: Bool) {
        let formatted = format(value, like: title, locale: locale)
        guard let token = bestToken(numberTokens(in: title), near: value) else {
            let words = title.trimmingCharacters(in: .whitespaces)
            return (words.isEmpty ? formatted : "\(formatted) \(words)", false)
        }
        var differs = true
        if let modelValue = token.value {
            var rounded = Decimal()
            var source = value
            NSDecimalRound(&rounded, &source, token.fractionDigits, .plain)
            differs = rounded != modelValue
        }
        return (title.replacingCharacters(in: token.range, with: formatted), differs)
    }

    struct NumberToken: Equatable {
        let range: Range<String.Index>
        let symbol: String?
        let value: Decimal?
        let fractionDigits: Int
        let significantDigits: Int
    }

    private static func bestToken(_ tokens: [NumberToken], near value: Decimal) -> NumberToken? {
        let withSymbol = tokens.filter { $0.symbol != nil }
        let pool = withSymbol.isEmpty ? tokens : withSymbol
        let target = NSDecimalNumber(decimal: value).doubleValue
        return pool.min { a, b in
            let da = a.value.map { abs(NSDecimalNumber(decimal: $0).doubleValue - target) } ?? .infinity
            let db = b.value.map { abs(NSDecimalNumber(decimal: $0).doubleValue - target) } ?? .infinity
            return da < db
        }
    }

    /// Every "[-][symbol]digits[sep digits]" run. Separators: when both "." and "," occur, the
    /// last one is the decimal point; a lone "," is decimal only with 1-2 digits after it
    /// ("1,234" is grouping); "." is decimal unless it repeats ("1.234.567").
    static func numberTokens(in s: String) -> [NumberToken] {
        var out: [NumberToken] = []
        var i = s.startIndex
        while i < s.endIndex {
            guard s[i].isNumber else { i = s.index(after: i); continue }
            let firstDigit = i
            var end = i
            while end < s.endIndex {
                let c = s[end]
                if c.isNumber { end = s.index(after: end); continue }
                if c == "." || c == "," {
                    let next = s.index(after: end)
                    if next < s.endIndex, s[next].isNumber { end = next; continue }
                }
                break
            }
            var start = firstDigit
            var symbol: String?
            var negative = false
            if start > s.startIndex {
                let before = s.index(before: start)
                if currencySymbols.contains(s[before]) {
                    symbol = String(s[before]); start = before
                    if start > s.startIndex {
                        let b2 = s.index(before: start)
                        if s[b2] == "-" || s[b2] == "−" { negative = true; start = b2 }
                    }
                } else if s[before] == "-" || s[before] == "−" {
                    negative = true; start = before
                }
            }
            let raw = String(s[firstDigit..<end])
            let dots = raw.filter { $0 == "." }.count
            let commas = raw.filter { $0 == "," }.count
            var decimalSep: Character?
            if dots > 0 && commas > 0 {
                decimalSep = raw.last(where: { $0 == "." || $0 == "," })
            } else if dots == 1 {
                decimalSep = "."
            } else if commas == 1, let c = raw.lastIndex(of: ","), raw.distance(from: c, to: raw.endIndex) - 1 <= 2 {
                decimalSep = ","
            }
            var intPart = raw
            var fracPart = ""
            if let sep = decimalSep, let idx = raw.lastIndex(of: sep) {
                intPart = String(raw[..<idx])
                fracPart = String(raw[raw.index(after: idx)...])
            }
            let intDigits = intPart.filter(\.isNumber)
            let normalized = fracPart.isEmpty ? intDigits : "\(intDigits).\(fracPart)"
            var value = Decimal(string: normalized, locale: Locale(identifier: "en_US_POSIX"))
            if negative { value = value.map { -$0 } }
            let sig = (intDigits + fracPart).drop(while: { $0 == "0" }).count
            out.append(NumberToken(range: start..<end, symbol: symbol, value: value,
                                   fractionDigits: fracPart.count, significantDigits: sig))
            i = end
        }
        return out
    }
}
