// Patch M4 local lens text log (docs/visuals-m4/SPEC.md §7; BUILD_PLAN P1 item 7). Owner: L.
//
// Every content send's visible strings, origin and image px/bytes, so a complaint about the lens can be checked
// against what was actually on the lens. The probe keeps logging lengths and
// hashes only, so probe exports shared with agents stay text-free; this log is the founder's own data.
//
// - Phone only, never uploaded. Application Support/LensTextLog, one file per UTC day, file protection
//   `completeUntilFirstUserAuthentication`, excluded from device backups.
// - Every line is one entry sealed with AES-GCM (CryptoKit) under an injected key. The app derives it with HKDF (own
//   label) from the memory master key in the Keychain, the key that also seals the conversation transcripts
//   (Memory/Logic/MemoryTranscriptArchive.swift). History itself has no app key (it relies on file protection only),
//   so "the History key" of SPEC §7 is read as "the key of the encrypted conversation history".
// - Kept `VisualLimits.textLogRetentionDays` (7) days: older entries are pruned on open and once a day.
// - Developer › "Lens text log" (`ExperienceSettings.lensTextLog`, on by default in this personal build) switches
//   writing; Diagnostics › Export writes plain JSONL to a temporary file for the share sheet.
// - Forget everything deletes the whole log at once (`LensController.forgetEverything` on the vault's `onWipe`, by file
//   name, with no key), and with Developer › Delete its plain exports in the temporary folder too. Memory off leaves it:
//   Memory off locks the stores, it never deletes them.
//
// PURE FILE (Foundation + CryptoKit; key injected; compiled into AsterPocketTests). Nothing here is a hardware claim.

import CryptoKit
import Foundation

/// One content send (SPEC §7: `{wall, frame kind, origin, every visible string, image px/bytes}`).
struct LensTextLogEntry: Codable, Equatable, Sendable {
    var wall: Date
    var frameId: String
    /// `LensContent.kindName` (or "state" for a rail-only frame).
    var kind: String
    /// The Lens v2 screen ("answer", "points", "picture", "idle" …); nil for a v1 frame.
    var screen: String?
    var origin: LensOrigin
    /// Every string drawn on the lens, top to bottom (strip, main, note, rail).
    var strings: [String]
    /// Picture size in px [width, height] when the frame carries one.
    var imagePx: [Int]?
    var imageBytes: Int?
    /// `card_sent.why` of the send (content, mic, rail, resend …).
    var why: String?

    enum CodingKeys: String, CodingKey {
        case wall, kind, screen, origin, strings, why
        case frameId = "frame_id"
        case imagePx = "image_px"
        case imageBytes = "image_bytes"
    }
}

final class LensTextLog: @unchecked Sendable {
    static let keyInfo = Data("aster.lens.textlog.v1".utf8)
    static let filePrefix = "lens-text-"
    static let fileSuffix = ".log"
    /// Diagnostics › Export's plain copy in the temporary folder: `aster-lens-text-<UTC day>.jsonl`.
    static let exportPrefix = "aster-lens-text-"
    static let exportSuffix = ".jsonl"

