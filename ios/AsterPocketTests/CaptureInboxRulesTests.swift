// Wave 2 capture C7 (docs/wave2/capture-design.md §2.8-§2.9 with its Critique M12; the build plan's C7 tests_first): the
// phone's "To add" inbox. Hostless: CaptureInboxRules.swift is pure (Foundation + CryptoKit, the key injected); the app's
// CaptureInbox only publishes its items and supplies the Keychain's memory master key. "Now" is Sat 24 Oct 2026 14:02 BST.
// Synthetic captures and synthetic keys only; every file lives in a fresh temporary folder the test removes. Nothing here
// is hardware-verified.

import CryptoKit
import XCTest

final class CaptureInboxRulesTests: XCTestCase {
    private let zone = TimeZone(identifier: "Europe/London")!
    /// Sat 24 Oct 2026 14:02 BST.
    private var now: Date { LocalDay(year: 2026, month: 10, day: 24).at(hour: 14, minute: 2, in: zone) }
    /// Synthetic 32-byte "memory master keys" (never a real key).
    private let master = Data((0..<32).map { UInt8($0) })
    private let otherMaster = Data((0..<32).map { UInt8(200 - $0) })
    private var folders: [URL] = []

    private struct NoKey: Error {}

    /// A master key that can be missing (before the first unlock) and come back.
    private final class KeyBox {
        var master: Data?
        init(_ master: Data?) { self.master = master }
    }

    override func tearDown() {
        for folder in folders { try? FileManager.default.removeItem(at: folder) }
        folders = []
        super.tearDown()
    }

