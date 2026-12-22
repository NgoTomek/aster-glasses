// Cloud bridge P1 (docs/cloud-bridge/WIRE.md; wave-2 build plan step P1): the phone's hands wire types.
// Every synthetic example in Fixtures/hands-wire-v1.json decodes to its typed body; unknown types and keys are ignored;
// every limit is checked again on the phone (cut at a word, a long hero moves into the summary, extra rows and
// non-https sources go); URLs and domains never reach a lens field; a question with 0 or 1 options is free text
// (B12); device request bodies carry exactly WIRE.md's keys. Synthetic data only: nothing here has run against
// aster-api, the bridge, the phone or the glasses.

import XCTest

final class HandsWireTests: XCTestCase {

    // MARK: Fixture

    static func loadFixture() throws -> JSONValue {
        let bundle = Bundle(for: HandsWireTests.self)
        let url = try XCTUnwrap(bundle.url(forResource: "hands-wire-v1", withExtension: "json"),
                                "hands-wire-v1.json is missing from the test bundle")
        return try XCTUnwrap(JSONValue.decode(try Data(contentsOf: url)), "the fixture is not JSON")
    }

    static func upEvents(_ fx: JSONValue) -> [JSONValue] { fx["up"]?.arrayValue ?? [] }

    static func examples(_ fx: JSONValue, _ name: String) -> [JSONValue] {
        let routes = fx["routes"]?.arrayValue ?? []
        return routes.first { $0["name"]?.stringValue == name }?["examples"]?.arrayValue ?? []
    }

    static func replies(_ fx: JSONValue, _ name: String) -> [JSONValue] {
        examples(fx, name).compactMap { $0["reply"] }
    }

    static func up(_ fx: JSONValue, seq: Int) throws -> HandsUpEvent {
        let raw = try XCTUnwrap(upEvents(fx).first { $0["seq"]?.intValue == seq }, "no up event \(seq)")
        return try XCTUnwrap(HandsWire.upEvent(raw), "up event \(seq) did not decode")
    }

    /// RFC 3339 test clock, independent of HandsWire's own parser.
    static func iso(_ text: String) -> Date {
        let f = ISO8601DateFormatter()
        f.formatOptions = text.contains(".") ? [.withInternetDateTime, .withFractionalSeconds] : [.withInternetDateTime]
        guard let d = f.date(from: text) else { preconditionFailure("bad test time \(text)") }
        return d
    }

    static func caseName(_ p: HandsUpPayload) -> String {
        switch p {
        case .started: return "started"
        case .progress: return "progress"
        case .question: return "question"
        case .confirm: return "confirm"
        case .resolved: return "resolved"
        case .result: return "result"
        case .failed: return "failed"
        case .cancelled: return "cancelled"
        case .notice: return "notice"
        case .log: return "log"
        case .unknown(let type): return "unknown:" + type
        case .malformed(let type): return "malformed:" + type
        }
    }

    /// Adds a key a newer server or bridge might send to every object, at every depth.
    static func withFutureKeys(_ value: JSONValue) -> JSONValue {
        switch value {
        case .object(let object):
            var out = object.mapValues(withFutureKeys)
            out["zzFuture"] = .object(["nested": .int(1), "list": .array([.string("x")])])
            return .object(out)
        case .array(let items):
            return .array(items.map(withFutureKeys))
        default:
            return value
        }
    }

    /// One up event built from parts, decoded through the wire.
    static func event(_ type: String, _ body: JSONValue, seq: Int = 1, jobId: String? = "j_0123456789abcdef",
                      at: String = "2026-10-24T08:12:06.020Z") -> HandsUpEvent? {
        let envelope: [String: JSONValue] = [
            "seq": .int(seq),
            "jobId": jobId.map { .string($0) } ?? .null,
            "type": .string(type),
            "at": .string(at),
            "bridgeAt": .null,
            "body": body,
        ]
        return HandsWire.upEvent(.object(envelope))
    }

    // MARK: Every example decodes

