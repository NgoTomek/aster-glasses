// Speech-path logic shared by the custom WebRTC audio device and the earcon player
// (LENS_EXPERIENCE.md §1 T2/T3, §4.1 SPEAKING, §7 "Path", PM 3-6). Owner: P4.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests).
// Nothing here has run against the glasses. Every threshold, hangover and gain is
// provisional and tagged with the hardware test that will set it.
//
// Real-time rule: the types used on the audio render threads (`EarconMixer.mix`,
// `PlayoutActivity.observe`, `CaptureRing`, `PCMLevel`) never allocate, never log and
// never block. The render thread only ever *tries* a lock (`RTLock.tryLock`); when the
// lock is busy it skips that cycle's earcon mix rather than wait (the earcon starts one
// IO buffer later; no samples are lost or repeated).

import Foundation

// MARK: - Lock

/// `os_unfair_lock` on a stable heap address. `tryLock` is the only call a render
/// thread makes; app threads may `lock`.
final class RTLock: @unchecked Sendable {
    private let raw: UnsafeMutablePointer<os_unfair_lock>

    init() {
        raw = .allocate(capacity: 1)
        raw.initialize(to: os_unfair_lock())
    }

    deinit {
        raw.deinitialize(count: 1)
        raw.deallocate()
    }

    func lock() { os_unfair_lock_lock(raw) }
    func unlock() { os_unfair_lock_unlock(raw) }
    func tryLock() -> Bool { os_unfair_lock_trylock(raw) }

    @discardableResult
    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock()
        defer { unlock() }
        return try body()
    }
}

// MARK: - Levels

enum PCMLevel {
    /// Peak of interleaved Int16 samples as 0...1. Render-thread safe.
    static func peak(_ samples: UnsafePointer<Int16>, count: Int) -> Float {
        var maxMagnitude: Int32 = 0
        for i in 0..<max(0, count) {
            let v = Int32(samples[i])
            let m = v < 0 ? -v : v
            if m > maxMagnitude { maxMagnitude = m }
        }
        return min(1, Float(maxMagnitude) / 32767)
    }
}

/// Earcon level relative to Aster's speech (§7 "Level"): about −6 dB under speech
/// while speech is playing, otherwise the rendered peak (0.35, ack 0.25) as is. [HW H7]
enum EarconLevel {
    /// −6 dB as a linear factor. [HW H7]
    static let underSpeech: Float = 0.501
    /// Never quieter than this fraction of the rendered level (stays audible). [HW H7]
    static let minimumGain: Float = 0.3

    /// Gain applied to a rendered earcon whose own peak is `earconPeak`.
    /// `speechPeak` is the recent peak of Aster's speech (nil or ~0 when silent).
    static func gain(earconPeak: Float, speechPeak: Float?) -> Float {
        guard let speechPeak, speechPeak > 0.01, earconPeak > 0 else { return 1 }
        let target = speechPeak * underSpeech
        return min(1, max(minimumGain, target / earconPeak))
    }
}

// MARK: - Playout activity (SPEAKING evidence, §4.1)

/// Derives "Aster's audio is audible" from the samples actually handed to the output
/// unit, never from `output_audio_buffer.*` network events (PM 3).
///
/// Fed once per render cycle with the peak of the *remote speech* samples only
/// (earcons are mixed in afterwards and never count as speech).
struct PlayoutActivity: Equatable, Sendable {
    /// A buffer whose peak is above this counts as audible speech. WebRTC fills gaps
    /// with silence or very low comfort noise. [HW H6]
    var audibleThreshold: Float = 0.004
    /// Quiet time after the last audible buffer before the queue counts as drained.
    /// Bridges the gaps between words. [HW H6]
    var hangoverNs: UInt64 = 350_000_000

