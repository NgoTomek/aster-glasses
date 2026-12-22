// M1 rule tests (MEMORY_SPEC §11.1 rows Sealing, Private classifier, Conflict (vault side),
// Masking; §8 time; §10.2 expiry). Pure, table-driven. Synthetic text only.

import XCTest

final class MemoryCoreRulesTests: XCTestCase {
    private func sealed(_ text: String, asked: Bool = false) -> [String] {
        MemoryMasking.sealedValues(text, spans: MemorySealer.seal(text, askedPrivate: asked))
    }

    // MARK: Sealing (§2.4, D4)

    func testSealingTable() {
        let cases: [(String, [String])] = [
            ("Gym locker 108, code 4471", ["4471"]),
            ("Locker 108", []),
            ("Hotel room is 512", []),
            ("Wedding table is 12", []),
            ("Moved desks: now 3.07 on the third floor", []),
            ("Dinner at 6pm on 3 May", []),
            ("Friday train to Leeds leaves Piccadilly at 07:40, coach C seat 42", []),
            ("Bank sort code 20-45-77, account ends 3301", ["20-45-77", "3301"]),
            ("My NHS number is 943 476 5919", ["943 476 5919"]),
            ("Bike lock combination is 3719", ["3719"]),
            ("Office guest wifi password is bluefin-88", ["bluefin-88"]),
            ("Wifi at Mum's is BT-Hub-7C2, password rosemary22", ["rosemary22"]),
            ("The router admin password is on a sticker under the router", []),
            ("Edinburgh hotel is the Balmoral, booking reference BKG-55821", ["BKG-55821"]),
            ("Council tax reference is 6610-2283", ["6610-2283"]),
            ("Alarm code: 1234. Back door sticks", ["1234"]),
            ("Meeting moved to 2026-10-09", []),
            ("Amazon parcel locker collection code is 538211", ["538211"]),
            ("Car registration is MA21 XKD", []),
        ]
        for (text, expected) in cases {
            XCTAssertEqual(sealed(text), expected, text)
        }
        XCTAssertEqual(MemorySealer.seal("PIN 0000", askedPrivate: false).first?.rule, "S-code")
        XCTAssertEqual(MemorySealer.seal("My NHS number is 943 476 5919", askedPrivate: false).first?.rule, "S-account")
    }

    func testAskedPrivateSealsTheWholeText() {
        let text = "My sister is moving to Leeds"
        let spans = MemorySealer.seal(text, askedPrivate: true)
        XCTAssertEqual(spans, [SealedSpan(start: 0, end: text.count, rule: "S-asked")])
        XCTAssertEqual(MemoryMasking.masked(text, spans: spans), "[sealed]")
    }

    func testMaskedTextNeverHoldsASealedValue() {
        for memory in MemoryRankerFixture.memories {
            let spans = MemorySealer.seal(memory.text, askedPrivate: false)
            let masked = MemoryMasking.masked(memory.text, spans: spans)
            for value in MemoryMasking.sealedValues(memory.text, spans: spans) {
                XCTAssertFalse(masked.contains(value), memory.id)
            }
        }
        // Emoji and accents keep offsets in Characters.
        let text = "Café 👋 code 4471"
        XCTAssertEqual(MemoryMasking.masked(text, spans: MemorySealer.seal(text, askedPrivate: false)), "Café 👋 code [sealed]")
    }

    // MARK: Private classifier