    func testEveryFixtureEventDecodes() throws {
        let fx = try Self.loadFixture()
        let raws = Self.upEvents(fx)
        XCTAssertEqual(raws.count, 42)
        for raw in raws {
            let seq = raw["seq"]?.intValue ?? -1
            let event = try XCTUnwrap(HandsWire.upEvent(raw), "seq \(seq) did not decode")
            XCTAssertEqual(event.seq, seq)
            XCTAssertEqual(event.jobId, raw["jobId"]?.stringValue, "seq \(seq)")
            XCTAssertEqual(Self.caseName(event.payload), raw["type"]?.stringValue, "seq \(seq) decoded to the wrong body")
            XCTAssertEqual(event.at, Self.iso(raw["at"]?.stringValue ?? ""), "seq \(seq)")
        }

        let started = try XCTUnwrap(try Self.up(fx, seq: 1).payload.startedBody)
        XCTAssertEqual(started, HandsStarted(runtime: "openclaw", sessionLabel: "Aster · Flights WAW · j_3f9a2c7b1d4e5f60"))

        let progress = try XCTUnwrap(try Self.up(fx, seq: 2).payload.progressBody)
        XCTAssertEqual(progress, HandsProgress(step: "Google Flights · opening search", found: [], slot: .running))
        XCTAssertEqual(try Self.up(fx, seq: 7).payload.progressBody?.found, ["£84 Ryanair 07:10 STN", "£91 easyJet 9:40 LGW"])

        let question = try XCTUnwrap(try Self.up(fx, seq: 3).payload.questionBody)
        XCTAssertEqual(question.ref, "q_8c41d2e9a7b3")
        XCTAssertEqual(question.header, "Airports")
        XCTAssertEqual(question.question, "Which London airports are OK?")
        XCTAssertEqual(question.options, ["Any", "Heathrow only", "Not Luton", "Gatwick only"])
        XCTAssertFalse(question.multi)
        XCTAssertTrue(question.other)
        XCTAssertEqual(question.expiresAt, Self.iso("2026-10-24T08:27:14.000Z"))

        let send = try XCTUnwrap(try Self.up(fx, seq: 11).payload.confirmBody)
        XCTAssertEqual(send.ref, "c_2d9e4b71f0a6")
        XCTAssertEqual(send.verb, .send)
        XCTAssertEqual(send.title, "Send email?")
        XCTAssertEqual(send.target, "Sam Patel · gmail.com")
        XCTAssertEqual(send.recipients, ["Sam Patel"])
        XCTAssertEqual(send.preview, "Running 10 min late, sorry!")
        XCTAssertEqual(send.risk, .external)
        XCTAssertEqual(send.source, "ask_user")
        XCTAssertEqual(send.expiresAt, Self.iso("2026-10-24T08:22:09.200Z"))
        let post = try XCTUnwrap(try Self.up(fx, seq: 15).payload.confirmBody)
        XCTAssertEqual([post.verb.rawValue, post.risk.rawValue, post.target], ["post", "public", "Google Maps"])
        XCTAssertEqual(post.recipients, [])
        let delete = try XCTUnwrap(try Self.up(fx, seq: 19).payload.confirmBody)
        XCTAssertEqual([delete.verb.rawValue, delete.risk.rawValue, delete.title], ["delete", "destructive", "Delete 3 emails?"])
        let allow = try XCTUnwrap(try Self.up(fx, seq: 33).payload.confirmBody)
        XCTAssertEqual([allow.verb.rawValue, allow.risk.rawValue, allow.source], ["allow", "other", "plugin"])

        XCTAssertEqual(try Self.up(fx, seq: 4).payload.resolvedBody, HandsResolved(ref: "q_8c41d2e9a7b3", outcome: .answered, by: .aster))
        XCTAssertEqual(try Self.up(fx, seq: 12).payload.resolvedBody?.outcome, .approved)
        XCTAssertEqual(try Self.up(fx, seq: 16).payload.resolvedBody, HandsResolved(ref: "c_7a1f3c9e5b20", outcome: .denied, by: .timeout))
        XCTAssertEqual(try Self.up(fx, seq: 24).payload.resolvedBody?.outcome, .rejected)

        let flights = try XCTUnwrap(try Self.up(fx, seq: 8).payload.resultBody)
        XCTAssertEqual(flights.hero, "£84")
        XCTAssertEqual(flights.label, "Ryanair · Mon 2 Nov 07:10 STN")
        XCTAssertEqual(flights.rows, [HandsResultRow(label: "easyJet 9:40 LGW", value: "£91"),
                                      HandsResultRow(label: "Ryanair 18:25", value: "£99")])
        XCTAssertEqual(flights.summary, "Cheapest direct: Ryanair 07:10 from Stansted, £84. Assumed one adult with a cabin bag.")
        XCTAssertEqual(flights.sources.map(\.name), ["Google Flights"])
        XCTAssertEqual(flights.sources.map(\.url.absoluteString),
                       ["https://www.google.com/travel/flights?q=flights%20from%20London%20to%20Warsaw%20on%202026-11-02"])
        XCTAssertEqual(flights.checkedAt, Self.iso("2026-10-24T08:12:37.900Z"))
        XCTAssertEqual(flights.confidence, .checked)
        XCTAssertFalse(flights.isPrivate)
        XCTAssertNil(flights.stoppedAt)
        let sent = try XCTUnwrap(try Self.up(fx, seq: 13).payload.resultBody)
        XCTAssertEqual(sent.hero, "Sent")
        XCTAssertTrue(sent.isPrivate)
        XCTAssertEqual(sent.rows, [])
        let gyms = try XCTUnwrap(try Self.up(fx, seq: 27).payload.resultBody)
        XCTAssertEqual(gyms.confidence, .estimate)
        XCTAssertEqual(gyms.stoppedAt, 60)

        XCTAssertEqual(try Self.up(fx, seq: 41).payload.failedBody, HandsJobError(code: "blocked", text: "Skyscanner blocked the machine"))
        let offline = try Self.up(fx, seq: 42)
        XCTAssertEqual(offline.payload.failedBody?.code, "machine_offline")
        XCTAssertNil(offline.bridgeAt, "a server-made event has no bridge time")
        XCTAssertEqual(try Self.up(fx, seq: 21).payload.cancelledBody, HandsCancelled(by: .aster))
        XCTAssertEqual(try Self.up(fx, seq: 35).payload.cancelledBody, HandsCancelled(by: .stopAll))

        let halted = try Self.up(fx, seq: 36)
        XCTAssertNil(halted.jobId)
        XCTAssertEqual(halted.payload.noticeBody, HandsNotice(code: "halted", header: nil, aborted: 1, cronPaused: 1))
        XCTAssertEqual(try Self.up(fx, seq: 37).payload.noticeBody?.code, "resumed")
        XCTAssertEqual(try Self.up(fx, seq: 40).payload.noticeBody, HandsNotice(code: "secret_requested", header: "GITHUB_TOKEN", aborted: nil, cronPaused: nil))
        XCTAssertEqual(try Self.up(fx, seq: 32).payload.noticeBody?.code, "payment_denied")
        XCTAssertEqual(try Self.up(fx, seq: 6).payload.logBody, HandsLog(text: "Opened google.com/travel/flights"),
                       "log text keeps its URL: it never reaches the lens")
    }

