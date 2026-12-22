// s1023 journal (J1-J3; docs/s1023/journal-design.md §3, §6-§8): the main-actor glue between the conversation and the
// journal's writer (`ConversationJournalStore`, Conversation/Logic). The hooks are one statement each at the event sites
// (ConversationController+Events, ToolRouter, HistoryStore); this file turns app types into plain values and enqueues.
// It never touches a file, never waits, and nothing in the conversation path reads the journal back.
//
// - The journal follows History's conversations (same id as History and MemoryArchive/<id>.bin).
// - Critique C5: "off the record" by voice off the vault path (memory off, v1) takes the journal off the record itself.
// - Critique C12: "forget this conversation" while off the record keeps the new History id off the record too.
// - Critique C9: the vault's sealed values are snapshotted at a conversation start, at the backfill and on vault changes
//   (debounced); the store computes them on its queue.
// - Session events come from a probe observer (`attach(to:)`), not from hooks in the session code.
// Nothing here is hardware-verified.

import Combine
import Foundation
import UIKit

@MainActor
final class ConversationJournal: ObservableObject {
    let store: ConversationJournalStore
    /// Conversations on this phone (the Privacy row and the Developer section). Updated by the store.
    @Published private(set) var conversationCount = 0
    /// After `conversationCount` changed: AppModel re-renders the screens that read it through `journalPrivacy`.
    var onCountChanged: (() -> Void)?
    /// `ConversationJournalPolicy.enabled` (journal on and History not Off). Deletes and forgets work regardless.
    var enabled = false {
        didSet { if enabled != oldValue { store.setEnabled(enabled) } }
    }

    /// Providers set by `AppModel+Journal` (they read the controller, the settings and the vault).
    var offRecordNow: () -> Bool = { false }
    var memoryOnVault: () -> Bool = { false }
    var headerContext: () -> JournalHeaderContext = { JournalHeaderContext() }
    var sealedSources: () -> JournalSealedSources = { JournalSealedSources() }

    /// The History conversation being journaled.
    private(set) var currentId: UUID?
    private var currentOffRecord = false
    /// Critique C12: the current conversation was deleted in this main-actor turn (its off-the-record state); a History
    /// `begin` in the same turn continues it ("forget this conversation").
    private var deletedInThisTurn: Bool?
    nonisolated(unsafe) private var observers: [NSObjectProtocol] = []
    private var vaultWatch: AnyCancellable?