    func testPrivateClassifier() {
        let privateCases: [(String, Bool)] = [
            ("Tom's flat is 4B, 22 Albert Square", false),
            ("Jo the plumber's number is 07700 900123", false),
            ("I'm allergic to penicillin", false),
            ("Started the antibiotics course on 28 September", false),
            ("Gave Tom £20 for the concert tickets", false),
            ("Dentist appointment moved to Friday", false),
            ("Sam moved to 2C Beech Road", false),
            ("Sam lives in Chorlton now", true),
        ]
        for (text, linked) in privateCases {
            let spans = MemorySealer.seal(text, askedPrivate: false)
            XCTAssertTrue(MemorySealer.isPrivate(text, spans: spans, privateHint: false, personLinked: linked), text)
        }
        for text in ["Bin day is Thursday, recycling every other week", "Hotel room is 512", "Car: level 3, row F",
                     "My usual coffee is an oat flat white", "Book club is reading Piranesi this month"] {
            XCTAssertFalse(MemorySealer.isPrivate(text, spans: [], privateHint: false, personLinked: false), text)
        }
        // The model's hint raises, never lowers.
        XCTAssertTrue(MemorySealer.isPrivate("Bin day is Thursday", spans: [], privateHint: true, personLinked: false))
        XCTAssertTrue(MemorySealer.isPrivate("code 4471", spans: MemorySealer.seal("code 4471", askedPrivate: false),
                                             privateHint: false, personLinked: false))
    }

    func testNeverOfferedClasses() {
        for text in ["Code 4471", "I'm allergic to penicillin", "I owe Tom £20", "Sam's birthday is 14 November",
                     "My sister's flat is 2C", "Account ends 3301"] {
            XCTAssertTrue(MemorySealer.isNeverOffered(text, spans: MemorySealer.seal(text, askedPrivate: false), personLinked: false), text)
        }
        XCTAssertTrue(MemorySealer.isNeverOffered("Likes freesias", spans: [], personLinked: true))
        for text in ["Car: level 3, row F", "Bin day is Thursday", "Hotel room is 512", "I prefer aisle seats"] {
            XCTAssertFalse(MemorySealer.isNeverOffered(text, spans: [], personLinked: false), text)
        }
    }

    // MARK: Subject and conflicts (§5.4, D10)

    func testSubjects() {
        XCTAssertEqual(MemoryConflicts.subject(for: "Gym locker is 214, code 1902", kind: .fact, personId: nil), "locker")
        XCTAssertEqual(MemoryConflicts.subject(for: "Gym locker 108 now", kind: .fact, personId: nil), "locker")
        XCTAssertEqual(MemoryConflicts.subject(for: "Car: level 3, row F", kind: .place, personId: nil), "car")
        XCTAssertEqual(MemoryConflicts.subject(for: "Wifi at Mum's is BT-Hub-7C2, password rosemary22", kind: .fact, personId: nil), "wifi:mum")
        XCTAssertEqual(MemoryConflicts.subject(for: "Office guest wifi password is bluefin-88", kind: .fact, personId: nil), "wifi:office")
        XCTAssertEqual(MemoryConflicts.subject(for: "Bin day is Thursday", kind: .fact, personId: nil), "bin day")
        XCTAssertEqual(MemoryConflicts.subject(for: "Moved desks: now 3.07", kind: .fact, personId: nil), "desk")
        XCTAssertEqual(MemoryConflicts.subject(for: "Office desk is 4.12 on the fourth floor", kind: .fact, personId: nil), "desk")
        XCTAssertEqual(MemoryConflicts.subject(for: "I'm vegetarian", kind: .preference, personId: nil), "pref:diet")
        let sam = UUID()
        XCTAssertEqual(MemoryConflicts.subject(for: "Sam Patel lives in flat 7A, Ancoats", kind: .fact, personId: sam),
                       "person:\(sam.uuidString.lowercased()):address")
        XCTAssertEqual(MemoryConflicts.subject(for: "Sam Patel moved to 2C, Beech Road", kind: .fact, personId: sam),
                       "person:\(sam.uuidString.lowercased()):address")
    }

    // MARK: Crash fix (24 Oct): capitals whose lowercase changes length