    func testEveryDeviceReplyAndErrorDecodes() throws {
        let fx = try Self.loadFixture()

        let statuses = try Self.replies(fx, "status").map { try XCTUnwrap(HandsWire.statusReply($0)) }
        XCTAssertEqual(statuses.map(\.machine.state), [.online, .never, .offline])
        let online = statuses[0]
        XCTAssertEqual([online.lane, online.open, online.upSeq, online.maxOpen, online.maxRunning], [1, 1, 2, 5, 3])
        XCTAssertFalse(online.halted)
        XCTAssertEqual(online.machine.bridgeId, "b_6a1c9e3f0d27")
        XCTAssertEqual(online.machine.name, "aster-machine")
        XCTAssertEqual(online.machine.runtime, "openclaw")
        XCTAssertEqual(online.machine.version, "1.0.0")
        XCTAssertEqual(online.machine.runtimeVersion, "2026.10.6")
        XCTAssertEqual(online.machine.gateway, .up)
        XCTAssertEqual(online.machine.admin, true)
        XCTAssertEqual(online.machine.update, .ok)
        XCTAssertEqual(online.machine.updateAt, Self.iso("2026-10-24T03:02:11.000Z"))
        XCTAssertEqual(online.machine.lastSeen, Self.iso("2026-10-24T08:12:00.100Z"))
        XCTAssertEqual(statuses[1].machine, HandsMachine.never, "never paired: every key null except gateway unknown")

        let creates = try Self.replies(fx, "create").map { try XCTUnwrap(HandsWire.createReply($0)) }
        XCTAssertEqual(creates.map(\.job.state), [.queued, .running, .queued])
        XCTAssertEqual(creates.map(\.job.kind), [.prices, .prices, .errand])
        XCTAssertEqual(creates.map(\.machine.state), [.online, .online, .offline])
        let flights = creates[0].job
        XCTAssertEqual(flights.jobId, "j_3f9a2c7b1d4e5f60")
        XCTAssertEqual(flights.no, 1)
        XCTAssertEqual(flights.label, "Flights WAW")
        XCTAssertEqual(flights.understood, "LON → WAW · Mon 2 Nov · direct")
        XCTAssertEqual(flights.createdAt, Self.iso("2026-10-24T08:12:05.200Z"))
        XCTAssertNil(flights.startedAt)
        XCTAssertNil(flights.closedAt)
        XCTAssertNil(flights.lastStep)
        XCTAssertEqual(flights.found, [])
        XCTAssertNil(flights.pending)
        XCTAssertNil(flights.result)
        XCTAssertNil(flights.error)
        XCTAssertEqual(flights.limits, HandsJobLimits(softSec: 20, wrapSec: 45, hardSec: 60, extended: false))
        XCTAssertEqual(creates[1].job.startedAt, Self.iso("2026-10-24T08:12:06.020Z"))
        XCTAssertEqual(creates[2].job.limits, HandsJobLimits(softSec: nil, wrapSec: 570, hardSec: 600, extended: false))

        let jobs = try Self.replies(fx, "jobs").map { try XCTUnwrap(HandsWire.jobsReply($0)) }
        XCTAssertEqual(jobs.map(\.upSeq), [3, 42])
        XCTAssertEqual(jobs.map(\.jobs.count), [1, 8])
        XCTAssertEqual(jobs.map(\.skippedJobIds), [[], []])
        let asking = try XCTUnwrap(jobs[0].jobs.first)
        XCTAssertEqual(asking.state, .needsYou)
        XCTAssertEqual(asking.pending?.ref, "q_8c41d2e9a7b3")
        XCTAssertEqual(asking.pending?.kind, .question)
        XCTAssertEqual(asking.pending?.decided, false)
        XCTAssertEqual(asking.pending?.question?.options.count, 4)
        XCTAssertEqual(jobs[1].jobs.map(\.state), [.done, .done, .done, .cancelled, .done, .stopped, .failed, .failed])
        XCTAssertEqual(jobs[1].jobs[6].error, HandsJobError(code: "blocked", text: "Skyscanner blocked the machine"))
        XCTAssertEqual(jobs[1].jobs[5].limits, HandsJobLimits(softSec: 20, wrapSec: 165, hardSec: 180, extended: true))

        let pages = try Self.replies(fx, "events").map { try XCTUnwrap(HandsWire.eventsPage($0)) }
        XCTAssertEqual(pages.map { $0.events.map(\.seq) }, [[4, 5, 6, 7, 8], [], []])
        XCTAssertEqual(pages.map(\.next), [8, 8, 42])
        XCTAssertEqual(pages.map(\.resync), [false, false, true])
        XCTAssertEqual(pages.map(\.halted), [false, false, false])
        XCTAssertEqual(pages.map { $0.machine?.state }, [.online, .online, .offline])
        XCTAssertEqual(pages.map(\.retryAfterMs), [nil, 1000, nil])

        for reply in Self.replies(fx, "decide") + Self.replies(fx, "revoke") {
            XCTAssertTrue(HandsWire.isOK(reply))
        }
        XCTAssertEqual(Self.replies(fx, "steer").compactMap(HandsWire.steerReply), [HandsSteerReply(hardSec: 180)])
        XCTAssertEqual(Self.replies(fx, "cancel").compactMap(HandsWire.cancelReply), [HandsCancelReply(state: .cancelling)])
        XCTAssertEqual(Self.replies(fx, "stop_all").compactMap(HandsWire.stopAllReply), [HandsStopAllReply(jobs: 1, halted: true)])
        XCTAssertEqual(Self.replies(fx, "resume").compactMap(HandsWire.resumeReply), [HandsResumeReply(halted: false)])
        XCTAssertEqual(Self.replies(fx, "pair_claim").compactMap(HandsWire.pairClaimReply),
                       [HandsPairClaimReply(name: "aster-machine", runtime: "openclaw", version: "1.0.0",
                                            words: "maple river candle north", replaces: "mac-standin", expiresIn: 512)])
        XCTAssertEqual(Self.replies(fx, "pair_approve").compactMap(HandsWire.pairApproveReply),
                       [HandsPairApproveReply(bridgeId: "b_6a1c9e3f0d27", name: "aster-machine", declined: false),
                        HandsPairApproveReply(bridgeId: nil, name: nil, declined: true)])
        let bridges = try XCTUnwrap(Self.replies(fx, "bridges").first.flatMap(HandsWire.bridgesReply))
        XCTAssertEqual(bridges, [HandsBridgeRow(bridgeId: "b_6a1c9e3f0d27", name: "aster-machine", runtime: "openclaw",
                                                pairedAt: Self.iso("2026-10-24T07:55:40.000Z"),
                                                lastSeen: Self.iso("2026-10-24T08:12:00.100Z"), state: .online)])

        let errors = fx["errors"]?.arrayValue ?? []
        XCTAssertEqual(errors.count, 30)
        for error in errors {
            let reply = try XCTUnwrap(error["reply"])
            let decoded = try XCTUnwrap(HandsWire.errorReply(reply), "\(error["code"]?.stringValue ?? "?")")
            XCTAssertEqual(decoded.code, error["code"]?.stringValue)
            XCTAssertEqual(decoded.message, reply["error"]?["message"]?.stringValue)
        }
    }

    // MARK: Unknown types and keys

    func testUnknownTypesAndKeysAreIgnored() throws {
        let fx = try Self.loadFixture()
        // An up type from a newer bridge keeps its seq and job and is not an error.
        let unknown = try XCTUnwrap(HandsWire.upEvent(try XCTUnwrap(fx["unknown"]?["up"])))
        XCTAssertEqual(unknown.seq, 43)
        XCTAssertEqual(unknown.jobId, "j_71b3e6f0c8a2d495")
        XCTAssertEqual(Self.caseName(unknown.payload), "unknown:screenshot")

        // Keys a newer server or bridge adds, at any depth, change nothing.
        for raw in Self.upEvents(fx) {
            XCTAssertEqual(HandsWire.upEvent(Self.withFutureKeys(raw)), HandsWire.upEvent(raw), "seq \(raw["seq"]?.intValue ?? -1)")
        }
        for reply in Self.replies(fx, "status") {
            XCTAssertNotNil(HandsWire.statusReply(reply))
            XCTAssertEqual(HandsWire.statusReply(Self.withFutureKeys(reply)), HandsWire.statusReply(reply))
        }
        for reply in Self.replies(fx, "create") {
            XCTAssertEqual(HandsWire.createReply(Self.withFutureKeys(reply)), HandsWire.createReply(reply))
        }
        for reply in Self.replies(fx, "jobs") {
            XCTAssertEqual(HandsWire.jobsReply(Self.withFutureKeys(reply)), HandsWire.jobsReply(reply))
        }
        for reply in Self.replies(fx, "events") {
            XCTAssertEqual(HandsWire.eventsPage(Self.withFutureKeys(reply)), HandsWire.eventsPage(reply))
        }
        for reply in Self.replies(fx, "pair_claim") + Self.replies(fx, "pair_approve") + Self.replies(fx, "bridges") {
            let wider = Self.withFutureKeys(reply)
            XCTAssertEqual(HandsWire.pairClaimReply(wider), HandsWire.pairClaimReply(reply))
            XCTAssertEqual(HandsWire.pairApproveReply(wider), HandsWire.pairApproveReply(reply))
            XCTAssertEqual(HandsWire.bridgesReply(wider), HandsWire.bridgesReply(reply))
        }
        for error in fx["errors"]?.arrayValue ?? [] {
            let reply = try XCTUnwrap(error["reply"])
            XCTAssertEqual(HandsWire.errorReply(Self.withFutureKeys(reply)), HandsWire.errorReply(reply))
        }

        // A known type with a value outside its set is malformed, never guessed; it keeps its seq so the cursor moves on.
        let badVerb = try XCTUnwrap(Self.event("confirm", [
            "ref": "c_0123456789ab", "verb": "buy", "title": "Buy it?", "target": "Shop", "recipients": [],
            "preview": "1 item", "risk": "other", "source": "ask_user", "expiresAt": "2026-10-24T08:14:06.000Z",
        ], seq: 9))
        XCTAssertEqual(badVerb.seq, 9)
        XCTAssertEqual(Self.caseName(badVerb.payload), "malformed:confirm")
        // Informational values a later bridge may add stay readable.
        let laterSource = try XCTUnwrap(Self.event("confirm", [
            "ref": "c_0123456789ab", "verb": "send", "title": "Send email?", "target": "Sam Patel · gmail.com",
            "recipients": ["Sam Patel"], "preview": "Hi", "risk": "external", "source": "workflow",
            "expiresAt": "2026-10-24T08:14:06.000Z",
        ]))
        XCTAssertEqual(laterSource.payload.confirmBody?.source, "workflow")
        // No usable seq: not an event at all.
        XCTAssertNil(HandsWire.upEvent(["jobId": "j_0123456789abcdef", "type": "log", "at": "2026-10-24T08:12:06.020Z",
                                        "bridgeAt": .null, "body": ["text": "x"]]))
    }

