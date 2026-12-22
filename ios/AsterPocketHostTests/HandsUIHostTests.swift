// Wave 2 cloud bridge (P9; docs/wave2/cloud-bridge-design.md §1.8, §5.8, §5.9, §5.11; decisions CB12, CB14): the phone's
// screens for Aster's machine, hosted (inside the Debug app).
// - The Jobs screen, a job's detail, Settings › Personal › Aster's machine and the pairing sheet build and lay out from
//   HandsPresentation's plain values, with no app model and no network (HandsPresentationTests pins the words).
// - The coordinator's phone side against a scripted lane: pairing by a code plus four words, then Approve (the status is
//   asked again and notifications are asked for, once, in front); Forget this machine; a row's buttons on jobs the board
//   never saw (a job of an earlier app run); Approve on the phone held in the phone's own undo window; Run again with
//   his original words; Remove from phone; Stop everything and Resume from the phone; the Jobs screens' visibility.
// - The P9 fix-up: one held send or post at a time (a second Approve never drops the first), a phone decision acts only
//   on the item its row showed, a job made again keeps off the record, Try again only where it can start a job (and
//   once), and the guards the screens rely on (read-only stop and resume, typed answers, a declined pairing, a removed
//   job's board line, forgetting the machine during an undo window).
// Synthetic values only; nothing here has run against aster-api with the lane, the bridge, the phone or the glasses.

import SwiftUI
import XCTest
@testable import AsterPocket

// MARK: - Doubles

/// aster-api's hands lane, scripted: every call answers at once (or with the error a test set) and is recorded.
private final class PhoneLane: HandsAPIClient, @unchecked Sendable {
    private let lock = NSLock()
    private var _claims: [String] = []
    private var _approvals: [String] = []
    private var _revoked: [String] = []
    private var _cancels: [String] = []
    private var _decisions: [String] = []
    private var _creates: [HandsCreateRequest] = []
    private var _stops: [String] = []
    private var _resumes = 0
    private var _statusCalls = 0
    private var _bridgesCalls = 0
    private var _machine = HandsMachine.never
    private var _bridges: [HandsBridgeRow] = []
    private var _missing = false
    private var _claimError: AsterAPIError?
    private var _approveError: AsterAPIError?
    private var _revokeError: AsterAPIError?
    private var _declineApprove = false

    static let online = HandsMachine(state: .online, bridgeId: "b_6a1c9e3f0d27", name: "aster-machine", runtime: "openclaw",
                                     version: "1.0.0", runtimeVersion: "2026.10.6", gateway: .up, admin: true, update: .ok,
                                     updateAt: nil, lastSeen: Date())

    static func status(_ machine: HandsMachine) -> HandsStatusReply {
        HandsStatusReply(lane: 1, halted: false, open: 0, upSeq: 0, machine: machine, maxOpen: 5, maxRunning: 3)
    }

    var claims: [String] { lock.withLock { _claims } }
    var approvals: [String] { lock.withLock { _approvals } }
    var revoked: [String] { lock.withLock { _revoked } }
    var cancels: [String] { lock.withLock { _cancels } }
    var decisions: [String] { lock.withLock { _decisions } }
    var creates: [HandsCreateRequest] { lock.withLock { _creates } }
    var stops: [String] { lock.withLock { _stops } }
    var resumes: Int { lock.withLock { _resumes } }
    var statusCalls: Int { lock.withLock { _statusCalls } }
    var bridgesCalls: Int { lock.withLock { _bridgesCalls } }
    var machine: HandsMachine {
        get { lock.withLock { _machine } }
        set { lock.withLock { _machine = newValue } }
    }
    var bridges: [HandsBridgeRow] {
        get { lock.withLock { _bridges } }
        set { lock.withLock { _bridges = newValue } }
    }
    var missing: Bool {
        get { lock.withLock { _missing } }
        set { lock.withLock { _missing = newValue } }
    }
    var claimError: AsterAPIError? {
        get { lock.withLock { _claimError } }
        set { lock.withLock { _claimError = newValue } }
    }
    var approveError: AsterAPIError? {
        get { lock.withLock { _approveError } }
        set { lock.withLock { _approveError = newValue } }
    }
    var revokeError: AsterAPIError? {
        get { lock.withLock { _revokeError } }
        set { lock.withLock { _revokeError = newValue } }
    }
    /// The server answers an Approve "declined" (the claim was declined meanwhile).
    var declineApprove: Bool {
        get { lock.withLock { _declineApprove } }
        set { lock.withLock { _declineApprove = newValue } }
    }

    var handsLaneMissing: Bool { missing }

    func handsStatus() async throws -> HandsStatusReply {
        let machine: HandsMachine = lock.withLock {
            _statusCalls += 1
            return _machine
        }
        return Self.status(machine)
    }

    func handsCreateJob(_ request: HandsCreateRequest) async throws -> HandsCreateReply {
        let n: Int = lock.withLock {
            _creates.append(request)
            return _creates.count
        }
        var job = HandsJob(jobId: String(format: "j_%016x", 0xa000 + n), no: 100 + n, state: .queued, kind: request.kind,
                           label: request.label, understood: request.understood, createdAt: Date(),
                           limits: HandsKindLimits.of(request.kind).limits)
        job.clientJobId = request.clientJobId
        job.request = request.request
        job.heard = request.heard
        return HandsCreateReply(job: job, machine: machine)
    }

    func handsJobs(includeClosed: Bool) async throws -> HandsJobsReply { HandsJobsReply(jobs: [], upSeq: 0, skippedJobIds: []) }

    func handsEvents(after cursor: Int, wait seconds: Int) async throws -> HandsEventsPage {
        try await Task.sleep(nanoseconds: 300_000_000)
        return HandsEventsPage(events: [], next: cursor, resync: false, halted: false, machine: nil, retryAfterMs: nil)
    }

    func handsDecideQuestion(jobId: String, ref: String, choice: Int?, text: String?, source: HandsDecisionSource,
                             clientId: String) async throws {
        lock.withLock { _decisions.append("\(jobId):\(ref):\(choice.map(String.init) ?? text ?? ""):\(source.rawValue)") }
    }

    func handsDecideConfirm(jobId: String, ref: String, decision: HandsConfirmDecision, source: HandsDecisionSource,
                            shownMs: Int, clientId: String) async throws {
        lock.withLock { _decisions.append("\(jobId):\(ref):\(decision.rawValue):\(source.rawValue)") }
    }

    func handsSteer(jobId: String, text: String, extend: Bool, clientId: String) async throws -> HandsSteerReply {
        HandsSteerReply(hardSec: 180)
    }

    func handsCancel(jobId: String, clientId: String) async throws -> HandsCancelReply {
        lock.withLock { _cancels.append(jobId) }
        return HandsCancelReply(state: .cancelling)
    }

    func handsStopAll(source: HandsStopSource, clientId: String) async throws -> HandsStopAllReply {
        lock.withLock { _stops.append(source.rawValue) }
        return HandsStopAllReply(jobs: 1, halted: true)
    }

    func handsResume(clientId: String) async throws -> HandsResumeReply {
        lock.withLock { _resumes += 1 }
        return HandsResumeReply(halted: false)
    }

    func handsPairClaim(code: String) async throws -> HandsPairClaimReply {
        let error: AsterAPIError? = lock.withLock {
            _claims.append(code)
            return _claimError
        }
        if let error { throw error }
        return HandsPairClaimReply(name: "aster-machine", runtime: "openclaw", version: "1.0.0",
                                   words: "maple river candle north", replaces: nil, expiresIn: 512)
    }

