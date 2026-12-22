// Voice memo level measurement (how loud speech by other people is).
// Owner: M. PURE FILE (Foundation only; compiled into AsterPocketTests).
//
// 1 s RMS windows (dBFS) over the glasses HFP capture. The beamformed HFP mic favours the
// wearer's mouth, so other people should arrive markedly quieter: `quietSpeechShare` is the share
// of active windows 15-35 dB below the median active level, a PROXY for other voices (it is not
// speaker identification; room noise in that band counts too). Nothing is claimed about room
// capture: the numbers go to the `memo_levels` log and the memo record only. [M] every threshold.

import Foundation

struct MemoLevelMeter: Equatable, Sendable {
    /// Window length in seconds.
    var windowSeconds: Double = 1
    /// A window is "active" when it is this many dB above the quietest tenth (the floor). [M]
    var activeAboveFloorDB: Double = 6
    /// Below this a window is silence whatever the floor. [M]
    var absoluteFloorDBFS: Double = -70
    /// The quieter-voice band below the median active level. [M]
    var quietBand: ClosedRange<Double> = 15...35

    private(set) var windows: [Double] = []
    private var sumSquares: Double = 0
    private var samplesInWindow = 0
    private var rate: Double = 0

    init() {}

    /// Feeds mono Int16 samples at `sampleRate`.
    mutating func add(_ samples: [Int16], sampleRate: Double) {
        guard sampleRate > 0 else { return }
        if rate != sampleRate {
            // A route rebuild changed the rate: the partial window is dropped.
            rate = sampleRate
            sumSquares = 0
            samplesInWindow = 0
        }
        let perWindow = max(1, Int(sampleRate * windowSeconds))
        for s in samples {
            let v = Double(s) / 32768
            sumSquares += v * v
            samplesInWindow += 1
            if samplesInWindow >= perWindow {
                windows.append(Self.dbfs(meanSquare: sumSquares / Double(samplesInWindow)))
                sumSquares = 0
                samplesInWindow = 0
            }
        }
    }

    static func dbfs(meanSquare: Double) -> Double {
        guard meanSquare > 0 else { return -120 }
        return max(-120, 10 * log10(meanSquare))
    }

    static func percentile(_ sorted: [Double], _ p: Double) -> Double {
        guard !sorted.isEmpty else { return -120 }
        let idx = min(sorted.count - 1, max(0, Int((p * Double(sorted.count - 1)).rounded())))
        return sorted[idx]
    }

    /// nil when no full window was captured.
    func stats() -> MemoLevelStats? {
        guard !windows.isEmpty else { return nil }
        let sorted = windows.sorted()
        let p10 = Self.percentile(sorted, 0.10)
        let active = sorted.filter { $0 >= max(absoluteFloorDBFS, p10 + activeAboveFloorDB) }
        var voicedMedian: Double?
        var quietShare: Double?
        if !active.isEmpty {
            let median = Self.percentile(active, 0.5)
            voicedMedian = Self.round1(median)
            let quiet = active.filter { quietBand.contains(median - $0) }.count
            quietShare = Self.round3(Double(quiet) / Double(active.count))
        }
        return MemoLevelStats(windows: windows.count, p10: Self.round1(p10), p50: Self.round1(Self.percentile(sorted, 0.5)),
                              p90: Self.round1(Self.percentile(sorted, 0.9)), voicedMedian: voicedMedian,
                              quietSpeechShare: quietShare)
    }

    private static func round1(_ v: Double) -> Double { (v * 10).rounded() / 10 }
    private static func round3(_ v: Double) -> Double { (v * 1000).rounded() / 1000 }
}
