// Voice memo segment encoding and the capture worker (Build A, docs/BUILD_A_PLAN.md D7, D8; owner M).
// PURE FILE (Foundation + AVFoundation only; compiled into AsterPocketTests). Moved here from
// Memo/MemoCapture.swift by Patch A1 so the segment path is unit-tested.
//
// Patch A1 (runA3, 1 Oct: `memo_stop {seconds:52, segments:0}` -> "Nothing was heard"): the memo
// was recorded with the phone locked. Segment files use `.completeUnlessOpen`, so a closed file
// cannot be read back until the phone is unlocked, and `close()` silently returned nil. Every
// segment now also keeps its 16 kHz samples in memory (at most ~61 s, ~1.95 MB); when the file
// cannot be read back (locked phone) or could not be written, the segment is sent as an in-memory
// WAV built from those samples (`memo_encode {ok:false, step:"read", fallback:"wav_memory"}`).
// The raw audio never needs a file to be re-opened while locked. Nothing here is hardware-verified.

@preconcurrency import AVFoundation
import Foundation

// MARK: - WAV

enum MemoWAV {
    /// 16-bit little-endian mono PCM in a 44-byte RIFF/WAVE header.
    static func encode(_ samples: [Int16], sampleRate: Int) -> Data {
        let dataBytes = samples.count * 2
        var d = Data(capacity: 44 + dataBytes)
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        d.append(contentsOf: Array("RIFF".utf8)); u32(UInt32(36 + dataBytes))
        d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(1)
        u32(UInt32(sampleRate)); u32(UInt32(sampleRate * 2)); u16(2); u16(16)
        d.append(contentsOf: Array("data".utf8)); u32(UInt32(dataBytes))
        samples.withUnsafeBytes { raw in
            if CFByteOrderGetCurrent() == CFByteOrder(CFByteOrderLittleEndian.rawValue) {
                d.append(contentsOf: raw)
            } else {
                for s in samples { withUnsafeBytes(of: s.littleEndian) { d.append(contentsOf: $0) } }
            }
        }
        return d
    }
}

// MARK: - Segment encoder