    func handsPairApprove(code: String, approve: Bool) async throws -> HandsPairApproveReply {
        let (error, declines): (AsterAPIError?, Bool) = lock.withLock {
            _approvals.append("\(code):\(approve)")
            if approve, _approveError == nil, !_declineApprove { _machine = Self.online }
            return (_approveError, _declineApprove)
        }
        if let error { throw error }
        return approve && !declines ? HandsPairApproveReply(bridgeId: "b_6a1c9e3f0d27", name: "aster-machine", declined: false)
            : HandsPairApproveReply(bridgeId: nil, name: nil, declined: true)
    }

    func handsBridges() async throws -> [HandsBridgeRow] {
        lock.withLock {
            _bridgesCalls += 1
            return _bridges
        }
    }

    func handsRevoke(bridgeId: String) async throws {
        let error: AsterAPIError? = lock.withLock {
            _revoked.append(bridgeId)
            if _revokeError == nil { _machine = .never }
            return _revokeError
        }
        if let error { throw error }
    }
}

/// UNUserNotificationCenter as the coordinator sees it, counting the permission questions.
@MainActor
private final class AskingNotifier: HandsNotifying {
    var asked = 0
    var posted: [HandsNotificationContent] = []
    var withdrawn: [String] = []
    func post(_ content: HandsNotificationContent) { posted.append(content) }
    func withdraw(ids: [String]) { withdrawn += ids }
    func askPermissionOnce() async { asked += 1 }
}

// MARK: - The harness

/// The real router, store and coordinator (no conversation: the phone screens work without one).
@MainActor
private final class PhoneHarness {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hands-ui-\(UUID().uuidString)")
    let log: ProbeLog
    let lane = PhoneLane()
    let notifier = AskingNotifier()
    let tools: ToolRouter
    let store: HandsStore
    let hands: HandsCoordinator
    let pump: HandsEventPump?
    private var seq = 0

    init(flagHands: Bool = true, undoSeconds: Int = 10, phoneNotices: Bool = true, withPump: Bool = true) {
        log = ProbeLog(directory: dir.appendingPathComponent("probe"))
        let base = URL(string: "https://stub.aster.invalid/")!
        let device = StoredDevice(deviceToken: "test-token", deviceId: "test-device", sessionId: "test-session",
                                  assistant: true, pairedAt: Date(), baseURL: base.absoluteString)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HangingQuickURLProtocol.self]
        let api = AsterAPI(baseURL: base, testDevice: device, session: URLSession(configuration: config))
        tools = ToolRouter(api: api, log: log)
        store = HandsStore(directory: dir.appendingPathComponent("hands"))
        hands = HandsCoordinator(router: tools, api: lane, store: store, log: log)
        if withPump {
            let pump = HandsEventPump(api: lane, store: store, log: log)
            pump.onChanges = { [weak hands] changes in hands?.handle(changes) }
            hands.pump = pump
            self.pump = pump
        } else {
            pump = nil
        }
        hands.notifier = notifier
        var settings = ExperienceSettings()
        settings.flagHands = flagHands
        settings.flagTaskBoard = true
        settings.handsSendUndoSeconds = undoSeconds
        settings.handsPhoneNotices = phoneNotices
        hands.applySettings(settings)
    }

    func cleanUp() {
        pump?.stop()
        try? FileManager.default.removeItem(at: dir)
    }

    /// A machine record as a status probe leaves it.
    func paired(_ machine: HandsMachine = PhoneLane.online) {
        lane.machine = machine
        store.applyStatus(PhoneLane.status(machine))
    }

    /// A job the store holds that the board never saw (an earlier app run's), as the event pump would add it.
    func seed(_ job: HandsJob) {
        hands.handle(store.apply(.created(job)))
    }

    /// One up event for a job, as the event pump applies it.
    func event(_ jobId: String, _ payload: HandsUpPayload) {
        seq += 1
        let page = HandsEventsPage(events: [HandsUpEvent(seq: seq, jobId: jobId, at: Date(), bridgeAt: nil, payload: payload)],
                                   next: seq, resync: false, halted: false, machine: nil, retryAfterMs: nil)
        hands.handle(store.apply(page))
    }

    /// The open item's ref the job's Jobs row shows now (what the screen passes with a tap or a reply).
    func shownRef(_ jobId: String) -> String? {
        hands.jobsScreen(now: Date()).sections.flatMap(\.rows).first { $0.id == jobId }?.ref
    }

    /// The board id of the job Run again or Try again started last (its id starts "retry_").
    func retryBoardIds() -> [String] { tools.board.items.map(\.id).filter { $0.hasPrefix("retry_") } }

    func waitFor(_ timeout: Double = 3, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() >= deadline { return false }
            try? await Task.sleep(nanoseconds: 30_000_000)
        }
        return true
    }

    func records(_ ev: String) -> [ProbeRecord] { log.tail(limit: 2000).filter { $0.ev == ev } }
}

// MARK: - Synthetic values

private let london = TimeZone(identifier: "Europe/London")!
private let clock = HandsLensClock(timeZone: london, uses24Hour: true, locale: Locale(identifier: "en_GB"))
/// Mon 2 Nov 2026 10:00 in London.
private let ten = Date(timeIntervalSince1970: 1_793_613_600)

private func job(_ n: Int, _ state: HandsJobState, label: String = "Flights WAW", closed: Bool = false) -> HandsJob {
    var job = HandsJob(jobId: String(format: "j_%016x", n), no: n, state: state, kind: .prices, label: label,
                       understood: "LON → WAW · Mon 2 Nov", createdAt: ten.addingTimeInterval(-600),
                       startedAt: ten.addingTimeInterval(-590), closedAt: closed ? ten.addingTimeInterval(-300) : nil,
                       limits: HandsKindLimits.of(.prices).limits)
    job.request = "Find the cheapest direct flight from London to Warsaw on Monday 2 November."
    job.heard = ["find me the cheapest direct flight to Warsaw on the 2nd"]
    return job
}

private let airports = HandsQuestion(ref: "q_0123456789ab", header: "Airports", question: "Which London airports are OK?",
                                     options: ["Any", "Heathrow only", "Not Luton"], multi: false, other: true,
                                     expiresAt: Date().addingTimeInterval(900))

private let email = HandsConfirm(ref: "c_abcdef012345", verb: .send, title: "Send email?", target: "Sam Patel · gmail.com",
                                 recipients: ["Sam Patel"], preview: "Running 10 min late,\nsorry!", risk: .external,
                                 source: "ask_user", expiresAt: Date().addingTimeInterval(900))

private func flightResult() -> HandsResult {
    HandsResult(hero: "£84", label: "Ryanair 07:10 STN", rows: [HandsResultRow(label: "Departs", value: "07:10 STN")],
                summary: "Cheapest direct on Mon 2 Nov.",
                sources: [HandsSource(name: "Google Flights", url: URL(string: "https://www.google.com/travel/flights")!)],
                checkedAt: ten.addingTimeInterval(-300), confidence: .checked, isPrivate: false, stoppedAt: nil)
}

