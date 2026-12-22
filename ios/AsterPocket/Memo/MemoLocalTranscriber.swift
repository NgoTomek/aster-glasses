// Build B: on-device voice memo transcription with Apple SpeechAnalyzer + SpeechTranscriber (iOS 26)
// (docs/BUILD_B_PLAN.md §5 O, B-D9; docs/open-models/RECOMMENDATIONS.md A2). Owner: O. App-only.
//
// Behind `#available(iOS 26.0, *)` and `flagMemoLocalTranscription` (off until the HFP memo check O6).
// `MemoSession.localTranscribe` calls `transcribe(audio:contentType:)` for each closed 60 s segment;
// nil (unsupported phone, en-GB asset not installed, analyzer error, timeout, no words) uploads THAT
// segment to the existing aster-api segment route instead (no backend change). The en-GB asset is
// installed from the Memos screen (`installAsset`), never at first record. The segment's audio goes
// to a protected temporary file only for the analyzer and is deleted at once; nothing leaves the
// phone on this path. Nothing logs a transcript. Nothing is hardware-verified: 8 kHz beamformed HFP
// audio is untested, and SpeechTranscriber is weak on names ("Harrow" -> "Hero" on the Mac).

import AVFoundation
import Foundation
import Speech

final class MemoLocalTranscriber: @unchecked Sendable {
    static let localeIdentifier = "en-GB"
    /// A 60 s segment that has not finished by then goes to the server instead. [M]
    static let segmentTimeoutSeconds: Double = 45

    enum AssetState: String, Sendable {
        /// Older iOS, or this phone cannot run SpeechTranscriber.
        case unsupported
        case notInstalled
        case downloading
        case installed
    }

    init() {}

    /// iOS 26 and a phone that supports SpeechTranscriber (the asset may still be missing).
    static var isAvailable: Bool {
        if #available(iOS 26.0, *) { return SpeechTranscriber.isAvailable }
        return false
    }

    /// Whether the en-GB speech asset is on the phone.
    static func assetState() async -> AssetState {
        guard #available(iOS 26.0, *), SpeechTranscriber.isAvailable else { return .unsupported }
        guard let transcriber = await makeTranscriber() else { return .unsupported }
        switch await AssetInventory.status(forModules: [transcriber]) {
        case .installed: return .installed
        case .downloading: return .downloading
        case .supported: return .notInstalled
        default: return .unsupported
        }
    }

    /// Downloads and installs the en-GB asset (Apple's servers; the wearer asked for it on the Memos
    /// screen). Returns the state afterwards. Logs `memo_local_asset {state, ms}`.
    static func installAsset() async -> AssetState {
        guard #available(iOS 26.0, *), SpeechTranscriber.isAvailable,
              let transcriber = await makeTranscriber() else { return .unsupported }
        let started = Date()
        var code: String?
        do {
            if let locale = transcriber.selectedLocales.first { _ = try? await AssetInventory.reserve(locale: locale) }
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                try await request.downloadAndInstall()
            }
        } catch {
            code = "install_failed"
        }
        let state = await assetState()
        var data: [String: JSONValue] = ["state": .string(state.rawValue),
                                         "ms": .double((Date().timeIntervalSince(started) * 1000).rounded())]
        if let code { data["code"] = .string(code) }
        ProbeLog.shared.log("memo_local_asset", data: data)
        return state
    }

    @available(iOS 26.0, *)
    private static func makeTranscriber() async -> SpeechTranscriber? {
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: localeIdentifier)) else { return nil }
        return SpeechTranscriber(locale: locale, preset: .transcription)
    }

    /// One closed segment's bytes (as `MemoSegmentEncoder` produced them) -> text, or nil.
    func transcribe(audio: Data, contentType: String) async -> String? {
        guard Self.isAvailable, !audio.isEmpty else { return nil }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("memo-local", isDirectory: true)
        let ext = contentType.contains("wav") ? "wav" : "m4a"
        let url = dir.appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try audio.write(to: url, options: [.atomic, .completeFileProtectionUnlessOpen])
        } catch {
            return nil
        }
        defer { try? FileManager.default.removeItem(at: url) }
        return await transcribe(segmentAt: url)
    }

    /// The text of one closed segment file, or nil to fall back to the server.
    func transcribe(segmentAt url: URL) async -> String? {
        guard #available(iOS 26.0, *), Self.isAvailable else { return nil }
        let work = Task { await Self.run(url) }
        let timeout = Task {
            try? await Task.sleep(nanoseconds: UInt64(Self.segmentTimeoutSeconds * 1_000_000_000))
            if !Task.isCancelled { work.cancel() }
        }
        let text = await work.value
        timeout.cancel()
        return text
    }

    @available(iOS 26.0, *)
    private static func run(_ url: URL) async -> String? {
        guard let transcriber = await makeTranscriber(),
              await AssetInventory.status(forModules: [transcriber]) == .installed else { return nil }
        let results = transcriber.results
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let collector = Task { () -> String? in
            var text = ""
            do {
                for try await result in results { text += String(result.text.characters) }
            } catch {
                return nil
            }
            return text
        }
        do {
            let file = try AVAudioFile(forReading: url)
            try await withTaskCancellationHandler {
                if let end = try await analyzer.analyzeSequence(from: file) {
                    try await analyzer.finalizeAndFinish(through: end)
                } else {
                    await analyzer.cancelAndFinishNow()
                }
            } onCancel: {
                Task { await analyzer.cancelAndFinishNow() }
            }
        } catch {
            await analyzer.cancelAndFinishNow()
            collector.cancel()
            return nil
        }
        guard !Task.isCancelled, let raw = await collector.value else { return nil }
        let text = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return text.isEmpty ? nil : text
    }
}
