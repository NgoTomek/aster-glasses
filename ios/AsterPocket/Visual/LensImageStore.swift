// Per-turn cache of small source images for fact cards (BIG_ROUND_PLAN §5 V task 2). Owner: V.
//
// APP-ONLY (UIKit). NEVER import MWDATDisplay here. The fetch rules and the downscale live in
// Lens/LensImagePolicy.swift (https only, no cookies, <= 1 MB, <= 160 px, JPEG <= 16 KB).
// - Fetched only while `ExperienceSettings.flagLensImages` is on (the caller checks).
// - Keyed per turn: entries of turns older than the previous one are dropped at every use, and
//   everything is dropped at session end. A failed fetch is remembered for the same window, so
//   the image host is asked at most once per turn. Nothing is written to disk here (the phone history keeps
//   its own copy of a shown image under the history retention).
// - A card waits at most `LensImagePolicy.cardWait` (600 ms) for its image, then goes without it.
// - Logs carry the source domain only (`lens_image`), never the URL.
// - Read by Glasses/LensCardsRenderer.swift on whatever thread builds the frame, hence the lock.
// Whether `Image(image:)` renders on the glasses at all is unproven (CHART_SPEC C1).

import Foundation
import UIKit

final class LensImageStore: @unchecked Sendable {
    static let shared = LensImageStore()

    private struct Entry {
        let ref: LensImageRef
        let jpeg: Data
        let image: UIImage
        let turn: Int
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var inFlight: [String: Task<LensFetchedImage?, Never>] = [:]
    private var inFlightTurn: [String: Int] = [:]
    /// Keys whose fetch failed, with the turn (review fix): no second request to the image host
    /// within the turn (the wearer's IP and User-Agent are not sent again), and a later card does
    /// not wait the full `cardWait` again for a slow failure.
    private var failed: [String: Int] = [:]
    /// Patch M2 review: the `PictureSanity` rule a sanity-checked fetch broke, per key (same window as `failed`).
    private var refusedRules: [String: String] = [:]
    private let fetcher: LensImageFetcher
    private let log: ProbeLog

    init(fetcher: LensImageFetcher = LensImageFetcher(), log: ProbeLog = .shared) {
        self.fetcher = fetcher
        self.log = log
    }

    /// Starts fetching `url` for `turn` unless it is cached, in flight, or refused by the policy.
    /// `sanity` (Patch M2 review): run the picture pixel rules (`PictureSanity`) on the download, as "show me…"
    /// pictures do. Definition pictures pass true.
    func prefetch(_ url: String, turn: Int, sanity: Bool = false) {
        _ = task(for: url, turn: turn, sanity: sanity)
    }

