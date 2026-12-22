// ProbeLog: append-only JSONL evidence log. Owner: G5.
//
// Contract (INTERFACES.md "Probe"):
// - One JSON object per line. Fields: seq, run, cfg, item, step, ev, mono_ns,
//   mono_raw_ns, wall, data. `mono_ns` = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
//   (pauses while the device sleeps; fine for intra-turn intervals),
//   `mono_raw_ns` = CLOCK_MONOTONIC_RAW (keeps counting while asleep). The
//   growing gap between the two clocks across records is itself evidence that
//   the device slept between them.
// - Files live in Documents/probe/ (UIFileSharingEnabled, so they are also
//   reachable from the Files app) — one file per run.
// - The first record of every run is `ev == "header"` with ProbeHeader in data.
//   Records logged before the operator starts a run go to an automatic "boot"
//   file whose header has `auto: true` (so early DAT/audio events are not lost).
//   Both headers carry `appVersion`, `appBuild` and `buildUUID` (main executable LC_UUID, the same value
//   as a crash report's `slice_uuid`) plus `buildDate`, so a log names the exact build that wrote it.
// - `log(...)` is callable from any thread/actor and never throws. Records are
//   stamped and sequenced under a lock on the caller's thread; the file write
//   happens on a private serial queue in seq order. Write failures are counted
//   in `droppedWrites` and never crash the app.
// - Nothing here proves hardware behaviour. The log only records what the
//   software observed so a later analysis can confirm or refute claims.
// - Never log secrets: no device token, no OpenAI material, no tool argument
//   or result bodies (lengths only).

import Foundation
import Darwin
import UIKit

/// Monotonic clocks used by every module for timing. Never use Date for intervals.
enum ProbeClock {
    /// CLOCK_UPTIME_RAW in ns (does not advance while asleep).
    static func monoNs() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }
    /// CLOCK_MONOTONIC_RAW in ns (advances while asleep).
    static func monoRawNs() -> UInt64 { clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) }
    /// Milliseconds between two `monoNs()` readings (b - a), as Double.
    static func ms(from a: UInt64, to b: UInt64) -> Double { b >= a ? Double(b - a) / 1_000_000 : -Double(a - b) / 1_000_000 }
}

/// One JSONL line.
struct ProbeRecord: Codable, Sendable, Identifiable {
    var id: UInt64 { seq }
    let seq: UInt64
    let run: String
    let cfg: String
    let item: Int?
    let step: String?
    let ev: String
    let mono_ns: UInt64
    let mono_raw_ns: UInt64
    let wall: String
    let data: [String: JSONValue]
}

/// Versions and configuration recorded once per run (first line of the run).
/// Fields the app cannot read (Meta AI app version, glasses firmware, on-glasses
/// DAT app version) are typed in by the operator in Settings.
struct ProbeHeader: Codable, Sendable {
    var phoneModel: String
    var osVersion: String
    var appVersion: String
    var appBuild: String
    var datSdkVersion: String = "1.0.0"
    var webrtcVersion: String = "154.0.0"
    var metaAIAppVersion: String
    var glassesFirmware: String
    var datGlassesAppVersion: String
    var model: String
    var vad: String
    var audioConfig: String
    var baseURLHost: String
    var voiceProcessing: Bool
    var notes: String
    /// Lifecycle constants under test (FIX_PLAN §6; nil in headers written before the big round).
    var policy: ProbeLifecyclePolicyHeader?
    /// Developer "Keep glasses audio up while paused" (re-test R7b).
    var keepHFPWhilePaused: Bool?
    /// Main executable LC_UUID (= crash report `slice_uuid`) and its date: which exact build wrote this log
    /// (ProbeBuildInfo; nil in headers written before 2 Oct evening).
    var buildUUID: String?
    var buildDate: String?