    /// headNoun cut `text` with indices found in `text.lowercased()`. "İ" (U+0130) lowercases to "i̇", one UTF-8 byte
    /// longer, so a fact with no marker after it cut past the end and trapped ("String index range is out of bounds"):
    /// saving such a note (MemoryVault.save -> MemoryConflicts.subject -> headNoun) killed the app.
    func testSubjectOfAFactWithADottedCapitalINeverTraps() {
        XCTAssertEqual(MemoryConflicts.headNoun(of: "İstanbul flat"), "flat")
        XCTAssertEqual(MemoryConflicts.subject(for: "İstanbul flat", kind: .fact, personId: nil), "flat")
        XCTAssertEqual(MemoryConflicts.headNoun(of: "İzmir office code 77"), "office code")
        let sam = UUID()
        XCTAssertEqual(MemoryConflicts.subject(for: "İpek likes jazz", kind: .fact, personId: sam),
                       "person:\(sam.uuidString.lowercased()):jazz")
        // Two notes about the same flat still conflict (same subject, different values).
        let old = record("İstanbul flat is 7A")
        let new = record("İstanbul flat is 9C now")
        XCTAssertEqual(MemoryConflicts.detect(new, among: [old], replaces: nil, signalsChange: true),
                       MemoryConflict(existingId: old.id, reason: .changeSignalled))
    }

    /// Capitals whose lowercase is SHORTER in UTF-8 ("ẞ" -> "ß", the Kelvin sign -> "k", the Ohm sign -> "ω") made the
    /// same cut land a letter or two early: "locke", "draw", "mete".
    func testHeadNounWithCapitalsThatLowercaseShorter() {
        XCTAssertEqual(MemoryConflicts.headNoun(of: "ẞ locker is 9"), "locker")
        XCTAssertEqual(MemoryConflicts.headNoun(of: "\u{212A}itchen drawer is 3"), "drawer")
        XCTAssertEqual(MemoryConflicts.headNoun(of: "\u{2126}hm meter is in the shed"), "meter")
    }

    /// Every scalar whose lowercase has another UTF-8 length: 3 longer (İ, Ⱥ, Ⱦ) and 24 shorter (ẞ, the Kelvin, Ohm and
    /// Angstrom signs, 20 Latin Extended-C/D capitals). Without a marker the cut is the end of the text; with one, the
    /// marker's own position.
    static let lengthChangingCapitals: [UInt32] = [
        0x0130, 0x023A, 0x023E, 0x1E9E, 0x2126, 0x212A, 0x212B, 0x2C62, 0x2C64, 0x2C6D, 0x2C6E, 0x2C6F, 0x2C70, 0x2C7E,
        0x2C7F, 0xA78D, 0xA7AA, 0xA7AB, 0xA7AC, 0xA7AD, 0xA7AE, 0xA7B0, 0xA7B1, 0xA7B2, 0xA7C5, 0xA7CB, 0xA7DC,
    ]

    func testHeadNounNeverTrapsOnACapitalWhoseLowercaseChangesLength() {
        for v in Self.lengthChangingCapitals {
            let c = String(Character(Unicode.Scalar(v)!))
            let name = "U+" + String(v, radix: 16, uppercase: true)
            XCTAssertEqual(MemoryConflicts.headNoun(of: c + "x flat"), "flat", name)
            XCTAssertEqual(MemoryConflicts.headNoun(of: c + c + " locker is 108"), "locker", name)
        }
    }

    /// Ordinary facts keep exactly the head noun they had before the fix (these expectations also pass on the old code):
    /// markers in capitals, "=", " - ", a digit before any marker, accents, Greek, only a stop word before the marker.
    func testHeadNounOfOrdinaryFactsIsUnchanged() {
        let cases: [(text: String, head: String?)] = [
            ("Gym locker is 108", "locker"), ("GYM LOCKER IS 108", "locker"), ("Bin day is Thursday", "bin day"),
            ("Bin Day Is Thursday", "bin day"), ("Car: level 3, row F", "car"), ("Office desk is 4.12 on the fourth floor", "desk"),
            ("Moved desks: now 3.07", "desk"), ("Gym locker 108 now", "locker"), ("Hotel Room Is 512", "room"),
            ("Wedding table AT the Ritz", "table"), ("Passport number = 123", "passport number"), ("Dentist - Tuesday 3pm", "dentist"),
            ("Café table is 12", "table"), ("Zürich flat is on Bahnhofstrasse", "flat"), ("Mum's birthday is 3 May", "birthday"),
            ("Note: wifi code is 4471", nil), ("Große Pizza order was 2", "order"), ("Locker", "locker"), ("", nil),
            ("The car park FOR the gym is level 2", "park"), ("Ελλάδα trip is in May", "trip"),
            ("Spare keys are under the mat", "spare key"),
        ]
        for c in cases { XCTAssertEqual(MemoryConflicts.headNoun(of: c.text), c.head, c.text) }
    }

