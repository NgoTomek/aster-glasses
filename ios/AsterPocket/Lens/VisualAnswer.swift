// Patch M4 typed visual answers on the phone (docs/visuals-m4/SPEC.md §3.4-§3.6; BUILD_PLAN P2 item 3). Owner: R.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests).
//
// `VisualAnswer.content(...)` maps a typed visual (the server's derived quick `visual {kind, hero, rows, items}`, or
// one the phone builds) to ONE `LensContent` (SPEC §3.1 rule 2). The phone is the authority, as for every card:
// - every string is cleaned and a field that carried a domain or URL is dropped (never shown, D8);
// - every number in the hero, a row or an item must appear in the result's own text (`CardEvidence`, the same
//   "never invented" rule as a fact card); a row that fails is dropped, a hero that fails refuses the visual;
// - values are never cut (too long = the field is refused); labels and items are cut at a word.
// A miss returns nil and the caller keeps the facts card (`QuickAnswerCard`), never speech. `none` -> nil.
//
// Layout choices that the frozen `LensContent` cases force (reported to the integrator):
// - fact with detail rows -> `.answer` (hero = the value, lines = label + rows), because `.fact` has one label line;
//   fact without rows -> `.fact` (keeps the source name and the picture path, `ToolRouter.withImage`).
// - score -> `.fact` with a hero of <= 21 characters (`VisualKind.score` rides on `.fact`, M4_INTERFACES §2.4).
// - weather -> `.answer`; time -> `.fact`; definition -> `.answer`; steps -> first `.step` page; picture -> nil
//   (pictures only come from the phone's picture route).

import Foundation

extension VisualAnswer {
    /// A mapped visual: the content, its type, and the text quoted to the model ("The card is already on the lens").
    struct Mapped: Equatable, Sendable {
        let content: LensContent
        let kind: VisualKind
        let text: String
    }

    /// Wire decode of a server `visual` object (tolerant; nil when absent or not an object).
    static func parse(_ v: JSONValue?) -> VisualAnswer? {
        guard let v, case .object = v else { return nil }
        guard let visual = try? JSONDecoder().decode(VisualAnswer.self, from: Data(v.encodedString().utf8)) else { return nil }
        return visual
    }

    /// SPEC §3.6 signature: the lens content for `visual`, or nil (`none`, a miss, or nothing usable).
    /// `facts` and `sources` are the result's; `label` is what the hero is (the quick `fact.label`, or a task label).
    static func content(_ visual: VisualAnswer?, facts: [String], sources: [QuickSource], context: CardValidationContext,
                        label: String? = nil, evidence: [String]? = nil) -> LensContent? {
        map(visual, facts: facts, sources: sources, context: context, label: label, evidence: evidence)?.content
    }