    /// End time (mono ns) of the last audible buffer. 0 = never.
    private(set) var lastAudibleEndNs: UInt64 = 0
    /// Start time of the current audible run (first audible sample). 0 = none.
    private(set) var runStartNs: UInt64 = 0
    /// Recent speech peak (decays), for the earcon trim.
    private(set) var recentPeak: Float = 0
    private var recentPeakNs: UInt64 = 0

    init(audibleThreshold: Float = 0.004, hangoverNs: UInt64 = 350_000_000) {
        self.audibleThreshold = audibleThreshold
        self.hangoverNs = hangoverNs
    }

    /// One render cycle: `peak` of the speech samples, covering `[startNs, endNs)`.
    mutating func observe(peak: Float, startNs: UInt64, endNs: UInt64) {
        if peak >= audibleThreshold {
            if !isActive(at: startNs) { runStartNs = startNs }
            lastAudibleEndNs = endNs
            if peak >= recentPeak || endNs &- recentPeakNs > 3_000_000_000 {
                recentPeak = peak
                recentPeakNs = endNs
            }
        }
    }

    /// True while audible samples were played less than `hangoverNs` ago.
    func isActive(at nowNs: UInt64) -> Bool {
        lastAudibleEndNs > 0 && nowNs < lastAudibleEndNs &+ hangoverNs
    }

    /// When the queue last drained (end of the last audible buffer), once the hangover
    /// has passed; 0 while still active or never played.
    func drainedNs(at nowNs: UInt64) -> UInt64 {
        isActive(at: nowNs) ? 0 : lastAudibleEndNs
    }

    /// Speech peak within the last 3 s (nil when Aster has been silent).
    func speechPeak(at nowNs: UInt64) -> Float? {
        guard recentPeakNs > 0, nowNs &- recentPeakNs < 3_000_000_000 else { return nil }
        return recentPeak
    }

    /// Forget the current run (barge-in flush, device rebuilt).
    mutating func reset(at nowNs: UInt64) {
        if isActive(at: nowNs) { lastAudibleEndNs = nowNs &- hangoverNs }
        runStartNs = 0
    }
}

// MARK: - Earcon mixer (§7 "Path")

/// Mixes rendered earcons into the playout samples of the one audio device that also
/// plays Aster's speech, so the echo canceller sees them as reference [HW H6].
///
/// App threads `enqueue`; the render thread `mix`es. Slots are preallocated, so the
/// render thread never allocates or frees memory.
final class EarconMixer: @unchecked Sendable {
    /// The process-wide speech path (there is one audio device per process).
    static let shared = EarconMixer()

    struct Completed: Equatable, Sendable {
        let earcon: Earcon
        let token: Int
        /// Mono ns when the first / last sample was mixed into the output (0 = never mixed).
        let startNs: UInt64
        let endNs: UInt64
        /// Dropped before it finished (barge-in, rate change, device stopped).
        let dropped: Bool
    }

    private struct Slot {
        var samples: UnsafeMutablePointer<Float>
        var capacity: Int
        var count = 0
        var position = 0
        var delayFrames = 0
        var sampleRate: Double = 0
        var earcon: Earcon = .ack
        var peak: Float = 0
        var token = 0
        var busy = false
        var startNs: UInt64 = 0
        var dropRequested = false
    }

    static let slotCount = 6
    /// 1 s at 48 kHz: every earcon plus lead-in and a 0.5 s delay fits. [§7]
    static let slotCapacity = 48_000

    private let lock = RTLock()
    private var slots: [Slot]
    private var completed: [Completed] = []
    private var nextToken = 1
    /// Output rate of the running device (0 = no speech path running).
    private var runningRate: Double = 0

    init() {
        slots = (0..<Self.slotCount).map { _ in
            let p = UnsafeMutablePointer<Float>.allocate(capacity: Self.slotCapacity)
            p.initialize(repeating: 0, count: Self.slotCapacity)
            return Slot(samples: p, capacity: Self.slotCapacity)
        }
        completed.reserveCapacity(64)
    }

    deinit {
        for s in slots { s.samples.deallocate() }
    }

    // MARK: Device side