    private func record(_ text: String, kind: MemoryKind = .fact, personId: UUID? = nil, at: Date = Date()) -> MemoryRecord {
        let spans = MemorySealer.seal(text, askedPrivate: false)
        return MemoryRecord(id: UUID(), kind: kind, text: text, subject: MemoryConflicts.subject(for: text, kind: kind, personId: personId),
                            sealedSpans: spans, isPrivate: !spans.isEmpty, pinned: false, personId: personId, place: nil,
                            createdAt: at, updatedAt: at, dateUnknown: false, timeZone: "Europe/London", expiresAt: nil,
                            source: .voiceAsked, consentSurface: .lens, version: 1)
    }

    func testConflictDetection() {
        let old = record("Gym locker 214")
        let new = record("Gym locker 108 now")
        XCTAssertEqual(MemoryConflicts.detect(new, among: [old], replaces: nil, signalsChange: true),
                       MemoryConflict(existingId: old.id, reason: .changeSignalled))
        XCTAssertEqual(MemoryConflicts.detect(new, among: [old], replaces: nil, signalsChange: false),
                       MemoryConflict(existingId: old.id, reason: .other))
        let oldWithCode = record("Gym locker is 214, code 1902")
        XCTAssertEqual(MemoryConflicts.detect(record("Gym locker 108"), among: [oldWithCode], replaces: nil, signalsChange: true)?.reason,
                       .oldHeldMore(note: "Old note also had a code"))
        // Different subject: no conflict. Same values: no conflict.
        XCTAssertNil(MemoryConflicts.detect(record("Hotel room is 512"), among: [old], replaces: nil, signalsChange: true))
        XCTAssertNil(MemoryConflicts.detect(record("The gym locker 214"), among: [old], replaces: nil, signalsChange: false))
        // `replaces` names an existing id.
        let other = record("Bin day is Thursday")
        XCTAssertEqual(MemoryConflicts.detect(record("Bins go out Friday"), among: [other], replaces: other.id, signalsChange: false)?.existingId,
                       other.id)
        // Person + attribute.
        let sam = UUID()
        let flat = record("Sam Patel lives in flat 7A, Ancoats", personId: sam)
        XCTAssertEqual(MemoryConflicts.detect(record("Sam Patel moved to 2C, Beech Road", personId: sam), among: [flat],
                                              replaces: nil, signalsChange: true)?.reason, .changeSignalled)
        XCTAssertTrue(MemoryConflicts.signalsChange("Gym locker is 108 now"))
        XCTAssertFalse(MemoryConflicts.signalsChange("Gym locker is 108"))
    }

    func testNormalisedKey() {
        XCTAssertEqual(MemoryConflicts.normalisedKey("Code four four seven one."), MemoryConflicts.normalisedKey("code 4471"))
        XCTAssertEqual(MemoryConflicts.normalisedKey("Table  twenty two"), "table 22")
        XCTAssertEqual(MemoryConflicts.normalisedKey("Bin day is THURSDAY!"), "bin day is thursday")
        XCTAssertNotEqual(MemoryConflicts.normalisedKey("Locker 108"), MemoryConflicts.normalisedKey("Locker 180"))
    }

    // MARK: Time (§8, §10.2)