/// A phone state with one job of every kind the Jobs screen draws.
private func busyDay() -> HandsPhoneState {
    var asking = job(1, .needsYou)
    asking.pending = HandsPending(item: .question(airports), decided: false)
    asking.pendingOrder = 3
    var confirming = job(2, .needsYou, label: "Email Sam")
    confirming.pending = HandsPending(item: .confirm(email), decided: false)
    confirming.pendingOrder = 2
    var running = job(3, .running, label: "Gym prices")
    running.lastStep = "Google Maps · gym prices"
    running.notices = [HandsJobNotice(at: ten.addingTimeInterval(-60), code: HandsNotice.secretRequested, header: "GITHUB_TOKEN")]
    var done = job(4, .done, closed: true)
    done.result = flightResult()
    done.steps = [HandsLogLine(at: ten.addingTimeInterval(-590), text: "Starting"),
                  HandsLogLine(at: ten.addingTimeInterval(-500), text: "Google Flights · opening search")]
    var failed = job(5, .failed, label: "Tickets AM", closed: true)
    failed.error = HandsJobError(code: "blocked", text: "Skyscanner blocked the machine")
    var long = job(6, .done, label: String(repeating: "Very long label ", count: 8), closed: true)
    long.result = HandsResult(hero: "12,345,678", label: String(repeating: "wide words ", count: 30), rows: [],
                              summary: String(repeating: "A long summary sentence. ", count: 12), sources: [],
                              checkedAt: nil, confidence: .unsure, isPrivate: false, stoppedAt: 60)
    return HandsPhoneState(jobs: [asking, confirming, running, done, failed, long], machine: PhoneLane.online,
                           halted: false, laneMissing: false, everPaired: true, checkedAt: ten.addingTimeInterval(-60),
                           undo: nil)
}

// MARK: - Tests

