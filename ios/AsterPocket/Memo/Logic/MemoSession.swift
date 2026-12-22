// One voice memo from first segment to the saved record (Build A, docs/BUILD_A_PLAN.md D8, §3.3.4,
// §5 package M). Owner: M. PURE FILE (Foundation only; compiled into AsterPocketTests).
//
// - Segments (60 s, AAC 16 kHz mono) are uploaded for transcription as they close, each with one
//   retry on a transient error; a segment that still fails leaves "[gap]" in the transcript.
// - Build B (O): with `localTranscribe` set, each segment is first transcribed on the phone; only a
//   segment with no local text is uploaded (per-segment fallback). `memo_segment` then carries
//   `local` / `fallback`.
// - At stop: wait for every upload, join, ask for the title / summary / to-dos (one retry), then
//   save the memo through the sink (the encrypted vault). A failed summary still saves the
//   transcript with a fallback title: what the wearer recorded is never thrown away because the
//   summary did not come back.
// - aster-api keeps no audio, transcript or summary (BUILD_A_PLAN §3.3.4). Nothing here logs a
//   transcript, a title or a to-do: counts, lengths, codes and ms only.
// Nothing here is hardware-verified.

import Foundation

/// A coded failure from the memo routes (`AsterAPIError.code` in the app adapter).
struct MemoTransportError: Error, Equatable, Sendable {
    let code: String
    /// Transient (transport, timeout, 5xx): worth the one retry.
    let retryable: Bool
}

/// aster-api's memo routes (app: `AsterAPI+Memo.swift`; tests: a fake).
protocol MemoTransport: AnyObject, Sendable {
    func memoSegment(seq: Int, audio: Data, contentType: String) async throws -> MemoSegmentResult
    func memoSummary(transcript: String, timezone: String) async throws -> MemoSummaryResult
}

/// Where a finished memo is kept (MemoryVault).
@MainActor
protocol MemoSink: AnyObject {
    func saveMemo(_ memo: VoiceMemo) throws
}

extension MemoryVault: MemoSink {}

/// Wipe fixes (the skeptic's nit): the sink a memo finishes into, taken when it starts (MemoController.start). A memo still
/// being transcribed or summarised when Forget everything's wipe lands (local, or a web wipe seen at a sync) is never saved
/// into the vault that follows: its words were spoken before he forgot everything. The vault's wipe generation tells
/// (`importGeneration`, bumped by every wipe, as the importer's own fence uses it); the outcome is `forgottenCode`.
@MainActor
final class MemoWipeFence: MemoSink {
    static let forgottenCode = "forgotten"
    struct Forgotten: Error {}
    private let vault: MemoryVault
    private let generation: Int

    init(vault: MemoryVault) {
        self.vault = vault
        generation = vault.importGeneration
    }

    func saveMemo(_ memo: VoiceMemo) throws {
        guard vault.importGeneration == generation else { throw Forgotten() }
        try vault.saveMemo(memo)
    }
}

extension MemoPolicy {
    /// MemoController.start's refusal, with the vault's facts read from the vault here (so MemoEndToEndTests runs it on a
    /// real vault): memos are kept only in an open, writable vault (and transcribed through `transport`). Wipe fixes
    /// (fix-up, the skeptic's should-fix): never inside Forget everything's 30 s Undo window. Every word of such a memo is
    /// spoken after he tapped, yet the vault refuses any save inside the window and the fence (taken before its wipe)
    /// refuses one that finishes after it, so it was lost; now it never starts.
    @MainActor
    static func startRefusal(enabled: Bool, phase: MemoPhase, sessionLive: Bool, glassesHFP: Bool, speechPath: Bool,
                             paired: Bool, vault: MemoryVault?, transport: Bool) -> StartRefusal? {
        startRefusal(enabled: enabled, phase: phase, sessionLive: sessionLive, glassesHFP: glassesHFP, speechPath: speechPath,
                     paired: paired, vaultReady: vault?.state == .ready && vault?.readOnly == false && transport,
                     forgetEverythingPending: vault?.forgetEverythingPending == true)
    }
}