    // MARK: Limits are checked again on the phone

    func testLimitsAreRecheckedOnThePhone() throws {
        // The cut rule (WIRE §2): the longest prefix that fits and ends just before a space; then trailing spaces, then a
        // trailing " ·", ",", ";", ":" or "-" go; no space inside the limit gives ""; never inside a word or a number.
        XCTAssertEqual(HandsText.cut("Gym prices · Islington area", limit: 12), "Gym prices")
        XCTAssertEqual(HandsText.cut("Cheapest: Ryanair", limit: 12), "Cheapest")
        XCTAssertEqual(HandsText.cut("£84, £91, £99 return", limit: 10), "£84, £91")
        XCTAssertEqual(HandsText.cut("Supercalifragilistic", limit: 10), "")
        XCTAssertEqual(HandsText.cut("short", limit: 10), "short")
        XCTAssertEqual(HandsText.cut("Ryanair · Monday 2 November 07:10 · Stansted", limit: 40), "Ryanair · Monday 2 November 07:10")
        // Code points after NFC: "£84" is 3; a decomposed é counts once.
        XCTAssertEqual(HandsText.length("£84"), 3)
        XCTAssertEqual(HandsText.clean("Cafe\u{0301} cre\u{0300}me"), "Café crème")
        XCTAssertEqual(HandsText.length(HandsText.clean("Cafe\u{0301}")), 4)
        // Control characters never survive (a newline only inside a confirm preview).
        XCTAssertEqual(HandsText.clean("Google\tFlights\u{0007} ·  fares\n"), "Google Flights · fares")
        XCTAssertEqual(HandsText.clean("Hi Sam,\nRunning late\u{0000}", keepNewlines: true), "Hi Sam,\nRunning late")

        // A result over its limits.
        let summary = "Cheapest direct: Ryanair 07:10 from Stansted."
        let rows: [JSONValue] = [
            ["label": "easyJet 9:40 LGW", "value": "£91"],
            ["label": "Ryanair 18:25 from Stansted", "value": "£99"],
            ["label": "Wizz Air", "value": "£105 return"],
            ["label": "BA", "value": "£140"],
            ["label": "LOT", "value": "£150"],
        ]
        let sources: [JSONValue] = [
            ["name": "Google Flights", "url": "https://www.google.com/travel/flights"],
            ["name": "Old fares page", "url": "http://fares.example.org/"],
            ["name": "Skyscanner", "url": "https://www.skyscanner.net/"],
            ["name": "Too long", "url": .string("https://www.skyscanner.net/" + String(repeating: "a", count: 300))],
            ["name": "Fares A", "url": "https://a.example.org/"],
            ["name": "Fares B", "url": "https://b.example.org/"],
            ["name": "Fares C", "url": "https://c.example.org/"],
            ["name": "Fares D", "url": "https://d.example.org/"],
        ]
        let body: JSONValue = [
            "hero": "£84 return, one adult",
            "label": "Ryanair · Monday 2 November 07:10 · Stansted",
            "rows": .array(rows),
            "summary": .string(summary),
            "sources": .array(sources),
            "checkedAt": "2026-10-24T08:12:37.900Z",
            "confidence": "checked",
            "private": false,
            "stoppedAt": .null,
        ]
        let result = try XCTUnwrap(Self.event("result", body)?.payload.resultBody)
        XCTAssertEqual(result.hero, "", "a hero over 14 moves out")
        XCTAssertEqual(result.summary, "£84 return, one adult. " + summary)
        XCTAssertEqual(result.label, "Ryanair · Monday 2 November 07:10")
        XCTAssertEqual(result.rows, [HandsResultRow(label: "easyJet 9:40 LGW", value: "£91"),
                                     HandsResultRow(label: "Ryanair 18:25", value: "£99"),
                                     HandsResultRow(label: "Wizz Air", value: "£105")], "rows over 3 dropped, each cut at a word")
        XCTAssertEqual(result.sources.map(\.name), ["Google Flights", "Skyscanner", "Fares A", "Fares B", "Fares C"],
                       "only https, at most 5, none over 300")
        XCTAssertTrue(result.sources.allSatisfy { $0.url.scheme == "https" })
        // With no usable private flag a result counts as private: the safe side for his data.
        guard case .object(var unflagged) = body else { return XCTFail("the result body is not an object") }
        unflagged.removeValue(forKey: "private")
        XCTAssertEqual(Self.event("result", .object(unflagged))?.payload.resultBody?.isPrivate, true)
        unflagged["private"] = "no"
        XCTAssertEqual(Self.event("result", .object(unflagged))?.payload.resultBody?.isPrivate, true)

        // A long summary is cut to 300 at a word; a hero within 14 stays a hero.
        let longSummary = String(repeating: "Fares checked live on two sites. ", count: 12)
        let long = try XCTUnwrap(Self.event("result", [
            "hero": "£84", "label": "Ryanair", "rows": [], "summary": .string(longSummary), "sources": [],
            "checkedAt": "2026-10-24T08:12:37.900Z", "confidence": "estimate", "private": false, "stoppedAt": 60,
        ])?.payload.resultBody)
        XCTAssertEqual(long.hero, "£84")
        XCTAssertLessThanOrEqual(HandsText.length(long.summary), 300)
        XCTAssertTrue(longSummary.hasPrefix(long.summary + " "), "cut just before a space")

        // A question over its limits keeps its first 4 options, in their places, so a choice number never shifts.
        let question = try XCTUnwrap(Self.event("question", [
            "ref": "q_0123456789ab",
            "header": "Airports to check",
            "question": .string(String(repeating: "Which airport? ", count: 12)),
            "options": ["Any", .string("Gatwick only if the train is running on time today"),
                        .string(String(repeating: "x", count: 45)), "Not Luton", "Stansted only", "City only"],
            "multi": false, "other": true, "expiresAt": "2026-10-24T08:27:14.000Z",
        ])?.payload.questionBody)
        XCTAssertEqual(question.header, "Airports to")
        XCTAssertLessThanOrEqual(HandsText.length(question.question), 160)
        XCTAssertTrue(question.question.hasSuffix("Which"))
        XCTAssertEqual(question.options, ["Any", "Gatwick only if the train is running on", "", "Not Luton"])

        // A confirm over its limits: the preview keeps its newlines.
        let preview = "Hi Sam,\nRunning 10 min late, sorry!\n" + String(repeating: "More words here. ", count: 20)
        let confirm = try XCTUnwrap(Self.event("confirm", [
            "ref": "c_0123456789ab", "verb": "send", "title": "Send email to Sam Patel now?",
            "target": .string("Sam Patel and the whole running club committee · gmail.com"),
            "recipients": ["Sam Patel", "Ann Lee", "Bo Chen", "Cy Diaz", "Di Evans", "Ed Ford", "Flo Gray"],
            "preview": .string(preview), "risk": "external", "source": "ask_user",
            "expiresAt": "2026-10-24T08:22:09.200Z",
        ])?.payload.confirmBody)
        XCTAssertEqual(confirm.title, "Send email to Sam Patel")
        XCTAssertEqual(confirm.target, "Sam Patel and the whole running club committee · gmail.com")
        XCTAssertEqual(confirm.recipients, ["Sam Patel", "Ann Lee", "Bo Chen", "Cy Diaz", "Di Evans"])
        XCTAssertTrue(confirm.preview.hasPrefix("Hi Sam,\nRunning 10 min late, sorry!\nMore words"))
        XCTAssertLessThanOrEqual(HandsText.length(confirm.preview), 280)

        // Step, found, failure, notice, log and session label.
        let progress = try XCTUnwrap(Self.event("progress", [
            "step": "Google Flights · reading every fare on the page", "found": ["£84 Ryanair 07:10 STN"], "slot": "waiting",
        ])?.payload.progressBody)
        XCTAssertEqual(progress.step, "Google Flights · reading every fare on")
        XCTAssertEqual(progress.slot, .waiting)
        let failed = try XCTUnwrap(Self.event("failed", [
            "code": "blocked", "text": .string(String(repeating: "Skyscanner blocked the machine. ", count: 6)),
        ])?.payload.failedBody)
        XCTAssertEqual(failed.text, String(repeating: "Skyscanner blocked the machine. ", count: 3) + "Skyscanner blocked the")
        XCTAssertLessThanOrEqual(HandsText.length(failed.text), 120)
        let notice = try XCTUnwrap(Self.event("notice", [
            "code": "secret_requested", "header": "GITHUB TOKEN FOR THE WORK ACCOUNT ON THE MACHINE", "aborted": .null,
            "cronPaused": .null,
        ])?.payload.noticeBody)
        XCTAssertEqual(notice.header, "GITHUB TOKEN FOR THE WORK ACCOUNT ON THE")
        let log = try XCTUnwrap(Self.event("log", ["text": .string(String(repeating: "Opened a page. ", count: 20))])?.payload.logBody)
        XCTAssertLessThanOrEqual(HandsText.length(log.text), 200)
        let started = try XCTUnwrap(Self.event("started", [
            "runtime": "openclaw", "sessionLabel": .string("Aster · " + String(repeating: "Flights WAW ", count: 12)),
        ])?.payload.startedBody)
        XCTAssertLessThanOrEqual(HandsText.length(started.sessionLabel), 120)
    }

