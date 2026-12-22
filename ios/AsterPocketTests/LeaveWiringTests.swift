// Wave 2 leave-now L9 (docs/wave2/leave-now-design.md §4.1-§4.3, critique B11, B12, G; the cal critique's B1; plan issue
// 14): the conversation voice path's wiring, hostless.
// - Source pins on the app files this target cannot run: the leave card counted as the turn's own visual (where it is
//   decided is the phone-intent chain's order, pinned once in PhoneIntentChainTests), the shortcut as the first check
//   in ToolRouter.startQuick (so a re-run of a cut-off search is covered and the quick cap is never spent), the
//   per-conversation reset, no scripted speech in the leave files (r2's fixedPrefixes and R2ScriptedLineTests stay as
//   they are), and no new voice/call field (the live backend sees the same body).
// - The pure pieces the conversation keeps and builds: LeaveTurnBook (the turn's leave question and the one card he asked
//   for, claimed before any await, updated in place at most once) and the asked card's lens card.
// Synthetic trips and times only. Nothing here is hardware-verified.

import XCTest

final class LeaveWiringTests: XCTestCase {
    private let london = TimeZone(identifier: "Europe/London")!
    /// Mon 26 Oct 2026 (London wall time is UTC from the 25th).
    private let monday = LocalDay(year: 2026, month: 10, day: 26)
    private let home = LeaveCoordinate(51.5290, -0.1255)
    private let bushHouse = LeaveCoordinate(51.5131, -0.1172)

    private func t(_ hhmm: String, _ seconds: Double = 0) -> Date {
        monday.at(hhmm, in: london)!.addingTimeInterval(seconds)
    }

    // MARK: - Source