@MainActor
final class MemoSession {
    enum Outcome: Equatable {
        case saved(VoiceMemo)
        case failed(code: String)
    }

    let id: String
    let createdAt: Date
    private let transport: MemoTransport
    private let clock: () -> Double
    private let log: (String, [String: JSONValue]) -> Void
    /// seq -> text (nil = failed after its retry).
    private(set) var texts: [Int: String?] = [:]
    private(set) var segmentCount = 0
    private var uploads: [Int: Task<Void, Never>] = [:]
    /// Wait between the first attempt and the retry (tests set 0).
    var retryDelaySeconds: Double = 1
    /// How long `finish` waits for a closed segment still on its way to the main actor.
    var lateSegmentWaitSeconds: Double = 3
    /// Build B (O, B-D9): on-device transcription tried first for each segment (audio, content
    /// type) -> text, or nil to upload THAT segment to aster-api as before. nil = server only.
    /// Empty or whitespace-only local text counts as nil (the server gets its chance).
    var localTranscribe: (@Sendable (Data, String) async -> String?)?

    init(transport: MemoTransport, createdAt: Date, id: String = UUID().uuidString,
         clock: @escaping () -> Double, log: @escaping (String, [String: JSONValue]) -> Void) {
        self.transport = transport
        self.createdAt = createdAt
        self.id = id
        self.clock = clock
        self.log = log
    }

    /// A closed segment: uploaded now (off the main actor's critical path; awaited at finish).
    /// `seq`: the capture worker's own segment number (review fix: a segment closed just before stop
    /// keeps its place, whatever order the main actor delivers it in). nil = the next number.
    @discardableResult
    func submit(audio: Data, contentType: String, seq explicitSeq: Int? = nil) -> Int {
        let seq = explicitSeq ?? segmentCount
        segmentCount = max(segmentCount, seq + 1)
        let transport = self.transport
        let delay = retryDelaySeconds
        let local = localTranscribe
        uploads[seq] = Task { [weak self] in
            let started = self?.clock() ?? 0
            var attempt = 0
            var text: String?
            var code: String?
            var localText: String?
            if let local, let raw = await local(audio, contentType) {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { localText = String(trimmed.prefix(MemoLimits.maxTranscriptChars)) }
            }
            text = localText
            while localText == nil, attempt < 2 {
                attempt += 1
                do {
                    let result = try await transport.memoSegment(seq: seq, audio: audio, contentType: contentType)
                    text = result.text
                    code = nil
                    break
                } catch let error as MemoTransportError {
                    code = error.code
                    if !error.retryable { break }
                } catch {
                    code = "transport"
                }
                if attempt < 2, delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            }
            guard let self else { return }
            self.texts[seq] = .some(text)
            var data: [String: JSONValue] = ["seq": .int(seq), "bytes": .int(audio.count),
                                             "ms": .double(((self.clock() - started) * 1000).rounded()),
                                             "ok": .bool(text != nil), "attempts": .int(attempt)]
            if let text { data["chars"] = .int(text.count) }
            if let code, text == nil { data["code"] = .string(code) }
            if local != nil {
                data["local"] = .bool(localText != nil)
                data["fallback"] = .bool(localText == nil)
            }
            self.log("memo_segment", data)
        }
        return seq
    }

