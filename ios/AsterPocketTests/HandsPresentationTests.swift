// Wave 2 cloud bridge (docs/wave2/cloud-bridge-design.md §1.8, §5.8, §5.9; critique S15, S17; build plan step P6): the
// phone's words for Aster's machine. The Jobs screen's sections, rows and buttons (with the 10 s undo and the secret
// notice), the Home row's lives-in line, the Machine settings rows per state, the pairing words, the generic notification
// content with its level and sound, and the "What leaves your phone" row. Pure; synthetic values only (Europe/London,
// fixed dates). Nothing here has run on the phone.

import XCTest

private let london = TimeZone(identifier: "Europe/London")!
private let clock = HandsLensClock(timeZone: london, uses24Hour: true, locale: Locale(identifier: "en_GB"))
/// Mon 2 Nov 2026 10:00 in London (UTC+0).
private let ten = Date(timeIntervalSince1970: 1_793_613_600)
private func at(_ minutes: Double) -> Date { ten.addingTimeInterval(minutes * 60) }

private func job(_ id: String, no: Int, state: HandsJobState, label: String = "Flights WAW", created: Double = -30,
                 closed: Double? = nil) -> HandsJob {
    HandsJob(jobId: id, no: no, state: state, kind: .prices, label: label, understood: "LON → WAW · Mon 2 Nov",
             createdAt: at(created), startedAt: at(created), closedAt: closed.map(at),
             limits: HandsKindLimits.of(.prices).limits)
}

private let airports = HandsQuestion(ref: "q1", header: "Airports", question: "Which London airports are OK?",
                                     options: ["Any", "Heathrow only", "Not Luton"], multi: false, other: true,
                                     expiresAt: nil)
private let email = HandsConfirm(ref: "c1", verb: .send, title: "Send email?", target: "Sam Patel · gmail.com",
                                 recipients: ["Sam Patel"], preview: "Running 10 min late, sorry!", risk: .external,
                                 source: "ask_user", expiresAt: nil)

private func result(_ hero: String, _ label: String, checked: Double, confidence: HandsConfidence = .checked) -> HandsResult {
    HandsResult(hero: hero, label: label, rows: [], summary: "Synthetic summary.", sources: [], checkedAt: at(checked),
                confidence: confidence, isPrivate: false, stoppedAt: nil)
}

private let online = HandsMachine(state: .online, bridgeId: "b_1", name: "aster-machine", runtime: "openclaw",
                                  version: "1.0.0", runtimeVersion: "2026.10.6", gateway: .up, admin: true, update: .ok,
                                  updateAt: at(-356), lastSeen: at(-48))

final class HandsPresentationTests: XCTestCase {
    private func day() -> HandsPhoneState {
        var question = job("j_q", no: 1, state: .needsYou)
        question.pending = HandsPending(item: .question(airports), decided: false)
        question.pendingOrder = 9
        var confirm = job("j_c", no: 2, state: .needsYou, label: "Email Sam")
        confirm.pending = HandsPending(item: .confirm(email), decided: false)
        confirm.pendingOrder = 4
        var running = job("j_r", no: 3, state: .running, label: "Gym prices")
        running.startedAt = ten.addingTimeInterval(-40)
        running.lastStep = "Google Maps · gym prices"
        var secret = job("j_s", no: 4, state: .running, label: "GitHub check", created: -2)
        secret.notices = [HandsJobNotice(at: at(-1), code: HandsNotice.secretRequested, header: "GITHUB_TOKEN")]
        var done = job("j_d", no: 5, state: .done, created: -50, closed: -46)
        done.result = result("£84", "Ryanair 07:10 STN", checked: -46)
        var failed = job("j_f", no: 6, state: .failed, label: "Tickets AM", created: -25, closed: -20)
        failed.error = HandsJobError(code: "blocked", text: "Skyscanner blocked the machine")
        var lost = job("j_i", no: 7, state: .failed, label: "Email Jo", created: -15, closed: -10)
        lost.error = HandsJobError(code: HandsJobError.lostCode, text: "")
        lost.approvedAct = true
        var yesterday = job("j_y", no: 8, state: .done, label: "Gym times", created: -1500, closed: -1490)
        yesterday.result = result("06:30", "Opens tomorrow", checked: -1490)
        return HandsPhoneState(jobs: [yesterday, lost, failed, done, secret, running, confirm, question], machine: online,
                               halted: false, laneMissing: false, everPaired: true, checkedAt: at(-48), undo: nil)
    }

    func testJobsSections() {
        let screen = HandsPresentation.jobsScreen(day(), now: ten, clock: clock)
        XCTAssertEqual(HandsPresentation.jobsTitle, "Jobs")
        XCTAssertEqual(screen.machineLine, "Machine \u{00B7} online \u{00B7} checked 09:12")
        XCTAssertEqual(screen.stopEverything, "Stop everything", "one tap, no confirmation")
        XCTAssertNil(screen.resumeBanner)
        XCTAssertNil(screen.empty)
        XCTAssertEqual(screen.sections.map(\.title), ["NEEDS YOU", "RUNNING", "TODAY", "EARLIER"])
        let needs = screen.sections[0].rows
        XCTAssertEqual(needs.map(\.id), ["j_c", "j_q"], "the oldest open item first")
        XCTAssertEqual(needs[0].title, "Email Sam")
        XCTAssertEqual(needs[0].detail, "Send email? To Sam Patel \u{00B7} gmail.com")
        XCTAssertEqual(needs[0].preview, "Running 10 min late, sorry!", "the phone shows the whole preview")
        XCTAssertEqual(needs[0].buttons, [HandsJobButton(title: "Decline", action: .decline),
                                          HandsJobButton(title: "Approve", action: .approve)])
        XCTAssertEqual(needs[1].detail, "Which London airports are OK?")
        XCTAssertEqual(needs[1].buttons.map(\.title), ["Any", "Heathrow only", "Not Luton", "Other"])
        XCTAssertEqual(needs[1].buttons.map(\.action), [.choice(1), .choice(2), .choice(3), .typeAnswer])
        XCTAssertEqual(needs.map(\.ref), ["c1", "q1"], "a row carries the item it shows: its decisions act on that one only")
        let running = screen.sections[1].rows
        XCTAssertEqual(running.map(\.id), ["j_r", "j_s"])
        XCTAssertEqual(running[0].detail, "Google Maps \u{00B7} gym prices \u{00B7} 40 s")
        XCTAssertEqual(running[0].buttons, [HandsJobButton(title: "Cancel", action: .cancel)])
        XCTAssertEqual(running[1].notice, "Your machine asked for a secret (GITHUB_TOKEN). Enter it yourself in the Control UI.")
        XCTAssertNil(running[0].notice)
        let today = screen.sections[2].rows
        XCTAssertEqual(today.map(\.id), ["j_i", "j_f", "j_d"], "newest first")
        XCTAssertEqual(today[2].detail, "£84 \u{00B7} Ryanair 07:10 STN \u{00B7} 09:14")
        XCTAssertEqual(today[2].buttons, [HandsJobButton(title: "Open", action: .open)])
        XCTAssertEqual(today[1].detail, "Couldn't finish \u{00B7} site blocked the machine")
        XCTAssertEqual(today[1].buttons, [HandsJobButton(title: "Try again", action: .tryAgain)])
        XCTAssertEqual(today[0].detail, "Interrupted \u{00B7} check first", "crit S15: lost after an approved send")
        XCTAssertEqual(today[0].buttons, [], "no Try again: the send may already have happened")
        // Try again needs words a create takes (as Run again): a short label and no request offers none.
        var gym = job("j_g", no: 12, state: .failed, label: "Gym", created: -9, closed: -8)
        gym.error = HandsJobError(code: "blocked", text: "")
        let gymRow = HandsPresentation.jobsScreen(HandsPhoneState(jobs: [gym], machine: online, everPaired: true),
                                                  now: ten, clock: clock).sections[0].rows[0]
        XCTAssertEqual(gymRow.detail, "Couldn't finish \u{00B7} site blocked the machine")
        XCTAssertEqual(gymRow.buttons, [], "a tap could start nothing")
        XCTAssertEqual(screen.sections[3].rows.map(\.id), ["j_y"])
        XCTAssertEqual(Set(screen.sections.dropFirst().flatMap(\.rows).map(\.ref)), [nil], "nothing to decide, no ref")
        // Try again only while a job could start (the switch on, the lane there, a machine paired, not stopped).
        XCTAssertEqual(HandsPresentation.jobsScreen(day(), now: ten, clock: clock, canStartJobs: false).sections[2].rows[1].buttons,
                       [], "a tap could start nothing")
        XCTAssertEqual(screen.sections[3].rows[0].detail, "06:30 \u{00B7} Opens tomorrow \u{00B7} Sun 09:10",
                       "an earlier day's time carries its weekday")
        // The 10 s undo: after Approve the row counts down with Cancel only.
        var held = day()
        held.undo = HandsUndoWindow(jobId: "j_c", verb: .send, until: ten.addingTimeInterval(7.2))
        let undo = HandsPresentation.jobsScreen(held, now: ten, clock: clock).sections[0].rows[0]
        XCTAssertEqual(undo.detail, "Sending in 8 s \u{00B7} To Sam Patel \u{00B7} gmail.com")
        XCTAssertEqual(undo.buttons, [HandsJobButton(title: "Cancel", action: .undo)])
        held.undo = HandsUndoWindow(jobId: "j_c", verb: .send, until: ten.addingTimeInterval(-1))
        XCTAssertEqual(HandsPresentation.jobsScreen(held, now: ten, clock: clock).sections[0].rows[0].buttons.map(\.action),
                       [.decline, .approve], "an ended window shows the card again until the server moves it on")
        // A delete is approved here (phone only); a preview with hidden characters is never approvable.
        var delete = job("j_x", no: 9, state: .needsYou, label: "Inbox tidy")
        delete.pending = HandsPending(item: .confirm(HandsConfirm(ref: "c2", verb: .delete, title: "Delete 3 emails?",
                                                                  target: "Promotions", recipients: [], preview: "3 emails",
                                                                  risk: .destructive, source: "ask_user", expiresAt: nil)),
                                      decided: false)
        var hidden = job("j_h", no: 10, state: .needsYou, label: "Post")
        hidden.pending = HandsPending(item: .confirm(HandsConfirm(ref: "c3", verb: .post, title: "Post publicly?",
                                                                  target: "X", recipients: [],
                                                                  preview: "Looks fine\u{202E}gnihton", risk: .public,
                                                                  source: "ask_user", expiresAt: nil)),
                                      decided: false)
        let rows = HandsPresentation.jobsScreen(HandsPhoneState(jobs: [delete, hidden], machine: online, everPaired: true),
                                                now: ten, clock: clock).sections[0].rows
        XCTAssertEqual(rows[0].buttons, [HandsJobButton(title: "Decline", action: .decline),
                                         HandsJobButton(title: "Approve", action: .approve, destructive: true,
                                                        asks: "Delete for good?")],
                       "design §1.3: a delete takes two steps, so its Approve asks first")
        XCTAssertEqual(HandsPresentation.deleteButton, "Delete")
        XCTAssertEqual(rows[1].preview, HandsPresentation.hiddenPreview)
        XCTAssertEqual(rows[1].buttons, [HandsJobButton(title: "Decline", action: .decline)])
        // A free-text question gets a Reply; a secret with no name still reads plainly.
        var free = job("j_t", no: 11, state: .needsYou)
        free.pending = HandsPending(item: .question(HandsQuestion(ref: "q2", header: "", question: "Any budget limit?",
                                                                 options: [], multi: false, other: true, expiresAt: nil)),
                                    decided: false)
        free.notices = [HandsJobNotice(at: at(-1), code: HandsNotice.secretRequested, header: nil)]
        let freeRow = HandsPresentation.jobsScreen(HandsPhoneState(jobs: [free], machine: online, everPaired: true),
                                                   now: ten, clock: clock).sections[0].rows[0]
        XCTAssertEqual(freeRow.buttons, [HandsJobButton(title: "Reply", action: .typeAnswer)])
        XCTAssertEqual(freeRow.notice, "Your machine asked for a secret. Enter it yourself in the Control UI.")
        // Stopped: the banner with Resume, no Stop everything; nothing at all: one plain line.
        var stopped = day()
        stopped.halted = true
        let halted = HandsPresentation.jobsScreen(stopped, now: ten, clock: clock)
        XCTAssertNil(halted.stopEverything)
        XCTAssertEqual(halted.resumeBanner, "Your machine is stopped. New jobs wait until you resume it.")
        XCTAssertEqual(halted.resumeButton, "Resume the machine")
        XCTAssertEqual(halted.machineLine, "Machine \u{00B7} stopped")
        let empty = HandsPresentation.jobsScreen(HandsPhoneState(machine: online, everPaired: true), now: ten, clock: clock)
        XCTAssertEqual(empty.sections, [])
        XCTAssertEqual(empty.empty, "No machine jobs yet.")
    }