    private var app: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("AsterPocket")
    }

    /// A file's text.
    private func source(_ path: String) throws -> String {
        try String(contentsOf: app.appendingPathComponent(path), encoding: .utf8)
    }

    /// A file's code: comment lines and trailing comments left out, so a comment naming a call never counts as the call.
    private func code(_ path: String) throws -> String {
        try source(path).components(separatedBy: "\n").compactMap { line -> String? in
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("//") { return nil }
            if let range = line.range(of: " // ") { return String(line[..<range.lowerBound]) }
            return line
        }.joined(separator: "\n")
    }

    /// The text from `start` up to (not including) the first `end` after it.
    private func slice(_ text: String, from start: String, to end: String) throws -> String {
        let from = try XCTUnwrap(text.range(of: start), "no \(start)")
        let to = try XCTUnwrap(text.range(of: end, range: from.upperBound..<text.endIndex), "no \(end) after \(start)")
        return String(text[from.lowerBound..<to.lowerBound])
    }

    /// Where `needle` first starts in `text`, as an offset (fails the test when it is missing).
    private func at(_ needle: String, in text: String, _ what: String) throws -> Int {
        let range = try XCTUnwrap(text.range(of: needle), "\(what): no \(needle)")
        return text.distance(from: text.startIndex, to: range.lowerBound)
    }

    // MARK: - Pins

    /// The leave card he asked for is the turn's own visual (the topic-change half of staleness keeps it). Where it is
    /// decided (after the calendar, before weather and time, at the reply's first words and where the transcript lands) is
    /// the phone-intent chain's order, pinned once in PhoneIntentChainTests.
    func testTheAskedCardIsTheTurnsOwnVisual() throws {
        let events = try code("Conversation/ConversationController+Events.swift")
        let ended = try slice(events, from: "let phoneCardUp = ", to: "lensController?.wearerTurnEnded(")
        XCTAssertTrue(ended.contains("tools.phoneIntentCardUp(turn: wearerTurnCount) || tools.leaveIntentUp(turn: wearerTurnCount)"), ended)
        XCTAssertTrue(ended.contains("LensTurnSubject.of(") && ended.contains("phoneCardUp: phoneCardUp)"), ended)
    }

    /// Critique B12: the shortcut is the first thing startQuick does with a clean query, before the same-query check and the
    /// task board's admission, so a phone answer never joins a running search or spends the quick cap; both callers
    /// (a completed response and the re-run of a cut-off call) go through startQuick.
    func testShortcutIsTheFirstCheckInStartQuick() throws {
        let router = try code("Realtime/ToolRouter.swift")
        let start = try slice(router, from: "private func startQuick(_ call: RealtimeFunctionCall", to: "private func beginQuick(")
        let clean = try at("QuickSearchRequest.cleanQuery(raw)", in: start, "startQuick")
        let leave = try at("delegate?.toolRouterLeaveAnswer(query: query)", in: start, "startQuick")
        let same = try at("DroppedToolRerun.sameQueryWindow", in: start, "startQuick")
        let admit = try at("admitSearch(kind: .quick)", in: start, "startQuick")
        let begin = try at("beginQuick(callId: call.callId", in: start, "startQuick")
        XCTAssertLessThan(clean, leave)
        XCTAssertLessThan(leave, same, "before the same-query check")
        XCTAssertLessThan(same, admit)
        XCTAssertLessThan(admit, begin)
        // Logged with codes only: the call id, whether the phone answered, and why.
        let log = try slice(start, from: "log.log(\"leave_search_shortcut\"", to: "])")
        for field in ["\"call_id\"", "\"used\"", "\"why\""] { XCTAssertTrue(log.contains(field), field) }
        XCTAssertFalse(log.contains("query"), "never the query")
        // Both callers.
        let completed = try slice(router, from: "func handleCompleted(_ calls: [RealtimeFunctionCall]", to: "func forgetEarly(")
        XCTAssertTrue(completed.contains("case .quickSearch?:\n                    output = self.startQuick(call, batch: batch)"))
        let rerun = try slice(router, from: "func rerunDropped(_ call: RealtimeFunctionCall)", to: "private func storeResult(")
        XCTAssertTrue(rerun.contains("case .quickSearch?: output = startQuick(call, batch: batchCounter)"))
        // The delegate's default keeps today's behaviour for a delegate without leave-now.
        let defaults = try slice(try source("Realtime/ToolRouter.swift"),
                                 from: "/// W2 leave-now L9 (docs/wave2/leave-now-design.md §4.3): a default", to: "\n}\n")
        XCTAssertTrue(defaults.contains("func toolRouterLeaveAnswer(query: String) -> LeaveSearchAnswer? { nil }"))
    }

    /// Plan issue 14: the turn's leave state goes with the conversation, next to the calendar's.
    func testLeaveTurnStateResetsWithTheSession() throws {
        let router = try code("Realtime/ToolRouter.swift")
        let cancel = try slice(router, from: "func cancelAll() {", to: "func sessionRenewed(")
        let calendar = try XCTUnwrap(cancel.range(of: "addOns.calendar.reset()"))
        let near = String(cancel[calendar.lowerBound...].prefix(240))
        XCTAssertTrue(near.contains("addOns.leave.reset()"), near)
        XCTAssertTrue(near.contains("leaveIntentTurn = nil"), near)
    }

    /// Rules check: the leave files never speak (no scripted line, so r2's fixedPrefixes and R2ScriptedLineTests are
    /// untouched and RECENT CONVERSATION gets no new phone line). Comments count too. L12: the proactive card is silent,
    /// so no earcon and no reply either, and the files L11 and L12 added are covered (AppModel+Leave, the settings screen,
    /// the lens's proactive rules).
    func testNoScriptedSpeechInLeaveFiles() throws {
        var files: [URL] = []
        let leaveNow = app.appendingPathComponent("LeaveNow")
        let walker = try XCTUnwrap(FileManager.default.enumerator(at: leaveNow, includingPropertiesForKeys: nil))
        for case let url as URL in walker where url.pathExtension == "swift" { files.append(url) }
        for path in ["Conversation/ConversationController+Leave.swift", "App/AppModel+Leave.swift", "UI/LeaveNowSettingsView.swift",
                     "Glasses/Logic/LensProactive.swift"] {
            files.append(app.appendingPathComponent(path))
        }
        XCTAssertTrue(files.contains { $0.lastPathComponent == "LeaveNotifier.swift" })
        XCTAssertGreaterThan(files.count, 14)
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            for call in ["speak(", "sayPhoneLine(", "earcons?.", ".play(", "requestResponse("] {
                XCTAssertFalse(text.contains(call), "\(file.lastPathComponent) holds \(call)")
            }
        }
    }

    /// Design H ("no new wire field"): the voice/call options, as AsterAPI encodes them and AppModel and the conversation
    /// fill them, name nothing of leave-now, so the live backend sees an identical body.
    func testVoiceCallOptionsCarryNoLeaveField() throws {
        let options = try slice(try source("Aster/AsterAPI.swift"), from: "struct VoiceCallOptions:", to: "\nstruct VoiceCallAnswer")
        XCTAssertTrue(options.contains("var wireFields: [String: String]"))
        XCTAssertFalse(options.lowercased().contains("leave"))
        let voiceOptions = try slice(try source("App/AppModel.swift"), from: "var voiceOptions: VoiceCallOptions {", to: "\n    }\n")
        XCTAssertFalse(voiceOptions.lowercased().contains("leave"))
        let a2 = try slice(try source("Conversation/ConversationController+Memory.swift"),
                           from: "func a2Options(_ base: VoiceCallOptions) -> VoiceCallOptions {", to: "\n    }\n")
        XCTAssertFalse(a2.lowercased().contains("leave"))
    }

    // MARK: - L11: turned on in the app (plan L11; schedule.json's AppModel, Settings, Developer and Info.plist rows)

    /// The Swift files directly in `folder` (not its subfolders).
    private func swiftFiles(_ folder: String) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: app.appendingPathComponent(folder).path)
            .filter { $0.hasSuffix(".swift") }.sorted().map { folder + "/" + $0 }
    }

    /// Every Swift file of the app, as paths under AsterPocket/.
    private func allAppFiles() throws -> [String] {
        let walker = try XCTUnwrap(FileManager.default.enumerator(atPath: app.path))
        var out: [String] = []
        for case let path as String in walker where path.hasSuffix(".swift") { out.append(path) }
        return out.sorted()
    }

    private func count(_ needle: String, in text: String) -> Int { text.components(separatedBy: needle).count - 1 }

    /// The controller is made once, next to UpcomingSource, and wired once, after the journal. AppModel.swift gets one-line
    /// calls inside its existing functions and closures; the wear closures keep their bodies and are never reassigned
    /// (schedule.json's AppModel row).
    func testLeaveNowWiredOnceInAppModel() throws {
        let model = try code("App/AppModel.swift")
        XCTAssertEqual(count("let leaveNow: LeaveNowController", in: model), 1)
        let declarations = try slice(model, from: "let upcoming = UpcomingSource()", to: "let cues: AudioCuePlayer")
        XCTAssertTrue(declarations.contains("let leaveNow: LeaveNowController"), "next to upcoming: \(declarations)")
        // Created in init, with the calendar read through UpcomingSource's store (critique B14: no third EKEventStore).
        let initBody = try slice(model, from: "init(log: ProbeLog = .shared) {", to: "func onLaunch() {")
        XCTAssertTrue(initBody.contains("self.leaveNow = LeaveNowController(calendar: LeaveCalendarReader(upcoming: upcoming)"), initBody)
        // Wired once, after the journal.
        XCTAssertEqual(count("wireLeaveNow()", in: model), 1)
        XCTAssertLessThan(try at("wireJournal()", in: initBody, "init"), try at("wireLeaveNow()", in: initBody, "init"))
        let leave = try code("App/AppModel+Leave.swift")
        XCTAssertEqual(count("func wireLeaveNow()", in: leave), 1)
        XCTAssertEqual(count("leaveNow.start()", in: leave), 1, "started once, at the end of the wiring")
        // One line each: the voice state (the conversation gate, critique G), the app in front, the settings.
        let voice = try slice(model, from: "func voiceStateChanged(_ voice: VoiceState) {", to: "func refreshIdleStart(reason: String")
        XCTAssertTrue(voice.contains("leaveNow.voiceChanged(voice, wasCold: wasCold)"), voice)
        let scene = try slice(model, from: "func sceneDidChange(_ phase: String) {", to: "func applyBaseURL(")
        let active = try slice(scene, from: "if phase == \"active\" {", to: "} else {")
        XCTAssertTrue(active.contains("leaveNow.appBecameActive()"), active)
        let apply = try slice(model, from: "private func applyConversationSettings() {", to: "var developerOverrides: [String] {")
        XCTAssertTrue(apply.contains("leaveNow.settings = LeaveSettings(settings.experience)"), apply)
        // The existing wear closures keep their bodies and gain one line each.
        let activity = try slice(model, from: "conversation.onWearerActivity = { [weak self] kind, warmTalk in", to: "\n        }\n")
        for line in ["self?.glasses.wearerActivity(kind: kind, warmTalk: warmTalk)",
                     "if kind.hasPrefix(\"talk_\") { self?.lensController.noteWearerTalk() }",
                     "self?.leaveNow.noteWearerActivity()"] {
            XCTAssertTrue(activity.contains(line), "\(line) in \(activity)")
        }
        let wear = try slice(model, from: "glasses.onWearBegan = { [weak self] in", to: "\n        }\n")
        for line in ["self?.lensController.resetWear()", "self?.conversation.resetWear()", "self?.conversation.glassesDonnedRouteCheck()",
                     "self?.warmUpServer(reason: \"wear_began\")", "self?.leaveNow.poke(.wearBegan)"] {
            XCTAssertTrue(wear.contains(line), "\(line) in \(wear)")
        }
        // Neither closure is reassigned anywhere in App/.
        for assignment in ["conversation.onWearerActivity = ", "glasses.onWearBegan = "] {
            let total = try swiftFiles("App").map { count(assignment, in: try code($0)) }.reduce(0, +)
            XCTAssertEqual(total, 1, assignment)
        }
    }

    /// Plan issue 1 (design §4.1): a changed latched line reaches the model within scheduleContextUpdate's 1 s debounce
    /// instead of waiting for the next turn, the upcoming.onWake pattern. The five voice hooks (L9) go one to one to the
    /// controller, with the date the conversation passes.
    func testLatchedLineChangeSchedulesAContextUpdate() throws {
        let leave = try code("App/AppModel+Leave.swift")
        let wire = try slice(leave, from: "func wireLeaveNow() {", to: "\n    }\n")
        XCTAssertTrue(wire.contains("leaveNow.onContextLineChanged = { [weak self] in self?.conversation.scheduleContextUpdate() }"), wire)
        XCTAssertTrue(try code("App/AppModel+M5.swift").contains("upcoming.onWake = { [weak self] in self?.conversation.scheduleContextUpdate() }"))
        // The controller fires it only when the latch changes (LeaveNowHostTests: once per change, never for jitter) and when
        // Forget everything takes the line away.
        let controller = try code("LeaveNow/LeaveNowController.swift")
        XCTAssertEqual(count("onContextLineChanged?()", in: controller), 2)
        XCTAssertTrue(try slice(controller, from: "private func finish(", to: "private func scheduleNext(").contains("onContextLineChanged?()"))
        XCTAssertTrue(try slice(controller, from: "func forgetEverything() {", to: "\n    }\n").contains("onContextLineChanged?()"))
        // The five hooks, each set once.
        for hook in ["addOns.leaveLine = ", "addOns.leaveAskedCard = ", "addOns.leaveLatchedCard = ", "addOns.leaveRefresh = ",
                     "addOns.leaveSearchAnswer = "] {
            XCTAssertEqual(count(hook, in: wire), 1, hook)
        }
        for call in ["leaveNow.contextLine(includeTitle: includeTitle, now: now)", "leaveNow.askedCard(now: now)",
                     "leaveNow.latchedCard(now: now)", "leaveNow.refreshNow(trigger: .voiceAsk)",
                     "leaveNow.searchAnswer(query: query, turnMatched: matched, cardSent: sent)"] {
            XCTAssertTrue(wire.contains(call), call)
        }
        // The timetable through UpcomingSource, Forget everything (saved places, the plan and the ledgers), a schedule change.
        XCTAssertTrue(wire.contains("upcoming.timetableOccurrences(from: from, to: to)"))
        XCTAssertTrue(wire.contains("vault.onWipe.append { [weak self] in self?.leaveNow.forgetEverything() }"), wire)
        XCTAssertTrue(wire.contains("vault.onImportChanged.append { [weak self] in self?.leaveNow.poke(.scheduleChanged) }"), wire)
    }

    /// Landing fix (the final check): the chain LeaveNowHostTests runs for the lens's upcoming list is the app's. AppModel+M5
    /// reads the timetable through `vault.scheduleReader`, refreshes UpcomingSource at every import change (which Memory off
    /// and Forget everything now run too, `MemoryVault.lockDown`), and puts what UpcomingSource publishes on the lens.
    func testTheLensListFollowsTheVaultsImportChanges() throws {
        let m5 = try code("App/AppModel+M5.swift")
        let wire = try slice(m5, from: "func wirePatchM5() {", to: "\n    }\n")
        XCTAssertTrue(wire.contains("upcoming.store = vault.scheduleReader"), wire)
        XCTAssertTrue(wire.contains("upcoming.onEvents = { [weak self] events in self?.lensController.setV2Events(events) }"), wire)
        XCTAssertTrue(wire.contains("vault.onImportChanged.append { [weak self] in self?.importStoreChanged() }"), wire)
        let changed = try slice(m5, from: "func importStoreChanged() {", to: "\n    }\n")
        XCTAssertTrue(changed.contains("upcoming.refresh()"), changed)
    }

    /// Landing fix (the final check, main-side): Forget everything sends the context again within scheduleContextUpdate's
    /// 1 s debounce (the onWake pattern), so the model's Schedule: line stops naming the wiped timetable before his next
    /// question. Before, a wipe sent it only through leave-now's own hook, and only when a Leave: line had been latched.
    func testForgetEverythingSendsTheContextAgain() throws {
        let wire = try slice(try code("App/AppModel+M5.swift"), from: "func wirePatchM5() {", to: "\n    }\n")
        XCTAssertEqual(count("vault.onWipe.append { [weak self] in self?.conversation.scheduleContextUpdate() }", in: wire), 1, wire)
    }

    /// The TfL key (founder decision LN-7) is pasted into a SecureField in the feature's own Developer section and goes only
    /// into TfLKeyStore (the Keychain, app-only pin). Nothing in the settings view logs or prints, and the key is never kept
    /// anywhere else (schedule.json: secure fields stay inside the feature's own view).
    func testTfLKeyFieldIsSecureAndNeverLogged() throws {
        let view = try code("UI/LeaveNowSettingsView.swift")
        let section = try slice(view, from: "struct LeaveNowDeveloperSection: View {", to: "\n}\n")
        XCTAssertTrue(section.contains("SecureField("), "a secure field")
        XCTAssertTrue(section.contains("TfLKeyStore().save("), "saved into the Keychain")
        XCTAssertFalse(section.contains("TextField("), "never a plain text field")
        // The draft lives in the view's memory only and is emptied as it is saved.
        XCTAssertTrue(section.contains("@State private var keyDraft = \"\""))
        XCTAssertGreaterThanOrEqual(count("keyDraft = \"\"", in: section), 2)
        XCTAssertFalse(section.contains("Text(keyDraft"))
        XCTAssertFalse(view.contains("@AppStorage"))
        XCTAssertFalse(view.contains("UserDefaults"))
        // Never logged or printed: no log or print call anywhere in the settings view.
        for never in ["print(", "NSLog(", "os_log(", "Logger(", "debugPrint(", "dump(", ".log("] {
            XCTAssertNil(view.range(of: never), never)
        }
        // DeveloperSettingsView gets one line, the section; the key itself appears nowhere else in the app's wiring.
        let developer = try code("UI/DeveloperSettingsView.swift")
        XCTAssertEqual(count("LeaveNowDeveloperSection(", in: developer), 1)
        XCTAssertNil(developer.range(of: "TfLKeyStore"))
        XCTAssertNil(try code("App/AppModel+Leave.swift").range(of: "TfLKeyStore"))
        let keyUsers = try allAppFiles().filter { try code($0).contains("TfLKeyStore()") }
        XCTAssertEqual(keyUsers, ["LeaveNow/TfLClient.swift", "UI/LeaveNowSettingsView.swift"])
    }

    /// Design §6.10 and the plan: location and notification prompts come only with the app in front. The controller asks
    /// only from appBecameActive (AppModel.sceneDidChange("active")) and from the three Settings asks, which AppModel calls
    /// only through leaveAsk, whose first line refuses while Aster is not in front.
    func testPermissionAsksOnlyWithTheAppInFront() throws {
        let leave = try code("App/AppModel+Leave.swift")
        let ask = try slice(leave, from: "func leaveAsk(_ action: LeaveStatusAction) {", to: "\n    }\n")
        let guardAt = try at("guard UIApplication.shared.applicationState == .active else { return }", in: ask, "leaveAsk")
        for request in ["leaveNow.askWhileUsing()", "leaveNow.askAlways()", "leaveNow.askPreciseOnce()",
                        "requestAuthorization(options: [.alert, .sound])", "lensCalendar.requestAccessForAsk()"] {
            XCTAssertLessThan(guardAt, try at(request, in: ask, "leaveAsk"), request)
        }
        XCTAssertEqual(count("requestAuthorization(", in: leave), 1, "notifications are asked only from leaveAsk")
        // The controller's own requests: When In Use and Always from appBecameActive and Settings, precise once from Settings.
        let controller = try code("LeaveNow/LeaveNowController.swift")
        XCTAssertEqual(count("location.requestWhenInUse()", in: controller), 2)
        XCTAssertEqual(count("location.requestAlways()", in: controller), 2)
        XCTAssertEqual(count("location.requestTemporaryPrecise()", in: controller), 1)
        // Who calls them: the active scene, and leaveAsk.
        for (call, owner) in [("leaveNow.appBecameActive()", "App/AppModel.swift"), ("leaveNow.askWhileUsing()", "App/AppModel+Leave.swift"),
                              ("leaveNow.askAlways()", "App/AppModel+Leave.swift"), ("leaveNow.askPreciseOnce()", "App/AppModel+Leave.swift")] {
            let callers = try allAppFiles().filter { try code($0).contains(call) }
            XCTAssertEqual(callers, [owner], call)
            XCTAssertEqual(count(call, in: try code(owner)), 1, call)
        }
        // The screen never asks iOS itself: its buttons go through leaveAsk.
        let view = try code("UI/LeaveNowSettingsView.swift")
        for never in ["requestAuthorization", "requestWhenInUse", "requestAlways", "requestTemporaryPrecise", "requestAccess"] {
            XCTAssertNil(view.range(of: never), never)
        }
        XCTAssertTrue(view.contains("model.leaveAsk("))
    }

    /// Settings › Personal gets one row (its value the summary), and Developer, Diagnostics and What leaves your phone one
    /// line each (schedule.json's Settings, Developer and PhoneCopy rows).
    func testSettingsScreensAreReachable() throws {
        let settings = try code("UI/SettingsView.swift")
        let personal = try slice(settings, from: "@ViewBuilder private var personalSection: some View {",
                                 to: "@ViewBuilder private var listeningSection: some View {")
        for part in ["destination(.leaveNow)", "LeaveSettingsCopy.rowTitle", "LeaveSettingsCopy.summary(experience)"] {
            XCTAssertTrue(personal.contains(part), part)
        }
        XCTAssertTrue(try slice(settings, from: "enum SettingsDestination: Hashable {", to: "\n}\n").contains("leaveNow"))
        XCTAssertTrue(settings.contains("case .leaveNow: LeaveNowSettingsView()"))
        XCTAssertEqual(count("LeaveNowDiagnosticsSection(", in: try code("UI/DiagnosticsView.swift")), 1)
        XCTAssertTrue(try code("UI/WhatLeavesView.swift").contains("p.leaveNow = LeaveSettings(model.settings.experience).active"))
        let view = try code("UI/LeaveNowSettingsView.swift")
        XCTAssertTrue(view.contains("Text(LeaveSettingsCopy.attribution)"), "Powered by TfL Open Data (critique G)")
    }

    /// L11 review: Developer › Leave-now's settings count in Settings' "Developer settings changed" note and go back with
    /// Reset developer settings, one line each in AppModel (the lists are LeaveSettingsCopy's, pinned in LeaveSettingsTests).
    func testLeaveDeveloperSettingsCountInTheOverridesAndTheReset() throws {
        let model = try code("App/AppModel.swift")
        let overrides = try slice(model, from: "var developerOverrides: [String] {", to: "func resetDeveloperSettings() {")
        XCTAssertEqual(count("out += LeaveSettingsCopy.developerOverrides(x)", in: overrides), 1, overrides)
        // Before the server, which is never reset.
        XCTAssertLessThan(try at("LeaveSettingsCopy.developerOverrides(x)", in: overrides, "developerOverrides"),
                          try at("SettingsCopy.developerServerName", in: overrides, "developerOverrides"))
        let reset = try slice(model, from: "func resetDeveloperSettings() {", to: "func registerGlasses() async {")
        XCTAssertEqual(count("LeaveSettingsCopy.resetDeveloper(&s.experience)", in: reset), 1, reset)
        XCTAssertLessThan(try at("LeaveSettingsCopy.resetDeveloper(&s.experience)", in: reset, "resetDeveloperSettings"),
                          try at("settings = s", in: reset, "resetDeveloperSettings"))
    }

    // MARK: - L12: the proactive card and the alerts (plan L12)

    /// AppModel+Leave wires the alerts, the surface and the card before the start; AppModel's lens-event loop gives card
    /// clears to leave-now before the conversation sees them, and the lens back up as the re-send's trigger; a don is his
    /// activity (critique A1); a leave alert in front is a banner with its sound.
    func testProactiveCardWiredInAppModel() throws {
        let leave = try code("App/AppModel+Leave.swift")
        let wire = try slice(leave, from: "func wireLeaveNow() {", to: "\n    }\n")
        for part in ["let notifier = LeaveNotifier(center: SystemLeaveNotificationCenter(log: log), log: log,",
                     "asksAutomatically: !ConversationJournal.runningUnderTests)",
                     "leaveNow.notifier = notifier",
                     "LeaveSurface.live(conversation: self.conversation, lens: self.lensController, don: self.glasses.wearPolicy.don,",
                     "hinge: self.glasses.wearPolicy.hinge, notificationsAllowed: notifier?.allowed ?? false,",
                     "appActive: UIApplication.shared.applicationState == .active)",
                     "await self?.conversation.presentLeaveCard(card, floorMayBeBusy: floorMayBeBusy) ?? .notSent(.noConversation)"] {
            XCTAssertTrue(wire.contains(part), part)
        }
        for hook in ["leaveNow.notifier = ", "leaveNow.surface = ", "leaveNow.presentCard = "] {
            XCTAssertEqual(count(hook, in: wire), 1, hook)
            XCTAssertLessThan(try at(hook, in: wire, "wireLeaveNow"), try at("leaveNow.start()", in: wire, "wireLeaveNow"), hook)
            XCTAssertEqual(try allAppFiles().filter { try code($0).contains(hook) }, ["App/AppModel+Leave.swift"], hook)
        }
        let model = try code("App/AppModel.swift")
        let loop = try slice(model, from: "let lensEvents = lensController.events", to: "voiceObserver = conversation.$voiceState")
        let forward = "if case .cardCleared(let frameId, let reason) = event { self.leaveNow.cardCleared(frameId: frameId, reason: reason) }"
        XCTAssertEqual(count(forward, in: loop), 1, loop)
        XCTAssertLessThan(try at(forward, in: loop, "lens loop"), try at("self.conversation.handle(lensEvent: event)", in: loop, "lens loop"))
        XCTAssertEqual(count("leaveNow.cardCleared(", in: model), 1)
        // L12 follow-up (design §6.2, §1.3): the lens back up is the re-send's trigger too, not only a don, so a card that
        // went to the phone while the lens was hidden, lost or starting goes up then rather than at the next check.
        let back = "if case .availabilityChanged(.available) = event { self.leaveNow.poke(.lensAvailable) }"
        XCTAssertEqual(count(back, in: loop), 1, loop)
        XCTAssertLessThan(try at(back, in: loop, "lens loop"), try at("self.conversation.handle(lensEvent: event)", in: loop, "lens loop"))
        XCTAssertEqual(try allAppFiles().filter { try code($0).contains("poke(.lensAvailable)") }, ["App/AppModel.swift"])
        let wear = try slice(model, from: "glasses.onWearBegan = { [weak self] in", to: "\n        }\n")
        XCTAssertTrue(wear.contains("self?.leaveNow.noteWearerActivity()"), wear)
        let notice = try code("App/CameraNoticeController.swift")
        let willPresent = try slice(notice, from: "willPresent notification: UNNotification,", to: "\n    }\n")
        XCTAssertTrue(willPresent.contains(
            "completionHandler(LeaveNotices.presentsInForeground(id: notification.request.identifier) ? [.banner, .list, .sound] : [])"),
                      willPresent)
    }

    // MARK: - L14: the resting frame's leave variant (plan L14)

    /// AppModel+Leave wires the provider (a pure read), appends its two hooks (nothing ever assigns them, so a later feature
    /// appends its own) and hands the controller AppModel's refreshIdleStart, all before the start. AppModel's lens-event
    /// loop asks leave-now about a tap right after the pairing frames and before the Stop note and the conversation
    /// (schedule.json's fixed order). The surface reads the resting frame from the lens, and Developer › Leave-now has the
    /// resting cards' switch.
    func testRestingVariantWiredInAppModel() throws {
        let leave = try code("App/AppModel+Leave.swift")
        let wire = try slice(leave, from: "func wireLeaveNow() {", to: "\n    }\n")
        for part in ["lensController.restingLeave = { [weak leaveNow] in leaveNow?.restingVariant() }",
                     "lensController.onRestingFrameSent.append { [weak leaveNow] id, ok in leaveNow?.restingFrameSent(frameId: id, ok: ok) }",
                     "lensController.onRestingFrameDismissed.append { [weak leaveNow] id in leaveNow?.restingFrameDismissed(frameId: id) }",
                     "leaveNow.refreshResting = { [weak self] reason in self?.refreshIdleStart(reason: reason) }"] {
            XCTAssertEqual(count(part, in: wire), 1, part)
            XCTAssertLessThan(try at(part, in: wire, "wireLeaveNow"), try at("leaveNow.start()", in: wire, "wireLeaveNow"), part)
        }
        for file in try allAppFiles() {
            let text = try code(file)
            XCTAssertNil(text.range(of: "onRestingFrameSent = "), file)
            XCTAssertNil(text.range(of: "onRestingFrameDismissed = "), file)
        }
        XCTAssertEqual(try allAppFiles().filter { try code($0).contains("restingLeave = ") }, ["App/AppModel+Leave.swift"])
        let tap = try slice(leave, from: "func handleLeaveLensTap(_ action: LensAction, frameId: String) -> Bool {", to: "\n    }\n")
        XCTAssertTrue(tap.contains("leaveNow.restingTapped(action, frameId: frameId)"), tap)
        let live = try slice(leave, from: "static func live(conversation: ConversationController", to: "\n    }\n")
        XCTAssertTrue(live.contains("r.restingUp = lens.restingFrameUp"), live)

        let model = try code("App/AppModel.swift")
        let loop = try slice(model, from: "let lensEvents = lensController.events", to: "voiceObserver = conversation.$voiceState")
        let line = "if self.handleLeaveLensTap(action, frameId: frameId) { continue }"
        XCTAssertEqual(count(line, in: loop), 1, loop)
        let tapAt = try at(line, in: loop, "lens loop")
        XCTAssertLessThan(try at("if self.handlePairingLensTap(action, frameId: frameId) { continue }", in: loop, "lens loop"), tapAt)
        XCTAssertLessThan(tapAt, try at("if action == .stop { self.noteStopRequested() }", in: loop, "lens loop"))
        XCTAssertLessThan(tapAt, try at("self.conversation.handle(lensEvent: event)", in: loop, "lens loop"))
        XCTAssertEqual(count("handleLeaveLensTap(", in: model), 1, "one line in AppModel.swift")
        let view = try code("UI/LeaveNowSettingsView.swift")
        XCTAssertTrue(view.contains("Toggle(LeaveSettingsCopy.idleCardsTitle, isOn: $model.settings.experience.flagLeaveIdleCards)"))
    }

    /// Critique A2: the lens's proactive path never calls readyForCard (so never restartAfterDismiss), never starts or waits
    /// on the display, and checks the lens, the conversation's voice state and what it would cover before the install; last
    /// comes the caller's own `stillWanted` (L12 follow-up: schedule.json's superset signature, shared infra #3), and the
    /// `visual` goes with the card. The conversation's present checks the probe, a memo and the floor before the lens, never
    /// through the app card path, and its floor counts critique B13's sends about to happen.
    func testProactivePathNeverRestartsAndChecksBeforeTheLens() throws {
        let lens = try code("Glasses/LensController.swift")
        let path = try slice(lens, from: "func presentProactiveCard(", to: "var lensBusyReason: String? {")
        for never in ["readyForCard(", "restartAfterDismiss(", "Task.sleep", "startDisplay(", "bringUpDisplay("] {
            XCTAssertNil(path.range(of: never), never)
        }
        XCTAssertTrue(path.hasPrefix("func presentProactiveCard(_ content: LensContent, rail: LensRail?, origin: LensOrigin? = nil, "
                                     + "visual: VisualKind? = nil,\n                              stillWanted: (() -> Bool)? = nil) "
                                     + "async -> LensProactiveOutcome {"), path)
        let install = try at("install(", in: path, "presentProactiveCard")
        XCTAssertLessThan(try at("guard availability == .available else { return .notAvailable(availability) }", in: path, "path"), install)
        XCTAssertLessThan(try at("guard conversationActive, LensProactive.takesCards(snapshot.voice.voice) else { return .noConversation }",
                                 in: path, "path"), install)
        let busy = try at("if let busy = lensBusyReason { return .busy(busy) }", in: path, "path")
        let wanted = try at("if let stillWanted, !stillWanted() { return .notWanted }", in: path, "path")
        XCTAssertLessThan(busy, wanted, "the caller's own check comes after the lens's")
        XCTAssertLessThan(wanted, install)
        XCTAssertTrue(path.contains("origin: origin ?? Self.defaultOrigin(content), visual: visual)"), path)
        let conversation = try code("Conversation/ConversationController+Leave.swift")
        let present = try slice(conversation, from: "func presentLeaveCard(", to: "func leaveIntentAhead(")
        let lensCall = try at("lc.presentProactiveCard(", in: present, "presentLeaveCard")
        for check in ["if parts.heldByProbe { return .notSent(.probe) }", "if parts.memoRecording { return .notSent(.memo) }",
                      "if parts.floorBusy, !floorMayBeBusy { return .held(.floor) }"] {
            XCTAssertLessThan(try at(check, in: present, "presentLeaveCard"), lensCall, check)
        }
        XCTAssertNil(present.range(of: "presentAppCard("), "never the app card path")
        let parts = try slice(conversation, from: "func leaveSurfaceParts() -> LeaveConversationParts {", to: "\n    }\n")
        for part in ["resultFloorFree: toolRouterFloorIsFree()", "createOwed: tools.createOwed",
                     "phoneLineInFlight: tools.phoneLineInFlight", "deliveryRunning: tools.deliveryRunning",
                     "memoRecording: memo != nil", "heldByProbe: lensHeldByProbe"] {
            XCTAssertTrue(parts.contains(part), part)
        }
        XCTAssertTrue(try code("Realtime/ToolRouter.swift").contains("var deliveryRunning: Bool { deliveriesRunning > 0 }"))
    }

    /// Notification permission (the plan): asked once a launch, only from appBecameActive, with Aster in front and Time to
    /// leave on, and never by the XCTest host app.
    func testNotificationPermissionAskedOnlyInFrontOnce() throws {
        let notifier = try code("LeaveNow/LeaveNotifier.swift")
        let ask = try slice(notifier, from: "func readThenAsk(leaveNowOn: Bool) async {", to: "\n    }\n")
        XCTAssertEqual(count("center.requestAuthorization(", in: notifier), 1)
        XCTAssertTrue(ask.contains("guard asksAutomatically,"), ask)
        XCTAssertLessThan(try at("LeaveNotices.asksAuthorization(leaveNowOn: leaveNowOn, appActive: appActive()", in: ask, "readThenAsk"),
                          try at("center.requestAuthorization(options: [.alert, .sound])", in: ask, "readThenAsk"))
        XCTAssertLessThan(try at("askedThisLaunch = true", in: ask, "readThenAsk"),
                          try at("center.requestAuthorization(", in: ask, "readThenAsk"), "marked before the await: never twice")
        XCTAssertEqual(count("readThenAsk(leaveNowOn:", in: notifier), 2, "declared, and called from appBecameActive(leaveNowOn:)")
        let controller = try code("LeaveNow/LeaveNowController.swift")
        XCTAssertEqual(count("notifier?.appBecameActive(", in: controller), 1)
        XCTAssertTrue(try slice(controller, from: "func appBecameActive() {", to: "\n    }\n")
            .contains("notifier?.appBecameActive(leaveNowOn: settings.active)"))
        // The S1026 merge: main's machine lane asks too (AppModel+Hands `askPermissionOnce`, at a pairing), with Aster in
        // front and only while the permission is undetermined, as leave-now does: whichever asks first shows the one iOS
        // prompt, and the other then asks nothing.
        let askers = try allAppFiles().filter { try code($0).contains("requestAuthorization(options: [.alert, .sound])") }
        XCTAssertEqual(askers, ["App/AppModel+Hands.swift", "App/AppModel+Leave.swift", "App/CameraNoticeController.swift",
                                "LeaveNow/LeaveNotifier.swift"])
        let hands = try slice(try code("App/AppModel+Hands.swift"), from: "func askPermissionOnce() async {", to: "\n    }\n")
        XCTAssertTrue(hands.contains("guard UIApplication.shared.applicationState == .active,"), hands)
        XCTAssertTrue(hands.contains("authorizationStatus == .notDetermined else { return }"), hands)
    }

    // MARK: - The turn book (design §4.2, critique B11)

    func testTurnBookClaimsOncePerTurnAndUpdatesOnce() {
        var book = LeaveTurnBook()
        XCTAssertFalse(book.asked(turn: 3))
        book.noteAsked(turn: 3, form: .when)
        XCTAssertTrue(book.asked(turn: 3))
        XCTAssertFalse(book.asked(turn: 4), "a later turn asks again")
        // One card per turn, claimed before any await.
        XCTAssertTrue(book.claimCard(turn: 3))
        XCTAssertFalse(book.claimCard(turn: 3), "once per turn")
        // On its way: not on the lens yet, and nothing to update.
        XCTAssertFalse(book.onLens(currentCardId: nil))
        XCTAssertFalse(book.mayUpdate(turn: 3, currentCardId: "a_1"))
        book.noteSent(turn: 3, frameId: "a_1", sent: true)
        XCTAssertTrue(book.onLens(currentCardId: "a_1"))
        XCTAssertFalse(book.onLens(currentCardId: "a_2"), "Done, another card or its 60 s took it off")
        XCTAssertFalse(book.onLens(currentCardId: nil))
        // The one in-place update: only while it is still the lens's card.
        XCTAssertFalse(book.mayUpdate(turn: 3, currentCardId: "a_9"), "another card took the lens: never brought back")
        XCTAssertTrue(book.mayUpdate(turn: 3, currentCardId: "a_1"))
        book.noteUpdated(turn: 3, frameId: "a_2", sent: true)
        XCTAssertTrue(book.onLens(currentCardId: "a_2"), "the update went up as a new frame")
        XCTAssertFalse(book.mayUpdate(turn: 3, currentCardId: "a_2"), "once")
        // A send for an older turn's claim is not this card's.
        book.noteSent(turn: 2, frameId: "a_x", sent: true)
        XCTAssertTrue(book.onLens(currentCardId: "a_2"))
        XCTAssertFalse(book.onLens(currentCardId: "a_x"))
        // A new turn's card is claimed afresh, and the old turn's refresh never moves it.
        XCTAssertTrue(book.claimCard(turn: 5))
        book.noteSent(turn: 5, frameId: "a_5", sent: true)
        XCTAssertFalse(book.mayUpdate(turn: 3, currentCardId: "a_5"))
        XCTAssertTrue(book.mayUpdate(turn: 5, currentCardId: "a_5"))
        // A card that could not go up is never on the lens, and never updated.
        var failed = LeaveTurnBook()
        XCTAssertTrue(failed.claimCard(turn: 1))
        failed.noteSent(turn: 1, frameId: nil, sent: false)
        XCTAssertFalse(failed.onLens(currentCardId: nil))
        XCTAssertFalse(failed.mayUpdate(turn: 1, currentCardId: nil))
        // An update that did not go keeps the card it would have replaced.
        var kept = LeaveTurnBook()
        XCTAssertTrue(kept.claimCard(turn: 1))
        kept.noteSent(turn: 1, frameId: "a_1", sent: true)
        kept.noteUpdated(turn: 1, frameId: nil, sent: false)
        XCTAssertTrue(kept.onLens(currentCardId: "a_1"))
        XCTAssertFalse(kept.mayUpdate(turn: 1, currentCardId: "a_1"), "the one update was used")
        // Reset with the conversation.
        book.reset()
        XCTAssertFalse(book.asked(turn: 3))
        XCTAssertFalse(book.onLens(currentCardId: "a_5"))
        XCTAssertTrue(book.claimCard(turn: 5))
        // While it is up, the model's own fact, answer, figure and points are kept off (design §4.2); choices still go.
        XCTAssertEqual(LeaveVoice.modelCardKindsKept, ["fact", "answer", "figure", "points"])
        XCTAssertFalse(LeaveVoice.modelCardKindsKept.contains(ShowCardKind.choices.rawValue))
    }

    // MARK: - The card he asked for (critique B11)

    private var lecture: LeaveTrip {
        let s = t("10:00")
        return LeaveTrip(key: LeaveTrips.tripKey(sourceId: "cal-ml", start: s), title: "ML lecture", start: s,
                         end: s.addingTimeInterval(3600), placeText: "Bush House, Strand, London", placeTitle: "Bush House",
                         source: .calendar)
    }

    /// On foot from home: leave 09:41 for a 14 min walk, checked at 09:35.
    private func walk(_ stage: LeaveStage, leave: String = "09:41", minutes: Double = 14) -> LeavePlan {
        let leaveAt = t(leave)
        let route = LeaveRoute(kind: .walk, travelSeconds: minutes * 60, provider: .mapkitWalk, checkedAt: t("09:35"))
        return LeavePlan(trip: lecture, place: LeavePlace(coordinate: bushHouse, name: "Bush House", source: .geo), route: route,
                         leaveAt: leaveAt, arriveBy: t("09:55"), etaArrive: leaveAt.addingTimeInterval(minutes * 60),
                         checkedAt: t("09:35"), stage: stage, origin: LeaveFix(coordinate: home, accuracy: 20, at: t("09:35")))
    }

    func testAskedLensCardIsTheAskedKindFromTheLatchedPlan() throws {
        // The plan the model was given (the latched line's), as the asked kind: never pushed, never "mention it only if asked".
        var latch = LeaveContextLatch()
        latch.update(plan: walk(.soon), unavailable: nil, trip: nil, now: t("09:35"), zone: london, uses24h: true)
        let asked = try XCTUnwrap(LeaveAskedCard(latched: latch.snapshot, at: t("09:35")))
        // It keeps the clock the line was latched in, so the card and the model's words read the same times.
        XCTAssertEqual(asked.zone, london)
        XCTAssertTrue(asked.uses24h)
        let card = try XCTUnwrap(asked.lensCard(now: t("09:35")))
        XCTAssertEqual(card, LeaveCardBuilder.card(.asked, plan: walk(.soon), now: t("09:35"), zone: london, uses24h: true))
        XCTAssertEqual(card.kind, .asked)
        XCTAssertEqual(card.hero, "Leave in 6 min")
        XCTAssertEqual(card.sub.first, "by 09:41 · 14 min walk")
        XCTAssertEqual(card.leaveAt, t("09:41"))
        XCTAssertTrue(card.lensShowsSummary.hasPrefix("leave card from the phone: "), card.lensShowsSummary)
        // The relative hero is worked out at the send: more than 15 min ahead it is the clock.
        XCTAssertEqual(asked.lensCard(now: t("09:20"))?.hero, "Leave by 09:41")
        var twelve = LeaveContextLatch()
        twelve.update(plan: walk(.soon), unavailable: nil, trip: nil, now: t("09:20"), zone: london, uses24h: false)
        let asked12 = try XCTUnwrap(LeaveAskedCard(latched: twelve.snapshot, at: t("09:20")))
        XCTAssertEqual(asked12.lensCard(now: t("09:20"))?.hero, "Leave by 9:41am")
        // No travel time: the reason, the event, and nothing else.
        var unknown = LeaveContextLatch()
        unknown.update(plan: nil, unavailable: .locationOff, trip: lecture, now: t("09:35"), zone: london, uses24h: true)
        let none = try XCTUnwrap(LeaveAskedCard(latched: unknown.snapshot, at: t("09:35")))
        let card2 = try XCTUnwrap(none.lensCard(now: t("09:35")))
        XCTAssertEqual(card2.kind, .asked)
        XCTAssertEqual(card2.hero, "No travel time")
        XCTAssertEqual(card2.sub, ["Location off for Aster"])
        XCTAssertEqual(card2.eventTime, "10:00")
        XCTAssertNil(card2.leaveAt)
    }
}