    private var london: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Europe/London")!
        return c
    }

    private func at(_ s: String) -> Date { MemoryCoreRankerTests.iso(s) }

    func testWindows() {
        let now = at("2026-10-01T18:00:00+01:00") // Thursday
        XCTAssertEqual(MemoryTimeParser.window(in: "yesterday", now: now, calendar: london),
                       DateInterval(start: at("2026-09-30T00:00:00+01:00"), end: at("2026-10-01T00:00:00+01:00")))
        XCTAssertEqual(MemoryTimeParser.window(in: "this morning", now: now, calendar: london),
                       DateInterval(start: at("2026-10-01T00:00:00+01:00"), end: at("2026-10-01T12:00:00+01:00")))
        XCTAssertEqual(MemoryTimeParser.window(in: "last weekend", now: now, calendar: london),
                       DateInterval(start: at("2026-09-26T00:00:00+01:00"), end: at("2026-09-28T00:00:00+01:00")))
        XCTAssertEqual(MemoryTimeParser.window(in: "last week", now: now, calendar: london),
                       DateInterval(start: at("2026-09-21T00:00:00+01:00"), end: at("2026-09-28T00:00:00+01:00")))
        XCTAssertNil(MemoryTimeParser.window(in: "where did I park", now: now, calendar: london))
    }

    func testExpiryPhrases() {
        let now = at("2026-10-01T15:00:00+01:00") // Thursday
        XCTAssertEqual(MemoryTimeParser.expiry(phrase: "for today", kind: .fact, now: now, calendar: london), at("2026-10-02T04:00:00+01:00"))
        XCTAssertEqual(MemoryTimeParser.expiry(phrase: "tonight", kind: .fact, now: now, calendar: london), at("2026-10-02T04:00:00+01:00"))
        XCTAssertEqual(MemoryTimeParser.expiry(phrase: "this week", kind: .fact, now: now, calendar: london), at("2026-10-04T23:59:00+01:00"))
        XCTAssertEqual(MemoryTimeParser.expiry(phrase: "until 6", kind: .fact, now: now, calendar: london), at("2026-10-01T18:00:00+01:00"))
        XCTAssertEqual(MemoryTimeParser.expiry(phrase: "until 6:30pm", kind: .fact, now: now, calendar: london), at("2026-10-01T18:30:00+01:00"))
        XCTAssertEqual(MemoryTimeParser.expiry(phrase: "24h", kind: .fact, now: now, calendar: london), now.addingTimeInterval(86_400))
        XCTAssertEqual(MemoryTimeParser.expiry(phrase: "2 hours", kind: .fact, now: now, calendar: london), now.addingTimeInterval(7_200))
        XCTAssertEqual(MemoryTimeParser.expiry(phrase: "2026-10-03T12:00:00+01:00", kind: .fact, now: now, calendar: london),
                       at("2026-10-03T12:00:00+01:00"))
        // A place with no phrase: 24 h. A fact with none: no expiry. Nonsense: the default.
        XCTAssertEqual(MemoryTimeParser.expiry(phrase: nil, kind: .place, now: now, calendar: london), now.addingTimeInterval(86_400))
        XCTAssertNil(MemoryTimeParser.expiry(phrase: nil, kind: .fact, now: now, calendar: london))
        XCTAssertNil(MemoryTimeParser.expiry(phrase: "whenever", kind: .fact, now: now, calendar: london))
        XCTAssertNil(MemoryTimeParser.expiry(phrase: "2020-01-01T00:00:00Z", kind: .fact, now: now, calendar: london))
    }

    // MARK: People (§9)

    func testNamesFromTheWearersWords() {
        XCTAssertEqual(MemoryPeople.possessiveNames(in: "Sam Patel's partner is Alex"), ["Sam Patel"])
        XCTAssertEqual(MemoryPeople.possessiveNames(in: "Remember my colleague Priya likes tea"), ["Priya"])
        XCTAssertEqual(MemoryPeople.possessiveNames(in: "Friday's train is at 7"), [])
        XCTAssertEqual(MemoryPeople.possessiveNames(in: "My gym is PureGym"), [])
        XCTAssertEqual(MemoryPeople.possessiveNames(in: "Remember Tom's dog is called Biscuit"), ["Tom"])
    }
}