    // MARK: No URL in lens fields

    func testNoURLInLensFields() throws {
        let progress = try XCTUnwrap(Self.event("progress", [
            "step": "Opened https://www.google.com/travel/flights",
            "found": ["£84 on ryanair.com", "www.easyjet.com £91", "£99 Wizz via wizzair.com/en-gb"],
            "slot": "running",
        ])?.payload.progressBody)
        XCTAssertEqual(progress.step, "Opened")
        XCTAssertEqual(progress.found, ["£84", "£91", "£99 Wizz"])
        XCTAssertEqual(Self.event("progress", ["step": "Reading skyscanner.net fares", "found": [], "slot": "running"])?
                        .payload.progressBody?.step, "Reading fares")
        XCTAssertEqual(Self.event("progress", ["step": "Emailing sam@example.org now", "found": [], "slot": "running"])?
                        .payload.progressBody?.step, "Emailing now")
        // A step left with no letter is no step.
        XCTAssertNil(Self.event("progress", ["step": "https://www.google.com/", "found": [], "slot": "running"])?
                        .payload.progressBody?.step)

        let result = try XCTUnwrap(Self.event("result", [
            "hero": "ryanair.com",
            "label": "Cheapest at https://flights.example.travel/x?y=1",
            "rows": [["label": "ryanair.com 07:10", "value": "£84"], ["label": "easyJet", "value": "easyjet.com"]],
            "summary": "Read on https://www.google.com/travel/flights just now.",
            "sources": [["name": "Google Flights", "url": "https://www.google.com/travel/flights"]],
            "checkedAt": "2026-10-24T08:12:37.900Z", "confidence": "checked", "private": false, "stoppedAt": .null,
        ])?.payload.resultBody)
        XCTAssertEqual(result.hero, "")
        XCTAssertEqual(result.label, "Cheapest")
        XCTAssertEqual(result.rows, [HandsResultRow(label: "07:10", value: "£84")], "a row whose value was only a domain goes")
        XCTAssertEqual(result.summary, "Read on https://www.google.com/travel/flights just now.", "the summary is not a lens field")
        XCTAssertEqual(result.sources.map(\.url.absoluteString), ["https://www.google.com/travel/flights"])
        // The domain goes before the hero's length is checked, so "£84" stays the hero.
        XCTAssertEqual(Self.event("result", [
            "hero": "£84 at ryanair.com", "label": "Ryanair", "rows": [], "summary": "", "sources": [],
            "checkedAt": "2026-10-24T08:12:37.900Z", "confidence": "checked", "private": false, "stoppedAt": .null,
        ])?.payload.resultBody?.hero, "£84")

        // A JobView's lens fields get the same treatment.
        let view: JSONValue = [
            "jobId": "j_0123456789abcdef", "no": 1, "state": "running", "kind": "prices", "label": "Flights WAW",
            "understood": "LON → WAW", "createdAt": "2026-10-24T08:12:05.200Z", "startedAt": "2026-10-24T08:12:06.020Z",
            "closedAt": .null, "lastStep": "Opened www.google.com/travel/flights", "found": ["£84 on ryanair.com"],
            "pending": .null, "result": .null, "error": .null,
            "limits": ["softSec": 20, "wrapSec": 45, "hardSec": 60, "extended": false],
        ]
        let job = try XCTUnwrap(HandsWire.job(view))
        XCTAssertEqual(job.lastStep, "Opened")
        XCTAssertEqual(job.found, ["£84"])

        // A confirm target keeps its short disambiguator (WIRE §2), and the log keeps its URL.
        XCTAssertEqual(Self.event("confirm", [
            "ref": "c_0123456789ab", "verb": "send", "title": "Send email?", "target": "Sam Patel · gmail.com",
            "recipients": ["Sam Patel"], "preview": "Hi", "risk": "external", "source": "ask_user",
            "expiresAt": "2026-10-24T08:22:09.200Z",
        ])?.payload.confirmBody?.target, "Sam Patel · gmail.com")
        XCTAssertEqual(Self.event("log", ["text": "Opened https://www.google.com/travel/flights"])?.payload.logBody?.text,
                       "Opened https://www.google.com/travel/flights")
    }

    // MARK: B12: a question with 0 or 1 options is free text

    func testZeroOrOneOptionQuestionIsFreeText() throws {
        let fx = try Self.loadFixture()
        let none = try XCTUnwrap(try Self.up(fx, seq: 29).payload.questionBody)
        XCTAssertEqual(none.options, [])
        XCTAssertTrue(none.isFreeText)
        XCTAssertNil(none.choiceOptions, "never a lens choice card")
        XCTAssertTrue(none.other)
        let one = try XCTUnwrap(try Self.up(fx, seq: 23).payload.questionBody)
        XCTAssertEqual(one.options, ["Within 1 mile"])
        XCTAssertTrue(one.isFreeText)
        XCTAssertNil(one.choiceOptions)
        // A 1-option question always takes a free-text answer, whatever the wire says.
        let strict = try XCTUnwrap(Self.event("question", [
            "ref": "q_0123456789ab", "header": "Area", "question": "Near Islington?", "options": ["Within 1 mile"],
            "multi": false, "other": false, "expiresAt": "2026-10-24T10:15:08.100Z",
        ])?.payload.questionBody)
        XCTAssertTrue(strict.other)
        XCTAssertTrue(strict.isFreeText)

        let four = try XCTUnwrap(try Self.up(fx, seq: 3).payload.questionBody)
        XCTAssertFalse(four.isFreeText)
        XCTAssertEqual(four.choiceOptions, ["Any", "Heathrow only", "Not Luton", "Gatwick only"])
        let two = try XCTUnwrap(Self.event("question", [
            "ref": "q_0123456789ab", "header": "Bags", "question": "Cabin bag only?", "options": ["Cabin only", "Add a hold bag"],
            "multi": false, "other": true, "expiresAt": "2026-10-24T10:15:08.100Z",
        ])?.payload.questionBody)
        XCTAssertEqual(two.choiceOptions, ["Cabin only", "Add a hold bag"])
    }

