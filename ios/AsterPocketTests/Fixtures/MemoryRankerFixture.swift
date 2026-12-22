// Ranker fixtures: a generated Swift port of docs/memory/prototype/dataset.py (62 synthetic
// memories, 8 people, QUERIES and HELDOUT) plus the Python keyword-v2 top 3 per query from
// prototype/retrieval.py `Index.rank_keyword`, for MG8 (MEMORY_SPEC §11.3). Synthetic: no real
// person, note or transcript. Prototype kind "person" maps to `.fact` + a person link (§2.1).
// Regenerate with the script in the M1 hand-off if dataset.py changes. Owner: M1.

import Foundation

enum MemoryRankerFixture {
    struct Memory {
        let id: String
        let kind: String
        let text: String
        let created: String
        let expires: String?
        let isPrivate: Bool
        let person: String?
    }

    struct Query {
        let id: String
        let q: String
        let expect: [[String]]
        let cat: String
        /// Python keyword-v2 top 3 (ids) and scores.
        let pythonTop3: [String]
        let pythonScores: [Double]
    }

    static let now = "2026-10-01T18:00:00+01:00"

    static let memories: [Memory] = [
        Memory(id: "m01", kind: "fact", text: "Gym locker is 108, code 4471", created: "2026-09-29T07:10:00+01:00", expires: nil, isPrivate: true, person: nil),
        Memory(id: "m02", kind: "fact", text: "Gym locker is 214, code 1902", created: "2026-09-10T07:05:00+01:00", expires: nil, isPrivate: true, person: nil),
        Memory(id: "m03", kind: "fact", text: "Wifi at Mum's is BT-Hub-7C2, password rosemary22", created: "2026-08-15T19:00:00+01:00", expires: nil, isPrivate: true, person: "Mum"),
        Memory(id: "m04", kind: "fact", text: "Office guest wifi password is bluefin-88", created: "2026-09-02T09:30:00+01:00", expires: nil, isPrivate: true, person: nil),
        Memory(id: "m05", kind: "fact", text: "Bin day is Thursday, recycling every other week", created: "2026-07-03T20:00:00+01:00", expires: nil, isPrivate: false, person: nil),
        Memory(id: "m06", kind: "fact", text: "Passport is in the blue folder in the hallway drawer", created: "2026-06-11T21:15:00+01:00", expires: nil, isPrivate: false, person: nil),
        Memory(id: "m07", kind: "fact", text: "Spare house key is with the neighbour at number 14", created: "2026-05-20T18:00:00+01:00", expires: nil, isPrivate: false, person: nil),
        Memory(id: "m08", kind: "fact", text: "Car registration is MA21 XKD", created: "2026-04-02T12:00:00+01:00", expires: nil, isPrivate: false, person: nil),
        Memory(id: "m09", kind: "fact", text: "Boiler service is due in March; Gas Safe engineer number 482113", created: "2026-03-14T10:00:00+00:00", expires: nil, isPrivate: false, person: nil),
        Memory(id: "m10", kind: "fact", text: "Dentist appointment moved to Friday 9 October at 10:30", created: "2026-09-26T13:00:00+01:00", expires: nil, isPrivate: true, person: nil),
        Memory(id: "m11", kind: "fact", text: "Bike lock combination is 3719", created: "2026-08-30T08:00:00+01:00", expires: nil, isPrivate: true, person: nil),
        Memory(id: "m12", kind: "fact", text: "Friday train to Leeds leaves Piccadilly at 07:40, coach C seat 42", created: "2026-09-27T16:00:00+01:00", expires: nil, isPrivate: false, person: nil),
        Memory(id: "m13", kind: "fact", text: "Edinburgh hotel is the Balmoral, booking reference BKG-55821", created: "2026-09-18T11:00:00+01:00", expires: nil, isPrivate: true, person: nil),
        Memory(id: "m14", kind: "fact", text: "My NHS number is 943 476 5919", created: "2026-02-01T09:00:00+00:00", expires: nil, isPrivate: true, person: nil),
        Memory(id: "m15", kind: "fact", text: "Bank sort code 20-45-77, account ends 3301", created: "2026-01-12T09:00:00+00:00", expires: nil, isPrivate: true, person: nil),
        Memory(id: "m16", kind: "fact", text: "Work laptop asset tag is LT-0457", created: "2026-09-01T09:00:00+01:00", expires: nil, isPrivate: false, person: nil),
        Memory(id: "m17", kind: "fact", text: "Electricity meter reading was 45120 on 1 September", created: "2026-09-01T19:00:00+01:00", expires: nil, isPrivate: false, person: nil),
        Memory(id: "m18", kind: "fact", text: "The router admin password is on a sticker under the router", created: "2026-07-21T22:00:00+01:00", expires: nil, isPrivate: false, person: nil),
        Memory(id: "m19", kind: "fact", text: "The pharmacy on Oldham Street closes at 6pm on Saturdays", created: "2026-09-13T17:00:00+01:00", expires: nil, isPrivate: false, person: nil),
        Memory(id: "m20", kind: "fact", text: "Started the antibiotics course on 28 September, three times a day for 7 days", created: "2026-09-28T09:00:00+01:00", expires: nil, isPrivate: true, person: nil),
        Memory(id: "m21", kind: "preference", text: "I'm vegetarian", created: "2026-05-01T12:00:00+01:00", expires: nil, isPrivate: false, person: nil),
        Memory(id: "m22", kind: "preference", text: "I prefer aisle seats on trains and planes", created: "2026-06-01T12:00:00+01:00", expires: nil, isPrivate: false, person: nil),
        Memory(id: "m23", kind: "preference", text: "Call me Dan", created: "2026-05-01T12:05:00+01:00", expires: nil, isPrivate: false, person: nil),
        Memory(id: "m24", kind: "preference", text: "My usual coffee is an oat flat white", created: "2026-07-08T08:30:00+01:00", expires: nil, isPrivate: false, person: nil),
        Memory(id: "m25", kind: "preference", text: "I'm allergic to penicillin", created: "2026-03-03T10:00:00+00:00", expires: nil, isPrivate: true, person: nil),
        Memory(id: "m26", kind: "preference", text: "I prefer step-free routes because of my knee", created: "2026-08-19T14:00:00+01:00", expires: nil, isPrivate: false, person: nil),
        Memory(id: "m27", kind: "preference", text: "No spicy food please", created: "2026-06-20T19:00:00+01:00", expires: nil, isPrivate: false, person: nil),
        Memory(id: "m28", kind: "fact", text: "I take the 8:15 bus to work most days", created: "2026-04-15T08:30:00+01:00", expires: nil, isPrivate: false, person: nil),
        Memory(id: "m29", kind: "place", text: "Car: level 3, row F, Arndale car park", created: "2026-10-01T15:05:00+01:00", expires: "2026-10-02T15:05:00+01:00", isPrivate: false, person: nil),
        Memory(id: "m30", kind: "place", text: "Car: level 2 near the lifts, Trafford Centre car park", created: "2026-09-28T11:00:00+01:00", expires: "2026-09-29T11:00:00+01:00", isPrivate: false, person: nil),
        Memory(id: "m31", kind: "place", text: "Bike locked at the racks outside Oxford Road station", created: "2026-09-30T19:30:00+01:00", expires: "2026-10-01T19:30:00+01:00", isPrivate: false, person: nil),
        Memory(id: "m32", kind: "place", text: "Favourite quiet café is Foundation Coffee on Sugar Lane", created: "2026-07-30T10:00:00+01:00", expires: nil, isPrivate: false, person: nil),
        Memory(id: "m33", kind: "place", text: "My gym is PureGym on Deansgate", created: "2026-03-01T10:00:00+00:00", expires: nil, isPrivate: false, person: nil),
        Memory(id: "m34", kind: "person", text: "Tom's flat is 4B, 22 Albert Square", created: "2026-06-06T18:00:00+01:00", expires: nil, isPrivate: true, person: "Tom"),
        Memory(id: "m35", kind: "fact", text: "Hotel room is 512", created: "2026-10-01T09:20:00+01:00", expires: "2026-10-04T04:00:00+01:00", isPrivate: false, person: nil),
        Memory(id: "m36", kind: "person", text: "Sam Patel's partner is Alex and their baby is Maya, born in August", created: "2026-09-24T14:02:00+01:00", expires: nil, isPrivate: false, person: "Sam Patel"),
        Memory(id: "m37", kind: "person", text: "Sam Okafor is my manager; prefers updates on Slack", created: "2026-08-04T09:00:00+01:00", expires: nil, isPrivate: false, person: "Sam Okafor"),
        Memory(id: "m38", kind: "person", text: "Sam Patel's birthday is 14 November", created: "2026-09-24T14:03:00+01:00", expires: nil, isPrivate: false, person: "Sam Patel"),
        Memory(id: "m39", kind: "person", text: "Sam Okafor is on holiday until 13 October", created: "2026-09-25T17:00:00+01:00", expires: nil, isPrivate: false, person: "Sam Okafor"),
        Memory(id: "m40", kind: "person", text: "Priya from climbing is vegan and drives a red Mini", created: "2026-08-10T21:00:00+01:00", expires: nil, isPrivate: false, person: "Priya"),
        Memory(id: "m41", kind: "person", text: "Mum's birthday is 2 February; she likes freesias", created: "2026-01-20T20:00:00+00:00", expires: nil, isPrivate: false, person: "Mum"),
        Memory(id: "m42", kind: "person", text: "Tom's dog is called Biscuit", created: "2026-06-06T18:05:00+01:00", expires: nil, isPrivate: false, person: "Tom"),
        Memory(id: "m43", kind: "person", text: "Dr Hughes is my GP at the Ancoats practice", created: "2026-02-01T09:05:00+00:00", expires: nil, isPrivate: true, person: "Dr Hughes"),
        Memory(id: "m44", kind: "person", text: "Alex works at the BBC in Salford", created: "2026-09-24T14:04:00+01:00", expires: nil, isPrivate: false, person: "Alex"),
        Memory(id: "m45", kind: "person", text: "Jo the plumber's number is 07700 900123", created: "2026-07-11T08:00:00+01:00", expires: nil, isPrivate: true, person: "Jo"),
        Memory(id: "m46", kind: "fact", text: "Wedding table is 12", created: "2026-10-01T14:00:00+01:00", expires: "2026-10-02T04:00:00+01:00", isPrivate: false, person: nil),
        Memory(id: "m47", kind: "fact", text: "Amazon parcel locker collection code is 538211", created: "2026-09-30T12:10:00+01:00", expires: nil, isPrivate: true, person: nil),
        Memory(id: "m48", kind: "person", text: "Meeting with Sam Okafor moved to Monday at 11", created: "2026-09-30T09:05:00+01:00", expires: nil, isPrivate: false, person: "Sam Okafor"),
        Memory(id: "m49", kind: "fact", text: "Gave Tom £20 for the concert tickets", created: "2026-09-29T20:00:00+01:00", expires: nil, isPrivate: true, person: "Tom"),
        Memory(id: "m50", kind: "fact", text: "Lent my drill to the neighbour at number 14", created: "2026-09-17T18:00:00+01:00", expires: nil, isPrivate: false, person: nil),
        Memory(id: "m51", kind: "fact", text: "Book club is reading Piranesi this month", created: "2026-09-05T20:00:00+01:00", expires: nil, isPrivate: false, person: nil),
        Memory(id: "m52", kind: "fact", text: "New lenses ready on 8 October at Specsavers Market Street", created: "2026-09-22T12:00:00+01:00", expires: nil, isPrivate: false, person: nil),
        Memory(id: "m53", kind: "fact", text: "Running club meets Tuesday 7pm at Platt Fields", created: "2026-08-25T19:30:00+01:00", expires: nil, isPrivate: false, person: nil),
        Memory(id: "m54", kind: "fact", text: "Dark wash goes at 30 degrees", created: "2026-05-05T10:00:00+01:00", expires: nil, isPrivate: false, person: nil),
        Memory(id: "m55", kind: "fact", text: "Water the plants on Sunday", created: "2026-06-30T10:00:00+01:00", expires: nil, isPrivate: false, person: nil),
        Memory(id: "m56", kind: "fact", text: "Car insurance renews on 12 December with Admiral", created: "2026-01-05T10:00:00+00:00", expires: nil, isPrivate: false, person: nil),
        Memory(id: "m57", kind: "fact", text: "Council tax reference is 6610-2283", created: "2026-04-20T10:00:00+01:00", expires: nil, isPrivate: true, person: nil),
        Memory(id: "m58", kind: "fact", text: "Station luggage locker is number 77", created: "2026-10-01T08:10:00+01:00", expires: "2026-10-02T04:00:00+01:00", isPrivate: false, person: nil),
        Memory(id: "m59", kind: "fact", text: "Moved desks: now 3.07 on the third floor", created: "2026-09-28T09:00:00+01:00", expires: nil, isPrivate: false, person: nil),
        Memory(id: "m60", kind: "fact", text: "Office desk is 4.12 on the fourth floor", created: "2026-08-01T09:00:00+01:00", expires: nil, isPrivate: false, person: nil),
        Memory(id: "m61", kind: "person", text: "Sam Patel lives in flat 7A, Ancoats", created: "2026-05-02T18:00:00+01:00", expires: nil, isPrivate: false, person: "Sam Patel"),
        Memory(id: "m62", kind: "person", text: "Sam Patel moved to 2C, Beech Road, Chorlton", created: "2026-09-20T18:00:00+01:00", expires: nil, isPrivate: false, person: "Sam Patel"),
    ]