    /// Called by the audio device when its output starts / changes rate (0 when stopped).
    /// Queued earcons rendered at another rate are dropped (they would play off-pitch).
    func setOutputRate(_ rate: Double) {
        lock.withLock {
            runningRate = rate
            for i in slots.indices where slots[i].busy && slots[i].sampleRate != rate {
                finishLocked(i, endNs: 0, dropped: true)
            }
        }
    }

    /// Mixes due earcons into `out` (interleaved Int16, `channels` per frame).
    /// Render-thread safe: tries the lock and skips this cycle if it is busy.
    /// Returns true when any earcon sample was written.
    @discardableResult
    func mix(into out: UnsafeMutablePointer<Int16>, frames: Int, channels: Int,
             speechPeak: Float?, nowNs: UInt64, cycleEndNs: UInt64) -> Bool {
        guard frames > 0, channels > 0, lock.tryLock() else { return false }
        defer { lock.unlock() }
        var wrote = false
        for i in slots.indices where slots[i].busy {
            if slots[i].dropRequested {
                finishLocked(i, endNs: nowNs, dropped: true)
                continue
            }
            let gain = slots[i].peak > 0
                ? EarconLevel.gain(earconPeak: slots[i].peak, speechPeak: speechPeak) : 1
            var f = 0
            if slots[i].delayFrames > 0 {
                let skip = min(slots[i].delayFrames, frames)
                slots[i].delayFrames -= skip
                f = skip
            }
            while f < frames && slots[i].position < slots[i].count {
                if slots[i].startNs == 0 { slots[i].startNs = nowNs }
                let v = slots[i].samples[slots[i].position] * gain * 32767
                for c in 0..<channels {
                    let idx = f * channels + c
                    let sum = Float(out[idx]) + v
                    out[idx] = Int16(max(-32768, min(32767, sum)))
                }
                slots[i].position += 1
                f += 1
                wrote = true
            }
            if slots[i].position >= slots[i].count && slots[i].delayFrames == 0 {
                finishLocked(i, endNs: cycleEndNs, dropped: false)
            }
        }
        return wrote
    }

    /// The device stopped: everything still queued is dropped (it never played).
    func deviceStopped(nowNs: UInt64) {
        lock.withLock {
            runningRate = 0
            for i in slots.indices where slots[i].busy { finishLocked(i, endNs: 0, dropped: true) }
        }
    }

    // MARK: App side

    /// Output rate of the running speech path, or 0 when no device is playing.
    var outputRate: Double { lock.withLock { runningRate } }

    /// Frames still to be mixed (including delays), at the running rate.
    var pendingFrames: Int {
        lock.withLock {
            slots.filter(\.busy).map { $0.delayFrames + ($0.count - $0.position) }.reduce(0, +)
        }
    }

    /// Queues mono samples rendered at `sampleRate`. Returns a token, or nil when no
    /// device is running at that rate or every slot is busy.
    func enqueue(_ samples: [Float], sampleRate: Double, earcon: Earcon, delayFrames: Int = 0) -> Int? {
        lock.withLock {
            guard runningRate > 0, sampleRate == runningRate,
                  let i = slots.firstIndex(where: { !$0.busy }) else { return nil }
            let n = min(samples.count, slots[i].capacity)
            samples.withUnsafeBufferPointer { src in
                if let base = src.baseAddress { slots[i].samples.update(from: base, count: n) }
            }
            var peak: Float = 0
            for k in 0..<n { peak = max(peak, abs(samples[k])) }
            slots[i].count = n
            slots[i].position = 0
            slots[i].delayFrames = max(0, delayFrames)
            slots[i].sampleRate = sampleRate
            slots[i].earcon = earcon
            slots[i].peak = peak
            slots[i].token = nextToken
            slots[i].busy = true
            slots[i].startNs = 0
            slots[i].dropRequested = false
            nextToken += 1
            return slots[i].token
        }
    }