    /// The image for `url`, waiting at most `wait` seconds (never blocks speech: the caller sends
    /// the card without an image when this returns nil).
    func ref(for url: String, turn: Int, wait: Double = LensImagePolicy.cardWait, sanity: Bool = false) async -> LensImageRef? {
        let key = LensImagePolicy.key(for: url)
        if let hit = cached(key) { return hit.ref }
        if knownFailed(key) { return nil }
        guard let task = task(for: url, turn: turn, sanity: sanity) else { return nil }
        // Race the fetch against the wait cap; the fetch keeps running (it may serve history / a re-send).
        let got: LensFetchedImage? = await withCheckedContinuation { (c: CheckedContinuation<LensFetchedImage?, Never>) in
            let once = ResumeOnce(c)
            Task { once.resume(await task.value) }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(max(0, wait) * 1_000_000_000))
                once.resume(nil)
            }
        }
        _ = got
        return cached(key)?.ref
    }

    /// Patch M2 review: the pixel rule a sanity-checked fetch of `url` broke (nil = none, or not fetched yet).
    func sanityRefusal(for url: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return refusedRules[LensImagePolicy.key(for: url)]
    }

    /// The UIImage for a ref key (the lens renderer); nil once dropped.
    func image(forKey key: String) -> UIImage? {
        lock.lock(); defer { lock.unlock() }
        return entries[key]?.image
    }

    /// The JPEG for a ref key (the phone history copy).
    func jpeg(forKey key: String) -> Data? {
        lock.lock(); defer { lock.unlock() }
        return entries[key]?.jpeg
    }

    /// Drops entries older than the previous turn (a result from the last question may still land).
    func prune(currentTurn: Int) {
        lock.lock()
        entries = entries.filter { $0.value.turn >= currentTurn - 1 }
        failed = failed.filter { $0.value >= currentTurn - 1 }
        refusedRules = refusedRules.filter { failed[$0.key] != nil }
        let stale = inFlightTurn.filter { $0.value < currentTurn - 1 }.map(\.key)
        let tasks = stale.compactMap { inFlight.removeValue(forKey: $0) }
        for k in stale { inFlightTurn[k] = nil }
        lock.unlock()
        tasks.forEach { $0.cancel() }
    }

    /// Session end: everything goes, and running fetches stop.
    func clearAll() {
        lock.lock()
        entries.removeAll()
        failed.removeAll()
        refusedRules.removeAll()
        let tasks = Array(inFlight.values)
        inFlight.removeAll()
        inFlightTurn.removeAll()
        lock.unlock()
        tasks.forEach { $0.cancel() }
    }

    // MARK: Private

    private func cached(_ key: String) -> Entry? {
        lock.lock(); defer { lock.unlock() }
        return entries[key]
    }

    private func knownFailed(_ key: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return failed[key] != nil
    }

    private func task(for url: String, turn: Int, sanity: Bool = false) -> Task<LensFetchedImage?, Never>? {
        guard LensImagePolicy.allowedURL(url) != nil else {
            log.log("lens_image", data: ["domain": .string(LensImagePolicy.logDomain(url)), "ok": false, "error": "url_refused"])
            return nil
        }
        let key = LensImagePolicy.key(for: url)
        lock.lock()
        if entries[key] != nil || failed[key] != nil { lock.unlock(); return nil }
        if let running = inFlight[key] { lock.unlock(); return running }
        let fetcher = self.fetcher
        let log = self.log
        let domain = LensImagePolicy.logDomain(url)
        let started = Date()
        let t = Task<LensFetchedImage?, Never> { [weak self] in
            var fetched: LensFetchedImage?
            var failure: String?
            var refusedRule: String?
            do {
                fetched = try await fetcher.fetch(url, maxSide: LensImagePolicy.maxOutputSide,
                                                  maxBytes: LensImagePolicy.maxJPEGBytes, sanity: sanity)
            } catch let e as LensImageFetchError { failure = e.rawValue } catch let refused as PictureSanityError {
                failure = "picture_rule"
                refusedRule = refused.rule
            } catch {
                failure = "transport"
            }
            let ms = Date().timeIntervalSince(started) * 1000
            var data: [String: JSONValue] = ["domain": .string(domain), "ok": .bool(fetched != nil), "ms": .double(ms)]
            if let failure { data["error"] = .string(failure) }
            if let refusedRule { data["rule"] = .string(refusedRule) }
            if let f = fetched { data["bytes"] = .int(f.jpeg.count); data["w"] = .int(f.width); data["h"] = .int(f.height) }
            log.log("lens_image", data: data)
            self?.finish(key: key, url: url, turn: turn, fetched: Task.isCancelled ? nil : fetched,
                         failed: !Task.isCancelled && fetched == nil, refusedRule: refusedRule)
            return Task.isCancelled ? nil : fetched
        }
        inFlight[key] = t
        inFlightTurn[key] = turn
        lock.unlock()
        return t
    }

    private func finish(key: String, url: String, turn: Int, fetched: LensFetchedImage?, failed didFail: Bool,
                        refusedRule: String? = nil) {
        let image = fetched.flatMap { UIImage(data: $0.jpeg, scale: 1) }
        lock.lock()
        inFlight[key] = nil
        inFlightTurn[key] = nil
        if let fetched, let image {
            let ref = LensImageRef(key: key, sourceURL: url, width: fetched.width, height: fetched.height)
            entries[key] = Entry(ref: ref, jpeg: fetched.jpeg, image: image, turn: turn)
        } else if didFail || fetched != nil {
            // A failed fetch (or an undecodable JPEG) is remembered for this turn.
            failed[key] = turn
            if let refusedRule { refusedRules[key] = refusedRule }
        }
        lock.unlock()
    }
}

/// Resumes a continuation exactly once (first of the fetch and the wait cap wins).
private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<LensFetchedImage?, Never>?

    init(_ c: CheckedContinuation<LensFetchedImage?, Never>) { continuation = c }

    func resume(_ value: LensFetchedImage?) {
        lock.lock()
        let c = continuation
        continuation = nil
        lock.unlock()
        c?.resume(returning: value)
    }
}