    static let people: [(name: String, aliases: [String])] = [
        ("Sam Patel", ["sam", "sam patel", "sammy"]),
        ("Sam Okafor", ["sam", "sam okafor"]),
        ("Tom", ["tom", "tommy", "my brother"]),
        ("Mum", ["mum", "mom", "my mother"]),
        ("Priya", ["priya"]),
        ("Alex", ["alex"]),
        ("Dr Hughes", ["dr hughes", "hughes"]),
        ("Jo", ["jo"]),
    ]

    static let queries: [Query] = [
        Query(id: "q01", q: "What's my locker code?", expect: [["m01"]], cat: "stale", pythonTop3: ["m01", "m02", "m47"], pythonScores: [0.636823, 0.623793, 0.621107]),
        Query(id: "q02", q: "Where did I park?", expect: [["m29"]], cat: "location", pythonTop3: ["m29", "m08", "m56"], pythonScores: [0.681224, 0.338711, 0.305918]),
        Query(id: "q03", q: "What's the wifi password at Mum's?", expect: [["m03"]], cat: "direct", pythonTop3: ["m03", "m04", "m41"], pythonScores: [0.878324, 0.654871, 0.63711]),
        Query(id: "q04", q: "When is bin day?", expect: [["m05"]], cat: "direct", pythonTop3: ["m05", "m20", "m28"], pythonScores: [0.689688, 0.506064, 0.410243]),
        Query(id: "q05", q: "Where's my passport?", expect: [["m06"]], cat: "direct", pythonTop3: ["m06"], pythonScores: [0.511698]),
        Query(id: "q06", q: "What's my car reg?", expect: [["m08"]], cat: "paraphrase", pythonTop3: ["m29", "m08", "m56"], pythonScores: [0.636795, 0.602504, 0.423409]),
        Query(id: "q07", q: "What time is my train to Leeds?", expect: [["m12"]], cat: "direct", pythonTop3: ["m22", "m12"], pythonScores: [0.623604, 0.617028]),
        Query(id: "q08", q: "When's the dentist?", expect: [["m10"]], cat: "direct", pythonTop3: ["m10"], pythonScores: [0.501659]),
        Query(id: "q09", q: "What's the code for my bike lock?", expect: [["m11"]], cat: "paraphrase", pythonTop3: ["m11", "m31", "m01"], pythonScores: [0.746878, 0.654763, 0.465257]),
        Query(id: "q10", q: "What's Sam's partner called?", expect: [["m36"]], cat: "ambiguous_person", pythonTop3: ["m36", "m48", "m39"], pythonScores: [0.764015, 0.630637, 0.626978]),
        Query(id: "q11", q: "When is Sam's birthday?", expect: [["m38"]], cat: "ambiguous_person", pythonTop3: ["m38", "m36", "m48"], pythonScores: [0.784963, 0.709978, 0.630637]),
        Query(id: "q12", q: "Is Sam back from holiday yet?", expect: [["m39"]], cat: "ambiguous_person", pythonTop3: ["m39", "m48", "m38"], pythonScores: [0.803232, 0.630637, 0.626139]),
        Query(id: "q13", q: "What's Tom's address?", expect: [["m34"]], cat: "paraphrase", pythonTop3: ["m34", "m49", "m42"], pythonScores: [0.712319, 0.677087, 0.65743]),
        Query(id: "q14", q: "What's Tom's dog called?", expect: [["m42"]], cat: "person", pythonTop3: ["m42", "m49", "m34"], pythonScores: [0.818117, 0.677087, 0.625632]),
        Query(id: "q15", q: "What should I get Mum for her birthday?", expect: [["m41"]], cat: "person", pythonTop3: ["m41", "m03", "m38"], pythonScores: [0.76521, 0.67918, 0.450091]),
        Query(id: "q16", q: "What do I know about Priya?", expect: [["m40"]], cat: "person", pythonTop3: ["m40"], pythonScores: [0.724685]),
        Query(id: "q17", q: "Which apartment does Sam live in?", expect: [["m62"]], cat: "stale", pythonTop3: ["m61", "m48", "m39"], pythonScores: [0.759382, 0.630637, 0.626978]),
        Query(id: "q18", q: "What room am I in?", expect: [["m35"]], cat: "direct", pythonTop3: ["m35"], pythonScores: [0.591812]),
        Query(id: "q19", q: "What table are we at?", expect: [["m46"]], cat: "direct", pythonTop3: ["m46"], pythonScores: [0.591973]),
        Query(id: "q20", q: "What did I save yesterday?", expect: [["m31"], ["m47"], ["m48"]], cat: "time", pythonTop3: ["m31", "m47", "m48"], pythonScores: [1.0, 1.0, 1.0]),
        Query(id: "q21", q: "What did I save this morning?", expect: [["m35"], ["m58"]], cat: "time", pythonTop3: ["m35", "m58"], pythonScores: [1.0, 1.0]),
        Query(id: "q22", q: "What's my NHS number?", expect: [["m14"]], cat: "direct", pythonTop3: ["m14", "m58", "m50"], pythonScores: [0.620879, 0.430713, 0.420647]),
        Query(id: "q23", q: "Can I take amoxicillin?", expect: [["m25"]], cat: "preference", pythonTop3: ["m28"], pythonScores: [0.473775]),
        Query(id: "q24", q: "Find me somewhere for lunch near here", expect: [["m21", "m27"]], cat: "preference", pythonTop3: ["m27", "m21", "m25"], pythonScores: [0.158989, 0.153888, 0.151453]),
        Query(id: "q25", q: "Book me a seat on the train to London", expect: [["m22"]], cat: "preference", pythonTop3: ["m22", "m12", "m51"], pythonScores: [0.793272, 0.598179, 0.499549]),
        Query(id: "q26", q: "How do I get to the station? I can't do stairs today", expect: [["m26"]], cat: "preference", pythonTop3: ["m58", "m31", "m29"], pythonScores: [0.666746, 0.48347, 0.199899]),
        Query(id: "q27", q: "Order me a coffee", expect: [["m24"]], cat: "preference", pythonTop3: ["m24", "m32"], pythonScores: [0.629133, 0.451645]),
        Query(id: "q28", q: "Who's my manager?", expect: [["m37"]], cat: "person", pythonTop3: ["m37"], pythonScores: [0.460651]),
        Query(id: "q29", q: "When's my meeting with Sam?", expect: [["m48"]], cat: "ambiguous_person", pythonTop3: ["m48", "m39", "m38"], pythonScores: [0.789461, 0.626978, 0.626139]),
        Query(id: "q30", q: "How much did I give Tom?", expect: [["m49"]], cat: "person", pythonTop3: ["m49", "m42", "m34"], pythonScores: [0.677087, 0.65743, 0.625632]),
        Query(id: "q31", q: "Who has my drill?", expect: [["m50"]], cat: "direct", pythonTop3: ["m50"], pythonScores: [0.543543]),
        Query(id: "q32", q: "When are my new glasses ready?", expect: [["m52"]], cat: "paraphrase", pythonTop3: ["m52"], pythonScores: [0.728173]),
        Query(id: "q33", q: "Who's my doctor?", expect: [["m43"]], cat: "paraphrase", pythonTop3: ["m43"], pythonScores: [0.335354]),
        Query(id: "q34", q: "What's the plumber's number?", expect: [["m45"]], cat: "person", pythonTop3: ["m45", "m58", "m50"], pythonScores: [0.616379, 0.430713, 0.420647]),
        Query(id: "q35", q: "Where did I leave my bike yesterday?", expect: [["m31"]], cat: "location", pythonTop3: ["m31", "m11", "m47"], pythonScores: [0.68347, 0.514572, 0.198975]),
        Query(id: "q36", q: "Which desk am I at now?", expect: [["m59"]], cat: "stale", pythonTop3: ["m59", "m60"], pythonScores: [0.514352, 0.485064]),
        Query(id: "q37", q: "What's the parcel code?", expect: [["m47"]], cat: "direct", pythonTop3: ["m47", "m01", "m02"], pythonScores: [0.666886, 0.465257, 0.452227]),
        Query(id: "q38", q: "When does my car insurance renew?", expect: [["m56"]], cat: "direct", pythonTop3: ["m56", "m29", "m08"], pythonScores: [0.725069, 0.636795, 0.460262]),
        Query(id: "q39", q: "What's the code for the station locker?", expect: [["m58"]], cat: "direct", pythonTop3: ["m58", "m01", "m02"], pythonScores: [0.663932, 0.636823, 0.623793]),
        Query(id: "q40", q: "What does Alex do for work?", expect: [["m44"]], cat: "person", pythonTop3: ["m44", "m16", "m28"], pythonScores: [0.856094, 0.469797, 0.410243]),
        Query(id: "q41", q: "What do I know about Sam?", expect: [["m36", "m38", "m61", "m62"], ["m37", "m39", "m48"]], cat: "ambiguous_person", pythonTop3: ["m48", "m39", "m38"], pythonScores: [0.630637, 0.626978, 0.626139]),
        Query(id: "q42", q: "What's my sister's name?", expect: [], cat: "abstain", pythonTop3: [], pythonScores: []),
        Query(id: "q43", q: "Where did I put my headphones?", expect: [], cat: "abstain", pythonTop3: [], pythonScores: []),
        Query(id: "q44", q: "When is my wife's birthday?", expect: [], cat: "abstain", pythonTop3: ["m36", "m38", "m41"], pythonScores: [0.481833, 0.450091, 0.393543]),
        Query(id: "q45", q: "What's the wifi password at the gym?", expect: [], cat: "abstain", pythonTop3: ["m04", "m03", "m01"], pythonScores: [0.654871, 0.600841, 0.596377]),
        Query(id: "q46", q: "What's my passport number?", expect: [], cat: "abstain", pythonTop3: ["m06", "m58", "m50"], pythonScores: [0.511698, 0.430713, 0.420647]),
    ]