    // MARK: Request bodies carry exactly WIRE.md's keys

    func testRequestBodiesMatchTheFixture() throws {
        let fx = try Self.loadFixture()
        func body(_ name: String, _ index: Int) throws -> JSONValue {
            try XCTUnwrap(Self.examples(fx, name)[index]["body"])
        }
        let london = try XCTUnwrap(TimeZone(identifier: "Europe/London"))
        let flights = HandsCreateRequest(
            clientJobId: "6f1c2a4e-9b3d-4c7e-8a15-2d4f6b8e0c13", kind: .prices, label: "Flights WAW",
            understood: "LON → WAW · Mon 2 Nov · direct",
            request: "Find the cheapest direct flight from London to Warsaw on Monday 2 November 2026 for one adult. Any London airport. Report the three cheapest fares with airline, departure time and airport.",
            heard: ["find me the cheapest direct flight to Warsaw on the 2nd"],
            context: HandsJobContext.make(now: Self.iso("2026-10-24T08:12:05.000Z"), timeZone: london, city: "London"),
            offRecord: false)
        XCTAssertEqual(HandsWire.createBody(flights), try body("create", 0))
        XCTAssertEqual(HandsWire.createBody(flights), try body("create", 1), "a retry sends the same body")
        let trial = HandsCreateRequest(
            clientJobId: "b1d3f5a7-9c0e-4a2b-b6dc-4c6e8a0c2d74", kind: .errand, label: "Gym trial",
            understood: "Gym trial sign-up form",
            request: "Prepare a free trial day sign-up at the cheapest gym near Islington, up to the submit button.",
            heard: ["sign me up for a free trial at that gym"],
            context: HandsJobContext.make(now: Self.iso("2026-10-24T13:00:00.000Z"), timeZone: london, city: "London"),
            offRecord: false)
        XCTAssertEqual(HandsWire.createBody(trial), try body("create", 2))

        XCTAssertEqual(HandsWire.decideQuestionBody(jobId: "j_3f9a2c7b1d4e5f60", ref: "q_8c41d2e9a7b3", choice: 1, text: nil,
                                                    source: .lens, clientId: "2a4c6e8f-0b1d-4e73-9f15-7a9c1e3b5d86"),
                       try body("decide", 0))
        XCTAssertEqual(HandsWire.decideQuestionBody(jobId: "j_e7a2b5d9c0f41863", ref: "q_1b9f6c3d8e24", choice: nil,
                                                    text: "within two miles", source: .voice,
                                                    clientId: "7e9a1c3d-5f2b-4d86-a0c4-2e6a8c0e4f53"),
                       try body("decide", 1))
        XCTAssertEqual(HandsWire.decideConfirmBody(jobId: "j_5b7e19c3a8d2f041", ref: "c_2d9e4b71f0a6", decision: .approve,
                                                   source: .lens, shownMs: 2400, clientId: "5d2b8e41-7a3c-4f09-b6e2-1c8a4d7f3e95"),
                       try body("decide", 2))
        XCTAssertEqual(HandsWire.steerBody(jobId: "j_0a4d7c2e9b5f1368", text: "keep looking, also check Saturday", extend: true,
                                           clientId: "9a1c3e5f-7b2d-4f60-b8d2-4a6c8e0a2b97"),
                       try body("steer", 0))
        XCTAssertEqual(HandsWire.cancelBody(jobId: "j_c3e8f10a7b6d2945", clientId: "e2a4c6e8-0f1b-4d35-9c7a-3b5d7f9a1c42"),
                       try body("cancel", 0))
        XCTAssertEqual(HandsWire.stopAllBody(clientId: "3b5d7f9a-1c2e-4a84-9e06-8c0e2a4c6e18", source: .voice), try body("stop_all", 0))
        XCTAssertEqual(HandsWire.resumeBody(clientId: "7f9b1d3e-5a6c-4e08-94fa-2a4c6e8a0b52"), try body("resume", 0))
        XCTAssertEqual(HandsWire.pairClaimBody(code: "482913"), try body("pair_claim", 0))
        XCTAssertEqual(HandsWire.pairApproveBody(code: "482913", approve: true), try body("pair_approve", 0))
        XCTAssertEqual(HandsWire.pairApproveBody(code: "482913", approve: false), try body("pair_approve", 1))
        XCTAssertEqual(HandsWire.revokeBody(bridgeId: "b_6a1c9e3f0d27"), try body("revoke", 0))

        // A city the phone may not send is null, never a missing key.
        let noCity = HandsJobContext.make(now: Self.iso("2026-10-24T08:12:05.000Z"), timeZone: london, city: nil)
        var cityless = flights
        cityless.context = noCity
        XCTAssertEqual(HandsWire.createBody(cityless)?["context"]?["city"], .null)

        // The phone refuses what the server would refuse.
        let uuid = "2a4c6e8f-0b1d-4e73-9f15-7a9c1e3b5d86"
        XCTAssertNil(HandsWire.decideConfirmBody(jobId: "j_5b7e19c3a8d2f041", ref: "c_2d9e4b71f0a6", decision: .approve,
                                                 source: .voice, shownMs: 0, clientId: uuid),
                     "the voice model can never approve")
        XCTAssertNotNil(HandsWire.decideConfirmBody(jobId: "j_5b7e19c3a8d2f041", ref: "c_2d9e4b71f0a6", decision: .deny,
                                                    source: .voice, shownMs: 0, clientId: uuid),
                        "a spoken cancel in the undo window denies")
        XCTAssertNil(HandsWire.decideQuestionBody(jobId: "j_3f9a2c7b1d4e5f60", ref: "q_8c41d2e9a7b3", choice: nil, text: nil,
                                                  source: .lens, clientId: uuid), "exactly one of choice and text")
        XCTAssertNil(HandsWire.decideQuestionBody(jobId: "j_3f9a2c7b1d4e5f60", ref: "q_8c41d2e9a7b3", choice: 1, text: "Any",
                                                  source: .lens, clientId: uuid))
        XCTAssertNil(HandsWire.decideQuestionBody(jobId: "j_3f9a2c7b1d4e5f60", ref: "q_8c41d2e9a7b3", choice: 5, text: nil,
                                                  source: .lens, clientId: uuid), "choices are 1-4")
        XCTAssertNil(HandsWire.decideQuestionBody(jobId: "j_3f9a2c7b1d4e5f60", ref: "c_2d9e4b71f0a6", choice: 1, text: nil,
                                                  source: .lens, clientId: uuid), "a question ref starts q_")
        XCTAssertNil(HandsWire.cancelBody(jobId: "j_c3e8f10a7b6d2945", clientId: "not-a-uuid"))
        XCTAssertNil(HandsWire.pairClaimBody(code: "48291"))
        XCTAssertNil(HandsWire.revokeBody(bridgeId: "bridge-1"))
        var short = flights
        short.request = "  flights "
        XCTAssertNil(HandsWire.createBody(short), "a request under 8 code points")

        // Over-long fields are cut to the create limits at a word; heard keeps 2 lines.
        var wordy = flights
        wordy.label = "Flights to Warsaw cheapest direct"
        wordy.understood = "LON → WAW · Mon 2 Nov · direct · one adult · cabin bag"
        wordy.heard = ["find me the cheapest direct flight", "to Warsaw on the 2nd", "and a hotel"]
        wordy.request = String(repeating: "Find the cheapest direct flight. ", count: 40)
        let wordyBody = try XCTUnwrap(HandsWire.createBody(wordy))
        XCTAssertEqual(wordyBody["label"]?.stringValue, "Flights to Warsaw")
        XCTAssertEqual(wordyBody["understood"]?.stringValue, "LON → WAW · Mon 2 Nov · direct · one")
        XCTAssertEqual(wordyBody["heard"], ["find me the cheapest direct flight", "to Warsaw on the 2nd"])
        XCTAssertLessThanOrEqual(HandsText.length(wordyBody["request"]?.stringValue ?? ""), 1200)
    }