@MainActor
final class HandsUIHostTests: XCTestCase {
    /// Lays a screen out at an iPhone's width, in a window and on its own; true when it took some height.
    private func render<V: View>(_ view: V, file: StaticString = #filePath, line: UInt = #line) {
        let host = UIHostingController(rootView: view)
        let size = host.sizeThatFits(in: CGSize(width: 393, height: 10_000))
        XCTAssertGreaterThan(size.height, 0, file: file, line: line)
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: .zero)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = host
        window.isHidden = false
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        XCTAssertGreaterThan(host.view.bounds.height, 0, file: file, line: line)
        window.isHidden = true
        window.rootViewController = nil
    }

    /// The plan's test: every screen builds from HandsPresentation's plain values, with no app model and no network, and
    /// building one never acts (no stop, decide, pair or forget goes anywhere until he taps).
    func testScreensBuildFromPlainValues() {
        var fired: [String] = []
        let jobsActions = JobsActions(stopEverything: { fired.append("stop") }, resume: { fired.append("resume") },
                                      job: { action, row in fired.append("job \(action) \(row.id)") },
                                      open: { fired.append("open \($0)") }, reply: { row, _ in fired.append("reply \(row.id)") })
        let day = busyDay()
        var stopped = day
        stopped.halted = true
        var holding = day
        holding.undo = HandsUndoWindow(jobId: "j_0000000000000002", verb: .send, until: ten.addingTimeInterval(7))
        let screens = [
            HandsPresentation.jobsScreen(day, now: ten, clock: clock),
            HandsPresentation.jobsScreen(stopped, now: ten, clock: clock),
            HandsPresentation.jobsScreen(holding, now: ten, clock: clock),
            HandsPresentation.jobsScreen(day, now: ten, clock: clock, switchOn: false),
            HandsPresentation.jobsScreen(HandsPhoneState(machine: PhoneLane.online, everPaired: true), now: ten, clock: clock),
        ]
        XCTAssertNotNil(screens[0].stopEverything)
        XCTAssertNotNil(screens[1].resumeBanner)
        XCTAssertNotNil(screens[4].empty)
        for screen in screens {
            render(NavigationStack { JobsScreen(presentation: screen, actions: jobsActions) })
        }

        let detailActions = JobDetailActions(job: { action, _ in fired.append("detail \(action)") },
                                             reply: { _, _ in fired.append("detail reply") },
                                             runAgain: { fired.append("run again") }, remove: { fired.append("remove") })
        for item in day.jobs {
            for canStart in [true, false] {
                let detail = HandsPresentation.detail(item, day, now: ten, clock: clock, canStartJobs: canStart)
                render(NavigationStack { JobDetailScreen(detail: detail, actions: detailActions) })
            }
        }

        let settingsActions = MachineSettingsActions(toggle: { toggle, on in fired.append("toggle \(toggle) \(on)") },
                                                     action: { fired.append("action \($0)") })
        var offline = PhoneLane.online
        offline.state = .offline
        let inputs = [
            HandsSettingsInput(switchOn: false, laneMissing: false, machine: nil, halted: false, speakResults: true,
                               autoLive: true, phoneNotices: true),
            HandsSettingsInput(switchOn: true, laneMissing: true, machine: nil, halted: false, speakResults: true,
                               autoLive: true, phoneNotices: true),
            HandsSettingsInput(switchOn: true, laneMissing: false, machine: .never, halted: false, speakResults: true,
                               autoLive: true, phoneNotices: true),
            HandsSettingsInput(switchOn: true, laneMissing: false, machine: PhoneLane.online, halted: false,
                               speakResults: true, autoLive: false, phoneNotices: true),
            HandsSettingsInput(switchOn: true, laneMissing: false, machine: offline, halted: true, speakResults: false,
                               autoLive: true, phoneNotices: false),
        ]
        for input in inputs {
            let rows = HandsPresentation.settingsRows(input, clock: clock)
            for message in [nil, HandsPresentation.pairingFailure("transport")] {
                render(NavigationStack {
                    MachineSettingsScreen(rows: rows, forgetMessage: HandsPresentation.forgetMessage(input.machine),
                                          message: message, actions: settingsActions)
                })
            }
        }

        var claim = HandsPairClaimReply(name: "aster-machine", runtime: "openclaw", version: "1.0.0",
                                        words: "maple river candle north", replaces: "mac-standin", expiresIn: 512)
        let replacing = HandsPresentation.pairing(claim)
        claim.replaces = nil
        let first = HandsPresentation.pairing(claim)
        let steps: [PairMachineStep] = [.code(error: nil), .code(error: HandsPresentation.pairingFailure("pairing_expired")),
                                        .checking, .confirm(first), .confirm(replacing), .approving(first)]
        for step in steps {
            render(NavigationStack {
                PairMachineScreen(step: step, code: .constant("482 913"), next: { fired.append("next") },
                                  approve: { fired.append("approve") }, cancel: { fired.append("cancel") })
            })
        }
        XCTAssertEqual(fired, [], "building a screen never acts")
    }

    /// Design §1.8, decision CB12: the code (spaces and dashes ignored) is claimed, the machine's name and four words
    /// come back for him to check, and Approve pairs it; the machine's state is asked again at once and notifications are
    /// asked for (once, with Aster in front, only with "Notify me on the phone" on). Cancel declines it on the server. A
    /// code that is not 6 digits never leaves the phone; every failure says why in plain words.
    func testPairingByCodeAndWordsThenApprove() async {
        let h = PhoneHarness()
        defer { h.cleanUp() }
        let claimed = await h.hands.pairClaim(code: " 482-913 ")
        guard case .claimed(let claim) = claimed else { return XCTFail("claim: \(claimed)") }
        XCTAssertEqual(h.lane.claims, ["482913"])
        XCTAssertEqual(HandsPresentation.pairing(claim).wordsLine, "maple river candle north")

        let approved = await h.hands.pairApprove(code: "482913")
        XCTAssertEqual(approved, .paired)
        XCTAssertEqual(h.lane.approvals, ["482913:true"])
        XCTAssertEqual(h.lane.statusCalls, 1, "the machine's state at once")
        XCTAssertEqual(h.store.state.machine?.state, .online)
        XCTAssertTrue(h.store.snapshot.everPaired)
        XCTAssertTrue(h.hands.everPaired)
        XCTAssertEqual(h.notifier.asked, 1, "notifications are asked for at the pairing")

        let short = await h.hands.pairClaim(code: "48291")
        XCTAssertEqual(short, .failed(HandsPresentation.pairCodePrompt))
        XCTAssertEqual(h.lane.claims.count, 1, "a bad code never leaves the phone")

        h.lane.claimError = AsterAPIError(status: 410, code: "pairing_expired", message: "expired")
        let expired = await h.hands.pairClaim(code: "111111")
        XCTAssertEqual(expired, .failed(HandsPresentation.pairingFailure("pairing_expired")))
        h.lane.claimError = AsterAPIError(status: 403, code: "device_scope", message: "no lane")
        h.lane.missing = true
        let noLane = await h.hands.pairClaim(code: "111111")
        XCTAssertEqual(noLane, .failed(HandsPresentation.laneNote))
        h.lane.missing = false
        h.lane.claimError = AsterAPIError(status: 401, code: "device_disconnected", message: "gone")
        let repair = await h.hands.pairClaim(code: "111111")
        XCTAssertEqual(repair, .failed(HandsPresentation.pairingFailure(HandsPresentation.repairCode)))
        h.lane.claimError = nil

        h.lane.approveError = AsterAPIError(status: 404, code: "pairing_not_found", message: "no")
        let lost = await h.hands.pairApprove(code: "222222")
        XCTAssertEqual(lost, .failed(HandsPresentation.pairingFailure("pairing_not_found")))
        XCTAssertEqual(h.notifier.asked, 1, "a failed approve asks for nothing")
        h.lane.approveError = nil
        h.lane.declineApprove = true
        let declined = await h.hands.pairApprove(code: "444444")
        XCTAssertEqual(declined, .failed(HandsPresentation.pairingFailure("pairing_not_found")), "a declined approve pairs nothing")
        XCTAssertEqual(h.notifier.asked, 1, "and asks for nothing")
        h.lane.declineApprove = false

        await h.hands.pairDecline(code: "333333")
        XCTAssertEqual(h.lane.approvals.last, "333333:false", "Cancel declines it on the server")
        // Design §8: hands_pair {phase, ok, code}, codes only; a decline is the approve phase with approve false.
        let pairs = h.records("hands_pair")
        XCTAssertEqual(Set(pairs.compactMap { $0.data["phase"]?.stringValue }), ["claim", "approve"])
        XCTAssertTrue(pairs.contains { $0.data["phase"]?.stringValue == "approve" && $0.data["approve"]?.boolValue == false })
        XCTAssertTrue(pairs.contains { $0.data["code"]?.stringValue == "pairing_expired" && $0.data["ok"]?.boolValue == false })
        for record in pairs {
            XCTAssertFalse(record.data.values.contains { $0.stringValue?.contains("maple") == true }, "no words in the log")
        }

        let quiet = PhoneHarness(phoneNotices: false)
        defer { quiet.cleanUp() }
        let quietPaired = await quiet.hands.pairApprove(code: "482913")
        XCTAssertEqual(quietPaired, .paired)
        XCTAssertEqual(quiet.notifier.asked, 0, "with \"Notify me on the phone\" off nothing is asked")
    }

    /// Forget this machine: the paired bridge is revoked (its id from the machine record, else the bridges list) and the
    /// state is asked again; the Home row stays, since a machine was paired. A failed revoke says why.
    func testForgetRevokesTheMachineAndChecksAgain() async {
        let h = PhoneHarness()
        defer { h.cleanUp() }
        h.paired()
        let done = await h.hands.forgetMachine()
        XCTAssertNil(done)
        XCTAssertEqual(h.lane.revoked, ["b_6a1c9e3f0d27"])
        XCTAssertEqual(h.store.state.machine?.state, .never)
        XCTAssertTrue(h.store.snapshot.everPaired, "the Jobs row stays on Home")

        var unnamed = PhoneLane.online
        unnamed.bridgeId = nil
        h.paired(unnamed)
        h.lane.bridges = [HandsBridgeRow(bridgeId: "b_0f1e2d3c4b5a", name: "aster-machine", runtime: "openclaw",
                                         pairedAt: nil, lastSeen: nil, state: .online)]
        let viaList = await h.hands.forgetMachine()
        XCTAssertNil(viaList)
        XCTAssertEqual(h.lane.bridgesCalls, 1)
        XCTAssertEqual(h.lane.revoked.last, "b_0f1e2d3c4b5a")

        h.paired()
        h.lane.revokeError = AsterAPIError.transport("offline")
        let failed = await h.hands.forgetMachine()
        XCTAssertEqual(failed, HandsPresentation.pairingFailure("transport"))
        XCTAssertEqual(h.store.state.machine?.state, .online, "nothing changed")

        // Crit S27: forgetting the machine while a send waits in its undo window denies the send first.
        h.lane.revokeError = nil
        var confirming = job(35, .needsYou, label: "Email Sam")
        confirming.pending = HandsPending(item: .confirm(email), decided: false)
        h.seed(confirming)
        h.hands.phoneAction(.approve, jobId: confirming.jobId, ref: h.shownRef(confirming.jobId))
        XCTAssertEqual(h.hands.phoneState().undo?.jobId, confirming.jobId)
        let forgotten = await h.hands.forgetMachine()
        XCTAssertNil(forgotten)
        XCTAssertNil(h.hands.phoneState().undo, "the window is over")
        let denied = await h.waitFor { h.lane.decisions == ["\(confirming.jobId):\(email.ref):deny:phone"] }
        XCTAssertTrue(denied, "\(h.lane.decisions)")
    }

    /// The Jobs screen's buttons work on any job the phone holds, also one the board never saw (an earlier app run's):
    /// Cancel, an option, a typed answer, Decline; Run again sends his original words (never what he said last) and is
    /// refused for an open job and after an approved send.
    func testRowButtonsWorkOnJobsTheBoardNeverSaw() async {
        let h = PhoneHarness(withPump: false)
        defer { h.cleanUp() }
        h.paired()
        let running = job(11, .running)
        var asking = job(12, .needsYou)
        asking.pending = HandsPending(item: .question(airports), decided: false)
        var typing = job(13, .needsYou)
        typing.pending = HandsPending(item: .question(HandsQuestion(ref: "q_ffffffffffff", header: "", question: "Budget?",
                                                                    options: [], multi: false, other: true, expiresAt: nil)),
                                      decided: false)
        var confirming = job(14, .needsYou)
        confirming.pending = HandsPending(item: .confirm(email), decided: false)
        var failed = job(15, .failed, closed: true)
        failed.error = HandsJobError(code: "blocked", text: "")
        var sent = job(16, .failed, closed: true)
        sent.approvedAct = true
        for j in [running, asking, typing, confirming, failed, sent] { h.seed(j) }

        h.hands.phoneAction(.cancel, jobId: running.jobId, ref: nil)
        h.hands.phoneAction(.choice(2), jobId: asking.jobId, ref: h.shownRef(asking.jobId))
        h.hands.answerFromPhone(jobId: typing.jobId, ref: h.shownRef(typing.jobId), text: "  Under £100  ")
        h.hands.phoneAction(.decline, jobId: confirming.jobId, ref: h.shownRef(confirming.jobId))
        let posted = await h.waitFor { h.lane.cancels.count == 1 && h.lane.decisions.count == 3 }
        XCTAssertTrue(posted, "cancels \(h.lane.cancels), decisions \(h.lane.decisions)")
        XCTAssertEqual(h.lane.cancels, [running.jobId])
        XCTAssertEqual(Set(h.lane.decisions), [
            "\(asking.jobId):q_0123456789ab:2:phone",
            "\(typing.jobId):q_ffffffffffff:Under £100:phone",
            "\(confirming.jobId):c_abcdef012345:deny:phone",
        ])
        XCTAssertEqual(h.store.state.jobs[running.jobId]?.state, .cancelling)

        XCTAssertFalse(h.hands.runAgain(jobId: running.jobId), "an open job runs already")
        XCTAssertFalse(h.hands.runAgain(jobId: sent.jobId), "it may have sent already")
        XCTAssertTrue(h.hands.runAgain(jobId: failed.jobId))
        let created = await h.waitFor { h.lane.creates.count == 1 }
        XCTAssertTrue(created)
        XCTAssertEqual(h.lane.creates.first?.request, failed.request)
        XCTAssertEqual(h.lane.creates.first?.heard, failed.heard, "his original words")
        XCTAssertEqual(h.lane.creates.first?.label, failed.label)

        // B13's dedupe (on its own: above, five jobs are open, and the cap would refuse a second one anyway): a second
        // tap while the job it started is still open is that same job.
        let again = PhoneHarness(withPump: false)
        defer { again.cleanUp() }
        again.paired()
        again.seed(failed)
        XCTAssertTrue(again.hands.runAgain(jobId: failed.jobId))
        XCTAssertFalse(again.hands.runAgain(jobId: failed.jobId), "a second tap while that job is still open: the same job")
        let once = await again.waitFor { again.lane.creates.count == 1 }
        XCTAssertTrue(once)
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(again.lane.creates.count, 1, "one job, not two")
    }

    /// The phone does only what the row offers: no Approve on an OK whose recipient the card guard refuses (or that names
    /// none), no option the question doesn't have, no typed answer to a question that takes none, no Cancel on a closed
    /// job, no Try again after an approved send.
    func testOnlyWhatTheRowOffersIsDone() async {
        let h = PhoneHarness(withPump: false)
        defer { h.cleanUp() }
        h.paired()
        var hidden = job(61, .needsYou)
        var bidi = email
        bidi.target = "Sam\u{202E}letaP"
        hidden.pending = HandsPending(item: .confirm(bidi), decided: false)
        var asking = job(62, .needsYou)
        asking.pending = HandsPending(item: .question(airports), decided: false)
        var done = job(63, .done, closed: true)
        done.result = flightResult()
        var sent = job(64, .failed, closed: true)
        sent.error = HandsJobError(code: HandsJobError.lostCode, text: "")
        sent.approvedAct = true
        var choosing = job(65, .needsYou)
        choosing.pending = HandsPending(item: .question(HandsQuestion(ref: "q_cccccccccccc", header: "", question: "Which airport?",
                                                                      options: ["Heathrow only", "Gatwick or Luton"],
                                                                      multi: false, other: false, expiresAt: nil)),
                                        decided: false)
        for j in [hidden, asking, done, sent, choosing] { h.seed(j) }
        h.hands.answerFromPhone(jobId: choosing.jobId, ref: h.shownRef(choosing.jobId), text: "Stansted")
        h.hands.phoneAction(.approve, jobId: hidden.jobId, ref: h.shownRef(hidden.jobId))
        h.hands.phoneAction(.choice(4), jobId: asking.jobId, ref: h.shownRef(asking.jobId))
        h.hands.phoneAction(.cancel, jobId: done.jobId, ref: nil)
        h.hands.phoneAction(.tryAgain, jobId: sent.jobId, ref: nil)
        h.hands.phoneAction(.undo, jobId: asking.jobId, ref: h.shownRef(asking.jobId))
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(h.lane.decisions, [], "nothing the rows don't offer")
        XCTAssertEqual(h.lane.cancels, [])
        XCTAssertEqual(h.lane.creates.count, 0)
        XCTAssertNil(h.hands.phoneState().undo)
        XCTAssertEqual(h.records("hands_phone_action").count, 5)
        h.hands.phoneAction(.decline, jobId: hidden.jobId, ref: h.shownRef(hidden.jobId))
        let declined = await h.waitFor { h.lane.decisions == ["\(hidden.jobId):c_abcdef012345:deny:phone"] }
        XCTAssertTrue(declined, "Decline is always offered: \(h.lane.decisions)")
    }

    /// Approve on the phone (CB14) holds a send for the undo window on the phone's own banner: the row counts down with
    /// Cancel only and nothing is posted; Cancel denies it. With the window at 0 it is approved at once.
    func testPhoneApprovalHoldsItsUndoWindowOnThePhone() async throws {
        let h = PhoneHarness(undoSeconds: 10, withPump: false)
        defer { h.cleanUp() }
        h.paired()
        var confirming = job(21, .needsYou, label: "Email Sam")
        confirming.pending = HandsPending(item: .confirm(email), decided: false)
        h.seed(confirming)
        let tapped = Date()
        h.hands.phoneAction(.approve, jobId: confirming.jobId, ref: h.shownRef(confirming.jobId))
        let undo = try XCTUnwrap(h.hands.phoneState(now: tapped).undo)
        XCTAssertEqual(undo.jobId, confirming.jobId)
        XCTAssertEqual(undo.verb, .send)
        XCTAssertEqual(undo.until.timeIntervalSince(tapped), 10, accuracy: 0.5)
        let row = HandsPresentation.jobsScreen(h.hands.phoneState(now: tapped), now: tapped, clock: clock).sections[0].rows[0]
        XCTAssertEqual(row.buttons, [HandsJobButton(title: "Cancel", action: .undo)])
        XCTAssertTrue(row.detail.hasPrefix("Sending in "), row.detail)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(h.lane.decisions, [], "nothing goes during the window")
        h.hands.phoneAction(.undo, jobId: confirming.jobId, ref: h.shownRef(confirming.jobId))
        let denied = await h.waitFor { h.lane.decisions == ["\(confirming.jobId):c_abcdef012345:deny:phone"] }
        XCTAssertTrue(denied, "\(h.lane.decisions)")
        XCTAssertNil(h.hands.phoneState().undo)

        let quick = PhoneHarness(undoSeconds: 0, withPump: false)
        defer { quick.cleanUp() }
        quick.paired()
        quick.seed(confirming)
        quick.hands.phoneAction(.approve, jobId: confirming.jobId, ref: quick.shownRef(confirming.jobId))
        let approved = await quick.waitFor { quick.lane.decisions == ["\(confirming.jobId):c_abcdef012345:approve:phone"] }
        XCTAssertTrue(approved, "\(quick.lane.decisions)")
        XCTAssertNil(quick.hands.phoneState().undo)
    }

    /// Remove from phone: a closed job leaves the list (and its notifications go); the server's 24 h copy does not come
    /// back with the next snapshot. An open job is cancelled, never removed. A job with a board line keeps answering
    /// task_result from the copy it had.
    func testRemoveFromPhoneTakesAClosedJobOffTheList() async throws {
        let h = PhoneHarness(withPump: false)
        defer { h.cleanUp() }
        var done = job(31, .done, closed: true)
        done.result = flightResult()
        let open = job(32, .running)
        h.seed(done)
        h.seed(open)
        h.hands.removeFromPhone(jobId: open.jobId)
        XCTAssertNotNil(h.store.state.jobs[open.jobId], "an open job is cancelled, never removed")
        h.hands.removeFromPhone(jobId: done.jobId)
        XCTAssertNil(h.store.state.jobs[done.jobId])
        XCTAssertFalse(h.hands.phoneState().jobs.contains { $0.jobId == done.jobId })
        XCTAssertNil(h.hands.jobDetail(jobId: done.jobId, now: ten))
        XCTAssertTrue(h.notifier.withdrawn.contains("hands.\(done.jobId).done"))
        h.hands.handle(h.store.applySnapshot(HandsJobsReply(jobs: [done, open], upSeq: 0, skippedJobIds: []),
                                             includesClosed: true, requestedAt: Date()))
        XCTAssertNil(h.store.state.jobs[done.jobId], "the server's copy does not bring it back")
        XCTAssertNotNil(h.hands.jobDetail(jobId: open.jobId, now: ten))

        // A job with a line on the board (Run again started it): removed, its line still answers from the copy it had,
        // never as a job still starting.
        h.paired()
        var failed = job(33, .failed, closed: true)
        failed.error = HandsJobError(code: "blocked", text: "")
        h.seed(failed)
        XCTAssertTrue(h.hands.runAgain(jobId: failed.jobId))
        let boardId = try XCTUnwrap(h.retryBoardIds().first)
        let created = await h.waitFor { h.hands.jobId(forBoardItem: boardId) != nil }
        XCTAssertTrue(created)
        let rerun = try XCTUnwrap(h.hands.jobId(forBoardItem: boardId))
        h.event(rerun, .result(flightResult()))
        XCTAssertEqual(h.store.state.jobs[rerun]?.state, .done)
        h.hands.removeFromPhone(jobId: rerun)
        XCTAssertNil(h.store.state.jobs[rerun])
        let number = try XCTUnwrap(h.tools.taskNumber(boardId))
        let answer = h.hands.taskResult(boardId: boardId, number: number)
        XCTAssertEqual(answer?["quoted_result"]?.stringValue?.contains("£84"), true, "\(String(describing: answer))")
    }

    /// Stop everything on the phone is one tap with no question: the machine shows stopped at once (the Resume banner),
    /// the stop goes as the phone's; Resume clears it.
    func testStopEverythingAndResumeFromThePhone() async {
        let h = PhoneHarness(withPump: false)
        defer { h.cleanUp() }
        h.paired()
        h.seed(job(41, .running))
        var failed = job(42, .failed, closed: true)
        failed.error = HandsJobError(code: "blocked", text: "")
        h.seed(failed)
        func tryAgainShown() -> Bool {
            h.hands.jobsScreen(now: Date()).sections.flatMap(\.rows).first { $0.id == failed.jobId }?
                .buttons.contains { $0.action == .tryAgain } ?? false
        }
        XCTAssertTrue(tryAgainShown())
        h.hands.stopEverythingFromPhone()
        XCTAssertTrue(h.hands.phoneState().halted)
        let screen = h.hands.jobsScreen(now: Date())
        XCTAssertNil(screen.stopEverything)
        XCTAssertEqual(screen.resumeButton, HandsPresentation.resumeMachine)
        XCTAssertFalse(tryAgainShown(), "no Try again while stopped: it could not start a job")
        h.hands.phoneAction(.tryAgain, jobId: failed.jobId, ref: nil)
        let stopped = await h.waitFor { h.lane.stops == ["phone"] }
        XCTAssertTrue(stopped, "\(h.lane.stops)")
        XCTAssertEqual(h.lane.creates.count, 0)
        h.hands.resumeFromPhone()
        XCTAssertFalse(h.hands.phoneState().halted)
        let resumed = await h.waitFor { h.lane.resumes == 1 }
        XCTAssertTrue(resumed)
        XCTAssertNotNil(h.hands.jobsScreen(now: Date()).stopEverything)
        XCTAssertTrue(tryAgainShown(), "back after Resume")
    }

    /// The pump runs while the Jobs list or a job's detail shows (crit S20): pushing the detail over the list (whose
    /// onDisappear may come after the detail's onAppear) keeps it visible; it is never counted below zero.
    func testJobsScreensCountWhileEitherShows() {
        let h = PhoneHarness(withPump: false)
        defer { h.cleanUp() }
        h.hands.noteJobsScreen(appeared: true)
        h.hands.noteJobsScreen(appeared: true)
        h.hands.noteJobsScreen(appeared: false)
        XCTAssertTrue(h.hands.jobsScreenVisible)
        h.hands.noteJobsScreen(appeared: false)
        XCTAssertFalse(h.hands.jobsScreenVisible)
        h.hands.noteJobsScreen(appeared: false)
        XCTAssertFalse(h.hands.jobsScreenVisible)
        h.hands.noteJobsScreen(appeared: true)
        XCTAssertTrue(h.hands.jobsScreenVisible, "never counted below zero")
    }

    /// With the switch off the Jobs screen is read-only (design §5.11), its rows' buttons do nothing, Stop everything and
    /// Resume send nothing (also on a server without the lane), and a job's detail offers no Run again.
    func testSwitchOffMakesTheJobsScreenReadOnly() async {
        let h = PhoneHarness(flagHands: false, withPump: false)
        defer { h.cleanUp() }
        h.paired()
        var asking = job(51, .needsYou)
        asking.pending = HandsPending(item: .question(airports), decided: false)
        var failed = job(52, .failed, closed: true)
        failed.error = HandsJobError(code: "blocked", text: "")
        h.seed(asking)
        h.seed(failed)
        let screen = h.hands.jobsScreen(now: Date())
        XCTAssertNil(screen.stopEverything)
        XCTAssertTrue(screen.sections.flatMap(\.rows).flatMap(\.buttons).allSatisfy { $0.action == .open })
        h.hands.phoneAction(.choice(1), jobId: asking.jobId, ref: airports.ref)
        XCTAssertFalse(h.hands.runAgain(jobId: failed.jobId))
        XCTAssertNil(h.hands.jobDetail(jobId: failed.jobId, now: Date())?.runAgain)
        h.hands.stopEverythingFromPhone()
        h.hands.resumeFromPhone()
        XCTAssertFalse(h.hands.phoneState().halted, "nothing stopped")

        let noLane = PhoneHarness(withPump: false)
        defer { noLane.cleanUp() }
        noLane.paired()
        noLane.lane.missing = true
        noLane.seed(job(53, .running))
        noLane.hands.stopEverythingFromPhone()
        noLane.hands.resumeFromPhone()
        XCTAssertFalse(noLane.hands.phoneState().halted, "a server without the lane: nothing stopped")
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(h.lane.decisions, [])
        XCTAssertEqual(h.lane.creates.count, 0)
        XCTAssertEqual(h.lane.stops + noLane.lane.stops, [], "no stop sent")
        XCTAssertEqual(h.lane.resumes + noLane.lane.resumes, 0, "no resume sent")
    }

    // MARK: The P9 fix-up

    /// One held send or post at a time: a second Approve while another send waits in its undo window is refused (from
    /// the phone, and from a lens card that was already up), so the first one always ends approved (its window ran out)
    /// or denied (Cancel), never dropped. Meanwhile the other row offers Decline only and says why; after the window its
    /// Approve is back.
    func testSecondApprovalWaitsForTheFirstWindow() async throws {
        let h = PhoneHarness(undoSeconds: 1, withPump: false)
        defer { h.cleanUp() }
        h.paired()
        var a = job(71, .needsYou, label: "Email Sam")
        a.pending = HandsPending(item: .confirm(email), decided: false)
        var ann = email
        ann.ref = "c_bbbbbbbbbbbb"
        ann.target = "Ann Lee · gmail.com"
        var b = job(72, .needsYou, label: "Email Ann")
        b.pending = HandsPending(item: .confirm(ann), decided: false)
        h.seed(a)
        h.seed(b)
        func rowB() -> HandsJobRow? { h.hands.jobsScreen(now: Date()).sections.flatMap(\.rows).first { $0.id == b.jobId } }
        XCTAssertEqual(h.shownRef(a.jobId), email.ref)
        h.hands.phoneAction(.approve, jobId: a.jobId, ref: h.shownRef(a.jobId))
        XCTAssertEqual(h.hands.phoneState().undo?.jobId, a.jobId, "A is held")
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(rowB()?.buttons.map(\.action), [.decline], "no second Approve while A counts down")
        XCTAssertEqual(rowB()?.warning, "Wait until the other send goes or is cancelled, then approve this one.")
        h.hands.decide(jobId: b.jobId, ref: ann.ref, decision: .approve, source: .lens)
        h.hands.phoneAction(.approve, jobId: b.jobId, ref: ann.ref)
        XCTAssertEqual(h.hands.phoneState().undo?.jobId, a.jobId, "A is still the one held")
        let sent = await h.waitFor(5) { h.lane.decisions.contains("\(a.jobId):\(email.ref):approve:phone") }
        XCTAssertTrue(sent, "A goes when its window ends: \(h.lane.decisions)")
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(h.lane.decisions, ["\(a.jobId):\(email.ref):approve:phone"], "nothing for B")
        XCTAssertEqual(h.store.state.jobs[b.jobId]?.pending?.decided, false, "B still waits for him")
        XCTAssertTrue(h.records("hands_decide").contains { $0.data["code"]?.stringValue == "held_busy" })
        XCTAssertEqual(rowB()?.buttons.map(\.action), [.decline, .approve], "B's Approve is back")
        XCTAssertNil(rowB()?.warning)
        h.hands.phoneAction(.approve, jobId: b.jobId, ref: h.shownRef(b.jobId))
        XCTAssertEqual(h.hands.phoneState().undo?.jobId, b.jobId, "and holds B in its own window")
    }

    /// A phone decision acts only on the item its row showed: a tap, or the reply sheet's Send, that lands after the
    /// machine moved on to another question or OK posts nothing (a delete has no undo window, so this is its only guard);
    /// the item on screen now still works.
    func testPhoneDecisionsActOnlyOnTheItemTheRowShowed() async {
        let h = PhoneHarness(withPump: false)
        defer { h.cleanUp() }
        h.paired()
        let budget = HandsQuestion(ref: "q_aaaaaaaaaaaa", header: "", question: "Budget?", options: [], multi: false,
                                   other: true, expiresAt: nil)
        var typing = job(81, .needsYou)
        typing.pending = HandsPending(item: .question(budget), decided: false)
        let promotions = HandsConfirm(ref: "c_dddddddddddd", verb: .delete, title: "Delete 3 emails?", target: "Promotions",
                                      recipients: [], preview: "3 emails", risk: .destructive, source: "ask_user",
                                      expiresAt: nil)
        var tidying = job(82, .needsYou, label: "Inbox tidy")
        tidying.pending = HandsPending(item: .confirm(promotions), decided: false)
        h.seed(typing)
        h.seed(tidying)
        let sheetRef = h.shownRef(typing.jobId)
        let tapRef = h.shownRef(tidying.jobId)
        XCTAssertEqual(sheetRef, budget.ref, "the row carries the item it shows")
        XCTAssertEqual(tapRef, promotions.ref)
        // The machine moves on while the reply sheet is open, or while his finger is on its way.
        let dates = HandsQuestion(ref: "q_eeeeeeeeeeee", header: "", question: "Which dates?", options: [], multi: false,
                                  other: true, expiresAt: nil)
        h.event(typing.jobId, .resolved(HandsResolved(ref: budget.ref, outcome: .answered, by: .elsewhere)))
        h.event(typing.jobId, .question(dates))
        var inbox = promotions
        inbox.ref = "c_ffffffffffff"
        inbox.title = "Delete 300 emails?"
        inbox.target = "Inbox"
        inbox.preview = "300 emails"
        h.event(tidying.jobId, .resolved(HandsResolved(ref: promotions.ref, outcome: .expired, by: .timeout)))
        h.event(tidying.jobId, .confirm(inbox))
        XCTAssertEqual(h.store.state.jobs[typing.jobId]?.pending?.ref, dates.ref)
        XCTAssertEqual(h.store.state.jobs[tidying.jobId]?.pending?.ref, inbox.ref)
        h.hands.answerFromPhone(jobId: typing.jobId, ref: sheetRef, text: "Under £100")
        h.hands.phoneAction(.approve, jobId: tidying.jobId, ref: tapRef)
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(h.lane.decisions, [], "nothing goes to an item he never saw")
        XCTAssertEqual(h.records("hands_decide").filter { $0.data["code"]?.stringValue == "not_pending" }.count, 2)
        h.hands.answerFromPhone(jobId: typing.jobId, ref: h.shownRef(typing.jobId), text: "Next weekend")
        let answered = await h.waitFor { h.lane.decisions == ["\(typing.jobId):\(dates.ref):Next weekend:phone"] }
        XCTAssertTrue(answered, "the item on screen now: \(h.lane.decisions)")
    }

    /// A job made again keeps off the record: it is off the record when its original was, or when the conversation is
    /// now (Run again on the phone; Try again on the lens L6 or the board). Only an on-record job made again on the
    /// record goes out on the record.
    func testRunAgainAndTryAgainKeepOffTheRecord() async throws {
        let h = PhoneHarness(withPump: false)
        defer { h.cleanUp() }
        h.paired()
        var offRecordNow = true
        h.hands.readings = {
            var r = HandsConversationReadings()
            r.offRecord = offRecordNow
            return r
        }
        func failedJob(_ n: Int, _ request: String) -> HandsJob {
            var j = job(n, .failed, closed: true)
            j.error = HandsJobError(code: "blocked", text: "")
            j.request = request
            return j
        }
        // An on-record job run again while he is off the record.
        let onRecord = failedJob(91, "Find the cheapest direct flight from London to Warsaw on Monday 2 November.")
        h.seed(onRecord)
        XCTAssertTrue(h.hands.runAgain(jobId: onRecord.jobId))
        let first = await h.waitFor { h.lane.creates.count == 1 }
        XCTAssertTrue(first)
        XCTAssertEqual(h.lane.creates.last?.offRecord, true, "the conversation is off the record now")
        // That job fails; Try again on it (the lens L6, the board) once he is back on the record.
        let boardId = try XCTUnwrap(h.retryBoardIds().first)
        let created = await h.waitFor { h.hands.jobId(forBoardItem: boardId) != nil }
        XCTAssertTrue(created)
        let rerun = try XCTUnwrap(h.hands.jobId(forBoardItem: boardId))
        offRecordNow = false
        h.event(rerun, .failed(HandsJobError(code: "blocked", text: "")))
        XCTAssertTrue(h.hands.retryJob(boardId: boardId))
        let second = await h.waitFor { h.lane.creates.count == 2 }
        XCTAssertTrue(second)
        XCTAssertEqual(h.lane.creates.last?.offRecord, true, "its original was off the record")
        // An earlier app run's off-the-record job (its memo says so), run again on the record.
        let quiet = failedJob(92, "Find the cheapest train from London to Bristol tomorrow morning.")
        h.seed(quiet)
        h.store.setMemo(HandsJobMemo(offRecord: true), for: quiet.jobId)
        XCTAssertTrue(h.hands.runAgain(jobId: quiet.jobId))
        let third = await h.waitFor { h.lane.creates.count == 3 }
        XCTAssertTrue(third)
        XCTAssertEqual(h.lane.creates.last?.offRecord, true)
        // On the record, made again on the record.
        let plain = failedJob(93, "Find the opening hours of the Science Museum this Saturday.")
        h.seed(plain)
        XCTAssertTrue(h.hands.runAgain(jobId: plain.jobId))
        let fourth = await h.waitFor { h.lane.creates.count == 4 }
        XCTAssertTrue(fourth)
        XCTAssertEqual(h.lane.creates.last?.offRecord, false)
    }
}