    /// Under XCTest the app's own journal is never wired (critique C19): host tests make their own.
    nonisolated static var runningUnderTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    /// Documents/conversations (pulled with Documents by tools/pull_conversations.py and session_scorecard.py).
    nonisolated static var defaultDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(JournalSchema.folderName, isDirectory: true)
    }

    init(directory: URL = ConversationJournal.defaultDirectory, log: ProbeLog? = nil,
         fs: JournalFileSystem = LocalJournalFileSystem()) {
        let probe = log
        store = ConversationJournalStore(directory: directory, fs: fs, log: { ev, data in probe?.log(ev, data: data) })
        store.setCountObserver { [weak self] count in
            Task { @MainActor in
                guard let self, self.conversationCount != count else { return }
                self.conversationCount = count
                self.onCountChanged?()
            }
        }
    }

    deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }

    // MARK: Wiring

    /// Session events, server timing and the probe pointer of every record (critique C16: started from the log's
    /// current run, and its newest seq).
    func attach(to probe: ProbeLog) {
        store.setProbePosition(run: probe.currentRunId, seq: probe.tail(limit: 1).last?.seq ?? 0)
        let store = self.store
        probe.addObserver { record in
            store.observe(ev: record.ev, run: record.run, seq: record.seq, wall: record.wall, data: record.data)
        }
    }

    /// App background / terminate: fsync. Protected data back: retry lines a failed write kept.
    func observeApp() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        let store = self.store
        for name in [UIApplication.didEnterBackgroundNotification, UIApplication.willTerminateNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: nil) { _ in store.flush() })
        }
        observers.append(center.addObserver(forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil,
                                            queue: nil) { _ in store.retryPending() })
    }

    /// Critique C9: a new snapshot of the sealed values whenever the vault's notes or memos change (debounced).
    func watch(vault: MemoryVault) {
        vaultWatch = vault.$records.combineLatest(vault.$memos)
            .debounce(for: .seconds(1), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.enabled else { return }
                    self.store.updateSealedSources(self.sealedSources())
                }
            }
    }

    // MARK: History lifecycle (HistoryStore hooks)

    func historyBegan(_ id: UUID, at: Date) {
        let continues = deletedInThisTurn != nil
        let carryOff = deletedInThisTurn == true || (continues && offRecordNow())
        deletedInThisTurn = nil
        currentId = id
        currentOffRecord = carryOff
        guard enabled else { return }
        store.updateSealedSources(sealedSources())
        store.begin(id, at: at, context: headerContext(), offRecord: carryOff,
                    after: continues ? "forget_conversation" : nil)
    }

    func historyEnded(_ id: UUID, at: Date) {
        store.end(id, at: at)
        if id == currentId {
            currentId = nil
            currentOffRecord = false
        }
    }

    func historyOffRecord(_ id: UUID) {
        if id == currentId { currentOffRecord = true }
        store.offRecord(id, source: "history")
    }

    /// History delete (ids) or Clear all (nil). Always applied, even with the journal off.
    func historyDeleted(_ ids: Set<UUID>?) {
        if let current = currentId, ids?.contains(current) ?? true {
            deletedInThisTurn = currentOffRecord
            currentId = nil
            currentOffRecord = false
            Task { @MainActor [weak self] in self?.deletedInThisTurn = nil }
        }
        store.delete(ids)
    }

    /// `isPrivate` (Quality 25 Oct r3 final fix-up): the card is written private (a private turn's machine job's card).
    func historyCard(kind: String, summary: String, sent: Bool, at: Date, isPrivate: Bool = false) {
        guard enabled, currentId != nil, !currentOffRecord else { return }
        store.card(kind: kind, summary: summary, sent: sent, at: at, isPrivate: isPrivate)
    }

    func historySources(_ links: [HistorySourceLink]) {
        guard enabled, currentId != nil, !currentOffRecord else { return }
        store.sources(links.map { JournalLink(title: $0.title, url: $0.url) })
    }

    // MARK: Turns (ConversationController+Events hooks)

    /// Every transcript, side talk and late lines included (History keeps only answered ones). `current`: the line is the
    /// current turn's (else a late transcript of an earlier one); `item` nil for typed / C2 turns (critique C17).
    func wearer(_ text: String, item: String?, current: Bool, turnAddressed: Bool, answered: Bool, sideTalk: Bool, memo: Bool) {
        guard enabled, let id = currentId, !currentOffRecord else { return }
        let addressed = JournalAddressing.addressed(current: current, turnAddressed: turnAddressed,
                                                    namesAster: AddressingPolicy.containsName(text), answered: answered,
                                                    sideTalk: sideTalk)
        // Critique C5: off the vault path the controller ignores "off the record"; the journal honours it itself.
        if addressed == true, current, !memoryOnVault(), MemoryVoiceAct.isOffRecord(text) {
            currentOffRecord = true
            store.offRecord(id, source: "voice_no_vault")
            return
        }
        store.wearer(JournalWearerLine(text: text, item: item, late: !current, sideTalk: sideTalk, addressed: addressed,
                                       memo: memo))
    }

    func aster(_ text: String, response: String?, textOnly: Bool) {
        guard enabled, currentId != nil, !currentOffRecord else { return }
        store.aster(text, response: response, textOnly: textOnly)
    }

    func responseDone(id: String?, status: String?, reason: String?, origin: String, item: String?, answered: Bool,
                      sideTalk: Bool, hadAudio: Bool, calls: [RealtimeFunctionCall], replyText: String) {
        guard enabled, currentId != nil else { return }
        // Off the record nothing is written, but the response is claimed: a slow call of it never lands in a later file.
        guard !currentOffRecord else {
            store.claimResponse(id)
            return
        }
        store.response(JournalResponse(id: id, status: status, reason: reason, origin: origin, item: item, answered: answered,
                                       sideTalk: sideTalk, hadAudio: hadAudio, calls: calls.map(Self.call), replyText: replyText))
    }

    // MARK: Tools (ToolRouter hooks)

    func tool(_ call: RealtimeFunctionCall, output: JSONValue, ms: Double, muted: Bool) {
        guard enabled, currentId != nil, !currentOffRecord else { return }
        store.tool(Self.call(call), output: output, ms: ms, muted: muted)
    }

    /// Routed by call id in the store (a late result of a forgotten conversation never lands in the new one).
    func searchResult(callId: String, query: String, result: QuickSearchResult) {
        guard enabled else { return }
        store.result(callId: callId, query: query, result: result)
    }

    /// Quality 25 Oct r3 follow-up: the calls whose results a response the router asked for delivers (the store makes
    /// a delivery of a private turn's result private too).
    func responseDelivers(_ id: String, calls: [String]) {
        guard enabled else { return }
        store.delivers(response: id, calls: calls)
    }

    /// Quality 25 Oct r3 final fix-up (the final skeptic's should-fix 1): a call of the current conversation that is
    /// private though no turn of it made it so here: a private machine job made again, whose board line is no call of
    /// the model's (ConversationController.handsNotePrivateCall). Its result, its card and source links and the reply
    /// that delivers it are private as they land.
    func notePrivateCall(_ callId: String) {
        guard enabled, currentId != nil, !currentOffRecord else { return }
        store.notePrivateCall(callId)
    }

    private static func call(_ c: RealtimeFunctionCall) -> JournalCall {
        JournalCall(name: c.name, callId: c.callId, responseId: c.responseId, arguments: c.arguments,
                    isComplete: c.isComplete, itemStatus: c.itemStatus)
    }

    // MARK: Memory (vault hooks; applied even with the journal off)

    func forgetNote(_ record: MemoryRecord) { store.forgetNote(record.text) }
    func undoForgetNote(_ record: MemoryRecord) { store.undoForgetNote(record.text) }

    // MARK: Backfill (J3) and maintenance

    /// The archive is open (decrypted in RAM): its conversations and History's are written once. Values are copied here;
    /// the History records are mapped on the store's queue.
    func backfill(archive: MemoryTranscriptArchive?, history: HistoryStore) {
        guard enabled else { return }
        // History not read yet (a launch before the first unlock): an empty copy would finish the pass for good.
        guard history.block != .readFailed else { return }
        let transcripts = archive?.state == .ready ? archive?.transcripts : nil
        let offRecord = archive?.meta.offRecord ?? []
        let shapes = archive?.forgottenShapes ?? []
        let records = history.conversations
        let current = history.currentId
        // The pass follows the vault's unlock at once, before the debounced snapshot: it masks with the vault as it is.
        store.updateSealedSources(sealedSources())
        store.backfill(archiveAvailable: transcripts != nil, context: headerContext()) {
            JournalBackfill.Source(archive: transcripts, archiveOffRecord: offRecord, forgottenShapes: shapes,
                                   history: records.map(Self.backfillConversation), currentId: current)
        }
    }

    nonisolated static func backfillConversation(_ r: ConversationRecord) -> JournalBackfill.HistoryConversation {
        JournalBackfill.HistoryConversation(
            id: r.id, startedAt: r.startedAt, endedAt: r.endedAt, topic: r.topic,
            lines: r.lines.map { .init(you: $0.speaker == .you, text: $0.text, at: $0.at, addressed: $0.addressed) },
            cards: r.cards.map { .init(kind: $0.kind, summary: $0.summary, sent: $0.sent, at: $0.at) },
            sources: r.sources.map { JournalLink(title: $0.title, url: $0.url) })
    }

    /// Developer › "Delete the conversation journal".
    func deleteAll() {
        currentId = nil
        currentOffRecord = false
        store.deleteEverything()
    }

    // MARK: Header

    /// The build and device blocks of a header (the settings block comes from `headerContext`'s provider).
    static func buildFields() -> JournalFields {
        let info = Bundle.main.infoDictionary ?? [:]
        let probe = ProbeBuildInfo.headerFields()
        return ["uuid": probe["buildUUID"].map { .string($0) } ?? .null, "date": probe["buildDate"].map { .string($0) } ?? .null,
                "version": .string(info["CFBundleShortVersionString"] as? String ?? "?"),
                "number": .string(info["CFBundleVersion"] as? String ?? "?")]
    }

    static func deviceFields() -> JournalFields {
        ["model": .string(ProbeDeviceInfo.machine()), "os": .string(UIDevice.current.systemVersion)]
    }
}