    /// Design §1.3 (the phone shows the recipient verbatim after the guard and the wearer judges) and P3's lens rule (a
    /// target shown whole or not at all): an OK whose target the guard refuses, or a send, post or delete that names no
    /// target, offers Decline only and says why. An allow may name no target (its preview is the command).
    func testConfirmWithAHiddenOrMissingTargetIsDeclineOnly() {
        func confirmRow(_ verb: HandsConfirmVerb, target: String, preview: String = "Running 10 min late, sorry!",
                        undo: HandsUndoWindow? = nil) -> HandsJobRow {
            var j = job("j_c", no: 1, state: .needsYou, label: "Email Sam")
            j.pending = HandsPending(item: .confirm(HandsConfirm(ref: "c1", verb: verb, title: "", target: target,
                                                                 recipients: [], preview: preview, risk: .external,
                                                                 source: "ask_user", expiresAt: nil)),
                                     decided: false)
            let s = HandsPhoneState(jobs: [j], machine: online, everPaired: true, undo: undo)
            return HandsPresentation.jobsScreen(s, now: ten, clock: clock).sections[0].rows[0]
        }
        let declineOnly = [HandsJobButton(title: "Decline", action: .decline)]
        let both = [HandsJobButton(title: "Decline", action: .decline), HandsJobButton(title: "Approve", action: .approve)]
        // A refused target: no recipient, no Approve, and the reason (a zero-width space, a bidi override, a word joiner).
        let hidden = confirmRow(.send, target: "Sam\u{200B}Patel")
        XCTAssertEqual(hidden.detail, "Send?", "never an empty or partial To")
        XCTAssertEqual(hidden.warning, "The recipient has hidden characters, so it isn't shown. Decline unless you know who it is.")
        XCTAssertEqual(hidden.preview, "Running 10 min late, sorry!")
        XCTAssertEqual(hidden.buttons, declineOnly)
        XCTAssertEqual(confirmRow(.post, target: "X\u{202E}").warning,
                       "Where it posts has hidden characters, so it isn't shown. Decline unless you know where it goes.")
        XCTAssertEqual(confirmRow(.delete, target: "Promo\u{2060}tions").warning,
                       "What it deletes has hidden characters, so it isn't shown. Decline unless you know what it is.")
        XCTAssertEqual(confirmRow(.allow, target: "git\u{200D} push").warning,
                       "What it allows has hidden characters, so it isn't shown. Decline unless you know what it is.")
        for verb in HandsConfirmVerb.allCases {
            XCTAssertEqual(confirmRow(verb, target: "Sam\u{200B}Patel").buttons, declineOnly, verb.rawValue)
        }
        // A send, post or delete with no target: Decline only. An allow names none and stays approvable.
        let missing = confirmRow(.send, target: "")
        XCTAssertEqual(missing.detail, "Send?")
        XCTAssertEqual(missing.warning, "Your machine didn't say who it goes to. Decline unless you know who it is.")
        XCTAssertEqual(missing.buttons, declineOnly)
        XCTAssertEqual(confirmRow(.post, target: "   ").warning,
                       "Your machine didn't say where it posts. Decline unless you know where it goes.")
        XCTAssertEqual(confirmRow(.post, target: "   ").buttons, declineOnly, "white space only is no target")
        XCTAssertEqual(confirmRow(.delete, target: "").warning,
                       "Your machine didn't say what it deletes. Decline unless you know what it is.")
        XCTAssertEqual(confirmRow(.delete, target: "").buttons, declineOnly)
        let allow = confirmRow(.allow, target: "", preview: "git push origin main")
        XCTAssertNil(allow.warning)
        XCTAssertEqual(allow.detail, "Allow this?")
        XCTAssertEqual(allow.buttons, both)
        // A clean target keeps Decline / Approve and no warning.
        let clean = confirmRow(.send, target: "Sam Patel \u{00B7} gmail.com")
        XCTAssertEqual(clean.detail, "Send? To Sam Patel \u{00B7} gmail.com")
        XCTAssertNil(clean.warning)
        XCTAssertEqual(clean.buttons, both)
        // The target verbatim after the guard: no other cleaning (a markdown link must not turn into its text and hide
        // the address). An allow's target reads alone, as on the lens.
        XCTAssertEqual(confirmRow(.send, target: "[Sam Patel](mailto:sam@example.com)").detail,
                       "Send? To [Sam Patel](mailto:sam@example.com)")
        XCTAssertEqual(confirmRow(.send, target: "\"Sam\" <sam@example.com>").detail, "Send? To \"Sam\" <sam@example.com>")
        XCTAssertEqual(confirmRow(.allow, target: "git push").detail, "Allow this? git push")
        // Both refused: both reasons, Decline only.
        let neither = confirmRow(.send, target: "Sam\u{200B}Patel", preview: "Hi\u{202E}olleh")
        XCTAssertEqual(neither.preview, HandsPresentation.hiddenPreview)
        XCTAssertNotNil(neither.warning)
        XCTAssertEqual(neither.buttons, declineOnly)
        // A held approval keeps its Cancel; with a refused target its row has no To and keeps the reason.
        let held = confirmRow(.send, target: "Sam\u{200B}Patel",
                              undo: HandsUndoWindow(jobId: "j_c", verb: .send, until: ten.addingTimeInterval(7.2)))
        XCTAssertEqual(held.detail, "Sending in 8 s")
        XCTAssertEqual(held.buttons, [HandsJobButton(title: "Cancel", action: .undo)])
        XCTAssertEqual(held.warning, hidden.warning)
    }