// MARK: - Phone review: payments are never approvable

extension HandsUIHostTests {
    /// Payments are parked (founder, 24 Oct). The bridge denies the payment scope itself (design §4.6); the phone's own
    /// check is decide's: an Approve on an OK whose words are a payment, or any answer to a question that names one (its
    /// other options and a typed answer too), posts nothing (from the phone, the lens or the voice), while Decline still
    /// goes.
    func testPaymentsAreNeverApproved() async {
        let h = PhoneHarness(undoSeconds: 0, withPump: false)
        defer { h.cleanUp() }
        h.paired()
        let pay = HandsConfirm(ref: "c_000000000001", verb: .allow, title: "Pay £84?", target: "Ryanair", recipients: [],
                               preview: "Pay £84 with Visa ending 1234", risk: .other, source: "plugin",
                               expiresAt: Date().addingTimeInterval(100))
        var paying = job(101, .needsYou, label: "Book flight")
        paying.pending = HandsPending(item: .confirm(pay), decided: false)
        let checkout = HandsQuestion(ref: "q_000000000001", header: "Checkout", question: "Pay now?",
                                     options: ["Pay £84 now", "Pay at the airport", "Ask me later"], multi: false, other: false,
                                     expiresAt: nil)
        var asking = job(102, .needsYou, label: "Book flight")
        asking.pending = HandsPending(item: .question(checkout), decided: false)
        h.seed(paying)
        h.seed(asking)
        for source in [HandsDecisionSource.phone, .lens, .band, .voice] {
            h.hands.decide(jobId: paying.jobId, ref: pay.ref, decision: .approve, source: source)
        }
        h.hands.phoneAction(.approve, jobId: paying.jobId, ref: pay.ref)
        h.hands.decide(jobId: asking.jobId, ref: checkout.ref, decision: .choice(1), source: .voice)
        h.hands.decide(jobId: asking.jobId, ref: checkout.ref, decision: .choice(2), source: .lens)
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(h.lane.decisions, [], "no payment goes")
        XCTAssertTrue(h.records("hands_decide").contains { $0.data["code"]?.stringValue == "payment" })
        h.hands.phoneAction(.decline, jobId: paying.jobId, ref: pay.ref)
        h.hands.decide(jobId: asking.jobId, ref: checkout.ref, decision: .choice(3), source: .phone)   // "Ask me later"
        h.hands.decide(jobId: asking.jobId, ref: checkout.ref, decision: .text("Later"), source: .phone)
        let declined = await h.waitFor { h.lane.decisions == ["\(paying.jobId):\(pay.ref):deny:phone"] }
        XCTAssertTrue(declined, "Decline still goes: \(h.lane.decisions)")
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(h.lane.decisions, ["\(paying.jobId):\(pay.ref):deny:phone"],
                       "no answer of any kind to a question that names a payment")
    }
}