    /// Waits for every upload, summarises and saves. `durationSeconds` is the recorded length.
    /// `expectedSegments`: how many segments the worker closed (review fix): a segment still on its
    /// way to the main actor is waited for (up to `lateSegmentWaitSeconds`), never silently dropped;
    /// one that never arrives leaves a `[gap]`.
    func finish(durationSeconds: Double, levels: MemoLevelStats?, timezone: String, sink: MemoSink,
                expectedSegments: Int? = nil) async -> Outcome {
        if let expectedSegments {
            let waitUntil = clock() + lateSegmentWaitSeconds
            while (0..<expectedSegments).contains(where: { uploads[$0] == nil && texts[$0] == nil }), clock() < waitUntil {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            if expectedSegments > segmentCount {
                log("memo_segment_missing", ["expected": .int(expectedSegments), "submitted": .int(segmentCount)])
                segmentCount = expectedSegments
            }
        }
        // Uploads submitted while this waits are awaited too (in seq order).
        var awaited = Set<Int>()
        while let seq = uploads.keys.filter({ !awaited.contains($0) }).min() {
            awaited.insert(seq)
            await uploads[seq]?.value
        }
        uploads = [:]
        let transcript = MemoPolicy.joinTranscript(texts, count: segmentCount)
        if MemoPolicy.isEmptyTranscript(transcript) {
            let anyText = texts.values.contains { $0 != nil }
            let code = anyText ? "nothing_heard" : (segmentCount == 0 ? "no_audio" : "transcribe_failed")
            log("memo_refused", ["reason": .string(code), "segments": .int(segmentCount)])
            return .failed(code: code)
        }
        var title = MemoPolicy.fallbackTitle(transcript: transcript)
        var summary = ""
        var todos: [String] = []
        let started = clock()
        var summaryOK = false
        var summaryCode: String?
        for attempt in 1...2 {
            do {
                let result = try await transport.memoSummary(transcript: transcript, timezone: timezone)
                let t = Self.clean(result.title, limit: 60)
                if !t.isEmpty { title = t }
                summary = Self.clean(result.summary, limit: 300)
                todos = result.todos.map { Self.clean($0, limit: 80) }.filter { !$0.isEmpty }.prefix(MemoLimits.maxTodos).map { $0 }
                summaryOK = true
                break
            } catch let error as MemoTransportError {
                summaryCode = error.code
                if !error.retryable || attempt == 2 { break }
            } catch {
                summaryCode = "transport"
                if attempt == 2 { break }
            }
            if retryDelaySeconds > 0 { try? await Task.sleep(nanoseconds: UInt64(retryDelaySeconds * 1_000_000_000)) }
        }
        var summaryLog: [String: JSONValue] = ["ms": .double(((clock() - started) * 1000).rounded()), "ok": .bool(summaryOK),
                                               "todos": .int(todos.count), "chars": .int(transcript.count)]
        if let summaryCode, !summaryOK { summaryLog["code"] = .string(summaryCode) }
        log("memo_summary", summaryLog)
        let memo = VoiceMemo(id: id, createdAt: createdAt, durationSeconds: durationSeconds, title: title, summary: summary,
                             todos: todos, transcript: transcript, levels: levels)
        do {
            try sink.saveMemo(memo)
        } catch is MemoWipeFence.Forgotten {
            log("memo_refused", ["reason": .string(MemoWipeFence.forgottenCode)])
            return .failed(code: MemoWipeFence.forgottenCode)
        } catch {
            log("memo_refused", ["reason": "save_failed"])
            return .failed(code: "save_failed")
        }
        log("memo_saved", ["todos": .int(todos.count), "seconds": .double(durationSeconds.rounded()),
                           "segments": .int(segmentCount), "gaps": .int(texts.values.filter { $0 == nil }.count),
                           "summary": .bool(summaryOK)])
        return .saved(memo)
    }

    /// Plain text: Markdown marks and line breaks removed, whitespace collapsed, capped.
    nonisolated static func clean(_ text: String, limit: Int) -> String {
        var t = text.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "__", with: "")
            .replacingOccurrences(of: "`", with: "").replacingOccurrences(of: "#", with: "")
        t = t.split(whereSeparator: \.isNewline).joined(separator: " ")
        t = t.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
        for lead in ["- ", "* ", "• "] where t.hasPrefix(lead) { t = String(t.dropFirst(lead.count)) }
        t = t.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.count > limit ? String(t.prefix(limit)).trimmingCharacters(in: .whitespaces) : t
    }
}