    // MARK: The phone's limits are the contract's

    func testPhoneLimitsEqualTheFixture() throws {
        let fx = try Self.loadFixture()
        let limits = try XCTUnwrap(fx["limits"])
        func number(_ path: [String]) -> Int? {
            var value: JSONValue? = limits
            for key in path { value = value?[key] }
            return value?.intValue
        }
        let phone: [([String], Int)] = [
            (["create", "requestMin"], HandsLimits.Create.requestMin), (["create", "request"], HandsLimits.Create.request),
            (["create", "label"], HandsLimits.Create.label), (["create", "understood"], HandsLimits.Create.understood),
            (["create", "heard"], HandsLimits.Create.heard), (["create", "heardLine"], HandsLimits.Create.heardLine),
            (["create", "timezone"], HandsLimits.Create.timezone), (["create", "city"], HandsLimits.Create.city),
            (["decide", "text"], HandsLimits.decideText), (["steer", "text"], HandsLimits.steerText),
            (["started", "sessionLabel"], HandsLimits.sessionLabel),
            (["progress", "step"], HandsLimits.Progress.step), (["progress", "found"], HandsLimits.Progress.found),
            (["progress", "foundLine"], HandsLimits.Progress.foundLine),
            (["progress", "minIntervalSec"], HandsLimits.Progress.minIntervalSec),
            (["question", "header"], HandsLimits.Question.header), (["question", "question"], HandsLimits.Question.question),
            (["question", "optionsMin"], HandsLimits.Question.optionsMin),
            (["question", "optionsMax"], HandsLimits.Question.optionsMax), (["question", "option"], HandsLimits.Question.option),
            (["confirm", "title"], HandsLimits.Confirm.title), (["confirm", "target"], HandsLimits.Confirm.target),
            (["confirm", "recipients"], HandsLimits.Confirm.recipients), (["confirm", "recipient"], HandsLimits.Confirm.recipient),
            (["confirm", "preview"], HandsLimits.Confirm.preview),
            (["confirm", "decideWithinSec"], HandsLimits.Confirm.decideWithinSec),
            (["confirm", "expiryMarginSec"], HandsLimits.Confirm.expiryMarginSec),
            (["result", "hero"], HandsLimits.Result.hero), (["result", "label"], HandsLimits.Result.label),
            (["result", "rows"], HandsLimits.Result.rows), (["result", "rowLabel"], HandsLimits.Result.rowLabel),
            (["result", "rowValue"], HandsLimits.Result.rowValue), (["result", "summary"], HandsLimits.Result.summary),
            (["result", "sources"], HandsLimits.Result.sources), (["result", "sourceName"], HandsLimits.Result.sourceName),
            (["result", "sourceUrl"], HandsLimits.Result.sourceUrl),
            (["failed", "text"], HandsLimits.failedText), (["notice", "header"], HandsLimits.noticeHeader),
            (["log", "text"], HandsLimits.Log.text), (["log", "perJob"], HandsLimits.Log.perJob),
            (["jobs", "maxOpen"], HandsLimits.Jobs.maxOpen), (["jobs", "maxRunning"], HandsLimits.Jobs.maxRunning),
            (["jobs", "upEventsPerJob"], HandsLimits.Jobs.upEventsPerJob),
            (["clocks", "stalledAfterSec"], HandsLimits.Clocks.stalledAfterSec),
            (["clocks", "onlineWithinSec"], HandsLimits.Clocks.onlineWithinSec),
            (["poll", "deviceWaitMaxSec"], HandsLimits.Poll.deviceWaitMaxSec), (["poll", "pageMax"], HandsLimits.Poll.pageMax),
            (["poll", "busyRetryAfterMs"], HandsLimits.Poll.busyRetryAfterMs),
            (["pairing", "codeDigits"], HandsLimits.Pairing.codeDigits), (["pairing", "words"], HandsLimits.Pairing.words),
        ]
        for (path, value) in phone {
            XCTAssertEqual(number(path), value, path.joined(separator: "."))
        }

        let kinds = try XCTUnwrap(limits["kinds"]?.objectValue)
        XCTAssertEqual(Set(kinds.keys), Set(HandsJobKind.allCases.map(\.rawValue)))
        for kind in HandsJobKind.allCases {
            let wire = try XCTUnwrap(kinds[kind.rawValue], kind.rawValue)
            let mine = HandsKindLimits.of(kind)
            XCTAssertEqual(mine.softSec, wire["softSec"]?.intValue, kind.rawValue)
            XCTAssertEqual(wire["softSec"] == .null, mine.softSec == nil, kind.rawValue)
            XCTAssertEqual(mine.wrapSec, wire["wrapSec"]?.intValue, kind.rawValue)
            XCTAssertEqual(mine.hardSec, wire["hardSec"]?.intValue, kind.rawValue)
            XCTAssertEqual(mine.extendedWrapSec, wire["extendedWrapSec"]?.intValue, kind.rawValue)
            XCTAssertEqual(mine.extendedHardSec, wire["extendedHardSec"]?.intValue, kind.rawValue)
            XCTAssertEqual(mine.whenOffline.rawValue, wire["whenOffline"]?.stringValue, kind.rawValue)
            XCTAssertEqual(mine.queuedMaxSec, wire["queuedMaxSec"]?.intValue, kind.rawValue)
            XCTAssertEqual(mine.limits, HandsJobLimits(softSec: mine.softSec, wrapSec: mine.wrapSec, hardSec: mine.hardSec, extended: false))
        }
    }

    // MARK: Times

