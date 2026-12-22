// Next phone build (int-next), the early crash hunt's memory-privacy-1 (mini-session crash/confirmed-early.json): the
// older-lookups line read up to 60 earlier conversations turn by turn (`RecentContextPolicy.archiveTurns`, whose
// forgotten-note check hashes every content word of every line it scans) on the main actor, at every cold connect and in
// the renewal swap, although only a conversation with an ask from the 7-day window can add to the line. Synthetic
// conversations and searches. Nothing here is hardware-verified.

import XCTest

final class Quality25OctOlderLookupsScanTests: XCTestCase {
    private let london = TimeZone(identifier: "Europe/London")!
    /// Mon 26 Oct 2026 12:00 in London (GMT).
    private let noon = Date(timeIntervalSince1970: 1_793_016_000)
    /// A forgotten note (Memory or "forget that"), so the forgotten-shape check runs on every scanned line.
    private let shapes = [MemoryExtraction.forgottenShape("the spare key is under the blue flowerpot")]

    private func line(_ speaker: MemoryTranscriptLine.Speaker, _ text: String, _ when: Date, aside: String? = nil,
                      tool: String? = nil, forgotten: Bool = false, isPrivate: Bool? = nil) -> MemoryTranscriptLine {
        var l = MemoryTranscriptLine(id: UUID(), speaker: speaker, text: text, at: when, isPrivate: isPrivate, aside: aside,
                                     tool: tool)
        if forgotten { l.forgottenBy = "fp" }
        return l
    }

    /// A conversation that started `daysAgo`: `before` chat turns, then each ask (with its result), then `after` chat
    /// turns. `forgottenAsk` / `privateAsk`: the ask's own turn was forgotten / asked to be kept private.
    private func conversation(daysAgo: Double, asks: [String] = [], tool: String = "quick_search", before: Int = 1,
                              after: Int = 1, forgottenAsk: Bool = false, privateAsk: Bool = false) -> MemoryTranscript {
        let start = noon.addingTimeInterval(-daysAgo * 86_400)
        var t = MemoryTranscript(id: UUID(), startedAt: start)
        var at = start
        func next() -> Date { at = at.addingTimeInterval(20); return at }
        func chat(_ n: Int, _ tag: String) {
            for i in 0..<n {
                t.lines.append(line(.you, "A synthetic remark \(tag) \(i) about the weekend plans", next()))
                t.lines.append(line(.aster, "A synthetic reply \(tag) \(i) about those plans.", next()))
            }
        }
        chat(before, "before")
        for ask in asks {
            t.lines.append(line(.you, "Could you look that up for me?", next(), forgotten: forgottenAsk,
                                isPrivate: privateAsk ? true : nil))
            t.lines.append(line(.aster, ask, next(), aside: "ask", tool: tool))
            t.lines.append(line(.aster, "From £24 at the first venue.", next(), aside: "result", tool: tool))
            t.lines.append(line(.aster, "Tickets start at £24.", next()))
        }
        chat(after, "after")
        t.endedAt = next()
        return t
    }

    private func scan(_ transcripts: [MemoryTranscript], current: UUID? = nil, travelling: Set<UUID> = [],
                      offRecord: Set<UUID> = []) -> [UUID] {
        RecentContextPolicy.olderLookupScan(transcripts, since: noon.addingTimeInterval(-RecentContextPolicy.olderLookupDays * 86_400),
                                            now: noon, excluding: current, skip: travelling, offRecord: offRecord).map(\.id)
    }