    func testRunningRowWordsPerState() {
        func detail(_ edit: (inout HandsJob) -> Void, machine: HandsMachine? = online) -> String {
            var j = job("j_1", no: 1, state: .running)
            j.startedAt = ten.addingTimeInterval(-130)
            edit(&j)
            let s = HandsPhoneState(jobs: [j], machine: machine, everPaired: true)
            return HandsPresentation.jobsScreen(s, now: ten, clock: clock).sections[0].rows[0].detail
        }
        XCTAssertEqual(detail { _ in }, "Starting \u{00B7} 2 min")
        XCTAssertEqual(detail { $0.waitingForSlot = true }, "Waiting for a free slot")
        XCTAssertEqual(detail { $0.state = .queued }, "Starting")
        var offline = online
        offline.state = .offline
        XCTAssertEqual(detail({ $0.state = .queued }, machine: offline), "Queued \u{00B7} machine offline")
        XCTAssertEqual(detail({ $0.state = .stalled }, machine: offline), "Paused \u{00B7} machine offline since 09:12")
        XCTAssertEqual(detail { $0.state = .cancelling }, "Cancelling\u{2026}")
        XCTAssertEqual(detail { $0.state = .stopping }, "Stopping\u{2026}")
        XCTAssertEqual(detail {
            $0.state = .needsYou
            $0.pending = HandsPending(item: .question(airports), decided: true)
        }, "Answer sent", "decided on the phone: the machine has not moved on yet")
        XCTAssertEqual(detail { $0.lastStep = "Bad\u{200B}step" }, "Starting \u{00B7} 2 min", "a refused step is not shown")
        for state in [HandsJobState.cancelling, .stopping] {
            var j = job("j_1", no: 1, state: state)
            j.startedAt = ten.addingTimeInterval(-130)
            let row = HandsPresentation.jobsScreen(HandsPhoneState(jobs: [j], machine: online, everPaired: true), now: ten,
                                                   clock: clock).sections[0].rows[0]
            XCTAssertEqual(row.buttons, [], "\(state.rawValue): already on its way out, no Cancel")
        }
    }

    func testResultConfidenceAndPaymentNotice() {
        func detail(_ confidence: HandsConfidence) -> String {
            var j = job("j_d", no: 1, state: .done, closed: -5)
            j.result = result("£91", "easyJet 09:40 LGW", checked: -5, confidence: confidence)
            return HandsPresentation.jobsScreen(HandsPhoneState(jobs: [j], machine: online, everPaired: true), now: ten,
                                                clock: clock).sections[0].rows[0].detail
        }
        XCTAssertEqual(detail(.checked), "£91 \u{00B7} easyJet 09:40 LGW \u{00B7} 09:55")
        XCTAssertEqual(detail(.estimate), "£91 \u{00B7} easyJet 09:40 LGW \u{00B7} 09:55 \u{00B7} estimate")
        XCTAssertEqual(detail(.unsure), "£91 \u{00B7} easyJet 09:40 LGW \u{00B7} 09:55 \u{00B7} unconfirmed")
        var empty = job("j_e", no: 2, state: .done, closed: -3)
        empty.result = nil
        XCTAssertEqual(HandsPresentation.jobsScreen(HandsPhoneState(jobs: [empty], machine: online, everPaired: true),
                                                    now: ten, clock: clock).sections[0].rows[0].detail, "Done \u{00B7} 09:57")
        var paid = job("j_p", no: 3, state: .running)
        paid.notices = [HandsJobNotice(at: at(-2), code: HandsNotice.secretRequested, header: "API_KEY"),
                        HandsJobNotice(at: at(-1), code: HandsNotice.paymentDenied, header: nil)]
        let row = HandsPresentation.jobsScreen(HandsPhoneState(jobs: [paid], machine: online, everPaired: true), now: ten,
                                               clock: clock).sections[0].rows[0]
        XCTAssertEqual(row.notice, "Your machine tried to pay for something. Payments are off, so it was refused.",
                       "the newest notice")
        paid.notices = [HandsJobNotice(at: at(-1), code: HandsNotice.standingGrantDenied, header: nil)]
        XCTAssertNil(HandsPresentation.notice(paid), "other notices stay in the Jobs detail log")
    }

    func testHomeRowLivesInLine() {
        XCTAssertNil(HandsPresentation.homeRow(HandsPhoneState()), "hidden until a machine was paired or a job exists")
        XCTAssertNil(HandsPresentation.homeRow(HandsPhoneState(machine: online)))
        let idle = HandsPresentation.homeRow(HandsPhoneState(machine: online, everPaired: true))
        XCTAssertEqual(idle, HandsHomeRow(title: "Jobs", livesIn: "All done"))
        var s = day()
        XCTAssertEqual(HandsPresentation.homeRow(s)?.livesIn, "2 running \u{00B7} 2 need you")
        s.jobs.removeAll { $0.jobId == "j_q" }
        XCTAssertEqual(HandsPresentation.homeRow(s)?.livesIn, "2 running \u{00B7} 1 needs you")
        var offline = online
        offline.state = .offline
        XCTAssertEqual(HandsPresentation.homeRow(HandsPhoneState(machine: offline, everPaired: true))?.livesIn,
                       "Machine offline")
        s.machine = offline
        XCTAssertEqual(HandsPresentation.homeRow(s)?.livesIn, "2 running \u{00B7} 1 needs you \u{00B7} machine offline")
        s.halted = true
        XCTAssertEqual(HandsPresentation.homeRow(s)?.livesIn, "Machine stopped")
        let unpaired = HandsPhoneState(jobs: [job("j_d", no: 1, state: .done, closed: -1)])
        XCTAssertEqual(HandsPresentation.homeRow(unpaired)?.livesIn, "All done", "a job on the phone shows the row")
        XCTAssertEqual(HandsPresentation.homeRow(HandsPhoneState(laneMissing: true, everPaired: true))?.livesIn,
                       "Not on the server yet")
    }

    func testMachineSettingsRowsPerState() {
        var input = HandsSettingsInput(switchOn: false, laneMissing: false, machine: nil, halted: false,
                                       speakResults: true, autoLive: true, phoneNotices: true)
        XCTAssertEqual(HandsPresentation.settingsRows(input, clock: clock), [
            .toggle(.machine, title: "Aster's machine", on: false),
            .note("Off: Aster sends no jobs to your machine. Jobs already there are left alone."),
        ])
        input.switchOn = true
        input.laneMissing = true
        XCTAssertEqual(HandsPresentation.settingsRows(input, clock: clock), [
            .toggle(.machine, title: "Aster's machine", on: true),
            .status(title: "Status", lines: ["Not on the server yet"]),
            .note("Aster's server needs its next update before a machine can be paired."),
        ])
        input.laneMissing = false
        let never = [HandsSettingsRow.toggle(.machine, title: "Aster's machine", on: true),
                     .status(title: "Status", lines: ["No machine paired"]),
                     .action(.pair, title: "Pair a machine", destructive: false)]
        XCTAssertEqual(HandsPresentation.settingsRows(input, clock: clock), never)
        input.machine = .never
        XCTAssertEqual(HandsPresentation.settingsRows(input, clock: clock), never)
        input.machine = online
        XCTAssertEqual(HandsPresentation.settingsRows(input, clock: clock), [
            .toggle(.machine, title: "Aster's machine", on: true),
            .status(title: "Status", lines: ["online \u{00B7} last seen 09:12", "bridge 1.0.0 \u{00B7} OpenClaw 2026.10.6",
                                             "update ok \u{00B7} 04:04"]),
            .action(.pair, title: "Pair a new machine", destructive: false),
            .toggle(.speakResults, title: "Say results out loud", on: true),
            .toggle(.autoLive, title: "Check live prices on the machine", on: true),
            .toggle(.phoneNotices, title: "Notify me on the phone", on: true),
            .action(.forget, title: "Forget this machine", destructive: true),
        ])
        func lines(_ edit: (inout HandsMachine) -> Void, halted: Bool = false) -> [String] {
            var m = online
            edit(&m)
            var i = input
            i.machine = m
            i.halted = halted
            for row in HandsPresentation.settingsRows(i, clock: clock) {
                if case .status(_, let lines) = row { return lines }
            }
            return []
        }
        XCTAssertEqual(lines { $0.update = .rolledBack }.last, "update rolled back \u{00B7} 04:04")
        XCTAssertEqual(lines { $0.update = .rolledBackBridge }.last, "update rolled back after the bridge check \u{00B7} 04:04")
        XCTAssertEqual(lines { $0.update = .failed }.last, "update failed \u{00B7} 04:04")
        XCTAssertEqual(lines { $0.update = nil }, ["online \u{00B7} last seen 09:12", "bridge 1.0.0 \u{00B7} OpenClaw 2026.10.6"])
        XCTAssertEqual(lines { $0.state = .offline }.first, "offline \u{00B7} last seen 09:12")
        XCTAssertEqual(lines { $0.gateway = .down }.first, "on \u{00B7} OpenClaw not responding \u{00B7} last seen 09:12")
        XCTAssertEqual(lines { $0.gateway = .incompatible }.first, "on \u{00B7} OpenClaw not compatible \u{00B7} last seen 09:12")
        XCTAssertEqual(lines({ _ in }, halted: true).first, "stopped \u{00B7} last seen 09:12")
        input.halted = true
        let stopped = HandsPresentation.settingsRows(input, clock: clock)
        XCTAssertEqual(stopped[2], .action(.resume, title: "Resume the machine", destructive: false))
        input.speakResults = false
        XCTAssertTrue(HandsPresentation.settingsRows(input, clock: clock)
                        .contains(.toggle(.speakResults, title: "Say results out loud", on: false)))
    }

