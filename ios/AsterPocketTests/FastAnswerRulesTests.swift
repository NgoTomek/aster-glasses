// Wave 2 fast answers FA0-1 (docs/wave2/fast-answers-design.md §5.1, critique A7 and leave-now B): the bundled
// FastAnswerRules.json, which tools/fastbench/spec_replay.py also reads by path, and its freshness classes.
// The hostless bundle carries its own copy of the file (xcodegen copies a .json in Conversation/Logic as a resource).
// Synthetic text only. Nothing here is a phone, glasses or model measurement.

import XCTest

final class FastAnswerRulesTests: XCTestCase {
    private static var iosRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    }

    private func bundledData() throws -> Data {
        let bundle = Bundle(for: FastAnswerRulesBundleToken.self)
        let url = try XCTUnwrap(bundle.url(forResource: "FastAnswerRules", withExtension: "json"), "bundled rules")
        return try Data(contentsOf: url)
    }

    /// A fresh folder bundle that holds `contents` as FastAnswerRules.json (nil: no file at all).
    private func folderBundle(_ contents: Data?) throws -> Bundle {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fast-rules-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        if let contents { try contents.write(to: dir.appendingPathComponent("FastAnswerRules.json")) }
        return try XCTUnwrap(Bundle(path: dir.path))
    }

    func testRulesJSONDecodesFromTheBundle() throws {
        // load(bundle:) defaults to the token class's bundle: here the hostless test bundle and its own copy.
        let tokenBundle = Bundle(for: FastAnswerRulesBundleToken.self)
        XCTAssertNotEqual(tokenBundle.bundleURL, Bundle.main.bundleURL, "the token resolves to the test bundle")
        XCTAssertNotNil(tokenBundle.url(forResource: "FastAnswerRules", withExtension: "json"))
        let rules = try XCTUnwrap(FastAnswerRules.load(), "the bundled rules decode")
        XCTAssertEqual(FastAnswerRules.load(bundle: tokenBundle), rules)

        // §5.1's nine cue groups, in the file's (and the Python port's) order, none empty.
        XCTAssertEqual(FastAnswerRules.CueGroup.allCases.map(\.rawValue),
                       ["price", "hours", "sport", "news", "events", "travel", "markets", "nearby", "weather_other"])
        XCTAssertEqual(Set(rules.cueGroups.keys), Set(FastAnswerRules.CueGroup.allCases))
        for group in FastAnswerRules.CueGroup.allCases {
            XCTAssertFalse(rules.cueGroups[group, default: []].isEmpty, group.rawValue)
        }
        XCTAssertTrue(rules.cueGroups[.price, default: []].contains("how much"))
        XCTAssertTrue(rules.cueGroups[.hours, default: []].contains("what time does"))
        XCTAssertTrue(rules.cueGroups[.travel, default: []].contains("train"))
        // leave-now B: a web search for travel time has no origin, so these are not travel cues.
        XCTAssertFalse(rules.cueGroups[.travel, default: []].contains("how long to get"))
        XCTAssertFalse(rules.cueGroups[.travel, default: []].contains("how far"))

        // Critique A7: three freshness classes, in precedence order, none empty.
        XCTAssertEqual(FastAnswerRules.Freshness.precedence, [.lineStatus, .newsLive, .dayRelative])
        XCTAssertEqual(FastAnswerRules.Freshness.allCases.map(\.rawValue),
                       ["line_status", "news_live", "day_relative", "other"])
        XCTAssertEqual(Set(rules.freshness.keys), Set(FastAnswerRules.Freshness.precedence))
        for cls in FastAnswerRules.Freshness.precedence {
            XCTAssertFalse(rules.freshness[cls, default: []].isEmpty, cls.rawValue)
        }

        // Every phrase is already in the detector's normal form, so a whole-word match can find it.
        let phrases = rules.cueGroups.values.flatMap { $0 } + rules.freshness.values.flatMap { $0 }
        XCTAssertGreaterThan(phrases.count, 100)
        for phrase in phrases { XCTAssertEqual(FastAnswerRules.normalForm(phrase), phrase) }

        // A missing or malformed file returns nil, which turns the feature off. It never crashes.
        XCTAssertNotNil(FastAnswerRules.load(bundle: try folderBundle(try bundledData())), "a good copy loads")
        XCTAssertNil(FastAnswerRules.load(bundle: try folderBundle(nil)), "no file")
        XCTAssertNil(FastAnswerRules.load(bundle: try folderBundle(Data("{\"version\": 1,".utf8))), "cut short")
        XCTAssertNil(FastAnswerRules.load(bundle: try folderBundle(Data())), "empty file")
        XCTAssertNil(FastAnswerRules.decode(Data("[]".utf8)), "not an object")

        let good = try XCTUnwrap(JSONValue.decode(try bundledData())?.objectValue)
        func mutated(_ change: (inout [String: JSONValue]) -> Void) -> Data {
            var copy = good
            change(&copy)
            return JSONValue.object(copy).encodedData()
        }
        func mutatedGroup(_ key: String, _ change: (inout [String: JSONValue]) -> Void) -> Data {
            mutated { root in
                var block = root[key]?.objectValue ?? [:]
                change(&block)
                root[key] = .object(block)
            }
        }
        XCTAssertNotNil(FastAnswerRules.decode(mutated { _ in }), "the unchanged round trip decodes")
        XCTAssertNil(FastAnswerRules.decode(mutated { $0["version"] = 2 }), "a newer version")
        XCTAssertNil(FastAnswerRules.decode(mutated { $0.removeValue(forKey: "version") }), "no version")
        XCTAssertNil(FastAnswerRules.decode(mutated { $0.removeValue(forKey: "freshness") }), "no freshness block")
        XCTAssertNil(FastAnswerRules.decode(mutated { $0.removeValue(forKey: "cue_groups") }), "no cue groups")
        XCTAssertNil(FastAnswerRules.decode(mutatedGroup("cue_groups") { $0["price"] = [] }), "an empty group")
        XCTAssertNil(FastAnswerRules.decode(mutatedGroup("cue_groups") { $0.removeValue(forKey: "travel") }),
                     "a missing group")
        XCTAssertNil(FastAnswerRules.decode(mutatedGroup("cue_groups") { $0["weather"] = ["rain"] }),
                     "a group the app does not know")
        XCTAssertNil(FastAnswerRules.decode(mutatedGroup("cue_groups") { $0["sport"] = ["score", ""] }),
                     "an empty phrase")
        XCTAssertNil(FastAnswerRules.decode(mutatedGroup("freshness") {
            $0["order"] = ["news_live", "line_status", "day_relative"]
        }), "another precedence")
        XCTAssertNil(FastAnswerRules.decode(mutatedGroup("freshness") { $0.removeValue(forKey: "day_relative") }),
                     "a missing class")
        XCTAssertNil(FastAnswerRules.decode(mutatedGroup("freshness") { $0["news_live"] = 3 }), "not a list")
    }

    /// FA1-1: the detector's lists, limits and patterns (the rules file's "_doc" order).
    func testDetectorListsDecode() throws {
        let rules = try XCTUnwrap(FastAnswerRules.load())
        let lists: [(String, [String])] = [
            ("leading", rules.leading), ("trailing", rules.trailing), ("name", Array(rules.nameTokens)),
            ("name_variants", Array(rules.nameVariants)), ("cancel_tails", rules.cancelTails),
            ("request_phrases", rules.requestPhrases), ("question_starts", Array(rules.questionStarts)),
            ("time_words", rules.timeWords), ("general_forms", rules.generalForms),
            ("errand_phrases", rules.errandPhrases), ("memory_phrases", rules.memoryPhrases),
            ("picture_phrases", rules.picturePhrases), ("look_phrases", rules.lookPhrases),
            ("record_phrases", rules.recordPhrases), ("assistant_wake_words", rules.assistantWakeWords),
            ("greeting_words", Array(rules.greetingWords)), ("person_names", Array(rules.personNames)),
            ("possessive_brands", Array(rules.possessiveBrands)), ("place_prefixes", Array(rules.placePrefixes)),
            ("personal_words", Array(rules.personalWords)), ("anaphora_words", Array(rules.anaphoraWords)),
            ("existential_be", Array(rules.existentialBe)), ("compound_joiners", rules.compoundJoiners),
            ("private_keywords", rules.privateKeywords), ("stopwords", Array(rules.stopwords)),
        ]
        for (key, phrases) in lists {
            XCTAssertFalse(phrases.isEmpty, key)
            // Every phrase is already in the detector's normal form, so a whole-word match can find it.
            for phrase in phrases { XCTAssertEqual(FastAnswerRules.normalForm(phrase), phrase, "\(key): \(phrase)") }
        }
        XCTAssertEqual(rules.rawPriceCues, ["£"], "matched on the raw transcript (A6)")
        // Longest first, so "hey aster" strips before "hey" and "can you check if" before "can you check".
        for (key, phrases) in [("leading", rules.leading), ("trailing", rules.trailing),
                               ("request_phrases", rules.requestPhrases)] {
            XCTAssertEqual(phrases.map(\.count), phrases.map(\.count).sorted(by: >), key)
        }
        XCTAssertLessThan(try XCTUnwrap(rules.leading.firstIndex(of: "hey aster")),
                          try XCTUnwrap(rules.leading.firstIndex(of: "hey")))
        // Brand possessives are not people (critique C), and the wake words of other assistants are listed.
        XCTAssertTrue(rules.possessiveBrands.isSuperset(of: ["sainsbury", "mcdonald", "nando"]))
        XCTAssertTrue(rules.assistantWakeWords.contains("hey siri"))
        XCTAssertTrue(rules.personNames.contains("sam"))
        // Cue phrases keep the file's group order, split into words.
        XCTAssertEqual(rules.cuePhrases.first?.group, .price)
        XCTAssertTrue(rules.cuePhrases.contains(FastAnswerRules.CuePhrase(group: .hours, words: ["what", "time", "does"])))
        XCTAssertEqual(Set(rules.cuePhrases.map(\.group)), Set(FastAnswerRules.CueGroup.allCases))
        // A2 and A6's limits.
        XCTAssertEqual(rules.limits.keywordOverChars, 60)
        XCTAssertEqual(rules.limits.keywordMaxWords, 12)
        XCTAssertEqual(rules.limits.skipOverChars, 100)
        XCTAssertEqual(rules.limits.digitRunPrivate, 6)
        // The patterns compile as ICU expressions (the Python port compiles the same text).
        XCTAssertNotNil(rules.patterns.email.firstMatch(in: "write to john@example.com today"))
        XCTAssertNil(rules.patterns.email.firstMatch(in: "john at example dot com"))
        XCTAssertEqual(rules.patterns.leadingName.firstMatch(in: "Sam, do you know")?.group(1), "Sam")
        XCTAssertEqual(rules.patterns.possessive.firstMatch(in: "Is Sarah’s flight late")?.group(1), "Sarah")

        // A missing or malformed list, limit or pattern returns nil, which turns the feature off.
        let good = try XCTUnwrap(JSONValue.decode(try bundledData())?.objectValue)
        func mutated(_ change: (inout [String: JSONValue]) -> Void) -> Data {
            var copy = good
            change(&copy)
            return JSONValue.object(copy).encodedData()
        }
        func mutatedBlock(_ key: String, _ change: (inout [String: JSONValue]) -> Void) -> Data {
            mutated { root in
                var block = root[key]?.objectValue ?? [:]
                change(&block)
                root[key] = .object(block)
            }
        }
        XCTAssertNotNil(FastAnswerRules.decode(mutated { _ in }), "the unchanged round trip decodes")
        for key in ["leading", "trailing", "name", "cancel_tails", "request_phrases", "question_starts", "raw_price_cues",
                    "general_forms", "errand_phrases", "assistant_wake_words", "person_names", "stopwords",
                    "private_keywords", "limits", "patterns"] {
            XCTAssertNil(FastAnswerRules.decode(mutated { $0.removeValue(forKey: key) }), "no \(key)")
        }
        XCTAssertNil(FastAnswerRules.decode(mutated { $0["stopwords"] = [] }), "an empty list")
        XCTAssertNil(FastAnswerRules.decode(mutated { $0["leading"] = ["um", " "] }), "a blank phrase")
        XCTAssertNil(FastAnswerRules.decode(mutated { $0["errand_phrases"] = "book" }), "not a list")
        XCTAssertNil(FastAnswerRules.decode(mutatedBlock("limits") { $0.removeValue(forKey: "min_words") }),
                     "a missing limit")
        XCTAssertNil(FastAnswerRules.decode(mutatedBlock("limits") { $0["min_words"] = "three" }),
                     "a limit that is not a number")
        XCTAssertNil(FastAnswerRules.decode(mutatedBlock("limits") { $0["card_min_digits"] = 20 }),
                     "a card range upside down")
        XCTAssertNil(FastAnswerRules.decode(mutatedBlock("patterns") { $0["email"] = "([a-z" }),
                     "a pattern that does not compile")
        XCTAssertNil(FastAnswerRules.decode(mutatedBlock("patterns") { $0.removeValue(forKey: "possessive") }),
                     "a missing pattern")
    }

    /// FA1-2: the strict match's lists (synonyms, aliases, neutral words, dates, countries) and limits.
    func testMatchListsDecode() throws {
        let rules = try XCTUnwrap(FastAnswerRules.load())
        let lists: [(String, [String])] = [
            ("neutral", Array(rules.neutral)), ("relative_days", rules.relativeDays), ("months", Array(rules.months)),
            ("synonym_groups", rules.synonymGroups.values.flatMap { $0 }),
            ("aliases", rules.aliasGroups.flatMap(\.forms)), ("country_words", rules.countryWords.values.flatMap { $0 }),
            ("phrase_synonyms", rules.phraseSynonyms.flatMap { $0.words + [$0.token] }),
        ]
        for (key, phrases) in lists {
            XCTAssertFalse(phrases.isEmpty, key)
            for phrase in phrases { XCTAssertEqual(FastAnswerRules.normalForm(phrase), phrase, "\(key): \(phrase)") }
        }
        // Longest phrase first, so "opening hours" is replaced before a shorter phrase could split it.
        XCTAssertEqual(rules.phraseSynonyms.map(\.words.count), rules.phraseSynonyms.map(\.words.count).sorted(by: >))
        XCTAssertTrue(rules.phraseSynonyms.contains(FastAnswerRules.PhraseSynonym(words: ["how", "much"], token: "price")))
        // A word can sit in more than one group ("hours" closes and opens).
        XCTAssertEqual(rules.synonymIndex["hours"], ["close", "open"])
        XCTAssertEqual(rules.synonymIndex["fare"], ["price"])
        // An alias group explains all of its words: "pret" explains "pret a manger".
        let pret = try XCTUnwrap(rules.aliasGroups.first { $0.forms.contains("pret") })
        XCTAssertEqual(pret.words, ["pret", "a", "manger"])
        XCTAssertEqual(rules.countryWords["GB"], ["uk", "gb", "britain", "england"])
        XCTAssertEqual(rules.datePhrases.count, rules.timeWords.count + rules.relativeDays.count)
        XCTAssertTrue(rules.datePhrases.contains(["last", "night"]))
        XCTAssertEqual(rules.limits.reverseMin, 0.5)
        XCTAssertEqual(rules.limits.reverseMinCompound, 0.8)
        XCTAssertEqual(rules.limits.fuzzyMinChars, 5)
        XCTAssertNotNil(rules.patterns.year.firstMatch(in: "2026"))
        XCTAssertNil(rules.patterns.year.firstMatch(in: "2026s"))
        XCTAssertEqual(rules.patterns.dayNumber.firstMatch(in: "23rd")?.group(1), "23")

        let good = try XCTUnwrap(JSONValue.decode(try bundledData())?.objectValue)
        func mutated(_ change: (inout [String: JSONValue]) -> Void) -> Data {
            var copy = good
            change(&copy)
            return JSONValue.object(copy).encodedData()
        }
        func mutatedBlock(_ key: String, _ change: (inout [String: JSONValue]) -> Void) -> Data {
            mutated { root in
                var block = root[key]?.objectValue ?? [:]
                change(&block)
                root[key] = .object(block)
            }
        }
        XCTAssertNotNil(FastAnswerRules.decode(mutated { _ in }), "the unchanged round trip decodes")
        for key in ["phrase_synonyms", "synonym_groups", "aliases", "neutral", "relative_days", "months",
                    "country_words", "time_words"] {
            XCTAssertNil(FastAnswerRules.decode(mutated { $0.removeValue(forKey: key) }), "no \(key)")
        }
        XCTAssertNil(FastAnswerRules.decode(mutated { $0["aliases"] = [["pret", "pret a manger"], []] }),
                     "an empty alias group")
        XCTAssertNil(FastAnswerRules.decode(mutatedBlock("synonym_groups") { $0["price"] = [] }), "an empty group")
        XCTAssertNil(FastAnswerRules.decode(mutatedBlock("phrase_synonyms") { $0["how much"] = "" }), "an empty token")
        XCTAssertNil(FastAnswerRules.decode(mutatedBlock("limits") { $0["reverse_min"] = 1.5 }), "a share over 1")
        XCTAssertNil(FastAnswerRules.decode(mutatedBlock("limits") { $0.removeValue(forKey: "fuzzy_min_chars") }),
                     "a missing match limit")
        XCTAssertNil(FastAnswerRules.decode(mutatedBlock("patterns") { $0.removeValue(forKey: "year") }),
                     "a missing match pattern")
        XCTAssertNil(FastAnswerRules.decode(mutatedBlock("patterns") { $0["day_number"] = "(\\d" }),
                     "a match pattern that does not compile")
    }

    func testFreshnessClasses() throws {
        let rules = try XCTUnwrap(FastAnswerRules.load())
        // Critique A7's examples.
        XCTAssertEqual(rules.freshnessClass(of: "who won the arsenal game last night"), .newsLive)
        XCTAssertEqual(rules.freshnessClass(of: "what time does boots close today"), .dayRelative)
        XCTAssertEqual(rules.freshnessClass(of: "is the elizabeth line running ok"), .lineStatus)
        XCTAssertEqual(rules.freshnessClass(of: "how much is a flat white at pret"), .other)

        // The query is put in normal form first; phrases match whole words; line status, then news, then the day.
        XCTAssertEqual(rules.freshnessClass(of: "Is the Northern line running TODAY?"), .lineStatus)
        XCTAssertEqual(rules.freshnessClass(of: "Did Arsenal win today?"), .newsLive)
        XCTAssertEqual(rules.freshnessClass(of: "Is Prêt still open now?"), .dayRelative)
        XCTAssertEqual(rules.freshnessClass(of: "nowhere man lyrics"), .other, "'nowhere' is not 'now'")
        XCTAssertEqual(rules.freshnessClass(of: ""), .other)

        // The shared fixture's rows (tools/fastbench checks the Python port against the same rows).
        let url = Self.iosRoot.deletingLastPathComponent()
            .appendingPathComponent("tools/fixtures/fast_answer_cases.json")
        let fixture = try XCTUnwrap(JSONValue.decode(try Data(contentsOf: url)))
        XCTAssertEqual(fixture["synthetic"], .bool(true))
        let rows = try XCTUnwrap(fixture["freshness_cases"]?.arrayValue)
        XCTAssertGreaterThanOrEqual(rows.count, 9)
        for row in rows {
            let query = try XCTUnwrap(row["query"]?.stringValue)
            let expected = try XCTUnwrap(row["class"]?.stringValue.flatMap(FastAnswerRules.Freshness.init(rawValue:)))
            XCTAssertEqual(rules.freshnessClass(of: query), expected, query)
        }
    }

    func testNormalFormFoldsDiacriticsButNotCase() {
        // Lowercase (VoiceCommandParser.normalise), then diacritics folded: what spec_replay.normalise does (NFD
        // without its Mn marks), so both ports read the same words. Unicode case folding would go further than the
        // Python port (ß to ss, ligatures split), and the two would disagree on Latin text.
        XCTAssertEqual(FastAnswerRules.normalForm("Aster, how much is a flat white at Prêt?"),
                       "aster how much is a flat white at pret")
        XCTAssertEqual(FastAnswerRules.normalForm("Naïve café in Łódź"), "naive cafe in łodz")
        XCTAssertEqual(FastAnswerRules.normalForm("STRASSE"), "strasse")
        XCTAssertEqual(FastAnswerRules.normalForm("Straße"), "straße")
        XCTAssertEqual(FastAnswerRules.normalForm("\u{FB01}sh and \u{FB00}"), "\u{FB01}sh and \u{FB00}")
        XCTAssertEqual(FastAnswerRules.normalForm("\u{0149}"), "\u{0149}")
    }
}