// MARK: - Phone review: Delete for good? keeps the item it was asked on

extension HandsUIHostTests {
    /// The row card's "Delete for good?" acts through HandsJobQuestion with the row it was asked on, and closes when the
    /// row's open item changes (the dialog's Delete would otherwise act on whatever the row holds by then). Only code
    /// counts: a pinned line that is commented out fails the test.
    func testDeleteForGoodDialogKeepsTheRowItWasAskedOn() throws {
        let source = try String(contentsOf: Self.iosRoot.appendingPathComponent("AsterPocket/UI/JobsView.swift"), encoding: .utf8)
        let code = SourceCode.withoutComments(source)
        for line in ["@State private var asking: HandsJobQuestion?", "asking = HandsJobQuestion(button: item, row: row)",
                     "if let confirmed = question.confirmed(current: row) { tap(confirmed.action, confirmed.row) }",
                     ".onChange(of: row.ref) { _, _ in asking = nil }"] {
            XCTAssertTrue(code.contains(line), line)
        }
    }

    static var iosRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    }
}

// MARK: - Phone review: the pump stops when the app goes to the background

extension HandsUIHostTests {
    /// Crit S20: a Jobs or Machine screen counts for the pump only while the app is in front. SwiftUI sends no onDisappear
    /// when the app goes to the background, so a screen left open in a backgrounded app would otherwise keep the events
    /// long-poll running for as long as the app lives.
    func testAScreenLeftOpenInTheBackgroundStopsThePump() async {
        let h = PhoneHarness()
        defer { h.cleanUp() }
        h.paired()
        h.hands.noteJobsScreen(appeared: true)
        let running = await h.waitFor { h.pump?.isRunning == true }
        XCTAssertTrue(running, "the Jobs screen in front")
        h.hands.appActive = false
        XCTAssertEqual(h.pump?.isRunning, false, "the app went to the background with the screen open")
        h.hands.appActive = true
        XCTAssertEqual(h.pump?.isRunning, true, "back in front")
        h.hands.noteJobsScreen(appeared: false)
        h.hands.machineScreenVisible = true
        XCTAssertEqual(h.pump?.isRunning, true, "the Machine screen in front")
        h.hands.appActive = false
        XCTAssertEqual(h.pump?.isRunning, false, "and in the background")
    }
}