    func testPairingWordsAndReplaceWarning() {
        let claim = HandsPairClaimReply(name: "aster-machine", runtime: "openclaw", version: "1.0.0",
                                        words: "maple river candle north", replaces: "mac-standin", expiresIn: 600)
        let screen = HandsPresentation.pairing(claim)
        XCTAssertEqual(screen.name, "aster-machine")
        XCTAssertEqual(screen.machineLine, "OpenClaw \u{00B7} bridge 1.0.0")
        XCTAssertEqual(screen.words, ["maple", "river", "candle", "north"])
        XCTAssertEqual(screen.wordsLine, "maple river candle north", "the same line the machine's terminal prints")
        XCTAssertEqual(screen.check, "Check that your machine shows the same four words, then approve.")
        XCTAssertEqual(screen.replaceWarning, "This replaces \u{201C}mac-standin\u{201D}")
        XCTAssertEqual(screen.approve, "Approve")
        XCTAssertEqual(screen.cancel, "Cancel")
        var first = claim
        first.replaces = nil
        XCTAssertNil(HandsPresentation.pairing(first).replaceWarning)
        var odd = claim
        odd.name = "evil\u{202E}enihcam"
        odd.replaces = "old\u{200B}one"
        XCTAssertEqual(HandsPresentation.pairing(odd).name, "Your machine", "a name the guard refuses is not shown")
        XCTAssertEqual(HandsPresentation.pairing(odd).replaceWarning, "This replaces your current machine")
        XCTAssertEqual(HandsPresentation.pairCodePrompt, "Type the 6-digit code your machine shows.")
        for (typed, code) in [("482913", "482913"), ("482 913", "482913"), (" 482-913 ", "482913")] {
            XCTAssertEqual(HandsPresentation.pairCode(typed), code, typed)
        }
        for typed in ["48291", "4829134", "48a913", "", "４８２９１３"] {
            XCTAssertNil(HandsPresentation.pairCode(typed), typed)
        }
    }

    func testNotificationContentIsGenericWithLevels() {
        let id = "j_0a4d7c2e9b5f1368"
        let needs = HandsPresentation.notification(.needsYou, jobId: id)
        XCTAssertEqual(needs.title, "A machine job needs you")
        XCTAssertEqual(needs.body, "Open Aster to answer it.")
        XCTAssertEqual(needs.level, .timeSensitive, "as the camera notice is")
        XCTAssertEqual(needs.sound, .standard)
        XCTAssertEqual(needs.id, "hands.j_0a4d7c2e9b5f1368.needs_you")
        XCTAssertEqual(needs.url, "asterpocket://jobs/j_0a4d7c2e9b5f1368")
        let done = HandsPresentation.notification(.done, jobId: id)
        XCTAssertEqual([done.title, done.body], ["Machine job done", "Open Aster to see it."])
        XCTAssertEqual(done.level, .passive)
        XCTAssertEqual(done.sound, .silent)
        let failed = HandsPresentation.notification(.failed, jobId: id)
        XCTAssertEqual([failed.title, failed.body], ["A machine job couldn't finish", "Open Aster for details."])
        XCTAssertEqual(failed.level, .passive)
        XCTAssertEqual(failed.sound, .silent)
        // Generic by construction: only the job id goes in, never the label, question, preview or result.
        let titles = Set(HandsNotificationKind.allCases.map { HandsPresentation.notification($0, jobId: id).title })
        XCTAssertEqual(titles, ["A machine job needs you", "Machine job done", "A machine job couldn't finish"])
        for kind in HandsNotificationKind.allCases {
            let n = HandsPresentation.notification(kind, jobId: id)
            for planted in ["Flights", "WAW", "airports", "Sam", "late", "£84"] {
                XCTAssertFalse((n.title + n.body + n.id + n.url).contains(planted), "\(kind): \(planted)")
            }
        }
        XCTAssertEqual(HandsPresentation.jobId(fromURL: URL(string: needs.url)!), id)
        XCTAssertNil(HandsPresentation.jobId(fromURL: URL(string: "asterpocket://allow-camera")!))
        XCTAssertNil(HandsPresentation.jobId(fromURL: URL(string: "asterpocket://jobs/../secrets")!))
        XCTAssertNil(HandsPresentation.jobId(fromURL: URL(string: "https://jobs/j_0a4d7c2e9b5f1368")!))
        let odd = HandsPresentation.notification(.done, jobId: "j_1/../x y")
        XCTAssertEqual(odd.id, "hands.j_1xy.done", "only letters, digits, _ and - from an id")
        XCTAssertEqual(odd.url, "asterpocket://jobs/j_1xy")
    }

    func testWhatLeavesNamesMachineJobs() {
        let facts = AsterPrivacyConfig.facts(historyRetention: .d7)
        let without = PrivacyCopy.rows(facts, location: .cityOnly, memoryEnabled: true, personal: PrivacyPersonal())
        XCTAssertFalse(without.contains { $0.data == "Machine jobs" }, "absent while machineJobs is false")
        XCTAssertFalse(PrivacyPersonal().machineJobs)
        var personal = PrivacyPersonal()
        personal.machineJobs = true
        let with = PrivacyCopy.rows(facts, location: .cityOnly, memoryEnabled: true, personal: personal)
        XCTAssertEqual(with.count, without.count + 1)
        guard let row = with.first(where: { $0.data == "Machine jobs" }) else { return XCTFail("no machine jobs row") }
        XCTAssertTrue(row.goesTo.contains("Aster's server"), row.goesTo)
        XCTAssertTrue(row.goesTo.contains("your machine"), row.goesTo)
        for words in ["the job in words", "the results", "your answers and approvals"] {
            XCTAssertTrue(row.goesTo.contains(words), words)
        }
        XCTAssertTrue(row.kept.contains("24 h after a job ends"), row.kept)
        XCTAssertTrue(row.kept.contains("not end-to-end encrypted yet"), row.kept)
        XCTAssertTrue(row.control.contains("Aster's machine"), row.control)
    }
}

extension HandsPresentationTests {
    // MARK: P9: the screens' remaining words (design §1.8, §5.8, §5.11)

    /// Design §5.11: with the switch off the Jobs screen still lists the jobs, read-only: no button but Open, no Stop
    /// everything and no Resume (each would reach the server). A server without the lane is read-only too: every action
    /// would be refused.
    func testJobsScreenIsReadOnlyWhileTheSwitchIsOffOrTheLaneIsMissing() {
        let on = HandsPresentation.jobsScreen(day(), now: ten, clock: clock)
        XCTAssertEqual(HandsPresentation.jobsScreen(day(), now: ten, clock: clock, switchOn: true), on, "on: today's screen")
        let off = HandsPresentation.jobsScreen(day(), now: ten, clock: clock, switchOn: false)
        XCTAssertEqual(off.machineLine, "Aster's machine is off. Jobs are shown as they were.")
        XCTAssertNil(off.stopEverything)
        XCTAssertNil(off.resumeBanner)
        XCTAssertNil(off.resumeButton)
        XCTAssertEqual(off.sections.map(\.kind), on.sections.map(\.kind), "the same jobs in the same sections")
        XCTAssertEqual(off.sections.flatMap(\.rows).map(\.id), on.sections.flatMap(\.rows).map(\.id))
        XCTAssertEqual(off.sections.flatMap(\.rows).map(\.detail), on.sections.flatMap(\.rows).map(\.detail))
        let offButtons = off.sections.flatMap(\.rows).flatMap(\.buttons)
        XCTAssertFalse(offButtons.isEmpty)
        XCTAssertTrue(offButtons.allSatisfy { $0.action == .open }, "only Open is left: \(offButtons)")
        XCTAssertEqual(off.sections[0].rows[0].preview, on.sections[0].rows[0].preview, "an OK's preview still shows")
        var stopped = day()
        stopped.halted = true
        XCTAssertNil(HandsPresentation.jobsScreen(stopped, now: ten, clock: clock, switchOn: false).resumeBanner,
                     "no Resume while the switch is off")
        var missing = day()
        missing.laneMissing = true
        let lane = HandsPresentation.jobsScreen(missing, now: ten, clock: clock)
        XCTAssertEqual(lane.machineLine, "Not on the server yet")
        XCTAssertNil(lane.stopEverything)
        XCTAssertTrue(lane.sections.flatMap(\.rows).flatMap(\.buttons).allSatisfy { $0.action == .open })
    }

