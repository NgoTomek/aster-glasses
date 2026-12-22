// Wave 2 capture C7 (docs/wave2/capture-design.md §2.8 and §2.9 with its Critique M12; the build plan's C7): the phone's
// "To add" inbox, as rules and one sealed file.
//
// PURE FILE (Foundation + CryptoKit; the key is injected; compiled into AsterPocketTests). App/CaptureInbox.swift owns the
// app's one store (Application Support/CaptureInbox, the Keychain's memory master key) and publishes its items. Nothing
// adds to it before C8's capture run.
//
// - What waits here: a capture whose card ran out (expired), that a newer capture or card took the lens from
//   (superseded), that a new topic left (new_topic), whose result the lens could not take (lens_off), whose conversation
//   ended while the photo was read (no_conversation), that needs Calendar or Reminders access first (permission), or whose
//   save failed with nothing written (write_failed, the c8 fix-up). And (the c8 fix-up, critique M11) a write his pinch
//   approved while the phone was locked (locked), with the identifiers its locked saves returned, until the unlock writes
//   it: kept in the file so a relaunch keeps it; Dismiss on the phone cancels it.
//   Cancel discards, so a cancelled card never comes here; Dismiss on the phone, or Cancel on a card offered again,
//   takes one out.
// - At most CaptureTiming.inboxMax (5) items, newest first, each kept CaptureTiming.inboxTTL (24 h) from when it was
//   parked; when a sixth arrives the oldest goes. Swept at every change and every read.
// - Critique M12 (CAP-3: once on the lens): offered again once, and only the newest item, when it was parked within
//   CaptureTiming.reofferWindow (10 min) for an expired, parked or lens-off reason (never a permission item, which waits
//   for the permission, nor a failed write, which waits for a try on the phone), and only when it is newer than every
//   item offered before: an older one never comes back after a
//   newer one did. Once is per capture: one offered again never comes back, however it waits here again (its card ran
//   out again, or the lens went, and it is parked again under its id; or it was taken out to be added and came back).
//   Its item keeps the mark (in the file too), and the book remembers the ids it offered again, in RAM, the newest
//   CaptureInboxBook.reofferedIdsMax. A capture parked again replaces its item and counts its 24 h and its place from the
//   new park.
// - Text fields only: titles, places, days, minutes, hedges, codes. Never a photo, a thumbnail or the read's own text.
// - Sealed: one file, AES-GCM (CryptoKit) under a key derived with HKDF-SHA256 (own label) from the memory master key, as
//   Probe/LensTextLog.swift does; file protection completeUntilFirstUserAuthentication, excluded from device backups.
//   While the key cannot be read (before the first unlock since boot), the inbox is RAM only: a file it has not read yet is
//   never written over, and it is read, and what RAM gathered meanwhile sealed with it, at the next change or refresh
//   once the key is there. Off-the-record items stay in RAM, always; so do the items of a conversation that went off the
//   record after they were parked (the c8 fix-up's `markOffRecord`: going off the record covers the whole conversation).
// - Memory off leaves the inbox as it is (design §8: everything but the memory note works). Memory off
//   (MemoryVault.lockDown) locks the stores but keeps the master key and every file, so the inbox goes on sealing and
//   reading under it; with no master key yet, the app's first sealed write mints one (its key closure is
//   KeychainMemoryKeyStore.loadOrCreateMasterKey, as the lens text log's is). Off-the-record items stay in RAM either way.
// - Forget everything deletes the file by name, with no key (the master key it came from is already destroyed), and the
//   items in RAM. A master key change (a restore adopted the iCloud Keychain copy) seals the items again under the new key.
// Nothing here logs, and nothing here is hardware-verified.

import CryptoKit
import Foundation

// C1-C3's enums in the sealed file, by their raw values (the standard library's RawRepresentable coding).
extension CaptureWant: Codable {}
extension CaptureKind: Codable {}
extension CaptureHedge: Codable {}

// MARK: - The item