    /// Barge-in (§7: no earcon after a barge-in): drop every queued earcon that is not
    /// a privacy indicator (mic-open / mic-close keep playing, T3).
    func dropNonPrivacy() {
        lock.withLock {
            for i in slots.indices where slots[i].busy && !slots[i].earcon.isPrivacyIndicator {
                slots[i].dropRequested = true
            }
        }
    }

    /// s1025 r3 (T3): the output became the phone's own receiver or speaker: every queued earcon is dropped at once,
    /// privacy indicators included (the phone is not the glasses), unlike the barge-in drop. The running rate stays.
    /// Returns the dropped tokens; their records still come through `drainCompleted`, as dropped.
    @discardableResult
    func dropAll() -> [Int] {
        lock.withLock {
            var tokens: [Int] = []
            for i in slots.indices where slots[i].busy {
                tokens.append(slots[i].token)
                finishLocked(i, endNs: 0, dropped: true)
            }
            return tokens
        }
    }

    // MARK: Barge-in marker (§7: "No earcon ever plays after a barge-in")

    private var bargeInNs: UInt64 = 0

    /// A pinch Stop or a voice barge-in happened at `nowNs`.
    func noteBargeIn(nowNs: UInt64) { lock.withLock { bargeInNs = nowNs } }
    /// Aster is audible again: the barge-in no longer applies.
    func clearBargeIn() { lock.withLock { bargeInNs = 0 } }
    /// Mono ns of the barge-in still in force (0 = none).
    var lastBargeInNs: UInt64 { lock.withLock { bargeInNs } }

    /// Takes the finished / dropped records (app thread; for the `earcon` log).
    func drainCompleted() -> [Completed] {
        lock.withLock {
            let out = completed
            completed.removeAll(keepingCapacity: true)
            return out
        }
    }

    private func finishLocked(_ i: Int, endNs: UInt64, dropped: Bool) {
        // `completed` has reserved capacity; past 64 unread records the oldest are
        // not recorded rather than grow the array on the render thread.
        if completed.count < completed.capacity {
            completed.append(Completed(earcon: slots[i].earcon, token: slots[i].token,
                                       startNs: slots[i].startNs, endNs: dropped ? 0 : endNs, dropped: dropped))
        }
        slots[i].busy = false
        slots[i].count = 0
        slots[i].position = 0
        slots[i].delayFrames = 0
        slots[i].startNs = 0
        slots[i].dropRequested = false
    }
}

// MARK: - Capture ring (cold-start pre-roll, D7)

/// Fixed-capacity FIFO of mono Int16 frames used by one thread (the capture callback).
/// Holds at most `capacity` frames; on overflow the OLDEST frames are discarded.
struct CaptureRing {
    private var storage: [Int16]
    private var head = 0
    private(set) var count = 0
    /// Frames discarded because the ring was full (the 5 s cap of §4.3).
    private(set) var overflowed = 0
    var capacity: Int { storage.count }
    /// Effective cap (≤ capacity), e.g. 5 s at the current sample rate.
    var limit: Int {
        didSet { limit = min(max(1, limit), storage.count) }
    }

    init(capacity: Int) {
        storage = Array(repeating: 0, count: max(1, capacity))
        limit = max(1, capacity)
    }

    mutating func push(_ samples: UnsafePointer<Int16>, count n: Int) {
        guard n > 0 else { return }
        for k in 0..<n {
            while count >= limit {
                head = (head + 1) % storage.count
                count -= 1
                overflowed += 1
            }
            storage[(head + count) % storage.count] = samples[k]
            count += 1
        }
    }

    /// Copies up to `max` frames into `out` (FIFO) and returns how many.
    mutating func pop(into out: UnsafeMutablePointer<Int16>, max limit: Int) -> Int {
        let n = min(limit, count)
        for k in 0..<n { out[k] = storage[(head + k) % storage.count] }
        head = (head + n) % storage.count
        count -= n
        return n
    }

    mutating func clear() {
        head = 0
        count = 0
        overflowed = 0
    }
}