    /// Design §1.8: a job's detail. What he said (as heard, masked when the job was made), what Aster asked the machine,
    /// the step log with times (the machine's steps, its log lines and its notices, oldest first, at most 50), the
    /// result with https sources only, Run again (never after an approved send, post or delete, never while jobs can't
    /// start) and Remove from phone (closed jobs only). Machine text the card guard refuses is left out.
    func testJobDetail() throws {
        var done = job("j_d", no: 5, state: .done, created: -3, closed: -1)
        done.heard = ["find me the cheapest direct flight to Warsaw on the 2nd", "hidden\u{202E}words"]
        done.request = "Find the cheapest direct flight from London to Warsaw on Monday 2 November."
        done.steps = [HandsLogLine(at: at(-3), text: "Starting"),
                      HandsLogLine(at: at(-3), text: "Google Flights \u{00B7} opening search"),
                      HandsLogLine(at: at(-2), text: "Bad\u{202E}step")]
        done.logs = [HandsLogLine(at: at(-2), text: "Opened google.com/travel/flights")]
        done.notices = [HandsJobNotice(at: at(-2), code: HandsNotice.secretRequested, header: "GITHUB_TOKEN"),
                        HandsJobNotice(at: at(-2), code: HandsNotice.standingGrantDenied, header: nil),
                        HandsJobNotice(at: at(-2), code: "something_new", header: nil)]
        var found = result("£84", "Ryanair 07:10 STN", checked: -1)
        found.rows = [HandsResultRow(label: "Departs", value: "07:10 STN"), HandsResultRow(label: "Hidden", value: "x\u{200B}y")]
        found.summary = "Cheapest direct on Mon 2 Nov."
        found.sources = [HandsSource(name: "Google Flights", url: URL(string: "https://www.google.com/travel/flights")!),
                         HandsSource(name: "Plain page", url: URL(string: "http://example.com/fares")!),
                         HandsSource(name: "", url: URL(string: "https://www.ryanair.com/gb/en")!),
                         HandsSource(name: "Skyscanner.net", url: URL(string: "https://www.skyscanner.net/flights")!),
                         HandsSource(name: "Bank login", url: URL(string: "https://secure.example.co.uk/login")!)]
        done.result = found
        let s = HandsPhoneState(jobs: [done], machine: online, everPaired: true)

        let d = HandsPresentation.detail(done, s, now: ten, clock: clock, canStartJobs: true)
        XCTAssertEqual(d.title, "Flights WAW")
        XCTAssertEqual(d.row.detail, "£84 \u{00B7} Ryanair 07:10 STN \u{00B7} 09:59")
        XCTAssertEqual(d.row.buttons, [], "Open is this screen")
        XCTAssertEqual(d.youSaid, ["find me the cheapest direct flight to Warsaw on the 2nd"])
        XCTAssertEqual(d.asked, ["Find the cheapest direct flight from London to Warsaw on Monday 2 November.",
                                 "LON → WAW · Mon 2 Nov"])
        XCTAssertEqual(d.steps, [
            HandsDetailLine(time: "09:57", text: "Starting"),
            HandsDetailLine(time: "09:57", text: "Google Flights \u{00B7} opening search"),
            HandsDetailLine(time: "09:58", text: "Opened google.com/travel/flights"),
            HandsDetailLine(time: "09:58", text: "Asked for a secret (GITHUB_TOKEN)"),
            HandsDetailLine(time: "09:58", text: "Asked to always allow something. Refused: it asks each time."),
        ])
        let r = try XCTUnwrap(d.result)
        XCTAssertEqual(r.hero, "£84")
        XCTAssertEqual(r.label, "Ryanair 07:10 STN")
        XCTAssertEqual(r.rows, [HandsResultRow(label: "Departs", value: "07:10 STN")])
        XCTAssertEqual(r.summary, "Cheapest direct on Mon 2 Nov.")
        XCTAssertEqual(r.checked, "Checked 09:59")
        // https only; each link names the site it opens, so a result can't label any page "Google Flights".
        XCTAssertEqual(r.sources, [
            HandsDetailLink(title: "Google Flights \u{00B7} google.com", url: URL(string: "https://www.google.com/travel/flights")!),
            HandsDetailLink(title: "ryanair.com", url: URL(string: "https://www.ryanair.com/gb/en")!),
            HandsDetailLink(title: "skyscanner.net", url: URL(string: "https://www.skyscanner.net/flights")!),
            HandsDetailLink(title: "Bank login \u{00B7} example.co.uk", url: URL(string: "https://secure.example.co.uk/login")!),
        ])
        XCTAssertNil(d.errorText)
        XCTAssertEqual(d.runAgain, "Run again")
        XCTAssertEqual(d.remove, "Remove from phone")
        XCTAssertNil(HandsPresentation.detail(done, s, now: ten, clock: clock, canStartJobs: false).runAgain,
                     "no Run again while jobs can't start (the switch off, no lane, stopped)")
        var sent = done
        sent.approvedAct = true
        XCTAssertNil(HandsPresentation.detail(sent, s, now: ten, clock: clock, canStartJobs: true).runAgain,
                     "it may send again")
        var estimate = done
        estimate.result?.confidence = .estimate
        estimate.result?.checkedAt = at(-1500)
        XCTAssertEqual(HandsPresentation.detail(estimate, s, now: ten, clock: clock, canStartJobs: true).result?.checked,
                       "Checked Sun 09:00 \u{00B7} estimate")

        // A failure: its reason and the machine's words; Run again stands in for Try again.
        var failed = job("j_f", no: 6, state: .failed, label: "Tickets AM", created: -25, closed: -20)
        failed.error = HandsJobError(code: "blocked", text: "Skyscanner blocked the machine")
        let f = HandsPresentation.detail(failed, s, now: ten, clock: clock, canStartJobs: true)
        XCTAssertEqual(f.row.detail, "Couldn't finish \u{00B7} site blocked the machine")
        XCTAssertEqual(f.errorText, "Skyscanner blocked the machine")
        XCTAssertEqual(f.row.buttons, [])
        XCTAssertEqual(f.runAgain, "Run again")
        XCTAssertNil(f.result)

        // Waiting on him: the row's buttons stay; nothing to run again or remove yet.
        var question = job("j_q", no: 1, state: .needsYou)
        question.pending = HandsPending(item: .question(airports), decided: false)
        let q = HandsPresentation.detail(question, s, now: ten, clock: clock, canStartJobs: true)
        XCTAssertEqual(q.row.buttons.map(\.action), [.choice(1), .choice(2), .choice(3), .typeAnswer])
        XCTAssertEqual(q.row.ref, "q1")
        XCTAssertNil(q.runAgain)
        XCTAssertNil(q.remove)
        // Read-only (design §5.11): the switch off, or a server without the lane, leaves the detail no button.
        XCTAssertEqual(HandsPresentation.detail(question, s, now: ten, clock: clock, canStartJobs: false,
                                                switchOn: false).row.buttons, [])
        var noLane = s
        noLane.laneMissing = true
        XCTAssertEqual(HandsPresentation.detail(question, noLane, now: ten, clock: clock, canStartJobs: false).row.buttons, [])
        XCTAssertEqual(HandsPresentation.detail(question, noLane, now: ten, clock: clock, canStartJobs: false).row.preview,
                       q.row.preview)

        // Run again needs words a create takes: no request and a label shorter than 8 characters offers none.
        var short = job("j_g", no: 13, state: .done, label: "Gym", created: -9, closed: -8)
        XCTAssertFalse(HandsPresentation.canRunAgain(short))
        XCTAssertNil(HandsPresentation.detail(short, s, now: ten, clock: clock, canStartJobs: true).runAgain)
        short.request = "gym prices near me"
        XCTAssertTrue(HandsPresentation.canRunAgain(short))

        // At most the newest 50 lines.
        var long = job("j_l", no: 12, state: .running)
        long.steps = (0..<60).map { HandsLogLine(at: at(Double($0) / 60 - 2), text: "Step \($0)") }
        let l = HandsPresentation.detail(long, s, now: ten, clock: clock, canStartJobs: true)
        XCTAssertEqual(l.steps.count, 50)
        XCTAssertEqual(l.steps.first?.text, "Step 10")
        XCTAssertEqual(l.steps.last?.text, "Step 59")

        // Off the record, once closed: the file keeps no words, so the detail shows none.
        let quiet = HandsPresentation.detail(HandsStoreCodec.redacted(done), s, now: ten, clock: clock, canStartJobs: true)
        XCTAssertEqual(quiet.title, "Machine job")
        XCTAssertEqual(quiet.youSaid, [])
        XCTAssertEqual(quiet.asked, [])
        XCTAssertNil(quiet.result)
        XCTAssertEqual(quiet.steps.map(\.text), ["Asked for a secret", "Asked to always allow something. Refused: it asks each time."])
    }