    /// The full mapping (content, type, quoted text). `evidence` defaults to `facts` plus `label`.
    static func map(_ visual: VisualAnswer?, facts: [String], sources: [QuickSource], context: CardValidationContext,
                    label: String? = nil, evidence: [String]? = nil) -> Mapped? {
        guard let visual, visual.kind != .none else { return nil }
        // Phone-built weather / time come from the phone's own providers (no web text to check against).
        var m = Mapper(evidence: CardEvidence(texts: evidence ?? (facts + (label.map { [$0] } ?? []))),
                       checkNumbers: visual.kind != .weather && visual.kind != .time)
        let label = label.flatMap { m.label($0, limit: CardValidator.factLabelLimit) }
        let hero = visual.hero.flatMap { m.text($0) }
        let rows = visual.rows.compactMap { m.row($0) }
        let lensV2 = context.lensV2
        switch visual.kind {
        case .none, .picture:
            return nil
        case .fact:
            guard let hero, LensText.visibleLength(hero) <= VisualLimits.hero, m.numbersKnown(hero) else { return nil }
            if rows.isEmpty {
                guard let label else { return nil }
                let prov = QuickAnswerCard.factSourceName(sources).map { LensProvenance.sources($0, more: 0) }
                return Mapped(content: .fact(value: hero, label: label, provenance: prov, image: nil), kind: .fact,
                              text: "\(hero) · \(label)")
            }
            let lines = Array(((label.map { [$0] } ?? []) + rows.prefix(2).map(Self.line)).prefix(lensV2 ? 3 : LensBudget.maxLines))
            return Mapped(content: .answer(hero: hero, lines: lines, provenance: QuickAnswerCard.provenance(sources)),
                          kind: .fact, text: ([hero] + lines).joined(separator: " · "))
        case .score:
            guard let hero, LensText.visibleLength(hero) <= VisualLimits.scoreHero, m.numbersKnown(hero) else { return nil }
            let l = label ?? rows.first.map(Self.line) ?? "Score"
            let prov = QuickAnswerCard.factSourceName(sources).map { LensProvenance.sources($0, more: 0) }
            return Mapped(content: .fact(value: hero, label: l, provenance: prov, image: nil), kind: .score,
                          text: "\(hero) · \(l)")
        case .comparison:
            let kept = rows.filter { !$0.value.isEmpty }.prefix(VisualLimits.pointsMaxRows)
            guard kept.count >= 2 else { return nil }
            let topic = (label ?? hero).flatMap { LensText.fit($0, limit: VisualLimits.title)?.text } ?? ""
            let compare = kept.map { CompareRow(label: $0.label, value: $0.value) }
            return Mapped(content: .compare(topic: topic, rows: compare, pick: nil, provenance: QuickAnswerCard.provenance(sources)),
                          kind: .comparison,
                          text: ([topic].filter { !$0.isEmpty } + kept.map(Self.line)).joined(separator: " · "))
        case .list:
            var items = visual.items.compactMap { m.item($0) }
            if items.isEmpty { items = rows.map(Self.line).compactMap { m.item($0) } }
            items = Array(items.prefix(VisualLimits.listItems))
            guard !items.isEmpty else { return nil }
            let topic = (label ?? hero).flatMap { LensText.fit($0, limit: LensBudget.listTopic)?.text } ?? ""
            return Mapped(content: .list(topic: topic, page: nil, items: items), kind: .list,
                          text: ([topic].filter { !$0.isEmpty } + items).joined(separator: " · "))
        case .place:
            let rawName = visual.place?.name ?? visual.hero ?? label ?? ""
            guard let name = m.text(rawName).flatMap({ LensText.fit($0, limit: VisualLimits.rowFragment * 2)?.text }),
                  !name.isEmpty else { return nil }
            let placeRows = (visual.place?.rows ?? []).compactMap { m.row($0) } + rows
            guard !placeRows.isEmpty else { return nil }
            let shown = Array(placeRows.prefix(3))
            return Mapped(content: .place(VisualPlace(name: name, rows: shown), provenance: QuickAnswerCard.provenance(sources)),
                          kind: .place, text: ([name] + shown.map(Self.line)).joined(separator: " · "))
        case .points:
            guard let title = (hero ?? label).flatMap({ LensText.fit($0, limit: VisualLimits.title)?.text }), !title.isEmpty,
                  rows.count >= VisualLimits.pointsMinRows else { return nil }
            let shown = Array(rows.prefix(VisualLimits.pointsMaxRows))
            return Mapped(content: .points(title: title, rows: shown), kind: .points,
                          text: ([title] + shown.map(Self.line)).joined(separator: " · "))
        case .steps:
            let steps = visual.steps.compactMap { m.text($0) }.compactMap { LensText.fit($0, limit: VisualLimits.step)?.text }
            guard steps.count >= 2, let first = steps.first else { return nil }
            return Mapped(content: .step(n: 1, of: steps.count, item: StepItem(doText: first, expect: nil)), kind: .steps,
                          text: "Step 1 of \(steps.count) · \(first)")
        case .definition:
            guard let term = (hero ?? label).flatMap({ LensText.fit($0, limit: LensBudget.title)?.text }), !term.isEmpty,
                  let raw = visual.items.first ?? rows.first.map(Self.line), let def = m.text(raw),
                  let shown = LensText.fit(def, limit: VisualLimits.definition)?.text, !shown.isEmpty else { return nil }
            return Mapped(content: .answer(hero: term, lines: [shown], provenance: QuickAnswerCard.provenance(sources)),
                          kind: .definition, text: "\(term) · \(shown)")
        case .weather:
            guard let hero, LensText.visibleLength(hero) <= VisualLimits.hero else { return nil }
            let lines = Array(((label.map { [$0] } ?? []) + rows.map(Self.line)).prefix(LensBudget.maxLines))
            return Mapped(content: .answer(hero: hero, lines: lines, provenance: nil), kind: .weather,
                          text: ([hero] + lines).joined(separator: " · "))
        case .time:
            guard let hero, LensText.visibleLength(hero) <= VisualLimits.hero else { return nil }
            let l = label ?? rows.first.map(Self.line) ?? ""
            guard !l.isEmpty else { return nil }
            return Mapped(content: .fact(value: hero, label: l, provenance: nil, image: nil), kind: .time, text: "\(hero) · \(l)")
        }
    }

    /// "Label · value", or the fragment alone.
    static func line(_ r: VisualRow) -> String { r.value.isEmpty ? r.label : r.label + " · " + r.value }

    /// Cleans, refuses domains and unknown numbers, and fits each field (SPEC §3.3 caps).
    private struct Mapper {
        let evidence: CardEvidence
        let checkNumbers: Bool

        /// Cleaned text, or nil when empty or when it carried a domain / URL (refused, never stripped and shown).
        mutating func text(_ raw: String) -> String? {
            let c = LensText.clean(raw).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !c.isEmpty, !LensText.stripDomains(c).removed, !c.contains("://") else { return nil }
            return c
        }

        mutating func label(_ raw: String, limit: Int) -> String? {
            guard let t = text(raw), let fit = LensText.fit(t, limit: limit), !fit.text.isEmpty else { return nil }
            return fit.text
        }

        /// Every number of `s` appears in the evidence (no evidence numbers needed when `s` has none).
        func numbersKnown(_ s: String) -> Bool {
            guard checkNumbers else { return true }
            let tokens = ArithmeticCheck.numberTokens(in: s)
            guard !tokens.isEmpty else { return true }
            let known = evidence.numbers
            return tokens.allSatisfy { t in
                guard let n = t.value else { return false }
                return known.contains(n < 0 ? -n : n)
            }
        }

        /// A row at the caps (label shortened, value never cut) whose numbers are known; nil = dropped.
        mutating func row(_ r: VisualRow) -> VisualRow? {
            let l = text(r.label) ?? ""
            let v = r.value.isEmpty ? "" : (text(r.value) ?? "")
            // A field that carried a domain / URL drops the whole row (never shown half).
            if !r.value.isEmpty, v.isEmpty { return nil }
            if !LensText.clean(r.label).isEmpty, l.isEmpty { return nil }
            guard let fitted = PointsRules.fit(VisualRow(label: l, value: v)),
                  numbersKnown(fitted.label), numbersKnown(fitted.value) else { return nil }
            return fitted
        }

        /// A list item (<= 28, cut at a word; a number is never cut away) whose numbers are known.
        mutating func item(_ raw: String) -> String? {
            guard let t = text(raw), let fit = LensText.fit(t, limit: VisualLimits.listItem), !fit.text.isEmpty,
                  numbersKnown(fit.text) else { return nil }
            return fit.text
        }
    }
}