    /// Fills phone/app fields from the running process; caller supplies the rest.
    @MainActor
    static func current(model: String, vad: String, audioConfig: String, baseURLHost: String,
                        voiceProcessing: Bool, metaAIAppVersion: String, glassesFirmware: String,
                        datGlassesAppVersion: String, notes: String = "") -> ProbeHeader {
        let info = Bundle.main.infoDictionary ?? [:]
        let build = ProbeBuildInfo.headerFields()
        var header = ProbeHeader(
            phoneModel: ProbeDeviceInfo.machine(),
            osVersion: UIDevice.current.systemName + " " + UIDevice.current.systemVersion,
            appVersion: info["CFBundleShortVersionString"] as? String ?? "?",
            appBuild: info["CFBundleVersion"] as? String ?? "?",
            metaAIAppVersion: metaAIAppVersion, glassesFirmware: glassesFirmware,
            datGlassesAppVersion: datGlassesAppVersion, model: model, vad: vad,
            audioConfig: audioConfig, baseURLHost: baseURLHost,
            voiceProcessing: voiceProcessing, notes: notes)
        header.buildUUID = build["buildUUID"]
        header.buildDate = build["buildDate"]
        return header
    }

    func asJSON() -> JSONValue {
        guard let data = try? JSONEncoder().encode(self), let value = JSONValue.decode(data) else { return .null }
        return value
    }
}

/// The lifecycle constants a run was made with (FIX_PLAN §6), so a log says which policy it tested.
struct ProbeLifecyclePolicyHeader: Codable, Sendable, Equatable {
    var minGap: Double
    var budget: Int
    var budgetWindow: Double
    var hfpQuiet: Double
    var noStartedFailAfter: Double
    var dwaRecoveryDelay: Double

    static let current = ProbeLifecyclePolicyHeader(
        minGap: SessionLifecyclePolicy.minGapAfterEnd, budget: SessionLifecyclePolicy.autoCreateBudget,
        budgetWindow: SessionLifecyclePolicy.autoCreateWindow, hfpQuiet: SessionLifecyclePolicy.hfpQuiet,
        noStartedFailAfter: DisplayStartWait.noStartedFailAfter, dwaRecoveryDelay: SessionLifecyclePolicy.dwaRecoveryDelay)
}

/// Meta log alignment (FIX_PLAN §6 tool 2): the line count of the SDK's own log in this app's
/// sandbox, logged as `meta_log_mark {lines}` next to `dat_state`, `dat_error`, `display_state` and
/// `founder_mark`, so the SDK's untimed lines get a time window. At most once per 500 ms.
final class MetaLogMarker: @unchecked Sendable {
    static let shared = MetaLogMarker()
    static let markedEvents: Set<String> = ["dat_state", "dat_error", "display_state", "founder_mark"]
    private let lock = NSLock()
    private var lastNs: UInt64 = 0

    /// Library/Caches/MetaWearablesDAT/Logs/MetaWearablesDAT.log (the app's own sandbox).
    static var logURL: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("MetaWearablesDAT/Logs/MetaWearablesDAT.log")
    }

    /// Lines in the SDK log now, or nil (missing / unreadable / rate-limited).
    func countIfDue(nowNs: UInt64) -> Int? {
        lock.lock()
        guard nowNs &- lastNs >= 500_000_000 || lastNs == 0 else { lock.unlock(); return nil }
        lastNs = nowNs
        lock.unlock()
        guard let url = Self.logURL, let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        return data.reduce(0) { $1 == 0x0A ? $0 + 1 : $0 }
    }
}