/// Resamples Int16 mono at the capture rate to 16 kHz float and writes it to a temporary
/// `.m4a` (AAC) file per segment; `close()` returns the bytes and deletes the file. The same
/// samples are kept in memory for the segment so `close()` never depends on re-opening the file.
final class MemoSegmentEncoder {
    static let outputRate: Double = 16_000
    let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: MemoSegmentEncoder.outputRate,
                                  channels: 1, interleaved: false)!
    private var converter: AVAudioConverter?
    private var inputFormat: AVAudioFormat?
    private var file: AVAudioFile?
    private var url: URL?
    private var contentType = "audio/mp4"
    /// AAC failed once on this phone: later segments are WAV (16 kHz 16-bit, < 2 MB per 60 s).
    private var useWAV = false
    /// 16 kHz frames in the open segment (converted, whether or not the file write worked).
    private(set) var framesInSegment: Int64 = 0
    /// Frames the file actually holds.
    private var framesInFile: Int64 = 0
    /// In-memory 16 kHz copy of the open segment (the locked-phone fallback).
    private var pcm: [Int16] = []
    /// Logged once per segment.
    private var convertFailedLogged = false
    private let directory: URL
    private let log: (String, [String: JSONValue]) -> Void
    private let readBack: (URL) throws -> Data
    /// Tests: false skips the file and keeps the in-memory path only.
    private let useFile: Bool

    var segmentSeconds: Double { Double(framesInSegment) / Self.outputRate }

    init(directory: URL = MemoSegmentEncoder.directory, useFile: Bool = true,
         log: @escaping (String, [String: JSONValue]) -> Void = { _, _ in },
         readBack: @escaping (URL) throws -> Data = { try Data(contentsOf: $0) }) {
        self.directory = directory
        self.useFile = useFile
        self.log = log
        self.readBack = readBack
        pcm.reserveCapacity(Int(Self.outputRate * (MemoLimits.segmentSeconds + 2)))
    }

    /// Appends captured samples; returns the 16 kHz buffer (for the stop listener), or nil.
    func append(_ samples: [Int16], sampleRate: Double) -> AVAudioPCMBuffer? {
        guard !samples.isEmpty, sampleRate > 0 else { return nil }
        guard let converted = convert(samples, sampleRate: sampleRate) else {
            if !convertFailedLogged {
                convertFailedLogged = true
                log("memo_encode", ["ok": false, "step": "convert", "rate": .double(sampleRate)])
            }
            return nil
        }
        let n = Int(converted.frameLength)
        if let ch = converted.floatChannelData?[0] {
            for i in 0..<n {
                let v = max(-1, min(1, ch[i]))
                pcm.append(Int16((v * 32767).rounded()))
            }
        }
        framesInSegment += Int64(n)
        if useFile {
            if file == nil { openFile() }
            if let file {
                do {
                    try file.write(from: converted)
                    framesInFile += Int64(n)
                } catch {
                    log("memo_encode", ["ok": false, "step": "write", "wav": .bool(useWAV)])
                }
            }
        }
        return converted
    }

    /// Closes the open segment: (bytes, content type), or nil when nothing was captured.
    func close() -> (data: Data, contentType: String)? {
        let frames = framesInSegment
        let fileFrames = framesInFile
        let shadow = pcm
        let type = contentType
        let openURL = url
        file = nil   // AVAudioFile finalises the container when released.
        url = nil
        framesInSegment = 0
        framesInFile = 0
        convertFailedLogged = false
        pcm.removeAll(keepingCapacity: true)
        defer { if let openURL { try? FileManager.default.removeItem(at: openURL) } }
        guard frames > 0 else { return nil }
        // The file is used only when it holds every frame of the segment.
        if let openURL, fileFrames == frames {
            do {
                let data = try readBack(openURL)
                if !data.isEmpty { return (data, type) }
                log("memo_encode", ["ok": false, "step": "read", "empty": true, "fallback": "wav_memory"])
            } catch {
                let ns = error as NSError
                log("memo_encode", ["ok": false, "step": "read", "code": .int(ns.code), "fallback": "wav_memory"])
            }
        } else if useFile {
            log("memo_encode", ["ok": false, "step": openURL == nil ? "no_file" : "partial_file", "fallback": "wav_memory"])
        }
        guard !shadow.isEmpty else { return nil }
        return (MemoWAV.encode(shadow, sampleRate: Int(Self.outputRate)), "audio/wav")
    }

    private func convert(_ samples: [Int16], sampleRate: Double) -> AVAudioPCMBuffer? {
        if inputFormat?.sampleRate != sampleRate {
            guard let fmt = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: sampleRate, channels: 1, interleaved: true) else { return nil }
            inputFormat = fmt
            converter = AVAudioConverter(from: fmt, to: outFormat)
        }
        guard let inputFormat, let converter,
              let input = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(samples.count)) else { return nil }
        input.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { src in
            guard let dst = input.int16ChannelData?[0], let base = src.baseAddress else { return }
            dst.update(from: base, count: samples.count)
        }
        let capacity = AVAudioFrameCount(Double(samples.count) * Self.outputRate / sampleRate) + 256
        guard let output = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: capacity) else { return nil }
        let feed = ConverterFeed(input)
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, outStatus in
            guard let next = feed.take() else {
                outStatus.pointee = .noDataNow
                return nil
            }
            outStatus.pointee = .haveData
            return next
        }
        guard status != .error, output.frameLength > 0 else { return nil }
        return output
    }

    /// tmp/memo: raw segments live here only until uploaded (`close()` deletes each one).
    static var directory: URL { FileManager.default.temporaryDirectory.appendingPathComponent("memo", isDirectory: true) }

    /// Review fix: segments left behind by a crash or jetsam mid-memo are deleted before any new
    /// recording (MemoController init). Returns how many files were removed.
    @discardableResult
    static func sweepLeftovers(in dir: URL = MemoSegmentEncoder.directory) -> Int { MemoFiles.sweep(dir) }

    /// Data protection for raw memo audio: `.completeUnlessOpen`, so an open segment can still be
    /// written while the phone locks during a background recording, while a closed or left-over
    /// file is unreadable while locked. Patch A1: that is why `close()` falls back to the
    /// in-memory copy when the read-back fails.
    static let protection = FileProtectionType.completeUnlessOpen

    private func openFile() {
        let dir = directory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                 attributes: [.protectionKey: Self.protection])
        try? FileManager.default.setAttributes([.protectionKey: Self.protection], ofItemAtPath: dir.path)
        if !useWAV {
            let target = dir.appendingPathComponent(UUID().uuidString + ".m4a")
            let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: Self.outputRate,
                                           AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 32_000]
            if let f = try? AVAudioFile(forWriting: target, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false) {
                try? FileManager.default.setAttributes([.protectionKey: Self.protection], ofItemAtPath: target.path)
                file = f
                url = target
                contentType = "audio/mp4"
                return
            }
            useWAV = true
            log("memo_encode", ["ok": false, "step": "aac_open", "fallback": "wav"])
        }
        let target = dir.appendingPathComponent(UUID().uuidString + ".wav")
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: Self.outputRate,
                                       AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
                                       AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false]
        if let f = try? AVAudioFile(forWriting: target, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false) {
            try? FileManager.default.setAttributes([.protectionKey: Self.protection], ofItemAtPath: target.path)
            file = f
            url = target
            contentType = "audio/wav"
        } else {
            log("memo_encode", ["ok": false, "step": "wav_open"])
        }
    }
}

/// Hands one input buffer to `AVAudioConverter`'s input block exactly once (the block is called
/// synchronously inside `convert`; the box only satisfies the Sendable check).
private final class ConverterFeed: @unchecked Sendable {
    private var buffer: AVAudioPCMBuffer?
    init(_ buffer: AVAudioPCMBuffer) { self.buffer = buffer }
    func take() -> AVAudioPCMBuffer? {
        defer { buffer = nil }
        return buffer
    }
}

// MARK: - Stop listener seam

