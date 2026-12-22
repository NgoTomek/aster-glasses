// Wipe fixes (26 Oct): what Forget everything reaches through the vault's `onWipe` hooks (MemoryVault.wipeLocal runs each
// hook once, after the stores and the master key are destroyed), pinned on the app files this hostless target cannot run.
// The behaviour behind each hook is tested where it lives (hosted for the app-only ones: LensTextLogWipeHostTests).
// Nothing here is hardware-verified.

import CryptoKit
import XCTest

final class ForgetEverythingWiringTests: XCTestCase {
    // MARK: - Source

    private var app: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("AsterPocket")
    }

    /// A file's code: comment lines and trailing comments left out, so a comment naming a call never counts as the call.
    private func code(_ path: String) throws -> String {
        try String(contentsOf: app.appendingPathComponent(path), encoding: .utf8).components(separatedBy: "\n")
            .compactMap { line -> String? in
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

    private func count(_ needle: String, in text: String) -> Int { text.components(separatedBy: needle).count - 1 }

    // MARK: - The lens text log (item 1)

    /// Forget everything deletes the lens text log (Developer › Lens text log: every frame's words, sealed, 7 days) at once,
    /// through the vault's onWipe in AppModel+M5's wiring, which init runs once. Before, no hook reached it: the words stayed
    /// readable and exportable until a relaunch. What the hook does is LensTextLogWipeHostTests'.
    func testForgetEverythingDeletesTheLensTextLog() throws {
        let wire = try slice(try code("App/AppModel+M5.swift"), from: "func wirePatchM5() {", to: "\n    }\n")
        XCTAssertEqual(count("vault.onWipe.append { [weak self] in self?.lensController.forgetEverything() }", in: wire), 1, wire)
        let initBody = try slice(try code("App/AppModel.swift"), from: "init(log: ProbeLog = .shared) {", to: "\n    }\n")
        XCTAssertEqual(count("wirePatchM5()", in: initBody), 1, "the hooks are registered once, at launch")
    }

    /// Wipe audit: a memory export (every note in plain text, in tmp/aster-export-<UUID>) is removed when its share sheet
    /// closes, so one is left only when the app was killed with the sheet open; Forget everything sweeps those too, through
    /// the vault's onWipe in AppModel+M5. What the sweep does is MemoryExportWipeHostTests'.
    func testForgetEverythingSweepsLeftoverMemoryExports() throws {
        let wire = try slice(try code("App/AppModel+M5.swift"), from: "func wirePatchM5() {", to: "\n    }\n")
        XCTAssertEqual(count("vault.onWipe.append { MemoryExportFiles.removeLeftovers() }", in: wire), 1, wire)
    }

    // MARK: - Pins (wipe audit): stores Forget everything already removed, with no test holding the hook or the flow

    /// The share inbox (App Group): its folder, its private key and `inbox-key.pub` go at the wipe; a new pair is made at
    /// the next ready unlock. The hook is registered once, from AsterPocketApp's init.
    func testTheShareInboxAndItsKeysGo() throws {
        let inbox = try code("App/AppModel+Inbox.swift")
        let start = try slice(inbox, from: "func startInbox() {", to: "\n    }\n")
        XCTAssertEqual(count("vault.onWipe.append { InboxDrain.shared.wipe() }", in: start), 1, start)
        let wipe = try slice(inbox, from: "func wipe() {", to: "\n    }\n")
        for step in ["keys.destroy()", "try? FileManager.default.removeItem(at: InboxFolderRules.inbox(in: container))",
                     "try? FileManager.default.removeItem(at: container.appendingPathComponent(InboxFormat.publicKeyFile))"] {
            XCTAssertTrue(wipe.contains(step), step)
        }
        XCTAssertEqual(count("model.startInbox()", in: try code("App/AsterPocketApp.swift")), 1)
    }

    /// The encrypted originals (MemoryDocs) and the importer's RAM (decrypted originals, PDF passwords, zones, queue) go at
    /// the wipe, registered once per process.
    func testTheOriginalsAndTheImportersMemoryGo() throws {
        let start = try slice(try code("App/AppModel+Import.swift"), from: "func startMemoryImport() {", to: "\n    }\n")
        let hooked = try slice(start, from: "if !Self.memoryImportHooked {", to: "\n        }\n")
        XCTAssertEqual(count("vault.onWipe.append { docs.wipe() }", in: hooked), 1, hooked)
        XCTAssertEqual(count("vault.onWipe.append { MemoryImporter.shared.reset() }", in: hooked), 1, hooked)
    }

    /// MemoryDocStore.wipe (the hook above) takes the whole originals folder.
    @MainActor
    func testTheOriginalsFolderGoesAtTheWipe() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("docs-wipe-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let key = SymmetricKey(size: .bits256)
        let docs = MemoryDocStore(directory: dir, key: { key })
        let id = UUID()
        XCTAssertTrue(docs.store(Data("A photo of the timetable".utf8), docId: id))
        XCTAssertTrue(docs.has(docId: id))
        docs.wipe()
        XCTAssertNil(docs.load(docId: id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path), "the whole folder")
    }

    /// The memory engine's RAM (offers, the used set, sealed values, the offer book and the phone's pending item) and the
    /// keyed-hash subject key go at the wipe: the ToolRouter registers its hook whenever its vault is set.
    func testTheMemoryEnginesStateAndTheSubjectKeyGo() throws {
        let router = try code("Conversation/ToolRouter+Memory.swift")
        let changed = try slice(router, from: "func vaultChanged() {", to: "\n    }\n")
        XCTAssertEqual(count("vault.onWipe.append { [weak self] in", in: changed), 1, changed)
        let hook = try slice(router, from: "vault.onWipe.append { [weak self] in", to: "\n        }\n")
        XCTAssertTrue(hook.contains("self?.memoryEngine?.wipe()"), hook)
        XCTAssertTrue(hook.contains("Self.destroySubjectKey()"), hook)
    }

    /// The skeptic's must-fix: the launch finishes a Forget everything an earlier run left unfinished (the app died inside
    /// the 30 s window, or before its commit ended): History with the journal when "Also delete History" was on, and the
    /// saved answers. The vault finishes its own half at its unlock. What the resume does is ForgetAllInterruptedHostTests'.
    func testTheLaunchFinishesAForgetEverythingTheAppDiedInside() throws {
        let launch = try slice(try code("App/AppModel.swift"), from: "func onLaunch() {", to: "\n    }\n")
        XCTAssertEqual(count("MemoryForgetAllController.shared.resumeUnfinished(history: history, clips: clips, log: log)",
                             in: launch), 1, launch)
    }

    /// The skeptic's should-fix: Memory off (or the vault flag off) locks the vault down, and the lens's projection of the
    /// notes (their exact text) leaves RAM with them; the vault's next unlock gives the lens its projection again. What the
    /// wipe does to it is LensListsWipeHostTests'.
    func testMemoryOffEmptiesTheLensMemoryListAndTheUnlockFillsItAgain() throws {
        let memory = try code("App/AppModel+Memory.swift")
        let changed = try slice(memory, from: "func memorySettingsChanged() {", to: "\n    }\n")
        let off = try slice(changed, from: "if vault.state != .off {", to: "\n            }\n")
        XCTAssertEqual(count("vault.lockDown()", in: off), 1, off)
        XCTAssertEqual(count("lensController.updateMemory([])", in: off), 1, off)
        let unlock = try slice(memory, from: "private func unlockAndRefreshMemory() async {", to: "\n    }\n")
        let ready = try slice(unlock, from: "guard vault.state == .ready else { return }", to: "unlockMemoryArchive()")
        XCTAssertEqual(count("conversation.refreshLensMemory()", in: ready), 1, ready)
    }

    /// The skeptic's should-fix: every import-store change (Forget everything's window and its Undo too, which now tell the
    /// import owners) refreshes the lens list and the Memory page, and sends the model's context again within its 1 s
    /// debounce, so its Schedule: line follows before his next words. What the window hides is M5VaultCompatTests' and
    /// ImportWindowHostTests'.
    func testAnImportChangeSendsTheContextAgain() throws {
        let m5 = try code("App/AppModel+M5.swift")
        let changed = try slice(m5, from: "func importStoreChanged() {", to: "\n    }\n")
        for step in ["upcoming.refresh()", "refreshMemoryImportPage()", "conversation.scheduleContextUpdate()"] {
            XCTAssertEqual(count(step, in: changed), 1, step)
        }
        let wire = try slice(m5, from: "func wirePatchM5() {", to: "\n    }\n")
        XCTAssertEqual(count("vault.onImportChanged.append { [weak self] in self?.importStoreChanged() }", in: wire), 1, wire)
    }

    /// The skeptic's nit: MemoController takes the wipe fence when a memo starts and finishes the memo into it, so a memo
    /// still on its way when Forget everything's wipe lands is never saved into the vault that follows; the lens says why.
    /// What the fence does is MemoEndToEndTests'.
    func testAMemoFinishesIntoTheFenceItStartedWith() throws {
        let memo = try code("Memo/MemoController.swift")
        let start = try slice(memo, from: "func start(_ trigger: MemoTrigger) -> MemoPolicy.StartRefusal? {", to: "\n    }\n")
        XCTAssertEqual(count("wipeFence = MemoWipeFence(vault: vault)", in: start), 1, start)
        let stop = try slice(memo, from: "func stop(_ trigger: MemoTrigger) {", to: "\n    }\n")
        XCTAssertEqual(count("sink: fence", in: stop), 1, stop)
        XCTAssertEqual(count("sink: vault", in: stop), 0, stop)
        XCTAssertEqual(count("case MemoWipeFence.forgottenCode: return \"Forget everything ran\"", in: memo), 1)
    }

    /// The skeptic's should-fix (fix-up): MemoController.start reads the vault in one place, the start refusal that also
    /// refuses inside Forget everything's 30 s Undo window (`MemoPolicy.startRefusal(…, vault:)`), and the lens says why.
    /// What the refusal does is MemoEndToEndTests' and MemoPolicyTests'.
    func testNoMemoStartsInsideTheUndoWindow() throws {
        let start = try slice(try code("Memo/MemoController.swift"), from: "func start(_ trigger: MemoTrigger) -> MemoPolicy.StartRefusal? {",
                              to: "\n    }\n")
        XCTAssertEqual(count("paired: isPaired(), vault: vault, transport: transport != nil)", in: start), 1, start)
        XCTAssertEqual(count("vaultReady:", in: start), 0, start)
        let refusals = try slice(try code("Conversation/ConversationController+Memo.swift"),
                                 from: "private func showMemoRefusal(_ refusal: MemoPolicy.StartRefusal) {", to: "\n    }\n")
        XCTAssertEqual(count("case .forgetEverythingPending: wayOut = \"Forget everything is running\"", in: refusals), 1, refusals)
    }

    /// The skeptic's nit (fix-up): every card path that keeps a card for "save that" (show_card, the router's app cards, the
    /// phone's own weather and time card, the spoken-answer card) keeps it through `keepForSaveThat`, with the wipe mark
    /// taken before its send, so a card still on its way when a wipe lands is not kept afterwards. What it does is
    /// LensCardWipeHostTests'.
    func testEveryCardKeptForSaveThatChecksNoWipeLandedOnItsWay() throws {
        for (file, sites) in [("Conversation/ConversationController+ToolDelegate.swift", 3),
                              ("Conversation/ConversationController+Events.swift", 1)] {
            let text = try code(file)
            XCTAssertEqual(count("lastShownCard = ", in: text), 0, "\(file): only through keepForSaveThat")
            XCTAssertEqual(count("keepForSaveThat(", in: text), sites, file)
            XCTAssertEqual(count("let wipes = wipeMark", in: text), sites, file)
            XCTAssertEqual(count("sentSince: wipes)", in: text), sites, file)
        }
        let memory = try code("Conversation/ConversationController+Memory.swift")
        let keep = try slice(memory, from: "func keepForSaveThat(_ lines: [String], sentSince mark: Int?) {", to: "\n    }\n")
        XCTAssertEqual(count("guard wipeMark == mark else { return }", in: keep), 1, keep)
        XCTAssertEqual(count("var wipeMark: Int? { vault?.importGeneration }", in: memory), 1)
    }

    /// The skeptic's nit (fix-up): the Settings flow opens the window and undoes it through the controller, which keeps his
    /// request before the vault hides anything and puts it back before the vault's Undo (both run the import owners'
    /// hooks). What the order does is ForgetAllInterruptedHostTests'.
    func testTheSettingsFlowKeepsTheRequestOnTheOuterSideOfTheVaultsHooks() throws {
        let view = try code("UI/MemoryVaultView.swift")
        let flow = try slice(view, from: "private func startForgetAll(alsoHistory: Bool) {", to: "\n    }\n")
        XCTAssertEqual(count("forgetAll.begin(alsoHistory: alsoHistory, hide: { vault.beginForgetEverything() })", in: flow), 1, flow)
        XCTAssertEqual(count("guard opened else {", in: flow), 1, flow)
        let banner = try slice(view, from: "private func undoBanner(now: Date) -> (text: String, action: () -> Void)? {",
                               to: "\n    }\n")
        XCTAssertEqual(count("forgetAll.undo(restore: { vault.undoForgetEverything() })", in: banner), 1, banner)
        XCTAssertEqual(count("vault.beginForgetEverything()", in: view), 1, "the vault's begin only through the controller")
        XCTAssertEqual(count("vault.undoForgetEverything()", in: view), 1, "the vault's Undo only through the controller")
    }

    /// Settings › Memory › Forget everything: after the 30 s window the vault is wiped (its onWipe hooks run), every saved
    /// answer on Aster's server is deleted, and History (with the journal) only when "Also delete History" is on.
    func testTheSettingsFlowWipesTheVaultTheSavedAnswersAndHistoryWhenAsked() throws {
        let flow = try slice(try code("UI/MemoryVaultView.swift"), from: "private func startForgetAll(alsoHistory: Bool) {",
                             to: "\n    }\n")
        for step in ["hide: { vault.beginForgetEverything() }", "guard opened else {",
                     "do { try await vault.forgetEverything() } catch { failed.append(\"memory\") }",
                     "for clip in clips.items {", "do { try await clips.delete(id: clip.id) }",
                     "if alsoHistory { history.deleteAll() }"] {
            XCTAssertEqual(count(step, in: flow), 1, step)
        }
    }

    // MARK: - Wave 2 capture (C7)

    /// The phone's "To add" inbox (at most 5 captures waiting to be added, sealed, 24 h) goes at the wipe: the items in RAM
    /// and the sealed file, by name and with no key, through the vault's onWipe in AppModel+Capture's wiring, which init runs
    /// once, right after wireLeaveNow(). What the wipe does is CaptureInboxRulesTests'.
    /// C8 (the 26 Oct round): the capture run goes too, through a second hook in the same wiring: the run (a queued one, the
    /// busy queue, included), the asking card a second capture's Looking was about to park, its Undo and the write waiting
    /// for the unlock. The card's own clear (reason forget_everything) reaches the run after the hooks ran and is dropped,
    /// never parked. What the drop does is CaptureHostTests' (testForgetEverythingDropsTheCardAndTheRun).
    func testForgetEverythingDeletesTheCaptureInbox() throws {
        let wire = try slice(try code("App/AppModel+Capture.swift"), from: "func wireCapture() {", to: "\n    }\n")
        XCTAssertEqual(count("vault.onWipe.append { [weak inbox] in inbox?.wipe() }", in: wire), 1, wire)
        let initBody = try slice(try code("App/AppModel.swift"), from: "init(log: ProbeLog = .shared) {", to: "\n    }\n")
        XCTAssertEqual(count("wireCapture()", in: initBody), 1, "the hooks are registered once, at launch")
        XCTAssertEqual(count("wireLeaveNow()\n        wireCapture()", in: initBody), 1, "right after wireLeaveNow()")
        let wipe = try slice(try code("App/CaptureInbox.swift"), from: "func wipe() {", to: "\n    }\n")
        XCTAssertEqual(count("store.wipe()", in: wipe), 1, wipe)
        XCTAssertEqual(count("vault.onWipe.append { [weak self] in self?.conversation.captureForgetEverything() }", in: wire), 1, wire)
        let forget = try slice(try code("Conversation/ConversationController+Capture.swift"), from: "func captureForgetEverything() {",
                               to: "\n    }\n")
        // The c8 fix-up: the writes waiting for the unlock are their runs in RAM and their locked items in the inbox.
        for step in ["capture.run = nil", "capture.outgoing = nil", "capture.lastAdded = nil", "capture.deferredWrites = [:]",
                     "for item in capture.inbox?.items ?? [] where item.reason == .locked { capture.inbox?.dismiss(id: item.id) }",
                     "run.task?.cancel()"] {
            XCTAssertEqual(count(step, in: forget), 1, step)
        }
        let cleared = try slice(try code("Conversation/Logic/CaptureRunRules.swift"),
                                from: "static func action(reason: String, stage: CaptureCard.Stage) -> CaptureClearAction {", to: "\n    }\n")
        XCTAssertTrue(cleared.contains("if reason == \"forget_everything\" { return .drop }"), cleared)
    }
}
