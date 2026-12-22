// Wave 2 capture C7 (docs/wave2/capture-design.md §2.8 with its Critique M12; the build plan's C7): the phone's "To add"
// inbox, for the app. Owner: capture. App-only (the Keychain).
//
// One per app, made by AppModel.wireCapture() and handed to C8's capture run with the other services; the Home "To add"
// list (C9) shows `items`. The rules and the sealed file are App/Logic/CaptureInboxRules.swift's (CaptureInboxStore, tested
// hostless): at most 5 items, newest first, 24 h, one re-offer of the newest within 10 min; sealed under a key derived
// from the memory master key (the Keychain item, as the lens text log does) in Application Support/CaptureInbox, protected
// until the first unlock and never in a device backup; RAM only while the key cannot be read, and always for
// off-the-record items. Text fields only: never a photo or a thumbnail.
// Memory off leaves it as it is (design §8: everything but the memory note works): Memory off (MemoryVault.lockDown) locks
// the stores but keeps the master key and every file, so the inbox goes on sealing and reading; with no master key yet,
// its first sealed write mints one through KeychainMemoryKeyStore.loadOrCreateMasterKey(), as the lens text log does.
// Forget everything (`vault.onWipe`) deletes it by name, with no key; a master key change (`vault.onKeyChanged`) seals it
// again. Logs counts, reasons and codes only (`capture_inbox`): never a title, a place, a date or a time.
// Nothing adds to it yet (C8). Nothing here is hardware-verified.

import Combine
import Foundation

@MainActor
final class CaptureInbox: ObservableObject {
    /// Newest first, off-the-record items included (they live in RAM only).
    @Published private(set) var items: [CaptureInboxItem] = []
    private let store: CaptureInboxStore
    private let log: ProbeLog
    private let now: () -> Date
    /// The file state last logged, so a quiet refresh logs only a change. It starts as `.empty`, so a launch with nothing
    /// waiting (Add from camera off: nothing is ever parked) logs nothing.
    private var loggedFile: CaptureInboxStore.FileState = .empty

    init(directory: URL? = CaptureInboxStore.defaultDirectory,
         masterKey: @escaping () throws -> Data = { try KeychainMemoryKeyStore().loadOrCreateMasterKey() },
         log: ProbeLog = .shared, now: @escaping () -> Date = { Date() }) {
        self.store = CaptureInboxStore(directory: directory, masterKey: masterKey)
        self.log = log
        self.now = now
    }

    /// Reads the sealed file once it can, drops what is past 24 h and writes what the file is behind on (the launch; C9's
    /// Home list when it appears).
    func refresh() {
        store.refresh(now: now())
        publish("refresh", quiet: true)
    }

    /// C8: a capture the lens could not take, or that ran out, waits here.
    func add(_ item: CaptureInboxItem) {
        let gone = store.add(item, now: now())
        publish("add", ["reason": .string(item.reason.rawValue), "want": .string(item.want.rawValue),
                        "events": .int(item.events.count), "off_record": .bool(item.offRecord), "dropped": .int(gone.count)])
    }

    /// Dismiss on the phone, or Cancel on a card offered again: it goes. false when it was not here.
    @discardableResult
    func dismiss(id: String) -> Bool {
        let found = store.remove(id: id, now: now()) != nil
        publish("dismiss", ["found": .bool(found)])
        return found
    }

    /// Taken out to be added (from the phone, or a pinch on the card offered again).
    func take(id: String) -> CaptureInboxItem? {
        let item = store.remove(id: id, now: now())
        publish("take", ["found": .bool(item != nil)])
        return item
    }

    /// The c8 fix-up: their conversation went off the record: these items wait in RAM only from now on.
    @discardableResult
    func markOffRecord(ids: Set<String>) -> Int {
        let changed = store.markOffRecord(ids: ids, now: now())
        publish("off_record", ["changed": .int(changed)])
        return changed
    }

    /// Critique M12: the newest item, if it may come back on the lens now (C8 asks at a display wake or a don).
    func reofferCandidate() -> CaptureInboxItem? {
        let item = store.reofferCandidate(now: now())
        publish("refresh", quiet: true)
        return item
    }

    /// It went up on the lens again: never again, and nothing older either.
    func markReoffered(id: String) {
        store.markReoffered(id: id, now: now())
        publish("reoffered")
    }

    /// Forget everything: the items and the sealed file, by name, with no key.
    func wipe() {
        store.wipe()
        publish("wiped")
    }

    /// The memory master key changed: the items are sealed again under the new key.
    func rekey() {
        store.rekey(now: now())
        publish("rekeyed")
    }

    private func publish(_ op: String, quiet: Bool = false, _ extra: [String: JSONValue] = [:]) {
        let changed = items != store.items
        if changed { items = store.items }
        if quiet, !changed, loggedFile == store.file { return }
        loggedFile = store.file
        var data: [String: JSONValue] = ["op": .string(op), "count": .int(store.items.count),
                                         "kept": .int(store.book.persistable.count), "file": .string(store.file.rawValue)]
        data.merge(extra) { _, new in new }
        log.log("capture_inbox", data: data)
    }
}