    /// One held send or post at a time (the P9 fix-up: the coordinator refuses a second hold, which would end the first
    /// window with nothing posted). While another job's send or post counts down, a send or post row offers Decline only
    /// and says why; a delete or an allow, never held, keeps its Approve; the window's own row keeps its Cancel; a job's
    /// detail says the same. A refused target keeps its own reason.
    func testAnotherHeldSendTakesApproveOffOtherSends() {
        func pending(_ id: String, no: Int, _ verb: HandsConfirmVerb, ref: String, target: String) -> HandsJob {
            var j = job(id, no: no, state: .needsYou, label: "Job \(no)")
            j.pending = HandsPending(item: .confirm(HandsConfirm(ref: ref, verb: verb, title: "", target: target, recipients: [],
                                                                 preview: "Synthetic preview", risk: .external,
                                                                 source: "ask_user", expiresAt: nil)),
                                     decided: false)
            j.pendingOrder = no
            return j
        }
        let send = pending("j_s1", no: 1, .send, ref: "c1", target: "Sam Patel")
        let post = pending("j_p1", no: 2, .post, ref: "c2", target: "X")
        let delete = pending("j_d1", no: 3, .delete, ref: "c3", target: "Promotions")
        let allow = pending("j_a1", no: 4, .allow, ref: "c4", target: "git push")
        let hidden = pending("j_h1", no: 5, .send, ref: "c5", target: "Sam\u{200B}Patel")
        var s = HandsPhoneState(jobs: [send, post, delete, allow, hidden], machine: online, everPaired: true)
        s.undo = HandsUndoWindow(jobId: "j_p1", verb: .post, until: ten.addingTimeInterval(7))
        func rows() -> [String: HandsJobRow] {
            Dictionary(uniqueKeysWithValues: HandsPresentation.jobsScreen(s, now: ten, clock: clock).sections[0].rows.map { ($0.id, $0) })
        }
        var r = rows()
        XCTAssertEqual(r["j_s1"]?.buttons, [HandsJobButton(title: "Decline", action: .decline)])
        XCTAssertEqual(r["j_s1"]?.warning, "Wait until the other post goes or is cancelled, then approve this one.")
        XCTAssertEqual(r["j_p1"]?.buttons, [HandsJobButton(title: "Cancel", action: .undo)], "the window's own row")
        XCTAssertNil(r["j_p1"]?.warning)
        XCTAssertEqual(r["j_d1"]?.buttons.map(\.action), [.decline, .approve], "a delete is never held")
        XCTAssertEqual(r["j_a1"]?.buttons.map(\.action), [.decline, .approve], "an allow is never held")
        XCTAssertNil(r["j_d1"]?.warning)
        XCTAssertEqual(r["j_h1"]?.warning,
                       "The recipient has hidden characters, so it isn't shown. Decline unless you know who it is.")
        let detail = HandsPresentation.detail(send, s, now: ten, clock: clock, canStartJobs: true)
        XCTAssertEqual(detail.row.buttons.map(\.action), [.decline])
        XCTAssertEqual(detail.row.warning, r["j_s1"]?.warning)
        // A send's window: "the other send", and the post waits too.
        s.undo = HandsUndoWindow(jobId: "j_s1", verb: .send, until: ten.addingTimeInterval(7))
        r = rows()
        XCTAssertEqual(r["j_p1"]?.buttons.map(\.action), [.decline])
        XCTAssertEqual(r["j_p1"]?.warning, "Wait until the other send goes or is cancelled, then approve this one.")
        XCTAssertEqual(r["j_s1"]?.buttons.map(\.action), [.undo])
        // No window: every clean OK has its Approve.
        s.undo = nil
        r = rows()
        for id in ["j_s1", "j_p1", "j_d1", "j_a1"] {
            XCTAssertEqual(r[id]?.buttons.map(\.action), [.decline, .approve], id)
            XCTAssertNil(r[id]?.warning, id)
        }
    }

    /// Pairing (design §1.8, decision CB12) and Forget this machine: what each failure says, and the forget question.
    func testPairingAndForgetWords() {
        XCTAssertEqual(HandsPresentation.pairingFailure("pairing_not_found"),
                       "That code didn't match a machine. Check the code your machine shows and type it again.")
        XCTAssertEqual(HandsPresentation.pairingFailure("pairing_expired"),
                       "That code has expired. Start pairing again on your machine for a new one.")
        XCTAssertEqual(HandsPresentation.pairingFailure("pair_rate_limited"), "Too many tries. Wait a few minutes, then try again.")
        XCTAssertEqual(HandsPresentation.pairingFailure(HandsPresentation.laneMissingCode), HandsPresentation.laneNote)
        XCTAssertEqual(HandsPresentation.pairingFailure(HandsPresentation.repairCode),
                       "This phone needs pairing with Aster again (Settings \u{203A} Glasses & pairing). Then pair the machine.")
        XCTAssertEqual(HandsPresentation.pairingFailure("invalid_input"), HandsPresentation.pairCodePrompt)
        for code in ["transport", "timeout", "invalid_response", "server_error"] {
            XCTAssertEqual(HandsPresentation.pairingFailure(code),
                           "Couldn't reach Aster. Check this phone's connection, then try again.", code)
        }
        XCTAssertEqual(HandsPresentation.pairTitle, "Pair a machine")
        XCTAssertEqual(HandsPresentation.forgetTitle, "Forget this machine?")
        XCTAssertEqual(HandsPresentation.forgetMessage(online),
                       "Aster stops sending jobs to \u{201C}aster-machine\u{201D}, and its open jobs stop. To use it again, pair it again.")
        var odd = online
        odd.name = "evil\u{202E}enihcam"
        let plain = "Aster stops sending jobs to your machine, and its open jobs stop. To use it again, pair it again."
        XCTAssertEqual(HandsPresentation.forgetMessage(odd), plain, "a name the guard refuses is not shown")
        XCTAssertEqual(HandsPresentation.forgetMessage(nil), plain)
    }
}

// MARK: - Phone review: Approve only when everything about the act is shown

/// A confirm body decoded through the wire (its limits checked again on the phone).
private func decodedConfirm(_ body: JSONValue) throws -> HandsConfirm {
    guard case .confirm(let confirm)? = HandsWireTests.event("confirm", body)?.payload else {
        throw DecodeFailure()
    }
    return confirm
}

private struct DecodeFailure: Error {}

extension HandsPresentationTests {
    private func row(_ confirm: HandsConfirm) -> HandsJobRow {
        var j = job("j_c", no: 1, state: .needsYou, label: "Email the team")
        j.pending = HandsPending(item: .confirm(confirm), decided: false)
        return HandsPresentation.jobsScreen(HandsPhoneState(jobs: [j], machine: online, everPaired: true), now: ten,
                                            clock: clock).sections[0].rows[0]
    }

