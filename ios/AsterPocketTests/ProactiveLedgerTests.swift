// Wave 2 shared (leave-now L5; docs/wave2/leave-now-design.md critique D2, brief-design.md critique A7,
// meeting-brief-design.md M5, cloud-bridge-design.md §1.6): the one daily budget for unprompted lens cards. 8 a day across
// leave, the briefs and every later kind; the last 2 only for time-critical leave cards; job cards that answer his own asks
// are not counted; 10 min spacing for the briefs, never for leave; the priority leave, job, meeting, morning; local days;
// counts and times persisted. Synthetic times only. Nothing here is hardware-verified.

import XCTest

final class ProactiveLedgerTests: XCTestCase {
    private let london = TimeZone(identifier: "Europe/London")!
    /// Mon 26 Oct 2026 (London wall time is UTC from the 25th).
    private let monday = LocalDay(year: 2026, month: 10, day: 26)

    private func t(_ hhmm: String, _ seconds: Double = 0, on day: LocalDay? = nil) -> Date {
        (day ?? monday).at(hhmm, in: london)!.addingTimeInterval(seconds)
    }

    private func fresh() -> ProactiveLedger { ProactiveLedger(zone: london) }

    func testSharedDailyCapAcrossLeaveBriefsAndJobs() throws {
        var ledger = fresh()
        XCTAssertEqual(ProactiveLedger.dailyCap, 8)
        XCTAssertEqual(ProactiveLedger.timeCriticalReserve, 2)
        // Six counted cards across the features, each 15 min after the last (no spacing in the way).
        var at = t("07:00")
        for kind in [ProactiveKind.morning, .leave, .meeting, .leave, .meeting, .leave] {
            XCTAssertEqual(ledger.admit(kind: kind, at: at, timeCritical: kind == .leave), .admitted, "\(kind) at \(at)")
            ledger.record(kind: kind, at: at)
            at.addTimeInterval(15 * 60)
        }
        XCTAssertEqual(ledger.used(at: at), 6)
        XCTAssertEqual(ledger.count(.leave, at: at), 3)
        XCTAssertEqual(ledger.count(.meeting, at: at), 2)
        XCTAssertEqual(ledger.count(.morning, at: at), 1)

        // The last two slots: a time-critical leave card may use them; the briefs may not, even when they say they are
        // time-critical; a leave card that is not time-critical may not either.
        XCTAssertEqual(ledger.admit(kind: .meeting, at: at), .refused(.cap))
        XCTAssertEqual(ledger.admit(kind: .morning, at: at), .refused(.cap))
        XCTAssertEqual(ledger.admit(kind: .meeting, at: at, timeCritical: true), .refused(.cap))
        XCTAssertEqual(ledger.admit(kind: .leave, at: at, timeCritical: false), .refused(.cap))
        XCTAssertEqual(ledger.admit(kind: .leave, at: at, timeCritical: true), .admitted)

        // Job cards answer his own asks (cloud-bridge-design.md §1.6): admitted at any count and never counted.
        XCTAssertEqual(ledger.admit(kind: .job, at: at), .admitted)
        ledger.record(kind: .job, at: at)
        XCTAssertEqual(ledger.used(at: at), 6)
        XCTAssertEqual(ledger.count(.job, at: at), 0)

        // Leave takes slots 7 and 8; then nothing counted goes up today, and job cards still do.
        ledger.record(kind: .leave, at: at.addingTimeInterval(60))
        ledger.record(kind: .leave, at: at.addingTimeInterval(120))
        XCTAssertEqual(ledger.used(at: at.addingTimeInterval(120)), 8)
        XCTAssertEqual(ledger.admit(kind: .leave, at: at.addingTimeInterval(180), timeCritical: true), .refused(.cap))
        XCTAssertEqual(ledger.admit(kind: .job, at: at.addingTimeInterval(180)), .admitted)

        // Every kind is counted except job cards that answer his asks: a later kind (the deferred idle:job card, phase-2
        // watchers) is counted unless it says otherwise.
        for kind in ProactiveKind.allCases { XCTAssertEqual(kind.counted, kind != .job, "\(kind)") }
        XCTAssertEqual(ProactiveKind.allCases.filter(\.mayUseReserve), [.leave])

        // Days are local and reset at midnight (Europe/London).
        let tuesday = monday.adding(days: 1)
        XCTAssertEqual(ledger.used(at: t("23:59")), 8)
        XCTAssertEqual(ledger.used(at: t("00:00", on: tuesday)), 0)
        XCTAssertEqual(ledger.admit(kind: .morning, at: t("07:00", on: tuesday)), .admitted)
        var tue = ledger
        tue.record(kind: .morning, at: t("07:00", on: tuesday))
        XCTAssertEqual(tue.used(at: t("07:00", on: tuesday)), 1)
        XCTAssertEqual(tue.count(.leave, at: t("07:00", on: tuesday)), 0)

        // Persisted in UserDefaults under its own key: the day, the counts and the times, nothing else.
        let suite = "ProactiveLedgerTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(ProactiveLedger.defaultsKey, "aster.proactive.ledger.v1")
        XCTAssertEqual(ProactiveLedger.load(from: defaults, zone: london), fresh(), "nothing saved yet: an empty ledger")
        ledger.save(to: defaults)
        XCTAssertEqual(ProactiveLedger.load(from: defaults, zone: london), ledger)
        let data = try XCTUnwrap(defaults.data(forKey: ProactiveLedger.defaultsKey))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["day", "counts", "lastAt"])
        // A blob that does not decode is an empty ledger, never a crash.
        defaults.set(Data("not json".utf8), forKey: ProactiveLedger.defaultsKey)
        XCTAssertEqual(ProactiveLedger.load(from: defaults, zone: london), fresh())
    }

    func testSharedCapAndPriorityAcrossFeatures() {
        // The kinds every wave-2 feature draws from, highest priority first.
        XCTAssertEqual(ProactiveKind.allCases, [.leave, .job, .meeting, .morning])
        XCTAssertEqual(ProactiveLedger.byPriority([.morning, .meeting, .job, .leave]), [.leave, .job, .meeting, .morning])
        XCTAssertEqual(ProactiveLedger.byPriority([.morning, .meeting]), [.meeting, .morning])
        XCTAssertEqual(ProactiveLedger.byPriority([.job, .leave, .job]), [.leave, .job, .job])
        XCTAssertTrue(ProactiveKind.leave < .job && ProactiveKind.job < .meeting && ProactiveKind.meeting < .morning)

        // Due together: the higher one goes up first; a brief behind it is then refused for spacing.
        func run(_ due: [ProactiveKind], _ ledger: inout ProactiveLedger, at now: Date) -> [ProactiveKind] {
            var shown: [ProactiveKind] = []
            for kind in ProactiveLedger.byPriority(due)
            where ledger.admit(kind: kind, at: now, timeCritical: kind == .leave) == .admitted {
                ledger.record(kind: kind, at: now)
                shown.append(kind)
            }
            return shown
        }
        var ledger = fresh()
        XCTAssertEqual(run([.morning, .leave], &ledger, at: t("08:00")), [.leave])
        XCTAssertEqual(run([.meeting, .job], &ledger, at: t("08:30")), [.job], "the job card first; the brief is too close to it")
        XCTAssertEqual(run([.morning, .meeting], &ledger, at: t("08:45")), [.meeting], "the meeting brief outranks the morning brief")
        XCTAssertEqual(ledger.admit(kind: .morning, at: t("08:54")), .refused(.spacing))
        XCTAssertEqual(run([.morning], &ledger, at: t("08:55")), [.morning])

        // One cap for every feature: the morning and meeting briefs and leave all draw from the same 8.
        XCTAssertEqual(ledger.used(at: t("08:55")), 3, "leave, meeting and morning; the job card is not counted")
        var at = t("09:10")
        for kind in [ProactiveKind.meeting, .meeting, .morning] {
            XCTAssertEqual(ledger.admit(kind: kind, at: at), .admitted, "\(kind)")
            ledger.record(kind: kind, at: at)
            at.addTimeInterval(15 * 60)
        }
        XCTAssertEqual(ledger.used(at: at), 6)
        XCTAssertEqual(run([.morning, .meeting, .leave], &ledger, at: at), [.leave], "only leave may take the reserve")
        XCTAssertEqual(run([.leave, .meeting], &ledger, at: at.addingTimeInterval(60)), [.leave])
        XCTAssertEqual(run([.leave, .job], &ledger, at: at.addingTimeInterval(120)), [.job], "8 used: only the job card")
    }

    func testSpacingAppliesToBriefsNotToLeave() {
        XCTAssertEqual(ProactiveLedger.spacing, 10 * 60)
        XCTAssertEqual(ProactiveKind.allCases.filter(\.spaced), [.meeting, .morning])

        var ledger = fresh()
        ledger.record(kind: .leave, at: t("09:00"))
        // A brief needs 10 min from any other proactive card.
        XCTAssertEqual(ledger.admit(kind: .meeting, at: t("09:05")), .refused(.spacing))
        XCTAssertEqual(ledger.admit(kind: .morning, at: t("09:09", 59)), .refused(.spacing))
        XCTAssertEqual(ledger.admit(kind: .morning, at: t("09:10")), .admitted)
        ledger.record(kind: .morning, at: t("09:10"))
        XCTAssertEqual(ledger.admit(kind: .meeting, at: t("09:15")), .refused(.spacing), "from a brief too")

        // A time-critical leave card is never refused for spacing; nor is a job card.
        XCTAssertEqual(ledger.admit(kind: .leave, at: t("09:10", 1), timeCritical: true), .admitted)
        ledger.record(kind: .leave, at: t("09:10", 1))
        XCTAssertEqual(ledger.admit(kind: .leave, at: t("09:10", 2), timeCritical: true), .admitted)
        XCTAssertEqual(ledger.admit(kind: .leave, at: t("09:10", 2), timeCritical: false), .admitted)
        XCTAssertEqual(ledger.admit(kind: .job, at: t("09:10", 2)), .admitted)

        // A job card is another proactive card for the briefs' spacing, though it is not counted.
        ledger.record(kind: .job, at: t("09:30"))
        XCTAssertEqual(ledger.admit(kind: .morning, at: t("09:35")), .refused(.spacing))
        XCTAssertEqual(ledger.admit(kind: .morning, at: t("09:40")), .admitted)
        XCTAssertEqual(ledger.lastCardAt, t("09:30"))

        // Spacing is time, not the day: a card at 23:55 still spaces a brief at 00:01.
        var night = fresh()
        night.record(kind: .leave, at: t("23:55"))
        let tuesday = monday.adding(days: 1)
        XCTAssertEqual(night.admit(kind: .morning, at: t("00:01", on: tuesday)), .refused(.spacing))
        XCTAssertEqual(night.admit(kind: .morning, at: t("00:05", on: tuesday)), .admitted)

        // The cap is checked first: at the cap a brief is refused for the cap, even when it is also too close.
        var full = fresh()
        var at = t("06:00")
        for _ in 0..<6 {
            full.record(kind: .meeting, at: at)
            at.addTimeInterval(11 * 60)
        }
        XCTAssertEqual(full.admit(kind: .morning, at: at.addingTimeInterval(-6 * 60)), .refused(.cap), "5 min after the last")
    }
}