/// The on-device stop listener (`MemoStopListener` in the app; nil in tests).
protocol MemoStopListening: AnyObject, Sendable {
    func start()
    func append(_ buffer: AVAudioPCMBuffer)
    func shouldStop() -> Bool
    func stop()
}

// MARK: - Capture worker

/// Owns the tap drain, encoder, meter and stop listener on one serial queue. Callbacks arrive on
/// the main actor.
final class MemoCaptureWorker: @unchecked Sendable {
    struct Summary: Sendable {
        var seconds: Double
        var levels: MemoLevelStats?
        var dropped: Int
        var lastSegment: (data: Data, contentType: String)?
        /// The last segment's number (nil when there was none).
        var lastSeq: Int?
        /// Segments closed in all, the last one included.
        var segments: Int
        /// Patch A1: audio was captured but no segment could be produced (encoder failure).
        var captureFailed: Bool
    }

    let tap: MemoTapBuffer
    private let queue = DispatchQueue(label: "app.aster.pocket.memo", qos: .userInitiated)
    private var timer: DispatchSourceTimer?
    private let encoder: MemoSegmentEncoder
    private var meter = MemoLevelMeter()
    private let listener: MemoStopListening?
    private var capturedSeconds: Double = 0
    private var dropped = 0
    private let stateLock = NSLock()
    private var lastFrameNs: UInt64
    /// Segments closed so far (queue-confined): each gets its number here, so the order never
    /// depends on when the main actor delivers it.
    private var closedSegments = 0

    /// A segment closed (60 s): upload it as `seq`.
    var onSegment: (@MainActor (Data, String, Int) -> Void)?
    /// The on-device listener heard a settled stop phrase.
    var onStopPhrase: (@MainActor () -> Void)?

    init(listener: MemoStopListening?, encoder: MemoSegmentEncoder = MemoSegmentEncoder(),
         tap: MemoTapBuffer = MemoTapBuffer()) {
        self.listener = listener
        self.encoder = encoder
        self.tap = tap
        lastFrameNs = Self.monoNs()
    }

    private static func monoNs() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

    /// Seconds since the last captured frame (the route-loss check).
    var secondsSinceLastFrame: Double {
        let last = stateLock.withLock { lastFrameNs }
        let now = Self.monoNs()
        return now >= last ? Double(now - last) / 1e9 : 0
    }

    var seconds: Double { stateLock.withLock { capturedSeconds } }

    func start() {
        listener?.start()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.1, repeating: 0.1)
        t.setEventHandler { [weak self] in self?.drainOnce(callbacks: true) }
        timer = t
        t.resume()
    }

    /// Tests: one drain on the worker queue (as the 100 ms timer does).
    func drainNowForTesting() { queue.sync { drainOnce(callbacks: true) } }

    private func drainOnce(callbacks: Bool) {
        let drained = tap.drain()
        dropped += drained.dropped
        guard !drained.samples.isEmpty, drained.sampleRate > 0 else { return }
        stateLock.withLock {
            lastFrameNs = Self.monoNs()
            capturedSeconds += Double(drained.samples.count) / drained.sampleRate
        }
        meter.add(drained.samples, sampleRate: drained.sampleRate)
        // At most 1 s per append, so a segment closes within ~1 s of 60 s even after a backlog
        // (a WAV fallback segment stays under aster-api's 2 MiB limit).
        let slice = max(1, Int(drained.sampleRate))
        var start = 0
        while start < drained.samples.count {
            let end = min(drained.samples.count, start + slice)
            let part = start == 0 && end == drained.samples.count ? drained.samples : Array(drained.samples[start..<end])
            start = end
            if let buffer = encoder.append(part, sampleRate: drained.sampleRate), callbacks { listener?.append(buffer) }
            if MemoPolicy.segmentDue(segmentSeconds: encoder.segmentSeconds), let segment = encoder.close() {
                let callback = onSegment
                let seq = closedSegments
                closedSegments += 1
                Task { @MainActor in callback?(segment.data, segment.contentType, seq) }
            }
        }
        if callbacks, listener?.shouldStop() == true {
            let callback = onStopPhrase
            Task { @MainActor in callback?() }
        }
    }

    /// Stops the timer and the listener, drains what is left and closes the last segment.
    func finish() async -> Summary {
        await withCheckedContinuation { (continuation: CheckedContinuation<Summary, Never>) in
            queue.async { [self] in
                timer?.cancel()
                timer = nil
                listener?.stop()
                drainOnce(callbacks: false)
                let pending = encoder.segmentSeconds > 0
                let last = encoder.close()
                var lastSeq: Int?
                if last != nil {
                    lastSeq = closedSegments
                    closedSegments += 1
                }
                let seconds = stateLock.withLock { capturedSeconds }
                let summary = Summary(seconds: seconds, levels: meter.stats(),
                                      dropped: dropped, lastSegment: last, lastSeq: lastSeq, segments: closedSegments,
                                      captureFailed: (pending && last == nil) || (seconds > 0 && closedSegments == 0))
                continuation.resume(returning: summary)
            }
        }
    }
}