/// How fast a pre-roll backlog is handed to WebRTC once recording starts: each capture
/// callback delivers its own frames plus up to `catchUp − 1` times as many from the
/// backlog, so a 2 s backlog adds at most 2 s of extra latency that shrinks to zero. [HW H5]
enum PreRollPacing {
    static let catchUp = 2
    /// §4.3: the buffer holds at most 5 s.
    static let maxSeconds: Double = 5

    static func framesToDeliver(backlog: Int, callbackFrames: Int) -> Int {
        min(backlog, max(callbackFrames, callbackFrames * catchUp))
    }
}

// MARK: - Playback watchdog (PM 5)

/// "A playback watchdog ends playback at its duration + 3 s." With WebRTC the duration
/// is not known up front, so the watchdog arms when the server says its output buffer
/// stopped (or the response finished) and fires if local playout is still audible 3 s
/// later (a stuck or looping playout path).
struct PlaybackWatchdog: Equatable, Sendable {
    var graceNs: UInt64 = 3_000_000_000
    private(set) var armedAtNs: UInt64 = 0

    init(graceNs: UInt64 = 3_000_000_000) { self.graceNs = graceNs }

    mutating func serverAudioEnded(at nowNs: UInt64) { if armedAtNs == 0 { armedAtNs = nowNs } }
    mutating func serverAudioStarted() { armedAtNs = 0 }
    mutating func disarm() { armedAtNs = 0 }

    /// True once, when local playout is still active `graceNs` after the server ended.
    mutating func shouldFire(at nowNs: UInt64, playoutActive: Bool) -> Bool {
        guard armedAtNs > 0 else { return false }
        if !playoutActive { armedAtNs = 0; return false }
        guard nowNs >= armedAtNs &+ graceNs else { return false }
        armedAtNs = 0
        return true
    }
}

// MARK: - Route choice (PM 5)

/// "Choose the route once per conversation, after 600 ms with no route changes."
struct RouteQuietTracker: Equatable, Sendable {
    /// [HW H0] Quiet time required before the input is chosen.
    var quietNs: UInt64 = 600_000_000
    private(set) var lastChangeNs: UInt64 = 0

    init(quietNs: UInt64 = 600_000_000) { self.quietNs = quietNs }

    mutating func noteChange(at nowNs: UInt64) { lastChangeNs = nowNs }

    func isQuiet(at nowNs: UInt64) -> Bool {
        lastChangeNs == 0 || nowNs >= lastChangeNs &+ quietNs
    }
}

// MARK: - Echo verdicts per route (G6 → half-duplex)

/// The kind of route a conversation uses, independent of the app-only `AudioConfig`.
enum AudioRouteKind: String, Codable, Sendable, CaseIterable {
    /// Glasses HFP mic and output (C1).
    case glassesHFP
    /// Phone mic, A2DP output to the glasses (C4).
    case phoneMicA2DP
    /// Earbuds HFP mic and output (C5).
    case earbudsHFP
    /// Glasses on-device speech recognition as text, A2DP output (C2): never full duplex.
    case glassesASRText
}

/// Result of the H6 / G6 echo test on one route.
enum EchoVerdict: String, Codable, Sendable {
    /// Not measured yet.
    case untested
    /// 0 self-triggers in the G6 test: voice barge-in stays on.
    case passed
    /// Self-triggers seen: voice barge-in off, the SPEAKING note says `Pinch to stop`.
    case failed
}

enum DuplexPolicy {
    /// True when voice barge-in must be off on `route` (§4.1 note `ⓘ Pinch to stop`).
    /// Untested routes stay full duplex: the echo canceller is assumed, not proven, and
    /// `Stop` is the primary action while Aster speaks either way (T4). [HW H6]
    static func isHalfDuplex(_ route: AudioRouteKind, verdict: EchoVerdict) -> Bool {
        if route == .glassesASRText { return true }
        return verdict == .failed
    }
}