/// Process facts readable from any thread (no UIKit main-actor APIs).
enum ProbeDeviceInfo {
    /// Hardware identifier, e.g. "iPhone14,2" for iPhone 13 Pro.
    static func machine() -> String {
        var systemInfo = utsname()
        uname(&systemInfo)
        return withUnsafeBytes(of: &systemInfo.machine) { raw in
            String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
    }

    /// Minimal header for automatic (pre-run) files. Operator fields are absent.
    static func autoHeader() -> JSONValue {
        let info = Bundle.main.infoDictionary ?? [:]
        var fields: [String: JSONValue] = [
            "auto": .bool(true),
            "phoneModel": .string(machine()),
            "osVersion": .string(ProcessInfo.processInfo.operatingSystemVersionString),
            "appVersion": .string(info["CFBundleShortVersionString"] as? String ?? "?"),
            "appBuild": .string(info["CFBundleVersion"] as? String ?? "?"),
            "datSdkVersion": .string("1.0.0"),
            "webrtcVersion": .string("154.0.0"),
        ]
        // Which exact build (every build is "0.1.0 (1)"): LC_UUID = crash `slice_uuid` (session_scorecard.py).
        for (key, value) in ProbeBuildInfo.headerFields() { fields[key] = .string(value) }
        return .object(fields)
    }
}

/// Thread-safe JSONL writer. Use `ProbeLog.shared` from app code; tests may
/// create their own instance with a temporary directory.
final class ProbeLog: @unchecked Sendable {
    static let shared = ProbeLog()

    // Everything below `lock` is guarded by it, except the FileHandle, which is
    // only touched on `ioQueue`.
    private let lock = NSLock()
    private let ioQueue = DispatchQueue(label: "app.aster.pocket.probelog", qos: .utility)
    private let directory: URL
    private var handle: FileHandle?            // ioQueue only
    private var seq: UInt64 = 0
    private var runId: String = "none"
    private var runIsAuto = false
    private var cfg: String = "-"
    private var item: Int?
    private var step: String?
    private var continuations: [UUID: AsyncStream<ProbeRecord>.Continuation] = [:]
    /// s1023 journal: synchronous observers (every record, in order, on the logging thread, after the lock is released).
    private var observers: [@Sendable (ProbeRecord) -> Void] = []
    private var tailBuffer: [ProbeRecord] = []
    private let tailLimit = 500
    private var dropped: Int = 0
    private var currentFile: URL?
    /// Bytes queued for the current file (automatic boot files rotate past `bootFileCap`).
    private var bytesInFile = 0
    /// Last write time per throttled event name (automatic boot files only).
    private var lastThrottled: [String: UInt64] = [:]

    /// Outside an operator probe run the always-on boot log keeps high-rate events sparse:
    /// `audio_levels` at most once per this many seconds, and no per-delta server events.
    static let bootAudioLevelsInterval: Double = 1
    /// A boot file larger than this is closed and a new one opened.
    static let bootFileCap = 16 * 1024 * 1024
    /// At launch, boot files older than this are deleted, and the newest are kept within the
    /// total budget. Operator run files are never deleted automatically.
    static let bootFileMaxAgeDays: Double = 7
    static let bootFilesTotalBudget = 96 * 1024 * 1024
    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()
    private let wallFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    /// Number of records that failed to encode or write.
    var droppedWrites: Int { lock.lock(); defer { lock.unlock() }; return dropped }
    /// Current JSONL file (one file per run); nil before the first record.
    var fileURL: URL? { lock.lock(); defer { lock.unlock() }; return currentFile }
    /// Current run id ("none" before anything was logged).
    var currentRunId: String { lock.lock(); defer { lock.unlock() }; return runId }
    /// Logs directory (Documents/probe by default).
    var logsDirectory: URL { directory }

    init(directory: URL? = nil) {
        let base = directory ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("probe", isDirectory: true)
        self.directory = base
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        pruneBootFiles()
    }

