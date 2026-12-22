// Track cal (s1023 C3, C4): a tolerant show_card contract. 23 Oct 21:55:35 a fact card was refused `invalid` with no
// hint (its price came from an UNSURE quick result, which never counted as evidence; the same rule kept Patch M2 V9's
// guide cards off the lens, 21:51:15). Lenient decoding, kind synonyms, the fact value shape, unsure numbers as a guide,
// and a refusal code + note for every refusal. "Never invented" and "no captions" are pinned. Synthetic values only.

import XCTest

final class ShowCardToleranceTests: XCTestCase {
    private func ctx() -> CardValidationContext {
        var c = CardValidationContext()
        c.locale = Locale(identifier: "en_GB")
        c.lensV2 = true
        return c
    }

    private func validate(_ args: ShowCardArgs, sure: [String] = [], unsure: [String] = [], reply: String? = nil) -> CardValidation {
        CardValidator.validateDetailed(args, context: ctx(), evidence: CardEvidence(texts: sure, unsureTexts: unsure), reply: reply)
    }

    private func decoded(_ json: String) -> ShowCardArgs? {
        guard var args = ShowCardArgs.decode(json) else { return nil }
        let alias = ShowCardKindAlias.resolve(args.kind)
        if let change = alias.change, alias.kind != args.kind { args.lenientChanges.append(change); args.kind = alias.kind }
        return args
    }

    // MARK: Decoding

    func testStrictShapesDecodeExactlyAsBefore() throws {
        for json in [#"{"kind":"fact","title":"£4.50","label":"Flat white · Pret","source_ids":["s1"]}"#,
                     #"{"kind":"answer","title":"Closes 22:00","lines":["Lidl Camden","Sunday 10-4"]}"#,
                     #"{"kind":"compare","title":"Earbuds","rows":[{"label":"Sony","value":"£179"},{"label":"Jabra","value":"£149"}],"pick":1}"#,
                     #"{"kind":"points","title":"Leeds trains","rows":[{"label":"Fastest","value":"2h 12m"},{"label":"Cheapest","value":"£28"}]}"#,
                     #"{"kind":"choices","title":"Which train?","options":["8:10","8:40"]}"#,
                     #"{"kind":"steps","title":"Tyre","steps":[{"do":"Remove the wheel"},{"do":"Deflate fully","expect":"Flat"}]}"#] {
            let strict = try JSONDecoder().decode(ShowCardArgs.self, from: Data(json.utf8))
            let args = try XCTUnwrap(ShowCardArgs.decode(json), json)
            XCTAssertEqual(args, strict, json)
            XCTAssertTrue(args.lenientChanges.isEmpty, json)
        }
    }