    /// The log key from the memory master key (HKDF-SHA256, own label: the transcripts' key never leaves its file).
    static func deriveKey(masterKey: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: masterKey), info: keyInfo, outputByteCount: 32)
    }

    /// Writes nothing while false (Developer › Lens text log off).
    var enabled: Bool {
        get { lock.lock(); defer { lock.unlock() }; return isEnabled }
        set { lock.lock(); isEnabled = newValue; lock.unlock() }
    }

    let directory: URL
    private let key: SymmetricKey
    private let lock = NSLock()
    private var isEnabled: Bool
    private var lastPrunedDay: String?
    private let retentionDays: Int

    init(directory: URL, key: SymmetricKey, enabled: Bool = true, retentionDays: Int = VisualLimits.textLogRetentionDays) {
        self.directory = directory
        self.key = key
        self.isEnabled = enabled
        self.retentionDays = retentionDays
    }

    /// Application Support/LensTextLog.
    static var defaultDirectory: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("LensTextLog", isDirectory: true)
    }

    // MARK: Writing

    /// Appends one sealed entry. false when the log is off or the write failed (never throws into the lens path).
    @discardableResult
    func append(_ entry: LensTextLogEntry) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard isEnabled else { return false }
        let day = Self.dayString(entry.wall)
        if lastPrunedDay != day {
            lastPrunedDay = day
            pruneLocked(now: entry.wall)
        }
        guard let line = seal(entry) else { return false }
        return appendLine(line, to: fileURL(day: day))
    }

    // MARK: Reading

    /// Every entry still kept, oldest first. Lines that do not open (another key) are skipped.
    func entries() -> [LensTextLogEntry] {
        lock.lock(); defer { lock.unlock() }
        return entriesLocked()
    }

    /// Plain JSONL (one entry per line, keys sorted) for Diagnostics › Export.
    func exportJSONL() -> Data {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        var out = Data()
        for e in entries() {
            guard let d = try? enc.encode(e) else { continue }
            out.append(d)
            out.append(0x0A)
        }
        return out
    }

    /// Writes the export to a temporary file (the share sheet's item); nil when there is nothing to export.
    func exportURL(temporaryDirectory: URL = FileManager.default.temporaryDirectory) -> URL? {
        let data = exportJSONL()
        guard !data.isEmpty else { return nil }
        let stamp = Self.dayString(Date())
        let url = temporaryDirectory.appendingPathComponent(Self.exportPrefix + stamp + Self.exportSuffix)
        do {
            try data.write(to: url, options: [.atomic, .completeFileProtection])
            return url
        } catch {
            return nil
        }
    }

    // MARK: Retention

    /// Drops entries older than the retention window (whole files by day, then the lines of the boundary day).
    func prune(now: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        pruneLocked(now: now)
    }

    /// Deletes the whole log: Developer › Lens text log › Delete, and Forget everything (`LensController.forgetEverything`,
    /// on the vault's `onWipe`, wired in AppModel+M5).
    func deleteAll() {
        lock.lock(); defer { lock.unlock() }
        Self.deleteAll(in: directory)
    }

    /// Deletes every day's file in `directory` by name, with no key: Forget everything runs after the master key the log's
    /// key came from is destroyed, and the Keychain may not be readable, so the log goes whatever key sealed it.
    static func deleteAll(in directory: URL) {
        for url in files(in: directory) { try? FileManager.default.removeItem(at: url) }
    }

    /// Removes every day's plain export (`exportURL`) from `temporaryDirectory`. Nothing removed it after the share sheet,
    /// so Forget everything and Developer › Delete take it out with the log (wipe fixes, audit).
    static func deleteExports(in temporaryDirectory: URL) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: temporaryDirectory.path)) ?? []
        for name in names where name.hasPrefix(exportPrefix) && name.hasSuffix(exportSuffix) {
            try? FileManager.default.removeItem(at: temporaryDirectory.appendingPathComponent(name))
        }
    }

    // MARK: Visible strings

    /// Every string the frame draws, top to bottom: the Lens v2 layout when there is one, else the v1 plate, note and
    /// rail. Rail labels are included (they are on the lens too).
    static func visibleStrings(_ frame: LensFrame) -> [String] {
        var out: [String] = []
        if let v2 = frame.v2 {
            out += v2.strip.map(\.text)
            for g in v2.main { for b in g.blocks { out += strings(of: b) } }
        } else {
            if let content = frame.content { out += strings(of: content) }
            if let note = frame.note { out.append(note.text) }
        }
        if let rail = frame.rail {
            out.append(rail.label)
            let labels = LensChoices.buttonLabels(for: frame)
            out.append(labels[rail.primary] ?? rail.primary.label)
            if let s = rail.secondary { out.append(labels[s] ?? s.label) }
        }
        return out.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    static func strings(of b: LV2Block) -> [String] {
        switch b {
        case .row(let l): return [l.mark, l.lead?.text, l.main.text, l.trailing?.text].compactMap { $0 }
        case .table(let cols): return cols.flatMap { ($0.header.map { [$0] } ?? []) + $0.cells.map(\.text) }
        case .panes(let panes): return panes.flatMap { $0.blocks.flatMap(strings(of:)) }
        case .photo(let p): return p.beside.flatMap(strings(of:))
        }
    }

    static func strings(of c: LensContent) -> [String] {
        switch c {
        case .answer(let hero, let lines, let p): return [hero] + lines + [p?.text].compactMap { $0 }
        case .figure(let value, let caption, let p): return [caption, value, p.text]
        case .compare(let topic, let rows, _, let p): return [topic] + rows.flatMap { [$0.label, $0.value] } + [p?.text].compactMap { $0 }
        case .list(let topic, let page, let items): return [topic] + [page].compactMap { $0 } + items
        case .checklist(let current, let next, let done, let total): return [current] + [next].compactMap { $0 } + ["\(done) of \(total)"]
        case .step(let n, let of, let item): return ["Step \(n) of \(of)", item.doText] + [item.expect].compactMap { $0 }
        case .sources(let domains, let at): return domains + [at]
        case .memory(let h, let fact, let meta): return [h.text, fact] + [meta].compactMap { $0 }
        case .fact(let value, let label, let p, _): return [label, value] + [p?.text].compactMap { $0 }
        case .chart(let spec): return [spec.title, spec.takeaway]
        case .working(let t), .looking(let t): return [t]
        case .problem(_, let fact, let wayOut): return [fact, wayOut]
        case .nonceTest(let code), .pairingCode(let code), .pairingApprove(let code): return [code]
        case .choices(let prompt, let options, _): return [prompt] + options
        case .activity(let lines): return lines.map(\.text)
        case .picture(let caption, let source, _, _, _): return [caption, source]
        case .points(let title, let rows): return [title] + rows.flatMap { [$0.label, $0.value] }
        case .place(let place, let p): return [place.name] + place.rows.flatMap { [$0.label, $0.value] } + [p?.text].compactMap { $0 }
        case .pictureView: return []
        // Track cal: the calendar frame as its short list (the v2 rows are logged from the frame itself).
        case .agenda: return strings(of: c.legacyEquivalent)
        // Wave 2 leave-now: every string the leave card can show.
        case .leave(let l): return l.visibleStrings
        // Wave 2 capture: every string the capture card can show.
        case .capture(let card): return card.visibleStrings
        }
    }

    /// The picture a frame carries (px), for the entry.
    static func image(of c: LensContent?) -> LensImageRef? {
        switch c {
        case .picture(_, _, let image, _, _)?: return image
        case .pictureView(_, let image)?: return image
        case .fact(_, _, _, let image?)?: return image
        default: return nil
        }
    }

    // MARK: Internals

    static func dayString(_ d: Date) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC") ?? .current
        let c = cal.dateComponents([.year, .month, .day], from: d)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    private func fileURL(day: String) -> URL { directory.appendingPathComponent(Self.filePrefix + day + Self.fileSuffix) }

    private func files() -> [URL] { Self.files(in: directory) }

    private static func files(in directory: URL) -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter { $0.hasPrefix(filePrefix) && $0.hasSuffix(fileSuffix) }.sorted()
            .map { directory.appendingPathComponent($0) }
    }

    private func seal(_ entry: LensTextLogEntry) -> String? {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        guard let plain = try? enc.encode(entry), let box = try? AES.GCM.seal(plain, using: key), let combined = box.combined else {
            return nil
        }
        return combined.base64EncodedString()
    }

    private func open(_ line: Substring) -> LensTextLogEntry? {
        guard let data = Data(base64Encoded: String(line)), let box = try? AES.GCM.SealedBox(combined: data),
              let plain = try? AES.GCM.open(box, using: key) else { return nil }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return try? dec.decode(LensTextLogEntry.self, from: plain)
    }

    private func entriesLocked() -> [LensTextLogEntry] {
        var out: [LensTextLogEntry] = []
        for url in files() {
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            for line in text.split(separator: "\n") where !line.isEmpty {
                if let e = open(line) { out.append(e) }
            }
        }
        return out.sorted { $0.wall < $1.wall }
    }

    private func ensureDirectory() -> Bool {
        let fm = FileManager.default
        if fm.fileExists(atPath: directory.path) { return true }
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true,
                                   attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
            var dir = directory
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? dir.setResourceValues(values)
            return true
        } catch {
            return false
        }
    }

    private func appendLine(_ line: String, to url: URL) -> Bool {
        guard ensureDirectory() else { return false }
        let data = Data((line + "\n").utf8)
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            return fm.createFile(atPath: url.path, contents: data,
                                 attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        }
        guard let h = try? FileHandle(forWritingTo: url) else { return false }
        defer { try? h.close() }
        do {
            try h.seekToEnd()
            try h.write(contentsOf: data)
            return true
        } catch {
            return false
        }
    }

    private func pruneLocked(now: Date) {
        let cutoff = now.addingTimeInterval(-Double(retentionDays) * 86_400)
        let cutoffDay = Self.dayString(cutoff)
        for url in files() {
            let name = url.lastPathComponent
            let day = String(name.dropFirst(Self.filePrefix.count).dropLast(Self.fileSuffix.count))
            if day < cutoffDay {
                try? FileManager.default.removeItem(at: url)
            } else if day == cutoffDay {
                // The boundary day: keep only the lines still inside the window (and drop lines that do not open).
                guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
                let kept = text.split(separator: "\n").filter { line in
                    guard let e = open(line) else { return false }
                    return e.wall >= cutoff
                }
                if kept.isEmpty {
                    try? FileManager.default.removeItem(at: url)
                } else {
                    try? Data((kept.joined(separator: "\n") + "\n").utf8).write(to: url, options: .atomic)
                }
            }
        }
    }
}