    /// Deletes old automatic boot files (age, then total size). Operator runs are kept.
    private func pruneBootFiles() {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        let files = ((try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys)) ?? [])
            .filter { $0.pathExtension == "jsonl" && $0.lastPathComponent.contains("-boot-") }
        let cutoff = Date().addingTimeInterval(-Self.bootFileMaxAgeDays * 86_400)
        var kept: [(URL, Date, Int)] = []
        for url in files {
            let values = try? url.resourceValues(forKeys: Set(keys))
            let date = values?.contentModificationDate ?? .distantPast
            if date < cutoff { try? fm.removeItem(at: url); continue }
            kept.append((url, date, values?.fileSize ?? 0))
        }
        var total = 0
        for (url, _, size) in kept.sorted(by: { $0.1 > $1.1 }) {
            total += size
            if total > Self.bootFilesTotalBudget { try? fm.removeItem(at: url) }
        }
    }

    // MARK: Runs and context

    /// Starts a new run: opens a new file `probe-<ISO>-<run8>.jsonl` and writes the header record.
    @discardableResult
    func startRun(header: ProbeHeader) -> String {
        let id = UUID().uuidString.lowercased()
        lock.lock()
        openFileLocked(runId: id, suffix: String(id.prefix(8)))
        runIsAuto = false
        cfg = header.audioConfig
        item = nil
        step = nil
        lock.unlock()
        log("header", data: ["header": header.asJSON()])
        return id
    }

    /// The item/step currently stamped on records (e.g. captured when a turn begins).
    func contextSnapshot() -> (item: Int?, step: String?) {
        lock.lock(); defer { lock.unlock() }
        return (item, step)
    }

    /// Sets the context stamped on subsequent records.
    /// `item: .some(nil)` / `step: .some(nil)` clear the value; `nil` leaves it unchanged.
    func setContext(cfg: String? = nil, item: Int?? = nil, step: String?? = nil) {
        lock.lock(); defer { lock.unlock() }
        if let cfg { self.cfg = cfg }
        if let item { self.item = item }
        if let step { self.step = step }
    }

    // MARK: Logging

    /// Appends one record. Safe from any thread. Never throws.
    func log(_ ev: String, data: [String: JSONValue] = [:]) {
        let mono = ProbeClock.monoNs()
        let monoRaw = ProbeClock.monoRawNs()
        let now = Date()
        var autoHeader: ProbeRecord?
        lock.lock()
        if currentFile == nil {
            // First record before any operator run: open an automatic boot file.
            let id = "boot-" + UUID().uuidString.lowercased().prefix(8)
            openFileLocked(runId: id, suffix: id)
            runIsAuto = true
            autoHeader = makeRecordLocked(ev: "header", mono: mono, monoRaw: monoRaw, now: now,
                                          data: ["header": ProbeDeviceInfo.autoHeader()])
            writeLocked(autoHeader!)
        }
        if runIsAuto, skipInBootLocked(ev, data: data, mono: mono) {
            lock.unlock()
            return
        }
        let record = makeRecordLocked(ev: ev, mono: mono, monoRaw: monoRaw, now: now, data: data)
        writeLocked(record)
        if runIsAuto, bytesInFile > Self.bootFileCap {
            // Rotate the boot file; the next record opens a fresh one with its own header.
            let id = "boot-" + UUID().uuidString.lowercased().prefix(8)
            openFileLocked(runId: id, suffix: id)
            writeLocked(makeRecordLocked(ev: "header", mono: mono, monoRaw: monoRaw, now: now,
                                         data: ["header": ProbeDeviceInfo.autoHeader(), "rotated": .bool(true)]))
        }
        let sinks = Array(continuations.values)
        let watchers = observers
        lock.unlock()
        for sink in sinks {
            if let autoHeader { sink.yield(autoHeader) }
            sink.yield(record)
        }
        for watcher in watchers {
            if let autoHeader { watcher(autoHeader) }
            watcher(record)
        }
        if MetaLogMarker.markedEvents.contains(ev), let lines = MetaLogMarker.shared.countIfDue(nowNs: mono) {
            log("meta_log_mark", data: ["lines": .int(lines), "after": .string(ev)])
        }
    }

    /// Most recent records (newest last), up to `limit`.
    func tail(limit: Int = 200) -> [ProbeRecord] {
        lock.lock(); defer { lock.unlock() }
        return Array(tailBuffer.suffix(limit))
    }