/// Why a capture waits on the phone (design §7: `capture_pending.reason`).
enum CaptureInboxReason: String, Codable, Sendable, CaseIterable {
    /// Its Add or pick card ran out (CaptureTiming.confirmSeconds).
    case expired
    /// A newer capture or card took the lens while it waited for his pinch.
    case superseded
    /// He went on to a new topic.
    case newTopic = "new_topic"
    /// The lens was off, hidden or on a call screen when the result was ready (after M12's hold).
    case lensOff = "lens_off"
    /// The conversation ended while the photo was read.
    case noConversation = "no_conversation"
    /// Calendar or Reminders access is needed first (the generic notice; the Home list).
    case permission
    /// The c8 fix-up: the save failed with nothing written (EventKit refused it): it waits for a try on the phone ("Couldn't
    /// add it · Try again on your phone"), never shown as a permission item.
    case writeFailed = "write_failed"
    /// Critique M11 (the c8 fix-up): his pinch approved it while the phone was locked ("Adds when you unlock"): it waits
    /// here, sealed with the identifiers its locked saves returned, until the next unlock or Aster's next activation writes
    /// it (C8's captureUnlocked). It is decided.
    case locked

    /// Critique M12: the lens may offer it once more. A permission item waits for the permission instead, a failed write
    /// for a try on the phone, and a locked one (decided) for the unlock.
    var reofferable: Bool { self != .permission && self != .writeFailed && self != .locked }
}

/// One resolved event as the inbox keeps it: C3's CaptureEvent without the reader's order.
struct CaptureInboxEvent: Codable, Equatable, Sendable {
    var title: String
    var kind: CaptureKind
    /// "YYYY-MM-DD"; nil = no date (an undated reminder).
    var day: String?
    /// Minutes after midnight.
    var start: Int?
    var end: Int?
    var endNextDay: Bool
    var place: String?
    var hedges: [CaptureHedge]
    var passed: Bool
    var relativeWord: String?
    var until: Int?
    /// C11: his words (nil: a photo).
    var source: CaptureSource?

    enum CodingKeys: String, CodingKey {
        case title, kind, day, start, end, place, hedges, passed, until, source
        case endNextDay = "end_next_day"
        case relativeWord = "relative_word"
    }

    init(_ event: CaptureEvent) {
        title = event.title
        kind = event.kind
        day = event.day?.iso
        start = event.start
        end = event.end
        endNextDay = event.endNextDay
        place = event.place
        hedges = event.hedges
        passed = event.passed
        relativeWord = event.relativeWord
        until = event.until
        // C11: only his words are written (a photo's item keeps today's keys).
        source = event.source == .words ? .words : nil
    }

    /// Back to C3's event, `index` its place in the item.
    func event(index: Int) -> CaptureEvent {
        CaptureEvent(index: index, title: title, kind: kind, day: LocalDay(iso: day), start: start, end: end,
                     endNextDay: endNextDay, place: place, hedges: hedges, passed: passed, relativeWord: relativeWord,
                     until: until, source: source ?? .camera)
    }
}

/// One capture waiting on the phone: what it found and why it waits. Text fields only.
struct CaptureInboxItem: Codable, Equatable, Sendable, Identifiable {
    /// The capture run's id (`e_…`).
    var id: String
    var want: CaptureWant
    var reason: CaptureInboxReason
    /// When it was parked: its 24 h and the 10 min re-offer count from here.
    var parkedAt: Date
    /// The events the card showed (one, or the pick card's two or three), in their order.
    var events: [CaptureInboxEvent]
    /// Further dated items the reader saw (the pick card's "+N more").
    var more: Int
    /// Off the record: RAM only, never sealed into the file.
    var offRecord: Bool
    /// Offered once more on the lens already (critique M12).
    var reoffered: Bool
    /// A locked item (the c8 fix-up, critique M11): the identifier each event's locked save returned, in their order (nil:
    /// none), looked up first at the unlock so nothing is written twice. Opaque EventKit identifiers; nil (and left out of
    /// the file) for every other item.
    var identifiers: [String?]?

    enum CodingKeys: String, CodingKey {
        case id, want, reason, events, more, reoffered, identifiers
        case parkedAt = "parked_at"
        case offRecord = "off_record"
    }

    init(id: String, want: CaptureWant, reason: CaptureInboxReason, parkedAt: Date, events: [CaptureEvent], more: Int = 0,
         offRecord: Bool = false, identifiers: [String?]? = nil) {
        self.id = id
        self.want = want
        self.reason = reason
        self.parkedAt = parkedAt
        self.events = events.map { CaptureInboxEvent($0) }
        self.more = more
        self.offRecord = offRecord
        self.reoffered = false
        self.identifiers = identifiers
    }

    /// The events as C3's, ready for the card and the write plan.
    var captureEvents: [CaptureEvent] { events.enumerated().map { $0.element.event(index: $0.offset) } }
}

// MARK: - The rules