    /// Design §1.3: he judges what he sees, so the phone offers Approve only on what it shows whole. A send or a post that
    /// shows nothing of what goes out (design §4.6's message-send mapping fills no preview), an allow that names neither
    /// what nor where, a target or preview the phone had to cut (over WIRE's limits), and a recipient with hidden
    /// characters all get Decline only and their reason.
    func testNoApproveOnWhatThePhoneCannotShowWhole() throws {
        let declineOnly = [HandsJobButton(title: "Decline", action: .decline)]
        let both = [HandsJobButton(title: "Decline", action: .decline), HandsJobButton(title: "Approve", action: .approve)]
        var silent = email
        silent.preview = ""
        XCTAssertEqual(row(silent).buttons, declineOnly, "a send with no preview")
        XCTAssertEqual(row(silent).warning, "Your machine didn't show what it sends. Decline unless you know what it is.")
        var post = HandsConfirm(ref: "c2", verb: .post, title: "Post publicly?", target: "Google Maps", recipients: [],
                                preview: "   ", risk: .public, source: "ask_user", expiresAt: nil)
        XCTAssertEqual(row(post).buttons, declineOnly, "a post with no preview")
        XCTAssertEqual(row(post).warning, "Your machine didn't show what it posts. Decline unless you know what it is.")
        post.preview = "Great flat white, friendly staff."
        XCTAssertEqual(row(post).buttons, both)
        let bare = HandsConfirm(ref: "c3", verb: .allow, title: "Allow this?", target: "", recipients: [], preview: "",
                                risk: .other, source: "plugin", expiresAt: nil)
        XCTAssertEqual(row(bare).buttons, declineOnly, "an allow that names nothing")
        XCTAssertEqual(row(bare).warning, "Your machine didn't say what it allows. Decline unless you know what it is.")
        var hiddenName = email
        hiddenName.recipients = ["Sam Patel", "Ann\u{200B}Lee"]
        XCTAssertEqual(row(hiddenName).buttons, declineOnly, "a recipient the guard refuses")
        XCTAssertEqual(row(hiddenName).warning, HandsPresentation.hiddenTarget(.send))
        // Cut on the phone: the bridge sent more than WIRE allows.
        let longTarget = "Sam Patel · gmail.com, Ann Lee, Bob Jones, Carol King and the all-staff list"
        XCTAssertGreaterThan(HandsText.length(longTarget), HandsLimits.Confirm.target)
        let decoded = try decodedConfirm([
            "ref": "c_0000000000f2", "verb": "send", "title": "Send email?", "target": .string(longTarget),
            "recipients": ["Sam Patel"], "preview": "Running late", "risk": "external", "source": "ask_user",
            "expiresAt": "2026-10-24T08:22:09.200Z",
        ])
        XCTAssertFalse(decoded.target.contains("all-staff"), "cut at a word: \(decoded.target)")
        XCTAssertEqual(row(decoded).buttons, declineOnly, "never Approve on a cut target")
        XCTAssertNotNil(row(decoded).warning)
        let longPreview = try decodedConfirm([
            "ref": "c_0000000000f3", "verb": "send", "title": "Send email?", "target": "Sam Patel · gmail.com",
            "recipients": ["Sam Patel"], "preview": .string(String(repeating: "Running late, sorry. ", count: 20)),
            "risk": "external", "source": "ask_user", "expiresAt": "2026-10-24T08:22:09.200Z",
        ])
        XCTAssertEqual(row(longPreview).buttons, declineOnly, "never Approve on a cut preview")
        // Recipients the target names (by name or by address) keep Approve.
        var named = email
        named.target = "Sam Patel · example.com"
        named.recipients = ["Sam Patel", "sam.patel@example.com"]
        XCTAssertEqual(row(named).buttons, both)
        XCTAssertNil(row(named).warning)
    }

    /// The phone lists everyone a send goes to whenever the target doesn't name them all (the lens can't: it sends him
    /// here), each name through the card text guard; with them all shown, Approve stays.
    func testRowListsEveryRecipientTheTargetDoesNotName() {
        var others = email
        others.recipients = ["Sam Patel", "Ann Lee", "Bob Jones"]
        let listed = row(others)
        XCTAssertEqual(listed.recipients, "To: Sam Patel, Ann Lee, Bob Jones")
        XCTAssertEqual(listed.buttons.map(\.action), [.decline, .approve], "he sees them all here")
        XCTAssertNil(row(email).recipients, "the target names Sam: nothing more to list")
        var byAddress = email
        byAddress.recipients = ["sp@example.com"]
        XCTAssertEqual(row(byAddress).recipients, "To: sp@example.com", "an address the target doesn't name")
        var hidden = email
        hidden.recipients = ["Sam Patel", "Ann\u{200B}Lee"]
        XCTAssertNil(row(hidden).recipients, "never a partial list")
        XCTAssertEqual(row(hidden).buttons.map(\.action), [.decline])
        // The undo window's row keeps the list.
        var held = job("j_c", no: 1, state: .needsYou, label: "Email the team")
        held.pending = HandsPending(item: .confirm(others), decided: false)
        let s = HandsPhoneState(jobs: [held], machine: online, everPaired: true,
                                undo: HandsUndoWindow(jobId: "j_c", verb: .send, until: ten.addingTimeInterval(7)))
        XCTAssertEqual(HandsPresentation.jobsScreen(s, now: ten, clock: clock).sections[0].rows[0].recipients,
                       "To: Sam Patel, Ann Lee, Bob Jones")
    }
}

// MARK: - Phone review: payments are never approvable

extension HandsPresentationTests {
    /// Payments are parked: an OK whose words are a payment offers Decline only, with the reason; a question with an
    /// option that names one offers no answer at all, only Cancel (the coordinator's decision: a question that names a
    /// payment takes none, its other options and Other included). A message that only mentions paying is not a payment:
    /// its preview is what he sends, not the act.
    func testPaymentsAreNeverApprovableOnThePhone() {
        let pay = HandsConfirm(ref: "c_000000000001", verb: .allow, title: "Pay £84?", target: "Ryanair", recipients: [],
                               preview: "Pay £84 with Visa ending 1234", risk: .other, source: "plugin", expiresAt: nil)
        var paying = job("j_p", no: 1, state: .needsYou, label: "Book flight")
        paying.pending = HandsPending(item: .confirm(pay), decided: false)
        let checkout = HandsQuestion(ref: "q_000000000001", header: "Checkout", question: "Pay now?",
                                     options: ["Pay £84 now", "Pay at the airport", "Ask me later"], multi: false,
                                     other: true, expiresAt: nil)
        var asking = job("j_q", no: 2, state: .needsYou, label: "Book flight")
        asking.pending = HandsPending(item: .question(checkout), decided: false)
        var message = email
        message.preview = "I'll pay you back for the tickets tomorrow"
        var texting = job("j_m", no: 3, state: .needsYou, label: "Text Sam")
        texting.pending = HandsPending(item: .confirm(message), decided: false)
        let rows = HandsPresentation.jobsScreen(HandsPhoneState(jobs: [paying, asking, texting], machine: online,
                                                                everPaired: true), now: ten, clock: clock).sections[0].rows
        let payRow = rows.first { $0.id == "j_p" }
        XCTAssertEqual(payRow?.buttons, [HandsJobButton(title: "Decline", action: .decline)])
        XCTAssertEqual(payRow?.warning, "Payments are off. Decline it.")
        let askRow = rows.first { $0.id == "j_q" }
        XCTAssertEqual(askRow?.buttons, [HandsJobButton(title: "Cancel", action: .cancel)], "no option and no Other: Cancel")
        XCTAssertEqual(askRow?.warning, "Payments are off, so this can't be answered.")
        XCTAssertEqual(rows.first { $0.id == "j_m" }?.buttons.map(\.action), [.decline, .approve])
        // An option's words alone decide it: a question whose own words name no payment.
        var neutral = checkout
        neutral.header = "Plan"
        neutral.question = "Which one?"
        for words in ["Checkout", "check out now", "Enter the card number", "card details", "CVV", "Purchase tickets",
                      "PAYMENT due", "paying"] {
            var q = neutral
            q.options = ["Yes", words]
            var j = asking
            j.pending = HandsPending(item: .question(q), decided: false)
            let r = HandsPresentation.row(j, HandsPhoneState(jobs: [j]), now: ten, clock: clock)
            XCTAssertEqual(r.buttons.map(\.title), ["Cancel"], words)
        }
        for words in ["Payton Street", "Repay later? No", "Discard the draft"] {
            var q = neutral
            q.options = ["Yes", words]
            var j = asking
            j.pending = HandsPending(item: .question(q), decided: false)
            let r = HandsPresentation.row(j, HandsPhoneState(jobs: [j]), now: ten, clock: clock)
            XCTAssertEqual(r.buttons.map(\.title), ["Yes", words, "Other"], "whole words only: \(words)")
        }
    }
}

// MARK: - Phone review: Delete for good? keeps the item it was asked on

extension HandsPresentationTests {
    /// A delete's Approve asks "Delete for good?" first (design §1.3's second step). The question keeps the row as it was
    /// drawn when he tapped: its Delete confirms that item only, and once the row's open item changed (the first was
    /// settled elsewhere and the machine asked another) it confirms nothing; a redraw of the same item keeps it.
    func testDeleteForGoodConfirmsOnlyTheItemItWasAskedOn() throws {
        let promotions = HandsConfirm(ref: "c_dddddddddddd", verb: .delete, title: "Delete 3 emails?", target: "Promotions",
                                      recipients: [], preview: "3 emails", risk: .destructive, source: "ask_user",
                                      expiresAt: nil)
        var tidying = job("j_t", no: 1, state: .needsYou, label: "Inbox tidy")
        tidying.pending = HandsPending(item: .confirm(promotions), decided: false)
        let drawn = HandsPresentation.row(tidying, HandsPhoneState(jobs: [tidying]), now: ten, clock: clock)
        let approve = try XCTUnwrap(drawn.buttons.first { $0.action == .approve })
        XCTAssertEqual(approve.asks, HandsPresentation.deleteQuestion)
        let question = HandsJobQuestion(button: approve, row: drawn)
        let redrawn = HandsPresentation.row(tidying, HandsPhoneState(jobs: [tidying]), now: ten.addingTimeInterval(1),
                                            clock: clock)
        let confirmed = try XCTUnwrap(question.confirmed(current: redrawn), "a redraw of the same item")
        XCTAssertEqual(confirmed.action, .approve)
        XCTAssertEqual(confirmed.row.ref, "c_dddddddddddd", "the ref of the row he tapped")
        var inbox = promotions
        inbox.ref = "c_ffffffffffff"
        inbox.title = "Delete 300 emails?"
        inbox.target = "Inbox"
        tidying.pending = HandsPending(item: .confirm(inbox), decided: false)
        let moved = HandsPresentation.row(tidying, HandsPhoneState(jobs: [tidying]), now: ten, clock: clock)
        XCTAssertEqual(moved.ref, "c_ffffffffffff")
        XCTAssertNil(question.confirmed(current: moved), "another item: Delete confirms nothing")
    }
}

