// HistoryFileDecoding: lossy reading of `History/history.json` (Foundation patch F2-9, docs/FOUNDATION.md §6).
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). Before F2-9 one undecodable record (a new enum case
// from a newer build, a truncated write) made `HistoryStore.load()` read NOTHING, and the next coalesced save then
// overwrote the file with the few conversations of the new session: History silently lost everything (the file is
// excluded from backup). Now:
// - each record decodes on its own; a record that fails is dropped and counted, the rest load;
// - a top-level failure (not a JSON array at all) loads nothing and asks the store to move the file aside;
// - whenever anything was dropped or unreadable, the store keeps the original bytes as
//   `history.unreadable-<ts>.json` before it writes again, and never overwrites a file it could not move aside.

import Foundation

enum HistoryFileDecoding {
    struct Outcome<T> {
        /// Records that decoded.
        var records: [T]
        /// Elements of the top-level array that did not decode (dropped).
        var dropped: Int
        /// The file is not a JSON array of objects at all (nothing loaded).
        var unreadable: Bool

        /// The original bytes must be kept aside before the store writes again.
        var keepOriginal: Bool { unreadable || dropped > 0 }
    }

    /// One element of the top-level array, decoded on its own.
    private struct Lossy<T: Decodable>: Decodable {
        let value: T?
        init(from decoder: Decoder) throws { value = try? T(from: decoder) }
    }

    static func decode<T: Decodable>(_ type: T.Type, from data: Data, decoder: JSONDecoder) -> Outcome<T> {
        guard let elements = try? decoder.decode([Lossy<T>].self, from: data) else {
            return Outcome(records: [], dropped: 0, unreadable: true)
        }
        let records = elements.compactMap(\.value)
        return Outcome(records: records, dropped: elements.count - records.count, unreadable: false)
    }

    /// `history.unreadable-<UTC stamp>.json` next to the original (same folder: Application Support, excluded from
    /// backup, same file protection).
    static func quarantineName(at date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        return "history.unreadable-\(f.string(from: date)).json"
    }

    /// F2 review fix: a kept-aside copy's name (`history.unreadable-<stamp>[-<suffix>].json`).
    static func isQuarantineName(_ name: String) -> Bool {
        name.hasPrefix("history.unreadable-") && name.hasSuffix(".json")
    }

    /// The UTC stamp in a kept-aside copy's name, or nil.
    static func quarantineDate(fromName name: String) -> Date? {
        guard isQuarantineName(name) else { return nil }
        let stamp = name.dropFirst("history.unreadable-".count).prefix(16)
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        return f.date(from: String(stamp))
    }
}