/// The inbox's items in RAM: newest first, at most 5, 24 h, one re-offer.
struct CaptureInboxBook: Equatable, Sendable {
    static let maxItems = CaptureTiming.inboxMax
    static let lifetime = CaptureTiming.inboxTTL
    static let reofferWindow = CaptureTiming.reofferWindow
    /// How many offered-again capture ids the book remembers (RAM only; a capture still here keeps its own mark).
    static let reofferedIdsMax = 16

    private(set) var items: [CaptureInboxItem] = []
    /// The newest park time offered again so far: nothing parked at or before it is offered again (M12: once).
    private(set) var reofferedThrough: Date?
    /// The capture ids offered again (or read with the mark), newest last: one of them parked again is never offered
    /// again, even after it was taken out (M12: once per capture). RAM only: the file keeps each item's own mark.
    private(set) var reofferedIds: [String] = []

    init() {}

    /// Items in any order (the file's): newest first and capped. Nothing is swept without a clock.
    init(items: [CaptureInboxItem], reofferedThrough: Date? = nil) {
        self.reofferedThrough = reofferedThrough
        for item in items.reversed() { insert(item) }
        trim()
    }

    /// What the file may hold: every item but the off-the-record ones.
    var persistable: [CaptureInboxItem] { items.filter { !$0.offRecord } }

    /// Parks one capture (or replaces its item, by id: a capture offered again stays offered), then drops what is past
    /// 24 h and keeps the newest 5. Returns the ids that left.
    @discardableResult
    mutating func add(_ item: CaptureInboxItem, now: Date) -> [String] {
        insert(item)
        return sweep(now: now) + trim()
    }

    /// Takes one out (Dismiss, Cancel on a card offered again, an add from the phone).
    @discardableResult
    mutating func remove(id: String) -> CaptureInboxItem? {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return nil }
        return items.remove(at: index)
    }

    /// The c8 fix-up: the conversation these items came from went off the record (it covers the whole conversation), so
    /// they wait in RAM only from now on. One-way. Returns how many changed.
    @discardableResult
    mutating func markOffRecord(ids: Set<String>) -> Int {
        var changed = 0
        for index in items.indices where ids.contains(items[index].id) && !items[index].offRecord {
            items[index].offRecord = true
            changed += 1
        }
        return changed
    }

    /// Drops every item parked 24 h ago or more. Returns their ids.
    @discardableResult
    mutating func sweep(now: Date) -> [String] {
        let gone = items.filter { now.timeIntervalSince($0.parkedAt) >= Self.lifetime }.map(\.id)
        if !gone.isEmpty { items.removeAll { now.timeIntervalSince($0.parkedAt) >= Self.lifetime } }
        return gone
    }

    /// Critique M12: the newest item, when it may come back on the lens now; nil otherwise (never an older one).
    func reofferCandidate(now: Date) -> CaptureInboxItem? {
        guard let newest = items.first, newest.reason.reofferable, !newest.reoffered,
              now.timeIntervalSince(newest.parkedAt) <= Self.reofferWindow else { return nil }
        if let through = reofferedThrough, newest.parkedAt <= through { return nil }
        return newest
    }

    /// It went up on the lens again: never again (parked again or not), and nothing parked before it either.
    @discardableResult
    mutating func markReoffered(id: String) -> Bool {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return false }
        items[index].reoffered = true
        let at = items[index].parkedAt
        reofferedThrough = max(reofferedThrough ?? at, at)
        rememberReoffered(id)
        return true
    }

    /// The file's items under what RAM holds (RAM wins on an id, though never over the file's offered-again mark), newest
    /// first, swept and capped.
    mutating func merge(_ stored: CaptureInboxBook, now: Date) {
        let ram = items
        for id in stored.reofferedIds where !reofferedIds.contains(id) { rememberReoffered(id) }
        items = []
        for item in stored.items.reversed() { insert(item) }
        for item in ram.reversed() { insert(item) }
        reofferedThrough = [reofferedThrough, stored.reofferedThrough].compactMap { $0 }.max()
        sweep(now: now)
        trim()
    }

    mutating func removeAll() {
        items = []
        reofferedThrough = nil
        reofferedIds = []
    }

    /// By park time, newest first; on a tie the one inserted last comes first. A capture offered again stays offered
    /// (critique M12: once per capture): the item it replaces was, or its id is one this book offered again.
    private mutating func insert(_ item: CaptureInboxItem) {
        var item = item
        if item.reoffered || reofferedIds.contains(item.id) || items.contains(where: { $0.id == item.id && $0.reoffered }) {
            item.reoffered = true
            rememberReoffered(item.id)
        }
        items.removeAll { $0.id == item.id }
        let index = items.firstIndex { $0.parkedAt <= item.parkedAt } ?? items.count
        items.insert(item, at: index)
    }

    /// Newest last, at most `reofferedIdsMax`.
    private mutating func rememberReoffered(_ id: String) {
        reofferedIds.removeAll { $0 == id }
        reofferedIds.append(id)
        if reofferedIds.count > Self.reofferedIdsMax { reofferedIds.removeFirst(reofferedIds.count - Self.reofferedIdsMax) }
    }

    @discardableResult
    private mutating func trim() -> [String] {
        guard items.count > Self.maxItems else { return [] }
        let gone = items[Self.maxItems...].map(\.id)
        items.removeLast(items.count - Self.maxItems)
        return gone
    }
}

