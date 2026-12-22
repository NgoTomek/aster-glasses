// Wave 2 capture C7 fix-up (docs/wave2/capture-design.md §2.8 and §7 with its Critique M12; the skeptic's nit): the app's
// CaptureInbox logs counts, reasons and codes only, and only when something changed. With Add from camera off nothing is
// ever parked, so a launch with nothing waiting writes no `capture_inbox` line at all. Through the REAL CaptureInbox over a
// temporary folder, with a synthetic master key (never the Keychain's) and its own ProbeLog. Synthetic captures only.
// Nothing here is hardware-verified.

import XCTest
@testable import AsterPocket

@MainActor
final class CaptureInboxHostTests: XCTestCase {
    /// A synthetic 32-byte "memory master key" (never a real key).
    private let master = Data((0..<32).map { UInt8($0) })
    /// Sat 24 Oct 2026 14:02 BST.
    private let now = LocalDay(year: 2026, month: 10, day: 24).at(hour: 14, minute: 2, in: TimeZone(identifier: "Europe/London")!)
    private var folders: [URL] = []

    override func tearDown() async throws {
        for folder in folders { try? FileManager.default.removeItem(at: folder) }
        folders = []
    }

    private func folder(_ name: String) -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("capture-inbox-host-\(name)-\(UUID().uuidString)", isDirectory: true)
        folders.append(url)
        return url
    }

    private func inbox(_ dir: URL, _ log: ProbeLog, key: Data?) -> CaptureInbox {
        let at = now
        return CaptureInbox(directory: dir, masterKey: {
            guard let key else { throw CocoaError(.fileReadNoPermission) }
            return key
        }, log: log, now: { at })
    }

    private func lines(_ log: ProbeLog) -> [[String: JSONValue]] {
        log.tail(limit: 1000).filter { $0.ev == "capture_inbox" }.map(\.data)
    }

    private func item(_ id: String) -> CaptureInboxItem {
        CaptureInboxItem(id: id, want: .calendar, reason: .expired, parkedAt: now.addingTimeInterval(-60),
                         events: [CaptureEvent(index: 0, title: "Northbridge Hackathon", kind: .event,
                                               day: LocalDay(year: 2026, month: 10, day: 31), start: 600, end: 1080,
                                               place: "Shoreditch Town Hall", hedges: [])])
    }

    /// Add from camera off: nothing waits, so the launch read and every quiet refresh after it log nothing. Something
    /// parked logs one line; the next launch with it waiting logs one refresh line, then nothing; a launch before the first
    /// unlock (no key) with a file waiting says so once. Codes only, never a title, a place or a date.
    func testALaunchWithNothingWaitingLogsNothing() throws {
        let dir = folder("inbox")
        let log = ProbeLog(directory: folder("probe"))
        let first = inbox(dir, log, key: master)
        first.refresh()
        first.refresh()
        XCTAssertEqual(lines(log), [], "nothing waits: no capture_inbox line")
        XCTAssertEqual(first.items, [])

        first.add(item("e_one"))
        XCTAssertEqual(lines(log).map { $0["op"] }, [.string("add")])
        XCTAssertEqual(lines(log).first?["count"], .int(1))
        XCTAssertEqual(lines(log).first?["file"], .string("sealed"))

        let nextLog = ProbeLog(directory: folder("probe-next"))
        let next = inbox(dir, nextLog, key: master)
        next.refresh()
        next.refresh()
        XCTAssertEqual(next.items.map(\.id), ["e_one"])
        XCTAssertEqual(lines(nextLog).map { $0["op"] }, [.string("refresh")], "one line for what waited")
        XCTAssertEqual(lines(nextLog).first?["count"], .int(1))

        let lockedLog = ProbeLog(directory: folder("probe-locked"))
        let locked = inbox(dir, lockedLog, key: nil)
        locked.refresh()
        locked.refresh()
        XCTAssertEqual(lines(lockedLog).map { $0["file"] }, [.string("no_key")], "before the first unlock: once")

        for line in lines(log) + lines(nextLog) + lines(lockedLog) {
            let text = String(describing: line)
            for word in ["Northbridge", "Hackathon", "Shoreditch", "Town Hall", "2026-10-31", "e_one"] {
                XCTAssertFalse(text.contains(word), "\(word) in \(text)")
            }
        }
    }
}