    /// s1023 journal: `observer` sees every record (and an automatic boot header) synchronously, in seq order per thread,
    /// on the thread that logged it and after the lock is released, so it may log itself. It must stay O(1) and never
    /// wait (the conversation journal only enqueues). Unlike `records()` it never drops a record.
    func addObserver(_ observer: @escaping @Sendable (ProbeRecord) -> Void) {
        lock.lock()
        observers.append(observer)
        lock.unlock()
    }

    /// Live stream of new records (for the on-screen event tail). Each call
    /// returns an independent stream; several may be open at once.
    func records() -> AsyncStream<ProbeRecord> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(200)) { continuation in
            lock.lock()
            continuations[id] = continuation
            lock.unlock()
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                self.lock.lock()
                self.continuations[id] = nil
                self.lock.unlock()
            }
        }
    }

    // MARK: Export

    /// Waits for queued writes, fsyncs, and returns the current run's file
    /// for the share sheet (nil before the first record).
    func exportURL() -> URL? {
        flush()
        return fileURL
    }

    /// Drains the write queue and fsyncs the current file.
    func flush() {
        ioQueue.sync { try? self.handle?.synchronize() }
    }

    /// All JSONL files written so far, newest first.
    func allLogFiles() -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return files.filter { $0.pathExtension == "jsonl" }.sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    // MARK: Private (call with `lock` held)

    private func makeRecordLocked(ev: String, mono: UInt64, monoRaw: UInt64, now: Date,
                                  data: [String: JSONValue]) -> ProbeRecord {
        seq += 1
        return ProbeRecord(seq: seq, run: runId, cfg: cfg, item: item, step: step, ev: ev,
                           mono_ns: mono, mono_raw_ns: monoRaw,
                           wall: wallFormatter.string(from: now), data: data)
    }

    /// Boot-file sampling: `audio_levels` at most once per second, and no streaming delta
    /// server events (an operator run keeps everything).
    private func skipInBootLocked(_ ev: String, data: [String: JSONValue], mono: UInt64) -> Bool {
        switch ev {
        case "audio_levels":
            let interval = UInt64(Self.bootAudioLevelsInterval * 1_000_000_000)
            if let last = lastThrottled[ev], mono &- last < interval { return true }
            lastThrottled[ev] = mono
            return false
        case "rt_server", "rt_send":
            let type = data["type"]?.stringValue ?? ""
            return type.hasSuffix(".delta") || type == "input_audio_buffer.append"
        default:
            return false
        }
    }

    private func writeLocked(_ record: ProbeRecord) {
        tailBuffer.append(record)
        if tailBuffer.count > tailLimit { tailBuffer.removeFirst(tailBuffer.count - tailLimit) }
        guard var encoded = try? encoder.encode(record) else { dropped += 1; return }
        encoded.append(0x0A)
        bytesInFile += encoded.count
        let line = encoded
        ioQueue.async { [weak self] in
            guard let self else { return }
            guard let handle = self.handle else { self.countDrop(); return }
            do { try handle.write(contentsOf: line) } catch { self.countDrop() }
        }
    }

    private func countDrop() {
        lock.lock(); dropped += 1; lock.unlock()
    }

    private func openFileLocked(runId id: String, suffix: String) {
        let stamp = wallFormatter.string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let url = directory.appendingPathComponent("probe-\(stamp)-\(suffix).jsonl")
        runId = id
        currentFile = url
        bytesInFile = 0
        // Swap the handle on the IO queue so writes queued for the previous run
        // still land in the previous file, in order.
        ioQueue.async { [weak self] in
            guard let self else { return }
            try? self.handle?.synchronize()
            try? self.handle?.close()
            FileManager.default.createFile(atPath: url.path, contents: nil)
            self.handle = try? FileHandle(forWritingTo: url)
        }
    }
}