// MARK: - The sealed file

/// The inbox's one file (the LensTextLog pattern): AES-GCM under an HKDF key from the memory master key.
enum CaptureInboxSeal {
    /// HKDF's label: the inbox's own key (never the master key itself, nor another store's).
    static let keyInfo = Data("aster.capture.inbox.v1".utf8)
    /// Every file of the inbox starts with this (Forget everything deletes by it).
    static let filePrefix = "capture-inbox"
    static let fileName = filePrefix + ".v1.sealed"
    static let version = 1

    static func deriveKey(masterKey: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: masterKey), info: keyInfo, outputByteCount: 32)
    }

    /// The book's items (off-the-record ones left out) and its re-offer mark, sealed. nil when it could not be sealed.
    static func seal(_ book: CaptureInboxBook, key: SymmetricKey) -> Data? {
        let envelope = Envelope(v: version, items: book.persistable, reofferedThrough: book.reofferedThrough)
        guard let plain = try? JSONEncoder().encode(envelope), let box = try? AES.GCM.seal(plain, using: key) else { return nil }
        return box.combined
    }

    /// nil when it does not open: another key, damaged, or another version.
    static func open(_ data: Data, key: SymmetricKey) -> CaptureInboxBook? {
        guard let box = try? AES.GCM.SealedBox(combined: data), let plain = try? AES.GCM.open(box, using: key),
              let envelope = try? JSONDecoder().decode(Envelope.self, from: plain), envelope.v == version else { return nil }
        return CaptureInboxBook(items: envelope.items.filter { !$0.offRecord }, reofferedThrough: envelope.reofferedThrough)
    }

    private struct Envelope: Codable {
        var v: Int
        var items: [CaptureInboxItem]
        var reofferedThrough: Date?

        enum CodingKeys: String, CodingKey {
            case v, items
            case reofferedThrough = "reoffered_through"
        }
    }
}

// MARK: - The store

/// The inbox: its items in RAM (the book) and its sealed file. The app has one (App/CaptureInbox.swift).
final class CaptureInboxStore {
    /// The file's state after the last read or write (the app logs it as a code).
    enum FileState: String, Equatable, Sendable {
        /// Not read yet.
        case unread
        /// Nothing on disk: nothing to keep.
        case empty
        /// Read, or written, under the current key.
        case sealed
        /// The master key could not be read (before the first unlock since boot): RAM only for now.
        case noKey = "no_key"
        /// The file could not be read or written (file protection before the first unlock, a full disk).
        case unavailable
        /// The file did not open with this key (another key, or damaged): written over at the next change.
        case unreadable
    }