    func testLenientDecodeAcceptsReasonableShapes() throws {
        let cases: [(String, (ShowCardArgs) -> Bool, String)] = [
            (#"{"kind":"answer","title":"Closes 22:00","lines":"Lidl Camden"}"#, { $0.lines == ["Lidl Camden"] }, "lines_string"),
            (#"{"kind":"fact","value":"£95","label":"Fares"}"#, { $0.title == "£95" }, "title_from_value"),
            (#"{"kind":"fact","title":95,"label":"Fares"}"#, { $0.title == "95" }, "title_number"),
            (#"{"kind":"list","title":"Packing","items":[{"text":"Passport"},{"text":"Charger"}]}"#,
             { $0.items == ["Passport", "Charger"] }, "items_items"),
            (#"{"kind":"compare","title":"Fares","rows":[["Ryanair","£95"],["LOT","£140"]]}"#,
             { $0.rows == [CompareRow(label: "Ryanair", value: "£95"), CompareRow(label: "LOT", value: "£140")] }, "rows_pairs"),
            (#"{"kind":"compare","title":"Fares","rows":["Ryanair · £95","LOT: £140"]}"#,
             { $0.rows?.map(\.value) == ["£95", "£140"] }, "rows_strings"),
            (#"{"kind":"compare","title":"Fares","rows":[{"label":"Ryanair","value":95},{"label":"LOT"}]}"#,
             { $0.rows?.map(\.value) == ["95", ""] }, "rows_value"),
            (#"{"kind":"steps","title":"Tyre","steps":["Remove the wheel","Deflate fully"]}"#,
             { $0.steps?.map(\.do) == ["Remove the wheel", "Deflate fully"] }, "steps_items"),
            (#"{"kind":"fact","title":"£95","label":"Fares","source_ids":"s1"}"#, { $0.sourceIds == ["s1"] }, "source_ids_string"),
            (#"{"kind":"compare","title":"x","rows":[{"label":"a","value":"1"},{"label":"b","value":"2"}],"pick":"1"}"#,
             { $0.pick == 1 }, "pick_string"),
            (#"{"kind":"fact","title":"£95","label":"Fares","image":"false"}"#, { $0.image == false }, "image_string"),
            (#"{"kind":"chart","title":"Rain","chart_type":"trend","takeaway":"Rain later","series":[{"label":"13","value":"10"},{"label":"14","value":"60"}]}"#,
             { $0.series?.map(\.value) == [10, 60] }, "series_strings"),
        ]
        for (json, check, code) in cases {
            let args = try XCTUnwrap(ShowCardArgs.decode(json), json)
            XCTAssertTrue(check(args), json)
            XCTAssertTrue(args.lenientChanges.contains(code), "\(json): \(args.lenientChanges)")
        }
        XCTAssertNil(ShowCardArgs.decode(#"{"title":"no kind"}"#))
        XCTAssertNil(ShowCardArgs.decode("not json"))
    }

    func testKindSynonymsComeFromAnAllowlistOnly() throws {
        XCTAssertEqual(ShowCardKindAlias.resolve("price").kind, "fact")
        XCTAssertEqual(ShowCardKindAlias.resolve(" Fact ").kind, "fact")
        XCTAssertEqual(ShowCardKindAlias.resolve("table").kind, "compare")
        XCTAssertEqual(ShowCardKindAlias.resolve("fact").change, nil)
        XCTAssertEqual(ShowCardKindAlias.resolve("price").change, "kind_price")
        // An unknown kind stays refused, with the kinds in the note.
        let args = try XCTUnwrap(decoded(#"{"kind":"banner","title":"Hello"}"#))
        let v = validate(args)
        XCTAssertEqual(v.outcome, .notSent(.invalid))
        XCTAssertEqual(v.refusal, .unknownKind)
        XCTAssertEqual(v.refusal?.note, CardRefusal.kindsNote)
        let price = try XCTUnwrap(decoded(#"{"kind":"price","title":"£4.50","label":"Flat white"}"#))
        guard case .valid(let card) = validate(price, sure: ["A flat white is £4.50"]).outcome else { return XCTFail("price -> fact") }
        XCTAssertEqual(card.kind, .fact)
    }

    // MARK: Fact rules (Critique M12)

    /// The 21:55 shape (synthetic): a price the model took from an unsure quick result.
    func testFactNumberFromAnUnsureResultShowsAsAGuide() {
        let args = ShowCardArgs(kind: "fact", title: "£95", label: "Fares · 5 Nov", entity: "Kings Cross to Leeds")
        let unsure = ["Return fares from about £95, availability can't be confirmed", "£95"]
        let v = validate(args, unsure: unsure)
        guard case .valid(let card) = v.outcome, case .fact(let value, let label, _, _) = card.content else {
            return XCTFail("\(v)")
        }
        XCTAssertEqual(value, "≈£95", "V9's mark: never a confident-looking hero")
        XCTAssertTrue(label.hasSuffix("· guide"), label)
        XCTAssertTrue(v.normalised.contains("value_guide"))
        // The same price with a sure result is shown plainly.
        guard case .valid(let sure) = validate(args, sure: unsure).outcome, case .fact(let plain, let l2, _, _) = sure.content else {
            return XCTFail("sure")
        }
        XCTAssertEqual(plain, "£95")
        XCTAssertFalse(l2.contains("guide"))
    }

    func testUnsureNumberWithoutACurrencyOrUnitIsRefused() {
        let v = validate(ShowCardArgs(kind: "fact", title: "95", label: "Fares"), unsure: ["about 95 seats left"])
        XCTAssertEqual(v.refusal, .numberUnchecked)
        XCTAssertTrue(FactValueShape.hasCurrencyOrUnit("£95"))
        XCTAssertTrue(FactValueShape.hasCurrencyOrUnit("30%"))
        XCTAssertTrue(FactValueShape.hasCurrencyOrUnit("12 km"))
        XCTAssertFalse(FactValueShape.hasCurrencyOrUnit("95"))
    }

    func testInventedNumberIsStillRefusedWithDetailAndNote() {
        let v = validate(ShowCardArgs(kind: "fact", title: "£3.95", label: "Flat white"), sure: ["A flat white costs £4.50."],
                         unsure: ["roughly £4.20"])
        XCTAssertEqual(v.outcome, .notSent(.invalid))
        XCTAssertEqual(v.refusal, .numberUnchecked)
        XCTAssertEqual(v.refusal?.note, CardRefusal.numberNote)
        XCTAssertFalse(CardRefusal.numberNote.contains("quick_search"), "never invites a search nobody asked for")
        XCTAssertEqual(validate(ShowCardArgs(kind: "fact", title: "£4.50", label: "x")).refusal, .numberUnchecked,
                       "no evidence at all: refused")
    }

    func testFactValueWithWordsKeepsItsNumberWithItsQualifier() throws {
        func shaped(_ value: String) -> (String, String?)? {
            guard case .success(let s) = FactValueShape.shape(value) else { return nil }
            return (s.value, s.labelPrefix)
        }
        XCTAssertEqual(shaped("£95 return each way")?.0, "£95")
        XCTAssertEqual(shaped("£95 return each way")?.1, "Return each way")
        XCTAssertEqual(shaped("about £95 return")?.0, "≈£95", "an approximation keeps its mark")
        XCTAssertEqual(shaped("from £95 return")?.0, "from £95", "a bound stays with the number (it changes the meaning)")
        XCTAssertEqual(shaped("from £95 return")?.1, "Return")
        XCTAssertEqual(shaped("up to 30% off today")?.0, "up to 30%")
        XCTAssertEqual(shaped("£4.05 to £4.20 a cup")?.0, "£4.05-£4.20")
        XCTAssertEqual(shaped("£4.50")?.0, "£4.50", "within the budget: unchanged")
        XCTAssertNil(shaped("not sure, maybe £95 or so"), "a hedge, not a value")
        XCTAssertEqual(shaped("£95 or £140 depending on the day")?.0, "£95-£140", "V8: \"or\" between two prices is a range")
        XCTAssertNil(shaped("£95 and £140 on different days"), "two numbers: no single value")
        XCTAssertNil(shaped("£1,234,567.89"), "a number over the budget is never cut")
        // Through the validator: the words go to the front of the label.
        let v = validate(ShowCardArgs(kind: "fact", title: "£95 return each way", label: "Fares"), sure: ["£95"])
        guard case .valid(let card) = v.outcome, case .fact(let value, let label, _, _) = card.content else { return XCTFail("\(v)") }
        XCTAssertEqual(value, "£95")
        XCTAssertEqual(label, "Return each way · Fares")
        XCTAssertTrue(card.trimmed.contains("value"))
        XCTAssertTrue(v.normalised.contains("value_split"))
    }

    /// Critique M12 / m24: a phrase without digits and an empty value stay refused (no caption cards), with the note.
    func testPhraseAndEmptyValuesStayRefusedWithTheFactNote() {
        let phrase = validate(ShowCardArgs(kind: "fact", title: "Let me check that for you", label: "Flights"))
        XCTAssertEqual(phrase.refusal, .valueWords)
        XCTAssertEqual(phrase.refusal?.note, CardRefusal.factValueNote)
        let empty = validate(ShowCardArgs(kind: "fact", title: "", label: "Flights to Lisbon"))
        XCTAssertEqual(empty.refusal, .emptyValue)
        XCTAssertEqual(validate(ShowCardArgs(kind: "fact", title: "Supercalifragilistic", label: "x")).refusal, .valueTooLong)
    }

    /// Patch M2 V9 end to end: an unsure quick result's guide card passes with that result's own texts as evidence
    /// (21:51:15 it was refused because unsure results never counted).
    func testUnsureGuideFallbackPassesWithItsOwnEvidence() throws {
        let result = QuickSearchResult(answer: "Return flights Leeds to Lisbon are about £95 each way. Live availability is unconfirmed.",
                                       facts: [], unsure: true, sources: [], live: false, searched: true, model: "test",
                                       serviceTier: nil, elapsedMs: 0)
        guard case .card(let args, _) = CardFallback.decide(CardFallback.Input(replyText: "", responseHadShowCard: false,
                                                                              appCardSentForResponse: false, quick: result,
                                                                              evidence: result.evidenceTexts, addressed: true,
                                                                              lensAcceptsCards: true)) else {
            return XCTFail("V9 builds a guide card")
        }
        XCTAssertEqual(validate(args).refusal, .numberUnchecked, "the old evidence (sure results only) refused it")
        let v = validate(args, unsure: result.evidenceTexts)
        guard case .valid(let card) = v.outcome, case .fact(let value, let label, _, _) = card.content else { return XCTFail("\(v)") }
        XCTAssertEqual(value, "≈£95")
        XCTAssertTrue(label.hasSuffix("guide"), label)
        XCTAssertEqual(label.components(separatedBy: "guide").count, 2, "marked once")
    }

    // MARK: Other kinds keep their rules

    func testFillerAndThinPointsStayRefused() {
        let filler = ShowCardArgs(kind: "points", title: "Let me check", rows: [CompareRow(label: "Fares", value: "£95"),
                                                                               CompareRow(label: "Time", value: "2h")])
        XCTAssertEqual(validate(filler).refusal, .pointsFiller)
        let thin = ShowCardArgs(kind: "points", title: "Flights", rows: [CompareRow(label: "Fares", value: "£95")])
        XCTAssertEqual(validate(thin).refusal, .pointsRows, "one row is not points")
        let choices = ShowCardArgs(kind: "choices", title: "Which?", options: ["Only one"])
        XCTAssertEqual(validate(choices).refusal, .choicesCount)
        XCTAssertNotNil(CardRefusal.choicesCount.note)
    }

    func testEveryRefusalHasACodeAndTheModelHearsWhy() {
        XCTAssertEqual(Set(CardRefusal.allCases.map(\.rawValue)).count, CardRefusal.allCases.count)
        for r in [CardRefusal.unknownKind, .emptyValue, .valueTooLong, .valueWords, .numberUnchecked, .numberUnparsed,
                  .choicesCount, .pointsRows, .pointsFiller, .pointsTitle] {
            XCTAssertNotNil(r.note, r.rawValue)
            XCTAssertTrue(r.note?.hasPrefix("Not shown:") == true, r.rawValue)
        }
        // The wire carries the note on a not-sent result.
        var result = LensToolResult.notSent(.invalid)
        result.note = CardRefusal.factValueNote
        XCTAssertEqual(result.json["note"]?.stringValue, CardRefusal.factValueNote)
        XCTAssertEqual(result.json["lens"]?.stringValue, "not_sent")
    }

    // MARK: Crash fix (24 Oct): capitals whose lowercase is shorter

    /// Some capitals lowercase to fewer UTF-8 bytes ("ẞ" -> "ß", the Kelvin sign -> "k", the Ohm sign -> "ω"). NumberFirst
    /// read a lowercased copy of the value with the value's own indices, ran past the copy's end and trapped (the app
    /// died on such a show_card fact). Synthetic values: the value, its number, the words that move to the label.
    private static let shorterLowercase: [(value: String, number: String, words: String)] = [
        ("GROẞE PIZZA €12", "€12", "GROẞE PIZZA"),
        ("GROẞE PIZZA 12", "12", "GROẞE PIZZA"),
        ("\u{212A}elvin scale 300", "300", "\u{212A}elvin scale"),
        ("\u{2126} resistor value 220", "220", "\u{2126} resistor value"),
        ("STRAẞE NUMBER 12.", "12", "STRAẞE NUMBER"),
    ]

    func testFactValueShapeKeepsTheNumberWhenCapitalsLowercaseShorter() {
        for c in Self.shorterLowercase {
            XCTAssertEqual(FactValueShape.shape(c.value), .success(FactValueShape.Shaped(value: c.number, labelPrefix: c.words)),
                           c.value)
        }
    }

    func testNumberFirstReadsTheValueWhenCapitalsLowercaseShorter() {
        for c in Self.shorterLowercase {
            for approximate in [false, true] {
                guard case .success(let values) = NumberFirst.values(in: c.value, approximate: approximate) else {
                    XCTFail("\(c.value) approximate: \(approximate)")
                    continue
                }
                XCTAssertEqual(values.map(\.text), [approximate ? NumberFirst.approxMark + c.number : c.number], c.value)
                XCTAssertEqual(values.map { String(c.value[$0.range]) }, [c.number], "\(c.value): the span is the value's own")
            }
        }
    }

    /// The path that trapped: show_card kind fact -> CardValidator (the cleaner drops the trailing full stop of
    /// "STRAẞE NUMBER 12.", which is what made that one trap) -> FactValueShape -> NumberFirst.
    func testShowCardFactWithCapitalsThatLowercaseShorterIsShown() {
        for c in Self.shorterLowercase {
            let v = validate(ShowCardArgs(kind: "fact", title: c.value, label: "Note"), sure: [c.number])
            guard case .valid(let card) = v.outcome, case .fact(let value, let label, _, _) = card.content else {
                XCTFail("\(c.value): \(v)")
                continue
            }
            XCTAssertEqual(value, c.number, c.value)
            XCTAssertEqual(label, c.words + " · Note", c.value)
        }
    }

    /// Ordinary values read exactly as before the fix (these expectations also pass on the old code): every line the fix
    /// touched (the word before a range, a unit word in any case, "or so" after, a hedge before).
    func testNumberFirstReadsOrdinaryValuesExactlyAsBefore() {
        XCTAssertEqual(FactValueShape.shape("Große Pizza €12"), .success(FactValueShape.Shaped(value: "€12", labelPrefix: "Große Pizza")))
        XCTAssertEqual(FactValueShape.shape("about £95 return trip"),
                       .success(FactValueShape.Shaped(value: "≈£95", labelPrefix: "Return trip")))
        XCTAssertEqual(FactValueShape.shape("12 km"), .success(FactValueShape.Shaped(value: "12 km", labelPrefix: nil)))
        let reads: [(text: String, plain: String, guide: String, span: String)] = [
            ("Große Pizza €12", "€12", "≈€12", "€12"),
            ("about £95 return trip", "≈£95", "≈£95", "£95"),
            ("12 km", "12 km", "≈12 km", "12 km"),
            ("Hanoi is between 31 AND 35 DEGREES today", "31-35°", "31-35°", "31 AND 35 DEGREES"),
            ("about 40 PER CENT", "≈40%", "≈40%", "40 PER CENT"),
            ("It is 35 Degrees Celsius now", "35°C", "≈35°C", "35 Degrees Celsius"),
            ("It's 12 or so", "≈12", "≈12", "12"),
        ]
        for r in reads {
            for (approximate, expected) in [(false, r.plain), (true, r.guide)] {
                guard case .success(let values) = NumberFirst.values(in: r.text, approximate: approximate), values.count == 1 else {
                    XCTFail("\(r.text) approximate: \(approximate)")
                    continue
                }
                XCTAssertEqual(values[0].text, expected, r.text)
                XCTAssertEqual(String(r.text[values[0].range]), r.span, r.text)
            }
        }
        XCTAssertEqual(NumberFirst.values(in: "It takes up to 20 min"), .failure(NumberFirst.ValueError("hedged")))
    }

    /// The other direction: "İ" (U+0130) lowercases LONGER ("i̇", one UTF-8 byte more). NumberFirst slices `text` with its
    /// own indices since the fix above, so the value, its hedge, its unit word and its span read the same.
    func testNumberFirstReadsTheValueWhenCapitalsLowercaseLonger() {
        let reads: [(text: String, value: String, span: String)] = [
            ("İSTANBUL ABOUT 35 DEGREES", "≈35°", "35 DEGREES"),
            ("İİ 12 or so", "≈12", "12"),
        ]
        for r in reads {
            for approximate in [false, true] {
                guard case .success(let values) = NumberFirst.values(in: r.text, approximate: approximate), values.count == 1 else {
                    XCTFail("\(r.text) approximate: \(approximate)")
                    continue
                }
                XCTAssertEqual(values[0].text, r.value, r.text)
                XCTAssertEqual(String(r.text[values[0].range]), r.span, r.text)
            }
        }
        XCTAssertEqual(FactValueShape.shape("İSTANBUL ABOUT 35 DEGREES"),
                       .success(FactValueShape.Shaped(value: "≈35°", labelPrefix: "İSTANBUL")))
    }
}