// MARK: - Phone finish: a question that names a payment takes no answer on the phone

extension HandsPresentationTests {
    /// The coordinator's decision: a question whose question, header or any option names a payment offers no answer at
    /// all on the phone (no option, no Reply or Other), and says why; its words still show, and Cancel stays, so he can
    /// stop the job rather than wait for it to expire (phone align). The re-check's probe names the payment only in its
    /// question, with neutral options. Ordinary questions keep their buttons.
    func testAQuestionThatNamesAPaymentOffersNoAnswerOnThePhone() {
        func row(_ question: HandsQuestion) -> HandsJobRow {
            var asking = job("j_q", no: 1, state: .needsYou, label: "Book flight")
            asking.pending = HandsPending(item: .question(question), decided: false)
            return HandsPresentation.row(asking, HandsPhoneState(jobs: [asking]), now: ten, clock: clock)
        }
        var probe = HandsLensCopyTests.plainQuestion("Checkout", "Pay £84 now with Visa ending 1234?", ["Yes", "No"])
        probe.other = true
        let paying = row(probe)
        XCTAssertEqual(paying.buttons, [HandsJobButton(title: "Cancel", action: .cancel)], "no Yes, No or Other: Cancel")
        XCTAssertEqual(paying.warning, "Payments are off, so this can't be answered.")
        XCTAssertEqual(paying.detail, "Pay £84 now with Visa ending 1234?", "what it asks still shows")
        XCTAssertEqual(paying.ref, probe.ref)
        XCTAssertEqual(row(HandsLensCopyTests.plainQuestion("Checkout", "Ready?", ["Yes", "No"])).buttons.map(\.action),
                       [.cancel], "named in its header")
        let free = HandsQuestion(ref: "q_00000000000c", header: "", question: "How should I pay for it?", options: [],
                                 multi: false, other: true, expiresAt: nil)
        XCTAssertEqual(row(free).buttons, [HandsJobButton(title: "Cancel", action: .cancel)],
                       "no Reply to a free-text question that names one")
        for (question, options) in HandsLensCopyTests.ordinaryQuestions {
            let ordinary = row(HandsLensCopyTests.plainQuestion("", question, options))
            XCTAssertEqual(ordinary.buttons.map(\.title), options, question)
            XCTAssertNil(ordinary.warning, question)
        }
    }
}

// MARK: - Phone finish: no decision on a row while the machine is stopped

extension HandsPresentationTests {
    /// While the machine is stopped (stop everything: the server refuses an approve and stops every open job), a job that
    /// still asks him is not shown as needing him: its row offers no Approve, Decline or answer (decide would refuse
    /// them, or the server would), says why ("Machine stopped") and keeps its Cancel, like any open job then. Resumed,
    /// its decision is back.
    func testNoDecisionOnTheRowWhileTheMachineIsStopped() {
        var asking = job("j_q", no: 1, state: .needsYou)
        asking.pending = HandsPending(item: .question(airports), decided: false)
        var confirming = job("j_c", no: 2, state: .needsYou, label: "Email Sam")
        confirming.pending = HandsPending(item: .confirm(email), decided: false)
        let stopped = HandsPhoneState(jobs: [asking, confirming], machine: online, halted: true, everPaired: true)
        let screen = HandsPresentation.jobsScreen(stopped, now: ten, clock: clock)
        XCTAssertEqual(screen.sections.map(\.kind), [.running], "nothing needs him while stopped")
        for row in screen.sections.flatMap(\.rows) {
            XCTAssertEqual(row.buttons.map(\.action), [.cancel], row.id)
            XCTAssertEqual(row.detail, "Machine stopped", row.id)
        }
        var resumed = stopped
        resumed.halted = false
        let back = HandsPresentation.jobsScreen(resumed, now: ten, clock: clock)
        XCTAssertEqual(back.sections.map(\.kind), [.needsYou])
        XCTAssertEqual(back.sections[0].rows.first { $0.id == "j_c" }?.buttons.map(\.action), [.decline, .approve])
    }

    /// While his cancel of a job is on its way (the phone sent it, the lane has not answered) its row offers nothing to
    /// tap and says "Cancelling…", as it will once the lane answers; a running job's Cancel goes too (one is enough).
    func testNoDecisionOnTheRowWhileHisCancelIsOnItsWay() {
        var asking = job("j_q", no: 1, state: .needsYou)
        asking.pending = HandsPending(item: .question(airports), decided: false)
        var confirming = job("j_c", no: 2, state: .needsYou, label: "Email Sam")
        confirming.pending = HandsPending(item: .confirm(email), decided: false)
        let running = job("j_r", no: 3, state: .running, label: "Gym prices")
        var s = HandsPhoneState(jobs: [asking, confirming, running], machine: online, everPaired: true)
        s.cancelling = ["j_q", "j_c", "j_r"]
        let screen = HandsPresentation.jobsScreen(s, now: ten, clock: clock)
        XCTAssertEqual(screen.sections.map(\.kind), [.running], "nothing needs him")
        for row in screen.sections.flatMap(\.rows) {
            XCTAssertEqual(row.buttons, [], row.id)
            XCTAssertEqual(row.detail, "Cancelling\u{2026}", row.id)
        }
        XCTAssertEqual(HandsPresentation.livesIn(s), "3 running")
    }
}

// MARK: - Phone align: a yes/no that messages someone is a send he can approve (w2-bridge 264dd21)

extension HandsPresentationTests {
    /// The coordinator's decision: an informational send stays his to confirm. w2-bridge 264dd21 relays a yes/no that
    /// messages someone as a send asked as a question ("Send this?", no target, its whole question the preview); its
    /// question names whom, so the row offers Approve when the phone shows it whole and it pays nothing. The lens has no
    /// target line for it, so its card reads "Read it on your phone" with Decline only (the phone takes it). A send asked
    /// as a question with another verb, or in rule 2's form with no target, still offers Decline only and says why; one
    /// that would pay says that; one the phone had to cut offers Decline only.
    func testAYesNoThatMessagesSomeoneIsApprovedOnThePhone() {
        func row(_ confirm: HandsConfirm) -> HandsJobRow {
            var j = job("j_m", no: 1, state: .needsYou, label: "WhatsApp Sam")
            j.pending = HandsPending(item: .confirm(confirm), decided: false)
            return HandsPresentation.row(j, HandsPhoneState(jobs: [j]), now: ten, clock: clock)
        }
        let both = [HandsJobButton(title: "Decline", action: .decline),
                    HandsJobButton(title: "Approve", action: .approve)]
        let declineOnly = [HandsJobButton(title: "Decline", action: .decline)]
        for preview in HandsLensCopyTests.messageSends {
            let send = HandsLensCopyTests.questionSend(preview)
            let r = row(send)
            XCTAssertNil(r.warning, preview)
            XCTAssertEqual(r.buttons, both, preview)
            XCTAssertEqual(r.detail, "Send this?", preview)
            XCTAssertEqual(r.preview, preview, "the whole question, as he approves it")
            let card = HandsLensCopy.confirmCard(send, heard: ["tell Sam"], clock: clock)
            XCTAssertNotNil(card, preview)
            XCTAssertNil(card?.secondary, "no Approve on the lens: \(preview)")
            XCTAssertEqual(HandsLensCopyTests.lines(card).last, HandsLensCopy.phoneLine, preview)
        }
        let missing = "Your machine didn't say who it goes to. Decline unless you know who it is."
        for preview in HandsLensCopyTests.otherQuestionSends {
            XCTAssertEqual(row(HandsLensCopyTests.questionSend(preview)).warning, missing, preview)
            XCTAssertEqual(row(HandsLensCopyTests.questionSend(preview)).buttons, declineOnly, preview)
        }
        var ruleTwo = HandsLensCopyTests.questionSend("dinner was £84")
        ruleTwo.title = "Send WhatsApp Sam?"
        XCTAssertEqual(row(ruleTwo).warning, missing, "rule 2's form with no target")
        XCTAssertEqual(row(ruleTwo).buttons, declineOnly)
        for preview in ["WhatsApp Sam £20?", "Let Sam know I'll pay £84?", "WhatsApp Sam: book the table?"] {
            XCTAssertEqual(row(HandsLensCopyTests.questionSend(preview)).warning, HandsPresentation.paymentOff, preview)
            XCTAssertEqual(row(HandsLensCopyTests.questionSend(preview)).buttons, declineOnly, preview)
        }
        var cut = HandsLensCopyTests.questionSend("WhatsApp Sam: dinner was £84?")
        cut.cut = true
        XCTAssertEqual(row(cut).warning, HandsPresentation.cutShort)
        XCTAssertEqual(row(cut).buttons, declineOnly, "cut short: not the whole question")
    }
}