    /// The file's protection class (the folder's too): readable once the phone was unlocked after boot.
    static let protection = FileProtectionType.completeUntilFirstUserAuthentication
    static let writeOptions: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]

    let directory: URL?
    private(set) var book = CaptureInboxBook()
    private(set) var file: FileState = .unread
    /// The file was read (or found missing). Until then nothing is written over it.
    private(set) var fileRead = false
    /// RAM holds a change the file does not have yet (no key, or a write that failed).
    private(set) var dirty = false
    private let masterKey: () throws -> Data
    private var key: SymmetricKey?

    /// `masterKey`: the memory master key (the app's Keychain item); it throws while the key cannot be read.
    init(directory: URL?, masterKey: @escaping () throws -> Data) {
        self.directory = directory
        self.masterKey = masterKey
    }

    /// Application Support/CaptureInbox.
    static var defaultDirectory: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("CaptureInbox", isDirectory: true)
    }

    var items: [CaptureInboxItem] { book.items }
    var fileURL: URL? { directory?.appendingPathComponent(CaptureInboxSeal.fileName) }

    // MARK: Changes

    /// Reads the file once it can (the launch, then every call until it could), drops what is past 24 h, and writes what
    /// RAM holds when the file is behind.
    func refresh(now: Date) {
        readIfNeeded(now: now)
        if !book.sweep(now: now).isEmpty { dirty = true }
        if dirty { write() }
    }

    /// Parks one capture. Returns the ids that left to make room (or were past 24 h).
    @discardableResult
    func add(_ item: CaptureInboxItem, now: Date) -> [String] {
        readIfNeeded(now: now)
        let gone = book.add(item, now: now)
        dirty = true
        refresh(now: now)
        return gone
    }

    /// Takes one out: Dismiss, Cancel on a card offered again, or an add from the phone. nil when it is not here.
    @discardableResult
    func remove(id: String, now: Date) -> CaptureInboxItem? {
        readIfNeeded(now: now)
        let item = book.remove(id: id)
        if item != nil { dirty = true }
        refresh(now: now)
        return item
    }

    /// The c8 fix-up: these items' conversation went off the record: RAM only from now on (the file is written again
    /// without them). Returns how many changed.
    @discardableResult
    func markOffRecord(ids: Set<String>, now: Date) -> Int {
        readIfNeeded(now: now)
        let changed = book.markOffRecord(ids: ids)
        if changed > 0 { dirty = true }
        refresh(now: now)
        return changed
    }

    /// Critique M12: the item to offer once more on the lens, if any.
    func reofferCandidate(now: Date) -> CaptureInboxItem? {
        refresh(now: now)
        return book.reofferCandidate(now: now)
    }

    /// It went up on the lens again: never again, and nothing older either.
    func markReoffered(id: String, now: Date) {
        readIfNeeded(now: now)
        if book.markReoffered(id: id) { dirty = true }
        refresh(now: now)
    }

    /// Forget everything: the items in RAM, the derived key and the file, by name, with no key.
    func wipe() {
        book.removeAll()
        key = nil
        if let directory { Self.deleteFiles(in: directory) }
        fileRead = true
        dirty = false
        file = .empty
    }

    /// The memory master key changed: what RAM holds is sealed again under the new one.
    func rekey(now: Date) {
        key = nil
        if fileRead { dirty = true }
        refresh(now: now)
    }

    /// Deletes the inbox's files in `directory` by name (no key needed); anything else there stays.
    static func deleteFiles(in directory: URL) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names where name.hasPrefix(CaptureInboxSeal.filePrefix) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    // MARK: File

    private func currentKey() -> SymmetricKey? {
        if let key { return key }
        guard let master = try? masterKey(), master.count == 32 else { return nil }
        let derived = CaptureInboxSeal.deriveKey(masterKey: master)
        key = derived
        return derived
    }

    private func readIfNeeded(now: Date) {
        guard !fileRead else { return }
        guard let url = fileURL, FileManager.default.fileExists(atPath: url.path) else {
            fileRead = true
            file = .empty
            return
        }
        guard let key = currentKey() else {
            file = .noKey
            return
        }
        guard let data = try? Data(contentsOf: url) else {
            file = .unavailable
            return
        }
        fileRead = true
        guard let stored = CaptureInboxSeal.open(data, key: key) else {
            file = .unreadable
            dirty = true
            return
        }
        book.merge(stored, now: now)
        file = .sealed
        if book.persistable != stored.items || book.reofferedThrough != stored.reofferedThrough { dirty = true }
    }

    private func write() {
        guard let directory, let url = fileURL else {
            dirty = false   // no folder: RAM only
            return
        }
        guard fileRead else { return }   // never over a file not read yet: it stays dirty
        guard !book.persistable.isEmpty else {
            Self.deleteFiles(in: directory)
            dirty = false
            file = .empty
            return
        }
        guard let key = currentKey() else {
            file = .noKey   // RAM only until the key is there
            return
        }
        guard Self.ensureDirectory(directory), let sealed = CaptureInboxSeal.seal(book, key: key) else {
            file = .unavailable
            return
        }
        do {
            try sealed.write(to: url, options: Self.writeOptions)
            dirty = false
            file = .sealed
        } catch {
            file = .unavailable
        }
    }

    private static func ensureDirectory(_ directory: URL) -> Bool {
        let fm = FileManager.default
        if fm.fileExists(atPath: directory.path) { return true }
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.protectionKey: protection])
            var folder = directory
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? folder.setResourceValues(values)
            return true
        } catch {
            return false
        }
    }
}