    func testTimesParseAndLocalTimeKeepsThePhoneOffset() throws {
        XCTAssertEqual(HandsWire.time("2026-10-24T08:12:06.120Z"), Self.iso("2026-10-24T08:12:06.120Z"))
        XCTAssertEqual(HandsWire.time("2026-10-24T09:12:05+01:00"), Self.iso("2026-10-24T08:12:05Z"))
        XCTAssertNil(HandsWire.time("24 Oct 2026 09:12"))
        XCTAssertNil(HandsWire.time(nil))

        let london = try XCTUnwrap(TimeZone(identifier: "Europe/London"))
        XCTAssertEqual(HandsWire.localTime(Self.iso("2026-10-24T08:12:05.987Z"), timeZone: london), "2026-10-24T09:12:05+01:00",
                       "no fraction")
        XCTAssertEqual(HandsWire.localTime(Self.iso("2026-11-02T07:10:00.000Z"), timeZone: london), "2026-11-02T07:10:00+00:00",
                       "winter is +00:00, never Z")
        let newYork = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        XCTAssertEqual(HandsWire.localTime(Self.iso("2026-10-24T08:12:05.000Z"), timeZone: newYork), "2026-10-24T04:12:05-04:00")
        let kolkata = try XCTUnwrap(TimeZone(identifier: "Asia/Kolkata"))
        XCTAssertEqual(HandsWire.localTime(Self.iso("2026-10-24T08:12:05.000Z"), timeZone: kolkata), "2026-10-24T13:42:05+05:30")
        XCTAssertEqual(HandsJobContext.make(now: Self.iso("2026-10-24T08:12:05.000Z"), timeZone: london, city: "London"),
                       HandsJobContext(timezone: "Europe/London", local: "2026-10-24T09:12:05+01:00", city: "London"))
    }
}

// Test-only accessors for the typed bodies.
fileprivate extension HandsUpPayload {
    var startedBody: HandsStarted? { if case .started(let v) = self { return v }; return nil }
    var progressBody: HandsProgress? { if case .progress(let v) = self { return v }; return nil }
    var questionBody: HandsQuestion? { if case .question(let v) = self { return v }; return nil }
    var confirmBody: HandsConfirm? { if case .confirm(let v) = self { return v }; return nil }
    var resolvedBody: HandsResolved? { if case .resolved(let v) = self { return v }; return nil }
    var resultBody: HandsResult? { if case .result(let v) = self { return v }; return nil }
    var failedBody: HandsJobError? { if case .failed(let v) = self { return v }; return nil }
    var cancelledBody: HandsCancelled? { if case .cancelled(let v) = self { return v }; return nil }
    var noticeBody: HandsNotice? { if case .notice(let v) = self { return v }; return nil }
    var logBody: HandsLog? { if case .log(let v) = self { return v }; return nil }
}

// MARK: - Phone review: no bare domain or email on the lens

extension HandsWireTests {
    /// WIRE §2: the phone removes any URL or bare domain that slips into a lens field, for every country's sites, not only
    /// the twelve TLDs LensText knows (the sample jobs use .pl sites). Prices, times and decimals keep their dots.
    func testBareDomainsOfAnyCountryLeaveLensFields() throws {
        let progress = try XCTUnwrap(Self.event("progress", [
            "step": "Reading kayak.fr fares", "found": ["£59 trainline.eu", "Cheapest on ceneo.pl", "£84.50 at 07.10"],
            "slot": "running",
        ])?.payload.progressBody)
        XCTAssertEqual(progress.step, "Reading fares")
        XCTAssertEqual(progress.found, ["£59", "Cheapest", "£84.50 at 07.10"])
        XCTAssertEqual(Self.event("progress", ["step": "Allegro.pl/oferta/123 · prices", "found": [], "slot": "running"])?
                        .payload.progressBody?.step, "prices")
        let result = try XCTUnwrap(Self.event("result", [
            "hero": "£84", "label": "Opened booking.de",
            "rows": [["label": "via mbank.pl", "value": "£91"], ["label": "Wizz 1.5 h", "value": "£99"]],
            "summary": "Read on kayak.fr.", "sources": [], "checkedAt": "2026-10-24T08:12:37.900Z", "confidence": "checked",
            "private": false, "stoppedAt": .null,
        ])?.payload.resultBody)
        XCTAssertEqual(result.label, "Opened")
        XCTAssertEqual(result.rows, [HandsResultRow(label: "", value: "£91"), HandsResultRow(label: "Wizz 1.5 h", value: "£99")])
        XCTAssertEqual(result.summary, "Read on kayak.fr.", "the summary is not a lens field")
        let view: JSONValue = [
            "jobId": "j_0123456789abcdef", "no": 1, "state": "running", "kind": "prices", "label": "Flights WAW",
            "understood": "LON → WAW", "createdAt": "2026-10-24T08:12:05.200Z", "startedAt": "2026-10-24T08:12:06.020Z",
            "closedAt": .null, "lastStep": "Reading lot.com.pl fares", "found": ["£84 on wizzair.hu"],
            "pending": .null, "result": .null, "error": .null,
            "limits": ["softSec": 20, "wrapSec": 45, "hardSec": 60, "extended": false],
        ]
        let job = try XCTUnwrap(HandsWire.job(view))
        XCTAssertEqual(job.lastStep, "Reading fares")
        XCTAssertEqual(job.found, ["£84"])
        XCTAssertEqual(HandsText.stripURLs("Logged in as user@example.com").text, "Logged in as")
        XCTAssertEqual(HandsText.stripURLs("£84.50 · 07.10 · 1.5 km").text, "£84.50 · 07.10 · 1.5 km")
        XCTAssertFalse(HandsText.stripURLs("£84.50 · 07.10 · 1.5 km").removed)
    }
}

// MARK: - Phone review: Approve only when everything about the act is shown

extension HandsWireTests {
    /// A confirm field over WIRE's limits is cut at a word on the phone, and the cut is kept (`cut`), so neither the lens
    /// nor the phone offers Approve on what it cannot show whole: a target over 60, a preview over 280, more than 5
    /// recipients or one over 60. Within the limits nothing is flagged.
    func testOverLongConfirmFieldsAreCutAndFlagged() throws {
        XCTAssertEqual(try Self.up(try Self.loadFixture(), seq: 11).payload.confirmBody?.cut, false)
        func body(target: String = "Sam Patel · gmail.com", recipients: [JSONValue] = ["Sam Patel"],
                  preview: String = "Running late") -> JSONValue {
            ["ref": "c_0123456789ab", "verb": "send", "title": "Send email?", "target": .string(target),
             "recipients": .array(recipients), "preview": .string(preview), "risk": "external", "source": "ask_user",
             "expiresAt": "2026-10-24T08:22:09.200Z"]
        }
        XCTAssertEqual(Self.event("confirm", body())?.payload.confirmBody?.cut, false)
        let target = Self.event("confirm", body(target: "Sam Patel · gmail.com, Ann Lee, Bob Jones, Carol King and the all-staff list"))?
            .payload.confirmBody
        XCTAssertEqual(target?.cut, true)
        XCTAssertLessThanOrEqual(HandsText.length(target?.target ?? ""), HandsLimits.Confirm.target)
        XCTAssertEqual(Self.event("confirm", body(preview: String(repeating: "Running late, sorry. ", count: 20)))?
                        .payload.confirmBody?.cut, true)
        XCTAssertEqual(Self.event("confirm", body(recipients: ["A Ab", "B Bc", "C Cd", "D De", "E Ef", "F Fg"]))?
                        .payload.confirmBody?.cut, true, "a sixth recipient is never shown")
        XCTAssertEqual(Self.event("confirm", body(recipients: [.string("Sam Patel and " + String(repeating: "everyone ", count: 8))]))?
                        .payload.confirmBody?.cut, true)
        XCTAssertEqual(Self.event("confirm", body(target: String(repeating: "x", count: 60)))?.payload.confirmBody?.cut, false,
                       "exactly at the limit is whole")
    }
}