    /// The line as 0e31293's `olderLookups` built it, reading every one of the newest `olderLookupTranscripts`
    /// conversations turn by turn: the skip must leave it exactly as it was.
    private func everyConversationRead(_ transcripts: [MemoryTranscript], current: UUID?, travelling: [MemoryTranscript],
                                       offRecord: Set<UUID>, isPrivate: (String, RecentEntry.Kind) -> Bool) -> [RecentLine] {
        let since = noon.addingTimeInterval(-RecentContextPolicy.olderLookupDays * 86_400)
        let skip = Set(travelling.map(\.id))
        func isLookup(_ line: MemoryTranscriptLine) -> Bool {
            line.aside == "ask" && line.tool != "show_image" && line.tool != "look" && !line.text.isEmpty
        }
        var seen = Set(travelling.flatMap { $0.lines.filter(isLookup).map { RecentText.key(RecentText.clean($0.text)) } })
        var asks: [MemoryTranscriptLine] = []
        for t in transcripts.sorted(by: { $0.startedAt > $1.startedAt }).prefix(RecentContextPolicy.olderLookupTranscripts)
        where t.id != current && !skip.contains(t.id) && !offRecord.contains(t.id) {
            for group in RecentContextPolicy.archiveTurns(t, forgottenShapes: shapes) {
                asks += group.filter { isLookup($0) && $0.isPrivate != true && $0.at >= since && $0.at <= noon }
            }
        }
        let day = RecentContextPolicy.dayFormatter(london)
        var out: [RecentLine] = []
        for line in asks.sorted(by: { $0.at > $1.at }) {
            let text = RecentText.clean(line.text)
            guard !text.isEmpty, !isPrivate(text, .ask), seen.insert(RecentText.key(text)).inserted else { continue }
            let body = RecentText.clip(RecentPrivacy.masked(text), RecentContextPolicy.olderLookupCharacters)
            out.append(RecentLine(kind: .ask, text: day.string(from: line.at) + ", " + body, at: line.at))
            if out.count == RecentContextPolicy.maxOlderLookups { break }
        }
        return out
    }

    /// memory-privacy-1: only a conversation with an ask from the window among the lines `archiveTurns` scans (the
    /// newest `earlierLinesScanned`) is read turn by turn: one with no ask, asks older than `olderLookupDays`, only a
    /// picture's or a camera look's ask, or its asks before the scanned lines, could never add to the line, so it is
    /// skipped before a word of it is hashed. The line itself is the one every conversation read gave: forgotten and
    /// private turns, repeats of a travelling conversation's ask, the off-the-record conversation, the newest four.
    func testOnlyConversationsWithAnAskFromTheWindowAreRead() {
        let current = conversation(daysAgo: 0, asks: ["Current Act Leeds tickets"])
        let travelling = conversation(daysAgo: 0.5, asks: ["Halden Rue Manchester March tickets"])
        let offRecord = conversation(daysAgo: 1, asks: ["Secret Act Cardiff tickets"])
        let asked = conversation(daysAgo: 2, asks: ["Bryony Kestle Bristol March tickets", "Halden Rue Manchester March tickets"])
        let chatOnly = conversation(daysAgo: 2.5, before: 6)
        let tooOld = conversation(daysAgo: 9, asks: ["Old Act Glasgow tickets"])
        let picture = conversation(daysAgo: 3, asks: ["Larkspur Hall"], tool: "show_image")
        let look = conversation(daysAgo: 3.2, asks: ["the menu on the board"], tool: "look")
        let askBeforeTheScannedLines = conversation(daysAgo: 3.5, asks: ["Early Act Leeds tickets"], before: 0, after: 45)
        let askInTheScannedLines = conversation(daysAgo: 3.7, asks: ["Late Act York tickets"], before: 45, after: 0)
        let forgottenTurn = conversation(daysAgo: 4, asks: ["Forgotten Act Bath tickets"], forgottenAsk: true)
        let privateTurn = conversation(daysAgo: 4.5, asks: ["Private Act Hull tickets"], privateAsk: true)
        let more = (1...3).map { conversation(daysAgo: 5 + Double($0) / 10, asks: ["Act \($0) Derby February tickets"]) }
        XCTAssertGreaterThan(askBeforeTheScannedLines.lines.count, RecentContextPolicy.earlierLinesScanned)
        XCTAssertGreaterThan(askInTheScannedLines.lines.count, RecentContextPolicy.earlierLinesScanned)
        let all = [current, travelling, offRecord, asked, chatOnly, tooOld, picture, look, askBeforeTheScannedLines,
                   askInTheScannedLines, forgottenTurn, privateTurn] + more
        let read = Set(scan(all, current: current.id, travelling: [travelling.id], offRecord: [offRecord.id]))
        XCTAssertEqual(read, Set([asked, askInTheScannedLines, forgottenTurn, privateTurn].map(\.id) + more.map(\.id)),
                       "only conversations whose scanned lines hold an ask from the window")
        for skipped in [chatOnly, tooOld, picture, look, askBeforeTheScannedLines] {
            XCTAssertFalse(read.contains(skipped.id), "never read: \(skipped.lines.first { $0.aside == "ask" }?.text ?? "chat")")
        }
        // The line is the same as when every conversation was read.
        let isPrivate: (String, RecentEntry.Kind) -> Bool = { text, _ in text.contains("Private") }
        let line = RecentContextPolicy.olderLookups(all, now: noon, timeZone: london, excluding: current.id,
                                                    travelling: [travelling], offRecord: [offRecord.id],
                                                    forgottenShapes: shapes, isPrivate: isPrivate)
        XCTAssertEqual(line, everyConversationRead(all, current: current.id, travelling: [travelling],
                                                   offRecord: [offRecord.id], isPrivate: isPrivate))
        XCTAssertEqual(line.count, RecentContextPolicy.maxOlderLookups)
        let text = line.map(\.text).joined(separator: "; ")
        for kept in ["Bryony Kestle", "Late Act York", "Act 1 Derby", "Act 2 Derby"] { XCTAssertTrue(text.contains(kept), text) }
        for never in ["Current Act", "Halden Rue", "Secret Act", "Old Act", "Larkspur", "menu", "Early Act", "Forgotten Act",
                      "Private Act", "Act 3 Derby"] {
            XCTAssertFalse(text.contains(never), never)
        }
    }