// MARK: - Voice memo tap (Build A, docs/BUILD_A_PLAN.md D7; owner M)

/// Hand-off of captured mic frames from the capture callback (one writer) to the memo
/// recorder (one reader) while a voice memo records. The writer only ever *tries* the lock.
/// Patch A1 (runA3 `dropped_frames:13616`): when the lock is busy the frames are no longer
/// dropped but parked in a writer-only stash (preallocated, `stashCapacity` frames) and
/// published at the next write that gets the lock; `drain()` holds the lock only for at most two
/// block copies into a preallocated scratch buffer (it never allocates under the lock). Frames
/// are dropped (and counted) only when the reader fell behind and the buffer is full, when the
/// stash overflows (the lock stayed busy for a whole stash), or on a sample-rate change with
/// frames still buffered (a route rebuild mid-memo). Holds mono Int16 frames at one rate. [HW H0]
final class MemoTapBuffer: @unchecked Sendable {
    struct Drained: Equatable, Sendable {
        var samples: [Int16]
        var sampleRate: Double
        /// Frames lost since the previous drain (buffer full, stash full, or a rate change).
        var dropped: Int
    }

    private let lock = RTLock()
    private let storage: UnsafeMutablePointer<Int16>
    let capacity: Int
    // Guarded by `lock`.
    private var head = 0
    private var count = 0
    private var dropped = 0
    private var rate: Double = 0
    // Writer-only: frames parked while the lock was busy, and drops folded in at the next write.
    private let stash: UnsafeMutablePointer<Int16>
    let stashCapacity: Int
    private var stashCount = 0
    private var stashRate: Double = 0
    private var writerDropped = 0
    // Reader-only scratch (drain copies into it under the lock, then builds the array outside it).
    private let scratch: UnsafeMutablePointer<Int16>

    /// `capacity` frames (default 10 s at 48 kHz); `stashCapacity` (default 1 s at 48 kHz).
    init(capacity: Int = 480_000, stashCapacity: Int = 48_000) {
        self.capacity = max(1, capacity)
        self.stashCapacity = max(1, stashCapacity)
        storage = .allocate(capacity: self.capacity)
        storage.initialize(repeating: 0, count: self.capacity)
        stash = .allocate(capacity: self.stashCapacity)
        stash.initialize(repeating: 0, count: self.stashCapacity)
        scratch = .allocate(capacity: self.capacity)
        scratch.initialize(repeating: 0, count: self.capacity)
    }

    deinit {
        storage.deallocate()
        stash.deallocate()
        scratch.deallocate()
    }

    /// Capture thread. Never blocks, never allocates. Returns false when the lock was busy (the
    /// frames are then parked in the stash, or counted as dropped when the stash is full).
    @discardableResult
    func write(_ samples: UnsafePointer<Int16>, count n: Int, sampleRate: Double) -> Bool {
        guard n > 0 else { return true }
        guard lock.tryLock() else {
            park(samples, count: n, sampleRate: sampleRate)
            return false
        }
        defer { lock.unlock() }
        dropped &+= writerDropped
        writerDropped = 0
        if stashCount > 0 {
            appendLocked(UnsafePointer(stash), count: stashCount, sampleRate: stashRate)
            stashCount = 0
        }
        appendLocked(samples, count: n, sampleRate: sampleRate)
        return true
    }

    /// Writer-only, lock not held.
    private func park(_ samples: UnsafePointer<Int16>, count n: Int, sampleRate: Double) {
        if stashCount > 0, stashRate != sampleRate {
            writerDropped &+= stashCount
            stashCount = 0
        }
        stashRate = sampleRate
        let room = stashCapacity - stashCount
        let take = min(room, n)
        if take > 0 { (stash + stashCount).update(from: samples, count: take) }
        stashCount += take
        writerDropped &+= n - take
    }