// MARK: - Source pins read code only

/// Swift source as the source-pin tests read it: line and block comments taken out, so a pinned line that is commented
/// out no longer counts (the phone finish, after the re-check: a plain string match passed with the line commented out).
/// String literals are not parsed: the pinned lines and the bodies these tests read hold no "//" or "/*" in a string.
enum SourceCode {
    static func withoutComments(_ source: String) -> String {
        var out = ""
        var i = source.startIndex
        while i < source.endIndex {
            let rest = source[i...]
            if rest.hasPrefix("//") {
                i = rest.firstIndex(of: "\n") ?? source.endIndex
            } else if rest.hasPrefix("/*") {
                i = source.range(of: "*/", range: source.index(i, offsetBy: 2)..<source.endIndex)?.upperBound ?? source.endIndex
                out.append(" ")
            } else {
                out.append(source[i])
                i = source.index(after: i)
            }
        }
        return out
    }

    /// The body of the first declaration in `code` that contains `signature`: from its opening brace to the matching
    /// closing one. nil when there is none.
    static func body(of signature: String, in code: String) -> Substring? {
        guard let head = code.range(of: signature), let open = code[head.upperBound...].firstIndex(of: "{") else {
            return nil
        }
        var depth = 0
        var i = open
        while i < code.endIndex {
            if code[i] == "{" { depth += 1 }
            if code[i] == "}" {
                depth -= 1
                if depth == 0 { return code[open...i] }
            }
            i = code.index(after: i)
        }
        return nil
    }
}