    /// memory-privacy-1 at the size the finding measured (60 conversations of 80 lines, one forgotten note): with two
    /// conversations holding an ask from the window, two are read, not 60, and the line is the same, also through
    /// `earlierPart`, the path the connect and the renewal swap take.
    func testASixtyConversationArchiveReadsOnlyTheConversationsWithAsks() {
        var archive = (0..<58).map { n in conversation(daysAgo: 0.6 + Double(n) * 0.1, before: 40, after: 0) }
        let first = conversation(daysAgo: 2, asks: ["Odile Marsh Bristol May tickets"], before: 38, after: 0)
        let second = conversation(daysAgo: 6, asks: ["Ivo Brandt Leeds tickets"], before: 38, after: 0)
        archive += [first, second]
        XCTAssertEqual(archive.count, RecentContextPolicy.olderLookupTranscripts)
        XCTAssertTrue(archive.allSatisfy { $0.lines.count == RecentContextPolicy.earlierLinesScanned })
        let travelling = Array(archive.sorted { $0.startedAt > $1.startedAt }.prefix(RecentContextPolicy.maxEarlierConversations))
        XCTAssertEqual(Set(scan(archive, travelling: Set(travelling.map(\.id)))), [first.id, second.id],
                       "two conversations are read, not 60")
        let line = RecentContextPolicy.olderLookups(archive, now: noon, timeZone: london, excluding: nil,
                                                    travelling: travelling, offRecord: [], forgottenShapes: shapes,
                                                    isPrivate: { _, _ in false })
        XCTAssertEqual(line, everyConversationRead(archive, current: nil, travelling: travelling, offRecord: [],
                                                   isPrivate: { _, _ in false }))
        let expected = ["Sat 24 Oct, Odile Marsh Bristol May tickets", "Tue 20 Oct, Ivo Brandt Leeds tickets"]
        XCTAssertEqual(line.map(\.text), expected)
        let part = RecentContextPolicy.earlierPart(archive, now: noon, timeZone: london, excluding: nil, privateToLens: true,
                                                   forgottenShapes: shapes, isPrivate: { _, _ in false })
        XCTAssertEqual(part.olderLookups.map(\.text), expected, "the same through the connect's and the swap's path")
    }
}