    /// Lock held. Block copies (at most two); a full buffer drops the oldest frames.
    private func appendLocked(_ samples: UnsafePointer<Int16>, count n: Int, sampleRate: Double) {
        guard n > 0 else { return }
        if rate != sampleRate {
            dropped &+= count
            head = 0
            count = 0
            rate = sampleRate
        }
        var src = samples
        var n = n
        if n >= capacity {
            dropped &+= count + (n - capacity)
            src = samples + (n - capacity)
            n = capacity
            head = 0
            count = 0
        }
        let overflow = count + n - capacity
        if overflow > 0 {
            head = (head + overflow) % capacity
            count -= overflow
            dropped &+= overflow
        }
        let tail = (head + count) % capacity
        let first = min(n, capacity - tail)
        (storage + tail).update(from: src, count: first)
        if n > first { storage.update(from: src + first, count: n - first) }
        count += n
    }

    /// Reader (one non-render thread): everything buffered, oldest first. Holds the lock only for
    /// the block copy into the preallocated scratch buffer.
    func drain() -> Drained {
        lock.lock()
        let n = count
        let first = min(n, capacity - head)
        scratch.update(from: storage + head, count: first)
        if n > first { (scratch + first).update(from: storage, count: n - first) }
        let sampleRate = rate
        let lost = dropped
        head = 0
        count = 0
        dropped = 0
        lock.unlock()
        return Drained(samples: Array(UnsafeBufferPointer(start: scratch, count: n)), sampleRate: sampleRate, dropped: lost)
    }

    /// Tests only: runs `body` with the lock held (writes inside it see a busy lock).
    func withLockHeldForTesting(_ body: () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        body()
    }
}

// MARK: - Unit plan while interrupted (Patch A1)

/// What the speech-path device does with its IO unit (Patch A1, runA3 t=253-392 s). An iOS
/// interruption deactivates our session; `AudioOutputUnitStart` re-activates it implicitly and
/// takes the glasses HFP route back from the app that interrupted, which interrupts us again
/// (ten `began` events with no `ended`, each 1.1-2.6 s after one of our unit starts). Rule: once
/// interrupted, the unit is torn down and never built or started again until the interruption is
/// explicitly cleared (the wearer's Talk or an interruption resume opens the capture gate). A
/// route-change rebuild is deferred while interrupted or suspended.
enum SpeechPathUnitPolicy {
    enum Plan: Equatable, Sendable {
        /// Nothing wants IO: tear the unit down.
        case teardown
        /// Interrupted: tear down (if any) and do NOT start or build (`start_while_interrupted` = 0).
        case holdInterrupted
        /// The unit matches and runs.
        case keep
        /// The unit matches but is stopped: start it (build again if the start fails).
        case start
        /// Build a new unit (input / rate changed, or none).
        case build
    }

    static func plan(wantRun: Bool, interrupted: Bool, hasUnit: Bool, unitMatches: Bool, unitRunning: Bool) -> Plan {
        guard wantRun else { return .teardown }
        if interrupted { return .holdInterrupted }
        guard hasUnit, unitMatches else { return .build }
        return unitRunning ? .keep : .start
    }

    enum RouteAction: Equatable, Sendable {
        case ignore
        /// Interrupted or suspended: the new rate is picked up by the next reconcile.
        case deferred
        case rebuild
        case reconcile
    }

    static func routeChange(hasUnit: Bool, interrupted: Bool, suspended: Bool, rateChanged: Bool,
                            inputNoLongerAllowed: Bool) -> RouteAction {
        guard hasUnit || interrupted else { return .ignore }
        guard rateChanged || inputNoLongerAllowed else { return .ignore }
        if interrupted || suspended { return .deferred }
        return rateChanged ? .rebuild : .reconcile
    }

    /// Only an open capture gate (the wearer's Talk in force, or an interruption resume) clears
    /// the interruption. A closing gate never does (runA3: `reconcile("gate_closed")` restarted a
    /// RemoteIO unit inside the interruption).
    static func gateClearsInterruption(open: Bool) -> Bool { open }
}