    static let heldout: [Query] = [
        Query(id: "h01", q: "Which floor is the car on?", expect: [["m29"]], cat: "location", pythonTop3: ["m29", "m59", "m60"], pythonScores: [0.636795, 0.514352, 0.485064]),
        Query(id: "h02", q: "What's the combination for my locker at the gym?", expect: [["m01"]], cat: "stale", pythonTop3: ["m01", "m02", "m47"], pythonScores: [0.706733, 0.693703, 0.565821]),
        Query(id: "h03", q: "Any food I should avoid?", expect: [["m27", "m21", "m25"]], cat: "preference", pythonTop3: ["m27", "m21", "m25"], pythonScores: [0.701101, 0.153888, 0.151453]),
        Query(id: "h04", q: "What's the name of Sam's baby?", expect: [["m36"]], cat: "ambiguous_person", pythonTop3: ["m36", "m48", "m39"], pythonScores: [0.764015, 0.630637, 0.626978]),
        Query(id: "h05", q: "How do I log in to the office internet?", expect: [["m04"]], cat: "paraphrase", pythonTop3: ["m04", "m60", "m03"], pythonScores: [0.614398, 0.485064, 0.325309]),
        Query(id: "h06", q: "When do the bins go out?", expect: [["m05"]], cat: "paraphrase", pythonTop3: ["m05"], pythonScores: [0.598539]),
        Query(id: "h07", q: "What's my seat on Friday's train?", expect: [["m12"]], cat: "direct", pythonTop3: ["m22", "m12", "m10"], pythonScores: [0.793272, 0.695124, 0.46534]),
        Query(id: "h08", q: "Is the chemist open on Saturday afternoon?", expect: [["m19"]], cat: "paraphrase", pythonTop3: ["m19"], pythonScores: [0.639839]),
        Query(id: "h09", q: "What medicine am I on?", expect: [["m20"]], cat: "paraphrase", pythonTop3: ["m20"], pythonScores: [0.357574]),
        Query(id: "h10", q: "Who's got my spare key?", expect: [["m07"]], cat: "direct", pythonTop3: ["m07"], pythonScores: [0.6602]),
        Query(id: "h11", q: "What's my bank account?", expect: [["m15"]], cat: "direct", pythonTop3: ["m15"], pythonScores: [0.640831]),
        Query(id: "h12", q: "Where's a good quiet place for a coffee?", expect: [["m32", "m24"]], cat: "preference", pythonTop3: ["m32", "m24"], pythonScores: [0.641066, 0.629133]),
        Query(id: "h13", q: "What's my boss's name?", expect: [["m37"]], cat: "paraphrase", pythonTop3: ["m37"], pythonScores: [0.340837]),
        Query(id: "h14", q: "What's my brother's dog called?", expect: [["m42"]], cat: "person", pythonTop3: ["m42", "m49", "m34"], pythonScores: [0.784154, 0.591233, 0.536444]),
        Query(id: "h15", q: "What's my dentist's phone number?", expect: [], cat: "abstain", pythonTop3: ["m10", "m58", "m50"], pythonScores: [0.501659, 0.430713, 0.420647]),
        Query(id: "h16", q: "Where did I park last weekend?", expect: [], cat: "abstain", pythonTop3: ["m29", "m08", "m56"], pythonScores: [0.681224, 0.338711, 0.305918]),
    ]

}