    private func folder() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("capture-inbox-test-\(UUID().uuidString)",
                                                                               isDirectory: true)
        folders.append(url)
        return url
    }

    private func store(_ folder: URL, _ box: KeyBox) -> CaptureInboxStore {
        CaptureInboxStore(directory: folder, masterKey: {
            guard let master = box.master else { throw NoKey() }
            return master
        })
    }

    private func file(_ folder: URL) -> URL { folder.appendingPathComponent(CaptureInboxSeal.fileName) }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    private func event(_ title: String = "Northbridge Hackathon", place: String? = "Shoreditch Town Hall",
                       day: LocalDay? = LocalDay(year: 2026, month: 10, day: 31), start: Int? = 600, end: Int? = 1080,
                       hedges: [CaptureHedge] = []) -> CaptureEvent {
        CaptureEvent(index: 0, title: title, kind: .event, day: day, start: start, end: end, place: place, hedges: hedges)
    }

    private func item(_ id: String, _ reason: CaptureInboxReason = .expired, minutesAgo: Double = 0, offRecord: Bool = false,
                      want: CaptureWant = .calendar, events: [CaptureEvent]? = nil) -> CaptureInboxItem {
        CaptureInboxItem(id: id, want: want, reason: reason, parkedAt: now.addingTimeInterval(-minutesAgo * 60),
                         events: events ?? [event()], offRecord: offRecord)
    }

    // MARK: - At most 5, 24 h, newest first

    func testCapAndTTL() {
        XCTAssertEqual(CaptureInboxBook.maxItems, 5)
        XCTAssertEqual(CaptureInboxBook.lifetime, 86_400)
        var book = CaptureInboxBook()
        // Six in a row: newest first, and the oldest goes to keep five.
        for n in 0..<6 { book.add(item("e_\(n)", minutesAgo: Double(60 - n * 10)), now: now) }
        XCTAssertEqual(book.items.map(\.id), ["e_5", "e_4", "e_3", "e_2", "e_1"])
        // One parked earlier lands by its time, and the oldest still goes.
        XCTAssertEqual(book.add(item("e_late", minutesAgo: 35), now: now), ["e_1"])
        XCTAssertEqual(book.items.map(\.id), ["e_5", "e_4", "e_3", "e_late", "e_2"])
        // The same capture again replaces its item (one per capture).
        XCTAssertEqual(book.add(item("e_3", .lensOff, minutesAgo: 1), now: now), [])
        XCTAssertEqual(book.items.map(\.id), ["e_3", "e_5", "e_4", "e_late", "e_2"])
        XCTAssertEqual(book.items.first?.reason, .lensOff)
        // 24 h from when it was parked: kept a second before, gone at 24 h.
        var day = CaptureInboxBook()
        day.add(item("e_old", minutesAgo: 24 * 60 - 1), now: now)
        day.add(item("e_new"), now: now)
        XCTAssertEqual(day.items.map(\.id), ["e_new", "e_old"])
        XCTAssertEqual(day.sweep(now: now.addingTimeInterval(59)), [])
        XCTAssertEqual(day.sweep(now: now.addingTimeInterval(60)), ["e_old"])
        XCTAssertEqual(day.items.map(\.id), ["e_new"])
        XCTAssertEqual(day.add(item("e_stale", minutesAgo: 24 * 60), now: now), ["e_stale"], "never in once past 24 h")
        XCTAssertEqual(day.items.map(\.id), ["e_new"])
        // The store keeps the same rules, and what its file kept past 24 h is gone when it is read again.
        let dir = folder()
        let first = store(dir, KeyBox(master))
        for n in 0..<7 { first.add(item("e_s\(n)", minutesAgo: Double(70 - n * 10)), now: now) }
        XCTAssertEqual(first.items.map(\.id), ["e_s6", "e_s5", "e_s4", "e_s3", "e_s2"])
        let later = store(dir, KeyBox(master))
        later.refresh(now: now.addingTimeInterval(86_400 - 25 * 60))
        XCTAssertEqual(later.items.map(\.id), ["e_s6", "e_s5"], "the ones parked 30 min or more before now are past 24 h")
        let reread = store(dir, KeyBox(master))
        reread.refresh(now: now)
        XCTAssertEqual(reread.items.map(\.id), ["e_s6", "e_s5"], "and the file was written without them")
    }

    // MARK: - Sealed, and kept across a relaunch (critique M12)

    func testInboxSurvivesRelaunch() throws {
        let dir = folder()
        let before = store(dir, KeyBox(master))
        var talk = event("Fire safety talk", place: nil, day: LocalDay(year: 2026, month: 11, day: 2), start: 570, end: nil,
                         hedges: [.timeUnclear, .endMissing])
        talk.relativeWord = "Monday"
        var pick = item("e_two", .superseded, minutesAgo: 3, events: [event(), talk])
        pick.more = 2
        before.add(item("e_one", .lensOff, minutesAgo: 8, want: .reminder), now: now)
        before.add(pick, now: now)
        XCTAssertTrue(exists(file(dir)))
        // A relaunch: a new store over the same folder and key has nothing until it reads the file, then the same items.
        let after = store(dir, KeyBox(master))
        XCTAssertEqual(after.items, [])
        after.refresh(now: now.addingTimeInterval(60))
        XCTAssertEqual(after.items, before.items)
        XCTAssertEqual(after.items.map(\.id), ["e_two", "e_one"])
        // The events come back as C3's events, in order, ready for the card and the write plan.
        talk.index = 1
        XCTAssertEqual(after.items.first?.captureEvents, [event(), talk])
        XCTAssertEqual(after.items.first?.more, 2)
        XCTAssertEqual(after.items.first?.reason, .superseded)
        XCTAssertEqual(after.items.last?.want, .reminder)
        XCTAssertEqual(after.items.last?.reason, .lensOff)
        // What changes after the relaunch is kept too: a re-offer and a dismiss.
        after.markReoffered(id: "e_two", now: now.addingTimeInterval(60))
        XCTAssertEqual(after.remove(id: "e_one", now: now.addingTimeInterval(60))?.id, "e_one")
        let third = store(dir, KeyBox(master))
        third.refresh(now: now.addingTimeInterval(120))
        XCTAssertEqual(third.items.map(\.id), ["e_two"])
        XCTAssertEqual(third.items.first?.reoffered, true)
        XCTAssertEqual(third.book.reofferedThrough, pick.parkedAt)
        // A new store's first change reads the file first: the new item joins the file's.
        let fourth = store(dir, KeyBox(master))
        fourth.add(item("e_three", .noConversation, minutesAgo: 1), now: now.addingTimeInterval(120))
        XCTAssertEqual(fourth.items.map(\.id), ["e_three", "e_two"])
    }

    func testInboxFileIsSealed() throws {
        let dir = folder()
        let sealed = store(dir, KeyBox(master))
        sealed.add(item("e_sealed", minutesAgo: 2), now: now)
        let raw = try Data(contentsOf: file(dir))
        // Nothing in clear: no title, place, date or time, no field name, no id.
        for clear in ["Northbridge", "Hackathon", "Shoreditch", "Town Hall", "2026-10-31", "31 Oct", "600", "1080", "title",
                      "place", "parked_at", "expired", "e_sealed"] {
            XCTAssertNil(raw.range(of: Data(clear.utf8)), clear)
        }
        // AES-GCM under the key derived (HKDF, own label) from the master key: it opens with that key only.
        let key = CaptureInboxSeal.deriveKey(masterKey: master)
        XCTAssertEqual(CaptureInboxSeal.open(raw, key: key)?.items.map(\.id), ["e_sealed"])
        XCTAssertNil(CaptureInboxSeal.open(raw, key: CaptureInboxSeal.deriveKey(masterKey: otherMaster)), "another master key")
        XCTAssertNil(CaptureInboxSeal.open(raw, key: SymmetricKey(data: master)), "the master key itself is not the key")
        XCTAssertNil(CaptureInboxSeal.open(raw, key: LensTextLog.deriveKey(masterKey: master)), "nor the lens text log's")
        // Protected until the first unlock, never in a device backup. The simulator does not enforce Data Protection; when
        // it reports the class, it is this one.
        XCTAssertEqual(CaptureInboxStore.protection, .completeUntilFirstUserAuthentication)
        XCTAssertTrue(CaptureInboxStore.writeOptions.contains(.completeFileProtectionUntilFirstUserAuthentication))
        XCTAssertTrue(CaptureInboxStore.writeOptions.contains(.atomic))
        if let p = try FileManager.default.attributesOfItem(atPath: file(dir).path)[.protectionKey] as? FileProtectionType {
            XCTAssertEqual(p, .completeUntilFirstUserAuthentication)
        }
        XCTAssertEqual(try dir.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)

        // No key yet (before the first unlock since boot): RAM only, nothing on disk.
        let lockedDir = folder()
        let box = KeyBox(nil)
        let locked = store(lockedDir, box)
        locked.add(item("e_ram", minutesAgo: 1), now: now)
        XCTAssertEqual(locked.items.map(\.id), ["e_ram"])
        XCTAssertFalse(exists(file(lockedDir)), "nothing written without the key")
        XCTAssertEqual(locked.file, .noKey)
        // The key comes back: the next change seals what RAM holds.
        box.master = master
        locked.add(item("e_next"), now: now)
        let opened = try XCTUnwrap(CaptureInboxSeal.open(try Data(contentsOf: file(lockedDir)), key: key))
        XCTAssertEqual(opened.items.map(\.id), ["e_next", "e_ram"])
        XCTAssertEqual(locked.file, .sealed)

        // A file that cannot be read yet (no key at launch) is never written over: what RAM gets meanwhile waits, and joins
        // the file's items once the key is there.
        let waitingBox = KeyBox(nil)
        let waiting = store(dir, waitingBox)
        waiting.add(item("e_meanwhile", minutesAgo: 1), now: now)
        XCTAssertEqual(try Data(contentsOf: file(dir)), raw, "the sealed file is untouched")
        XCTAssertEqual(waiting.items.map(\.id), ["e_meanwhile"])
        waitingBox.master = master
        waiting.refresh(now: now)
        XCTAssertEqual(waiting.items.map(\.id), ["e_meanwhile", "e_sealed"])
        XCTAssertEqual(CaptureInboxSeal.open(try Data(contentsOf: file(dir)), key: key)?.items.map(\.id), ["e_meanwhile", "e_sealed"])
    }

    /// A file it has not read yet is never written over with the key there too: the key reads, but the file does not (file
    /// protection before the first unlock, or it is not readable). What RAM gets meanwhile waits, the file is untouched,
    /// and the two join once the file can be read.
    func testAnUnreadableFileIsNeverWrittenOverWithTheKeyThere() throws {
        let dir = folder()
        let first = store(dir, KeyBox(master))
        first.add(item("e_on_disk", minutesAgo: 2), now: now)
        let url = file(dir)
        let raw = try Data(contentsOf: url)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path) }
        let second = store(dir, KeyBox(master))
        second.add(item("e_meanwhile", minutesAgo: 1), now: now)
        XCTAssertEqual(second.file, .unavailable)
        XCTAssertEqual(second.items.map(\.id), ["e_meanwhile"])
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        XCTAssertEqual(try Data(contentsOf: url), raw, "never written over while unread")
        second.refresh(now: now)
        XCTAssertEqual(second.items.map(\.id), ["e_meanwhile", "e_on_disk"])
        XCTAssertEqual(second.file, .sealed)
        let key = CaptureInboxSeal.deriveKey(masterKey: master)
        XCTAssertEqual(CaptureInboxSeal.open(try Data(contentsOf: url), key: key)?.items.map(\.id), ["e_meanwhile", "e_on_disk"])
    }

    func testOffRecordItemsAreNeverPersisted() throws {
        let dir = folder()
        let inbox = store(dir, KeyBox(master))
        inbox.add(item("e_secret", .lensOff, minutesAgo: 1, offRecord: true), now: now)
        XCTAssertEqual(inbox.items.map(\.id), ["e_secret"], "it waits in RAM")
        XCTAssertFalse(exists(file(dir)), "an off-the-record item alone leaves nothing on disk")
        inbox.add(item("e_kept", minutesAgo: 2), now: now)
        XCTAssertEqual(inbox.items.map(\.id), ["e_secret", "e_kept"])
        let key = CaptureInboxSeal.deriveKey(masterKey: master)
        XCTAssertEqual(CaptureInboxSeal.open(try Data(contentsOf: file(dir)), key: key)?.items.map(\.id), ["e_kept"])
        // Sealing a book never writes one either, and opening never brings one back.
        var book = CaptureInboxBook()
        book.add(item("e_secret_2", offRecord: true), now: now)
        let sealed = try XCTUnwrap(CaptureInboxSeal.seal(book, key: key))
        XCTAssertEqual(CaptureInboxSeal.open(sealed, key: key)?.items, [])
        // After a relaunch only the kept one is there.
        let relaunched = store(dir, KeyBox(master))
        relaunched.refresh(now: now)
        XCTAssertEqual(relaunched.items.map(\.id), ["e_kept"])
        // The last kept one taken out: the file goes, though the off-the-record one still waits in RAM.
        XCTAssertNotNil(inbox.remove(id: "e_kept", now: now))
        XCTAssertEqual(inbox.items.map(\.id), ["e_secret"])
        XCTAssertFalse(exists(file(dir)))
    }

    /// The c8 fix-up (critique M11): a write his pinch approved while the phone was locked waits here as a locked item,
    /// sealed with the identifier each locked save returned (looked up first at the unlock, so it is never written twice),
    /// so a relaunch keeps it. Off the record it stays in RAM, as every off-the-record item. An item with no identifiers
    /// writes none to the file.
    func testALockedItemKeepsItsIdentifiersAcrossARelaunch() throws {
        let dir = folder()
        let inbox = store(dir, KeyBox(master))
        var locked = item("e_locked", .locked, minutesAgo: 1, events: [event(), event("Riverside Book Fair", place: nil)])
        locked.identifiers = ["ek-7", nil]
        inbox.add(locked, now: now)
        XCTAssertEqual(CaptureInboxReason.locked.rawValue, "locked")
        let relaunched = store(dir, KeyBox(master))
        relaunched.refresh(now: now)
        XCTAssertEqual(relaunched.items.map(\.id), ["e_locked"])
        XCTAssertEqual(relaunched.items.first?.reason, .locked)
        XCTAssertEqual(relaunched.items.first?.identifiers, ["ek-7", nil])
        XCTAssertEqual(relaunched.items.first?.events.map(\.title), ["Northbridge Hackathon", "Riverside Book Fair"])
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: try JSONEncoder().encode(locked)) as? [String: Any])
        let identifiers = try XCTUnwrap(object["identifiers"] as? [Any], "opaque EventKit identifiers: text only")
        XCTAssertEqual(identifiers.first as? String, "ek-7")
        XCTAssertTrue(identifiers.last is NSNull)
        let plain = try XCTUnwrap(JSONSerialization.jsonObject(with: try JSONEncoder().encode(item("e_plain"))) as? [String: Any])
        XCTAssertNil(plain["identifiers"])
        // Off the record: RAM only.
        let secretDir = folder()
        let secret = store(secretDir, KeyBox(master))
        var hidden = item("e_hidden", .locked, offRecord: true)
        hidden.identifiers = [nil]
        secret.add(hidden, now: now)
        XCTAssertEqual(secret.items.map(\.id), ["e_hidden"])
        XCTAssertFalse(exists(file(secretDir)))
    }

    /// The c8 fix-up: going off the record covers the whole conversation (ConversationController.setOffRecord), so what it
    /// parked before waits in RAM only from then on: the file is written again without it, and a relaunch has only the
    /// others. Only items still here are marked; the mark is one-way.
    func testItemsMarkedOffTheRecordLeaveTheFile() throws {
        let dir = folder()
        let inbox = store(dir, KeyBox(master))
        inbox.add(item("e_earlier", minutesAgo: 3), now: now)
        inbox.add(item("e_this", .lensOff, minutesAgo: 1), now: now)
        let key = CaptureInboxSeal.deriveKey(masterKey: master)
        XCTAssertEqual(CaptureInboxSeal.open(try Data(contentsOf: file(dir)), key: key)?.items.map(\.id), ["e_this", "e_earlier"])
        XCTAssertEqual(inbox.markOffRecord(ids: ["e_this", "e_gone"], now: now), 1, "only what is here")
        XCTAssertEqual(inbox.items.map(\.id), ["e_this", "e_earlier"], "it still waits, in RAM")
        XCTAssertEqual(inbox.items.map(\.offRecord), [true, false])
        XCTAssertEqual(CaptureInboxSeal.open(try Data(contentsOf: file(dir)), key: key)?.items.map(\.id), ["e_earlier"])
        let relaunched = store(dir, KeyBox(master))
        relaunched.refresh(now: now)
        XCTAssertEqual(relaunched.items.map(\.id), ["e_earlier"])
        XCTAssertEqual(inbox.markOffRecord(ids: ["e_this"], now: now), 0, "already off the record")
        // The last one on the record marked too: the file goes, and both still wait in RAM.
        XCTAssertEqual(inbox.markOffRecord(ids: ["e_earlier"], now: now), 1)
        XCTAssertFalse(exists(file(dir)))
        XCTAssertEqual(inbox.items.map(\.id), ["e_this", "e_earlier"])
        // The book's own rule.
        var book = CaptureInboxBook()
        book.add(item("e_a"), now: now)
        XCTAssertEqual(book.markOffRecord(ids: ["e_a", "e_b"]), 1)
        XCTAssertEqual(book.persistable, [])
    }

    // MARK: - Offered again once (critique M12; CAP-3)

    func testReofferOnlyTheNewestParkedItemWithinTenMinutes() {
        XCTAssertEqual(CaptureInboxBook.reofferWindow, 600)
        var book = CaptureInboxBook()
        XCTAssertNil(book.reofferCandidate(now: now), "nothing waits")
        // An expired, parked or lens-off item may come back; a permission item waits for the permission instead, one
        // whose save failed (the c8 fix-up's write_failed) waits for a try on the phone ("Try again on your phone"), and
        // one approved while the phone was locked (locked) is decided: it waits for the unlock.
        let heldBack: Set<CaptureInboxReason> = [.permission, .writeFailed, .locked]
        for reason in CaptureInboxReason.allCases {
            XCTAssertEqual(reason.reofferable, !heldBack.contains(reason), reason.rawValue)
            var one = CaptureInboxBook()
            one.add(item("e_\(reason.rawValue)", reason, minutesAgo: 1), now: now)
            XCTAssertEqual(one.reofferCandidate(now: now)?.id, heldBack.contains(reason) ? nil : "e_\(reason.rawValue)")
        }
        XCTAssertEqual(CaptureInboxReason.writeFailed.rawValue, "write_failed")
        book.add(item("e_older", .expired, minutesAgo: 4), now: now)
        book.add(item("e_newest", .lensOff, minutesAgo: 2), now: now)
        // Only the newest, and only within 10 min of its park.
        XCTAssertEqual(book.reofferCandidate(now: now)?.id, "e_newest")
        XCTAssertEqual(book.reofferCandidate(now: now.addingTimeInterval(8 * 60))?.id, "e_newest", "10 min after its park")
        XCTAssertNil(book.reofferCandidate(now: now.addingTimeInterval(8 * 60 + 1)), "past 10 min, and never the older one")
        // A newer permission item: nothing comes back on the lens (the older parked one is not the newest).
        var permission = book
        permission.add(item("e_permission", .permission), now: now)
        XCTAssertNil(permission.reofferCandidate(now: now))
        // Once: after it went up again, neither it nor anything older comes back.
        book.markReoffered(id: "e_newest")
        XCTAssertEqual(book.items.first?.reoffered, true)
        XCTAssertNil(book.reofferCandidate(now: now))
        // Cancelled (Cancel on the card offered again, or Dismiss on the phone): gone, and the older one never takes its
        // turn. A Cancel on the lens discards before anything is parked, so a cancelled card is never here.
        book.remove(id: "e_newest")
        XCTAssertEqual(book.items.map(\.id), ["e_older"])
        XCTAssertNil(book.reofferCandidate(now: now))
        // A capture parked later is the newest again and may come back once.
        book.add(item("e_later", .noConversation, minutesAgo: 0), now: now.addingTimeInterval(60))
        XCTAssertEqual(book.reofferCandidate(now: now.addingTimeInterval(60))?.id, "e_later")
        // Dismissed on the phone before it was ever offered: the newest one left is the newest parked item now.
        var dismissed = CaptureInboxBook()
        dismissed.add(item("e_a", .expired, minutesAgo: 3), now: now)
        dismissed.add(item("e_b", .superseded, minutesAgo: 1), now: now)
        dismissed.remove(id: "e_b")
        XCTAssertEqual(dismissed.reofferCandidate(now: now)?.id, "e_a", "the newest left, never offered, within 10 min")
        // The store asks the same rule and remembers the offer across a relaunch.
        let dir = folder()
        let inbox = store(dir, KeyBox(master))
        inbox.add(item("e_x", .expired, minutesAgo: 5), now: now)
        inbox.add(item("e_y", .lensOff, minutesAgo: 3), now: now)
        XCTAssertEqual(inbox.reofferCandidate(now: now)?.id, "e_y")
        inbox.markReoffered(id: "e_y", now: now)
        inbox.remove(id: "e_y", now: now)
        let relaunched = store(dir, KeyBox(master))
        XCTAssertNil(relaunched.reofferCandidate(now: now), "e_x is older than the one already offered")
        XCTAssertEqual(relaunched.items.map(\.id), ["e_x"])
    }

    /// Critique M12 (CAP-3: once on the lens) is once per capture: one offered again never comes back, however it waits
    /// here again. Its card ran out again, or the lens went while it was up, and the same capture is parked again (a fresh
    /// item under its id, a new park time); or it was taken out to be added (a pinch on it) and came back (the write
    /// failed); before or after a relaunch, and when RAM parked it again before the file could be read.
    func testAReofferedCaptureParkedAgainNeverComesBack() throws {
        let minute = now.addingTimeInterval(60)
        var book = CaptureInboxBook()
        book.add(item("e_a", .expired, minutesAgo: 2), now: now)
        XCTAssertEqual(book.reofferCandidate(now: now)?.id, "e_a")
        book.markReoffered(id: "e_a")
        XCTAssertNil(book.reofferCandidate(now: now))
        // Its card ran out again a minute later: parked again, a fresh item that counts from its new park.
        book.add(item("e_a", .expired, minutesAgo: -1), now: minute)
        XCTAssertEqual(book.items.map(\.id), ["e_a"])
        XCTAssertEqual(book.items.first?.parkedAt, minute, "a capture parked again counts its 24 h from the new park")
        XCTAssertEqual(book.items.first?.reoffered, true, "and stays offered")
        XCTAssertNil(book.reofferCandidate(now: minute), "once: it never comes back")
        // The lens went while it was up: parked again for another reason, still never.
        book.add(item("e_a", .lensOff, minutesAgo: -2), now: now.addingTimeInterval(120))
        XCTAssertEqual(book.items.first?.reason, .lensOff)
        XCTAssertNil(book.reofferCandidate(now: now.addingTimeInterval(120)))
        // Taken out to be added, then back here (the write failed): still never.
        XCTAssertNotNil(book.remove(id: "e_a"))
        book.add(item("e_a", .expired, minutesAgo: -3), now: now.addingTimeInterval(180))
        XCTAssertEqual(book.items.first?.reoffered, true, "taken out and back: still offered")
        XCTAssertNil(book.reofferCandidate(now: now.addingTimeInterval(180)))
        // A newer capture is the newest, and may come back once.
        book.add(item("e_b", .lensOff, minutesAgo: -4), now: now.addingTimeInterval(240))
        XCTAssertEqual(book.reofferCandidate(now: now.addingTimeInterval(240))?.id, "e_b")
        // Forget everything forgets the offers too.
        book.removeAll()
        book.add(item("e_a", .expired, minutesAgo: -5), now: now.addingTimeInterval(300))
        XCTAssertEqual(book.items.first?.reoffered, false)

        // The store, across a relaunch: the file's mark holds when the capture is parked again (the add reads the file
        // first), and after it was taken out and came back.
        let dir = folder()
        let first = store(dir, KeyBox(master))
        first.add(item("e_c", .expired, minutesAgo: 2), now: now)
        first.markReoffered(id: "e_c", now: now)
        let relaunched = store(dir, KeyBox(master))
        relaunched.add(item("e_c", .expired, minutesAgo: -1), now: minute)
        XCTAssertEqual(relaunched.items.first?.reoffered, true)
        XCTAssertNil(relaunched.reofferCandidate(now: minute))
        XCTAssertNotNil(relaunched.remove(id: "e_c", now: minute))
        relaunched.add(item("e_c", .expired, minutesAgo: -2), now: now.addingTimeInterval(120))
        XCTAssertEqual(relaunched.items.first?.reoffered, true, "taken out and back after a relaunch: still offered")
        XCTAssertNil(relaunched.reofferCandidate(now: now.addingTimeInterval(120)))
        // Parked again in RAM before the file could be read (no key at this launch): once the file is read, RAM's fresh
        // item never drops the file's mark, and the file keeps it.
        let lockedDir = folder()
        let before = store(lockedDir, KeyBox(master))
        before.add(item("e_d", .expired, minutesAgo: 2), now: now)
        before.markReoffered(id: "e_d", now: now)
        let box = KeyBox(nil)
        let locked = store(lockedDir, box)
        locked.add(item("e_d", .expired, minutesAgo: -1), now: minute)
        XCTAssertEqual(locked.file, .noKey)
        box.master = master
        locked.refresh(now: minute)
        XCTAssertEqual(locked.items.map(\.id), ["e_d"])
        XCTAssertEqual(locked.items.first?.parkedAt, minute, "RAM's park time wins")
        XCTAssertEqual(locked.items.first?.reoffered, true, "the file's mark is kept")
        XCTAssertNil(locked.reofferCandidate(now: minute))
        let reread = store(lockedDir, KeyBox(master))
        reread.refresh(now: minute)
        XCTAssertEqual(reread.items.first?.reoffered, true, "and sealed again with it")
        XCTAssertNil(reread.reofferCandidate(now: minute))
    }

    /// The book remembers only the newest ids it offered again; a capture still waiting keeps its own mark however many
    /// others were offered since, so parked again it still never comes back.
    func testAWaitingCaptureKeepsItsMarkPastTheRememberedIds() {
        var book = CaptureInboxBook()
        book.add(item("e_first", .expired, minutesAgo: 12), now: now)
        XCTAssertTrue(book.markReoffered(id: "e_first"))
        // Twenty newer captures within the last 10 min, each offered again and taken out.
        for n in 0..<20 {
            let id = "e_n\(n)"
            book.add(item(id, .expired, minutesAgo: 9.5 - Double(n) * 0.45), now: now)
            XCTAssertEqual(book.reofferCandidate(now: now)?.id, id)
            book.markReoffered(id: id)
            XCTAssertNotNil(book.remove(id: id))
        }
        XCTAssertEqual(book.items.map(\.id), ["e_first"])
        // e_first parked again now (its re-offered card ran out): still offered, never back.
        book.add(item("e_first", .lensOff, minutesAgo: 0), now: now)
        XCTAssertEqual(book.items.first?.reoffered, true)
        XCTAssertNil(book.reofferCandidate(now: now))
    }

    // MARK: - Forget everything, a new master key, text fields only

    /// Forget everything runs after the master key is destroyed: the file goes by name with no key, and the items in RAM go
    /// too. What comes after is sealed under the new key.
    func testWipeDeletesTheFileByNameWithoutTheKey() throws {
        let dir = folder()
        let first = store(dir, KeyBox(master))
        first.add(item("e_before"), now: now)
        XCTAssertTrue(exists(file(dir)))
        let box = KeyBox(nil)
        let wiping = store(dir, box)
        wiping.add(item("e_ram"), now: now)
        wiping.wipe()
        XCTAssertFalse(exists(file(dir)), "deleted by name, with no key")
        XCTAssertEqual(wiping.items, [])
        XCTAssertNil(wiping.reofferCandidate(now: now))
        first.wipe()
        XCTAssertEqual(first.items, [])
        // The next capture is sealed under the new master key; the old key opens nothing.
        box.master = otherMaster
        wiping.add(item("e_after"), now: now)
        let raw = try Data(contentsOf: file(dir))
        XCTAssertEqual(CaptureInboxSeal.open(raw, key: CaptureInboxSeal.deriveKey(masterKey: otherMaster))?.items.map(\.id), ["e_after"])
        XCTAssertNil(CaptureInboxSeal.open(raw, key: CaptureInboxSeal.deriveKey(masterKey: master)))
        // Only the inbox's own files go: anything else in the folder stays.
        let other = dir.appendingPathComponent("unrelated.txt")
        try Data("x".utf8).write(to: other)
        CaptureInboxStore.deleteFiles(in: dir)
        XCTAssertFalse(exists(file(dir)))
        XCTAssertTrue(exists(other))
    }

    /// The memory master key changed under the inbox (a restore adopted the iCloud Keychain copy): its items are sealed again
    /// under the new key, so the next launch still reads them.
    func testAKeyChangeSealsTheItemsAgain() throws {
        let dir = folder()
        let box = KeyBox(master)
        let inbox = store(dir, box)
        inbox.add(item("e_keep", minutesAgo: 1), now: now)
        box.master = otherMaster
        inbox.rekey(now: now)
        let raw = try Data(contentsOf: file(dir))
        XCTAssertEqual(CaptureInboxSeal.open(raw, key: CaptureInboxSeal.deriveKey(masterKey: otherMaster))?.items.map(\.id), ["e_keep"])
        XCTAssertNil(CaptureInboxSeal.open(raw, key: CaptureInboxSeal.deriveKey(masterKey: master)))
        let relaunched = store(dir, KeyBox(otherMaster))
        relaunched.refresh(now: now)
        XCTAssertEqual(relaunched.items.map(\.id), ["e_keep"])
    }

    /// Text fields only: what the item holds is the capture's words and codes, never a photo, a thumbnail or image bytes.
    func testAnItemHoldsTextFieldsOnly() throws {
        let encoded = try JSONEncoder().encode(item("e_fields", events: [event(hedges: [.noYear])]))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["id", "want", "reason", "parked_at", "events", "more", "off_record", "reoffered"])
        let events = try XCTUnwrap(object["events"] as? [[String: Any]])
        XCTAssertEqual(Set(events.flatMap(\.keys)), ["title", "kind", "day", "start", "end", "end_next_day", "place", "hedges",
                                                     "passed"])
        XCTAssertEqual(events.first?["day"] as? String, "2026-10-31")
        XCTAssertEqual(events.first?["hedges"] as? [String], ["no_year"])
        XCTAssertEqual(object["want"] as? String, "calendar")
        XCTAssertEqual(object["reason"] as? String, "expired")
    }
}
