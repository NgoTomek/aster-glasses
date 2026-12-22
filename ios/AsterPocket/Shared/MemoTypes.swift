// Voice memo shared types (Build A, docs/BUILD_A_PLAN.md §3.1 and §3.3). Owner: coordinator (frozen).
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). Memos use the glasses HFP mic only (no
// phone mic; no camera, so the capture LED stays off); a small REC dot on the lens
// only; Aster stays silent while recording; stop by pinch or voice; transcribed and summarised by
// aster-api; stored encrypted on the phone with memory; askable later. A memo mainly captures the
// wearer's own voice (beamformed HFP): how well other people are heard is MEASURED (`MemoLevelStats`),
// never claimed. Nothing here is hardware-verified.

import Foundation

/// Where a memo start / stop came from (logs only).
enum MemoTrigger: String, Codable, Sendable, CaseIterable {
    case lensRecord     // lens Record button
    case voice          // "Aster, record" (the `record` tool) / "stop recording"
    case lensStop       // lens Stop while recording
    case phone          // phone app
    case limit          // the length cap ended it
    case interrupted    // the route / session went away
}

/// The recorder's state as the lens and the phone see it. Producer: MemoController (owner M);
/// consumers: VoiceLensSnapshot.memo (lens, owner L) and the phone (owner U).
enum MemoPhase: Equatable, Sendable {
    case idle
    /// Recording since this monotonic time (ProbeClock seconds).
    case recording(since: Double)
    /// Stopped; segments uploading / transcribing / summarising.
    case processing
    /// Saved in the vault (id), with the to-do count for the lens confirmation.
    case saved(id: String, todos: Int)
    /// Failed (`code` is a stable wire / local code; never text the wearer said).
    case failed(code: String)
}

/// What the lens needs while a memo records: the REC dot and the elapsed time. nil = no memo.
struct MemoLensState: Equatable, Sendable {
    var since: Double
    /// Length cap reached soon (last 60 s): the lens may show the remaining time.
    var nearLimit = false
}

/// One stored memo (vault record payload, encrypted at rest by the vault; owner M).
struct VoiceMemo: Codable, Equatable, Sendable, Identifiable {
    let id: String
    let createdAt: Date
    var durationSeconds: Double
    /// <= 60 characters, from the server summary.
    var title: String
    /// One or two sentences.
    var summary: String
    /// Short imperative items, at most 8.
    var todos: [String]
    /// Full transcript (stored encrypted; never logged, never sent to the model except in a recall).
    var transcript: String
    /// Measurement of how loud non-wearer speech was (logs/diagnostics only).
    var levels: MemoLevelStats?
}

/// Per-memo level measurement. dBFS of 1 s RMS
/// windows over the HFP capture. `quietSpeechShare`: share of voiced windows 15-35 dB below the
/// wearer's median voiced level (a proxy for other people; not speaker identification).
struct MemoLevelStats: Codable, Equatable, Sendable {
    var windows: Int
    var p10: Double
    var p50: Double
    var p90: Double
    var voicedMedian: Double?
    var quietSpeechShare: Double?
}

/// Wire: `POST /api/device/memo/segment` answer (BUILD_A_PLAN §3.3).
struct MemoSegmentResult: Codable, Equatable, Sendable {
    let text: String
    let seq: Int
}

/// Wire: `POST /api/device/memo/summary` answer (BUILD_A_PLAN §3.3).
struct MemoSummaryResult: Codable, Equatable, Sendable {
    let title: String
    let summary: String
    let todos: [String]
}

/// Limits (BUILD_A_PLAN §3.3). [M] = unmeasured on the glasses.
enum MemoLimits {
    /// Segment length uploaded while recording (server cap: 2 MB per segment).
    static let segmentSeconds: Double = 60
    /// Longest memo in Build A. [M]
    static let maxSeconds: Double = 30 * 60
    /// Transcript characters sent for the summary (server cap: 40,000).
    static let maxTranscriptChars = 40_000
    static let maxTodos = 8
    /// aster-api's own upstream deadlines (backend/ai_backend.py MEMO_SEGMENT_TIMEOUT_SECONDS /
    /// MEMO_SUMMARY_TIMEOUT_SECONDS; pinned by backend/tests/test_memo_routes.py MemoTimeoutPinTest).
    static let serverSegmentDeadlineSeconds: Double = 40
    static let serverSummaryDeadlineSeconds: Double = 45
    /// The phone's request timeouts sit above the server's deadline plus network time (review fix:
    /// a phone timeout inside the server's deadline retried a summary still running), and inside
    /// Cloud Run's 60 s request limit.
    static let segmentRequestTimeoutSeconds: Double = 45
    static let summaryRequestTimeoutSeconds: Double = 55
}
