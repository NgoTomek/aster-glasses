// Cloud bridge (docs/wave2/cloud-bridge-design.md §5.1, §5.3, §5.10; crits B8, S12; wave-2 build plan step P3): a machine
// job's result as a quick result, so the router's taskResults, History's RECENT CONVERSATION (RecentLookup.summary), the
// journal's searchResult and the card evidence take it unchanged.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). Nothing calls it yet: the coordinator stores the converted
// result through the router's storeExternalResult in P8b. A job's own lens card is HandsLensCopy.resultCard, never a quick
// card built from this conversion.
// - B8: `answer` is the validated fields only (hero · label · rows). The 300-character summary is the agent's own prose,
//   so it stays on the phone (the Jobs detail): it never becomes the answer, a fact or card evidence.
// - S12: QuickFact is a value of at most 12 and a label of at most 26: both are fitted here (the value is never cut).
// - The visual is `.fact` with the hero and, as its rows, the label line then the result rows, so RecentLookup.summary
//   logs "Found: £84 · Ryanair · Mon 2 Nov 07:10 STN · …" under the ask.
// - An unsure result has no fact and no visual (as a quick result); sources are https only, with ids m1, m2, ….
// - A private result (its own flag, or a sealed span in a lens field) is kept beyond its own lens card as the job's label
//   only (`kept`), as its History card keeps it (design §9 case 18).
// Nothing here has run against the bridge, the phone or the glasses.

import Foundation

enum HandsResultBridge {
    /// `QuickSearchResult.provider` and `model` for a machine job.
    static let provider = "machine"
    static let model = "machine"
    /// Source ids "m1" … "m5", apart from the quick search's "s1" … "s3".
    static let sourceIdPrefix = "m"

    /// The quick-result form of a machine job's result, or nil when no validated field is left (no hero, no label and
    /// no row): there is nothing to log or to check a card against. `elapsedMs` is the job's run time.
    static func quickResult(_ result: HandsResult, elapsedMs: Int = 0) -> QuickSearchResult? {
        let hero = HandsText.clean(result.hero)
        let label = HandsText.clean(result.label)
        let rows = cleanRows(result.rows)
        let text = answer(result)
        guard !text.isEmpty else { return nil }
        let head = [hero, label].filter { !$0.isEmpty }.joined(separator: dot)
        let facts = ([head] + rows.map(rowText)).filter { !$0.isEmpty }
        let sources = quickSources(result.sources)
        let unsure = result.confidence == .unsure
        var bridged = QuickSearchResult(answer: text, facts: Array(facts.prefix(QuickSearchParser.maxFacts)), unsure: unsure,
                                        sources: sources, live: true, searched: true, model: model, serviceTier: nil,
                                        elapsedMs: max(0, elapsedMs))
        bridged.provider = provider
        // As a quick result: no fact and no visual when unsure (a confident-looking number before "not sure").
        if !unsure {
            bridged.fact = fact(hero: hero, label: label)
            if !hero.isEmpty {
                let visualRows = (label.isEmpty ? [] : [VisualRow(label: label)])
                    + rows.map { VisualRow(label: $0.label, value: $0.value) }
                bridged.visual = VisualAnswer(kind: .fact, hero: hero, rows: visualRows, sourceIds: sources.map(\.id))
            }
        }
        return bridged
    }

    /// The form a job's result is kept in beyond its own lens card (taskResults, so RECENT CONVERSATION's "Found:" line
    /// and the archive's aside, the card evidence and the journal): the quick-result form, or for a private result (its
    /// own flag, or a sealed span in a lens field: HandsDeliveryPolicy.isPrivate) only the job's label, as its History
    /// card keeps it (design §9 case 18): no hero, label line, row, fact, visual or source. nil when nothing is left.
    static func kept(_ result: HandsResult, jobLabel: String, elapsedMs: Int = 0) -> QuickSearchResult? {
        guard let whole = quickResult(result, elapsedMs: elapsedMs) else { return nil }
        guard HandsDeliveryPolicy.isPrivate(result) else { return whole }
        let name = TaskLabel.clean(jobLabel) ?? HandsDoTaskCall.fallbackLabel
        var label = QuickSearchResult(answer: name + " (private result)", facts: [], unsure: whole.unsure, sources: [],
                                      live: true, searched: true, model: model, serviceTier: nil,
                                      elapsedMs: whole.elapsedMs)
        label.provider = provider
        return label
    }

    /// B8: "£84 · Ryanair · Mon 2 Nov 07:10 STN · easyJet 9:40 LGW · £91 · Ryanair 18:25 · £99": the hero, the label and
    /// each row as "label · value", never the summary.
    static func answer(_ result: HandsResult) -> String {
        let parts = [HandsText.clean(result.hero), HandsText.clean(result.label)] + cleanRows(result.rows).map(rowText)
        let text = parts.filter { !$0.isEmpty }.joined(separator: dot)
        return QuickSearchParser.cap(text, QuickSearchParser.maxAnswerCharacters)
    }

    /// S12: the hero as the value (at most 12, never cut) and the label cut at a word to at most 26 (nil when a number
    /// would be cut away); nil without either.
    static func fact(hero: String, label: String) -> QuickFact? {
        guard !hero.isEmpty, LensText.visibleLength(hero) <= CardValidator.factValueLimit,
              let shown = HandsLensCopy.cutAtWords(label, limit: CardValidator.factLabelLimit) else { return nil }
        return QuickFact(value: hero, label: shown)
    }

    /// https sources with a host, as "m1" … in order; the name, else the registrable domain. Never a feed.
    static func quickSources(_ sources: [HandsSource]) -> [QuickSource] {
        var out: [QuickSource] = []
        for source in sources where out.count < HandsLimits.Result.sources {
            guard source.url.scheme?.lowercased() == "https", let host = source.url.host, !host.isEmpty else { continue }
            let name = HandsText.clean(source.name)
            out.append(QuickSource(id: sourceIdPrefix + String(out.count + 1),
                                   title: name.isEmpty ? LensText.registrableDomain(host) : name,
                                   url: source.url.absoluteString, feed: nil))
        }
        return out
    }

    private static let dot = " \u{00B7} "

    private static func cleanRows(_ rows: [HandsResultRow]) -> [HandsResultRow] {
        rows.compactMap { row in
            let value = HandsText.clean(row.value)
            return value.isEmpty ? nil : HandsResultRow(label: HandsText.clean(row.label), value: value)
        }
    }

    private static func rowText(_ row: HandsResultRow) -> String {
        row.label.isEmpty ? row.value : row.label + dot + row.value
    }
}
