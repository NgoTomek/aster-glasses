// "Show me…" picture lookup on the phone (Patch A2 X2; PATCH_A2_PLAN P2, P3, D-X2-1). Owner: X2.
//
// APP-ONLY (UIKit). NEVER import MWDATDisplay here. The rules live in Lens/PictureSources.swift
// (pure + the JSON / HTML fetcher) and Lens/LensImagePolicy.swift (the image fetch and downscale).
// - One ask -> up to 3 candidates (Wikimedia for a thing / place / animal / person, the quick search
//   route and the top page's og:image for a product), fetched in parallel. The first picture that
//   arrives sets a short grace for the others; the card goes up with what is in hand.
// - Pictures live in RAM for the conversation ("next", "show that again"); `clear()` at session end.
//   Nothing is written to disk here (the phone history keeps its own copy under its retention).
// - The lens bitmap is the picture aspect-fitted on a black canvas of the box the frame has
//   (552 × 72-184 px): black is see-through on the additive lens, and the canvas keeps `.fill` from
//   stretching the photo [HW C1: whether it renders at all is unproven].
// - Logs: `picture_lookup {route, candidates, shown, ms}`, `picture_image {domain, ok, error, bytes}`;
//   domains only, never a URL or the query.
// - Patch M2 (audit-images F5, F6): no `try?` that hides a stage. Every Wikimedia call logs
//   `picture_wiki {stage, ok, http, ms, error}`, every source page `picture_page {domain, http, bytes, ms, error}`
//   (http_status / too_large / timeout / wrong_type / transport / home_page / no_og_image are told apart), a
//   success `picture_image {domain, path_class, w, h}`, a logo-like picture `picture_image {error:"logo_suspect",
//   rule}`, and the first summary of the launch `wiki_contract {host, ok}`. The lens hears about the ask through
//   `progress` (V4: "Finding a picture · X" at once, "No picture found" on a miss).
// - Patch M4 (docs/visuals-m4/SPEC.md §4, §6; BUILD_PLAN P3), owner V:
//   * tone: every picture is lifted for the additive lens before its JPEG encode; candidates are ranked by the
//     source's mean luma (dark after bright, very dark refused; `picture_lookup.dark_ranked / dark_refused`);
//   * zoom: a larger copy of the picture on the lens (<= 1920 px, `PictureSources.zoomSourceURLs`) is fetched in the
//     background once it is up, with its saliency centre; the full-screen and 2× bitmaps and the next picture's
//     bitmap are pre-rendered off the main actor (SPEC §4.3.1, §6.2), so "bigger", "zoom in" and "next" are one
//     send each. View bitmaps are served under their own keys by `image(forKey:)` / `lensBitmap(forKey:boxHeight:)`
//     / `viewBitmap(forKey:)`;
//   * the measured size step-down (`recordSend(sent:attempted:seconds:)`, SPEC §4.3.1);
//   * the double-next guard (`decideModelCommand`, `notePhonePictureCommand`, `phoneMayRun`; SPEC §4.5);
//   * `prefetchEntity(_:)` (SPEC §6.4): a Wikimedia-only lookup that never blocks speech or the card.
//   Nothing here is hardware-verified.

import CoreGraphics
import Foundation
import UIKit

/// Patch M2 V4: what the lens shows while a picture is looked up (LensController subscribes).
enum PictureProgress: Equatable, Sendable {
    /// The ask started: "Finding a picture · <query>".
    case started(id: String, query: String)
    /// The lookup ended: `found` pictures are about to go up (the picture card replaces the row), or none.
    case finished(id: String, found: Bool)
}

/// Patch M2 V1: `wiki_contract {host, ok}` once per launch, on the first Wikimedia summary answer (the host
/// change that made every picture fail for a week shows up in the first log line, not after it).
final class WikiContractLog: @unchecked Sendable {
    static let shared = WikiContractLog()
    private let lock = NSLock()
    private var logged = false

    /// Logs the summary's thumbnail host once per launch; true when this call logged it.
    @discardableResult
    func note(summary data: Data, log: ProbeLog) -> Bool {
        guard let source = DefinitionImage.summaryThumbnailSource(data) else { return false }
        lock.lock()
        if logged { lock.unlock(); return false }
        logged = true
        lock.unlock()
        let ok = DefinitionImage.thumbnail(fromSummary: data) != nil
        log.log("wiki_contract", data: ["host": .string(DefinitionImage.logHost(source)), "ok": .bool(ok)])
        return true
    }
}

final class PictureLookup: @unchecked Sendable {
    static let shared = PictureLookup()

    /// Patch M2 V4: the lens's progress sink (set by LensController on the main actor; called from any task).
    var progress: (@Sendable (PictureProgress) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return progressSink }
        set { lock.lock(); progressSink = newValue; lock.unlock() }
    }
    private var progressSink: (@Sendable (PictureProgress) -> Void)?

    // Budgets: PictureDiscovery (Lens/PictureSources.swift, Patch M1).
    /// After the first picture lands, the others get this long to join the set.
    static let grace: Double = 0.8

    private struct Entry {
        let jpeg: Data
        let image: UIImage
        let width: Int
        let height: Int
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var bitmaps: [String: UIImage] = [:]
    private var health = PictureSendHealth()
    private var currentSet: PictureSet?
    // Patch M4 state (all under `lock`).
    private struct ZoomSource {
        let image: CGImage
        let width: Int
        let height: Int
        let saliency: (x: Double, y: Double)?
    }
    private var zoomSources: [String: ZoomSource] = [:]
    private var zoomOrder: [String] = []
    private var zoomTasks: [String: Task<Void, Never>] = [:]
    /// Rendered full-screen / zoom bitmaps by view key.
    private var views: [String: UIImage] = [:]
    private var viewOrder: [String] = []
    private var dedup = PictureCommandDedup()
    private var session: PictureViewSession?
    /// The box height the lens last asked a picture bitmap for (the next picture is pre-rendered at it).
    private var lastBoxHeight: Double?
    /// Patch M4 review fix: Settings › Lens position lift (LensController sets it), so views are rendered at the exact
    /// height the composer draws them (never re-fitted a second time).
    private var lift: Double = 0
    private var entityTasks: [String: Task<Void, Never>] = [:]
    private var entityItems: [String: PictureItem] = [:]
    private var entitySink: (@Sendable (_ entity: String, _ item: PictureItem) -> Void)?
    private var bigger: BiggerCard?
    private let fetcher: PictureFetcher
    private let images: LensImageFetcher
    private let log: ProbeLog

    init(fetcher: PictureFetcher = PictureFetcher(), images: LensImageFetcher = LensImageFetcher(), log: ProbeLog = .shared) {
        self.fetcher = fetcher
        self.images = images
        self.log = log
    }

    /// Patch M4: runs `body` under the lock (never call another locking method from inside it).
    fileprivate func lockedRead<T>(_ body: (PictureLookup) -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body(self)
    }

    @discardableResult
    fileprivate func lockedWrite<T>(_ body: (PictureLookup) -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body(self)
    }

    // MARK: State

    var set: PictureSet? {
        get { lock.lock(); defer { lock.unlock() }; return currentSet }
        set { lock.lock(); currentSet = newValue; lock.unlock() }
    }

    /// The set index the picture card on the lens started at, and its send time (to tell it is ours).
    var installed: (start: Int, sentAt: Double?)? {
        get { lock.lock(); defer { lock.unlock() }; return installedCard }
        set {
            lock.lock(); installedCard = newValue; lock.unlock()
            // Patch M4 (SPEC §4.3.1, §6.2): a picture went up: prepare its zoom source, its full-screen / 2× bitmaps
            // and the next picture's bitmap off the main actor.
            if let start = newValue?.start { prepareViews(at: start) }
        }
    }
    private var installedCard: (start: Int, sentAt: Double?)?

    /// Records a picture card send; two real failures in a row switch to the smaller size (`picture_downsized`).
    /// Patch M3: `attempted` false (the lens was not up) is not counted.
    func recordSend(sent: Bool, attempted: Bool = true) {
        recordSend(sent: sent, attempted: attempted, seconds: nil)
    }

    /// Patch M4 (SPEC §4.3.1): a picture / view send with its measured duration; the size steps down when the p50
    /// of the last 5 sends is over 1.5 s (M3's two-failure rule stays as the floor).
    func recordSend(sent: Bool, attempted: Bool, seconds: Double?) {
        lock.lock()
        let switched = health.record(sent: sent, attempted: attempted, seconds: seconds)
        let cause = health.downsizeCause
        let p50 = health.p50
        lock.unlock()
        if switched {
            log.log("picture_downsized", data: ["side": .int(LensImagePolicy.pictureDownsizedSide),
                                                "bytes": .int(LensImagePolicy.pictureDownsizedJPEGBytes),
                                                "cause": .string(cause ?? "failures"),
                                                "p50_ms": p50.map { .int(Int($0 * 1000)) } ?? .null])
        }
    }

    /// Patch M4: the full-screen / zoom bitmap detail after the measured step-down (1 = full box).
    var viewDetail: Double {
        lock.lock(); defer { lock.unlock() }
        return health.viewDetail
    }

    /// Session end: every picture goes.
    func clear() {
        lock.lock()
        entries.removeAll()
        bitmaps.removeAll()
        currentSet = nil
        installedCard = nil
        health.reset()
        for t in zoomTasks.values { t.cancel() }
        for t in entityTasks.values { t.cancel() }
        zoomTasks.removeAll()
        zoomSources.removeAll()
        zoomOrder.removeAll()
        views.removeAll()
        viewOrder.removeAll()
        dedup = PictureCommandDedup()
        session = nil
        bigger = nil
        lastBoxHeight = nil
        entityTasks.removeAll()
        entityItems.removeAll()
        lock.unlock()
    }

    func jpeg(forKey key: String) -> Data? {
        lock.lock(); defer { lock.unlock() }
        return entries[key]?.jpeg
    }

    func image(forKey key: String) -> UIImage? {
        lock.lock(); defer { lock.unlock() }
        return entries[key]?.image ?? views[key]
    }

    /// Patch M4: a pre-rendered full-screen / zoom bitmap (552 × 438, or smaller after the measured step-down),
    /// exactly as rendered; nil for any other key.
    func viewBitmap(forKey key: String) -> UIImage? {
        lock.lock(); defer { lock.unlock() }
        return views[key]
    }

    /// The lens bitmap for a picture in a `boxHeight` box (cached per key and height). Patch M4: a view key in a box
    /// at least as tall as its bitmap is returned as rendered.
    func lensBitmap(forKey key: String, boxHeight: Double) -> UIImage? {
        let cacheKey = key + "@" + String(Int(boxHeight))
        lock.lock()
        if key.hasPrefix("pic:") { lastBoxHeight = boxHeight }
        if let hit = bitmaps[cacheKey] { lock.unlock(); return hit }
        let view = views[key]
        let entry: (image: UIImage, width: Int, height: Int)? = entries[key].map { ($0.image, $0.width, $0.height) }
            ?? view.map { ($0, Int($0.size.width), Int($0.size.height)) }
        lock.unlock()
        if let view, Double(view.size.height) <= boxHeight, Double(view.size.width) <= PictureFrameFit.width { return view }
        guard let entry else { return nil }
        let size = CGSize(width: PictureFrameFit.width, height: boxHeight)
        let fit = PictureFrameFit.fitted(imageWidth: entry.width, imageHeight: entry.height, boxHeight: boxHeight)
        guard fit.width > 0, fit.height > 0 else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let out = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            UIColor.black.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            let rect = CGRect(x: ((size.width - fit.width) / 2).rounded(.down), y: ((size.height - fit.height) / 2).rounded(.down),
                              width: fit.width, height: fit.height)
            entry.image.draw(in: rect)
        }
        lock.lock()
        bitmaps[cacheKey] = out
        lock.unlock()
        return out
    }

    // MARK: Lookup

    /// The pictures for a `show` ask, in candidate order (at most 3). Empty = nothing found.
    /// Patch M1: Wikimedia first (summary, search with lead images, Commons) with the quick search started in
    /// parallel for the source pages' og:image; the image fetches share `PictureDiscovery.fetchBudget` and the
    /// whole ask stays within `PictureDiscovery.totalBudget` (PictureSources.swift).
    func lookup(_ request: PictureRequest, quick: @escaping @Sendable (String) async -> QuickSearchResult?) async -> [PictureItem] {
        let started = Date()
        let fetcher = self.fetcher
        let log = self.log
        let id = UUID().uuidString.prefix(8).lowercased()
        progress?(.started(id: String(id), query: request.query ?? request.wikiTitle ?? ""))
        let found = await PictureDiscovery.candidates(for: request, wikiJSON: { url in
            await Self.wikiJSON(url, fetcher: fetcher, log: log)
        }, quick: quick)
        for domain in found.homePages {
            log.log("picture_page", data: ["domain": .string(domain), "ok": false, "error": "home_page"])
        }
        // Patch M2 V4: the whole ask stays within `totalBudget` (no floor that could push it past 5 s).
        let left = PictureDiscovery.totalBudget - Date().timeIntervalSince(started)
        let budget = min(PictureDiscovery.fetchBudget, max(0, left))
        let fetched = budget >= 0.2 ? await fetchAll(found.candidates, budget: budget) : []
        // Patch M4 (SPEC §4.3.2): dark pictures after bright ones, very dark ones never shown.
        let items = PictureTone.ranked(fetched) { $0.meanLuma }
        let darkRefused = fetched.count - items.count
        let darkRanked = fetched.filter { $0.meanLuma.map { PictureTone.verdict(meanLuma: $0) == .rankDown } ?? false }.count
        var data: [String: JSONValue] = ["route": .string(found.route), "candidates": .int(found.candidates.count),
                                         "dark_refused": .int(darkRefused), "dark_ranked": .int(darkRanked),
                                         "shown": .int(items.count), "ms": .double(Date().timeIntervalSince(started) * 1000),
                                         "fetch_budget_ms": .int(Int(budget * 1000)), "home_pages": .int(found.homePages.count)]
        for (stage, kept) in found.wikiKept { data["kept_" + stage] = .int(kept) }
        log.log("picture_lookup", data: data)
        progress?(.finished(id: String(id), found: !items.isEmpty))
        return items
    }

    /// One Wikimedia JSON call with its `picture_wiki` line (and the launch's `wiki_contract`); nil on failure.
    static func wikiJSON(_ url: URL, fetcher: PictureFetcher, log: ProbeLog) async -> Data? {
        let started = Date()
        let stage = wikiStage(url)
        do {
            let data = try await fetcher.wikiJSON(url)
            log.log("picture_wiki", data: ["stage": .string(stage), "ok": true, "http": .int(200), "bytes": .int(data.count),
                                           "ms": .double(Date().timeIntervalSince(started) * 1000)])
            if stage == "summary" { WikiContractLog.shared.note(summary: data, log: log) }
            return data
        } catch {
            let code = Task.isCancelled ? "timeout" : ((error as? PictureFetchError)?.rawValue ?? "transport")
            log.log("picture_wiki", data: ["stage": .string(stage), "ok": false, "error": .string(code),
                                           "ms": .double(Date().timeIntervalSince(started) * 1000)])
            return nil
        }
    }

    /// summary | pageimages | commons | other, from the request URL (never logged itself).
    static func wikiStage(_ url: URL) -> String {
        if url.host?.lowercased() == PictureSources.commonsHost { return "commons" }
        if url.path.contains("/page/summary/") { return "summary" }
        if url.path.hasSuffix("/api.php") { return "pageimages" }
        if url.path.contains("/search/page") { return "search" }
        return "other"
    }

    /// "wikimedia" for a Wikimedia image, "deep" for any other page / image (home pages never get here).
    static func pathClass(_ url: String) -> String {
        DefinitionImage.isAllowedImage(url) ? "wikimedia" : "deep"
    }

    private func currentCaps() -> (Int, Int) {
        lock.lock(); defer { lock.unlock() }
        return (health.maxSide, health.maxBytes)
    }

    private func store(_ key: String, _ entry: Entry) {
        lock.lock(); defer { lock.unlock() }
        entries[key] = entry
    }

    /// Fetches every candidate in parallel; returns once all are done, or `grace` after the first
    /// picture, or at `budget`. Results keep the candidate order.
    private func fetchAll(_ candidates: [PictureCandidate], budget: Double) async -> [PictureItem] {
        guard !candidates.isEmpty else { return [] }
        let (side, bytes) = currentCaps()
        let collector = Collector(count: candidates.count)
        await withTaskGroup(of: Void.self) { group in
            for (i, c) in candidates.enumerated() {
                group.addTask { [self] in
                    let item = await self.fetchOne(c, maxSide: side, maxBytes: bytes)
                    await collector.put(i, item)
                }
            }
            group.addTask {
                // The overall cap, and the grace once the first picture is in.
                let deadline = Date().addingTimeInterval(budget)
                while Date() < deadline {
                    if await collector.isDone(grace: Self.grace) { break }
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
                await collector.close()
            }
            // The first child to finish after `close` ends the wait; the rest are cancelled.
            while await collector.isOpen { _ = await group.next() }
            group.cancelAll()
        }
        return await collector.items()
    }

    private func fetchOne(_ c: PictureCandidate, maxSide: Int, maxBytes: Int) async -> PictureItem? {
        var imageURL: String
        var caption = c.caption
        switch c.locator {
        case .image(let u):
            imageURL = u
        case .page(let page):
            let started = Date()
            let fetched = await fetcher.pageDetailed(page)
            var data: [String: JSONValue] = ["domain": .string(LensImagePolicy.logDomain(page)), "bytes": .int(fetched.bytes),
                                             "ms": .double(Date().timeIntervalSince(started) * 1000),
                                             "http": fetched.http.map { .int($0) } ?? .null]
            if let error = fetched.error {
                data["ok"] = false
                data["error"] = .string(Task.isCancelled ? "timeout" : error.rawValue)
                log.log("picture_page", data: data)
                return nil
            }
            guard let html = fetched.html, let pageURL = fetched.url,
                  let og = PictureSources.ogImage(html: html, pageURL: pageURL) else {
                data["ok"] = false
                data["error"] = "no_og_image"
                log.log("picture_page", data: data)
                return nil
            }
            data["ok"] = true
            log.log("picture_page", data: data)
            // Patch M2 V3: the page's own title is the caption (never the wearer's words over its picture).
            if let title = PictureSources.pageTitle(html: html) { caption = title }
            imageURL = og
        }
        let domain = LensImagePolicy.logDomain(imageURL)
        do {
            let fetched = try await images.fetch(imageURL, maxSide: maxSide, maxBytes: maxBytes, sanity: true, tone: true)
            guard let image = UIImage(data: fetched.jpeg, scale: 1) else { throw LensImageFetchError.decode }
            let key = "pic:" + LensImagePolicy.key(for: imageURL) + ":\(maxSide)"
            store(key, Entry(jpeg: fetched.jpeg, image: image, width: fetched.width, height: fetched.height))
            log.log("picture_image", data: ["domain": .string(domain), "ok": true, "bytes": .int(fetched.jpeg.count),
                                            "w": .int(fetched.width), "h": .int(fetched.height),
                                            "path_class": .string(Self.pathClass(imageURL)), "logo_suspect": false])
            return PictureItem(image: LensImageRef(key: key, sourceURL: imageURL, width: fetched.width, height: fetched.height),
                               caption: caption, source: c.source, meanLuma: fetched.meanLuma)
        } catch let refused as PictureSanityError {
            log.log("picture_image", data: ["domain": .string(domain), "ok": false, "error": "logo_suspect",
                                            "rule": .string(refused.rule)])
            return nil
        } catch {
            let code = Task.isCancelled ? "timeout" : ((error as? LensImageFetchError)?.rawValue ?? "transport")
            log.log("picture_image", data: ["domain": .string(domain), "ok": false, "error": .string(code)])
            return nil
        }
    }
}

/// Collects the parallel fetches (in candidate order) and says when the wait is over.
private actor Collector {
    private var slots: [PictureItem?]
    private var finished = 0
    private var firstAt: Date?
    private(set) var isOpen = true

    init(count: Int) { slots = Array(repeating: nil, count: count) }

    func put(_ index: Int, _ item: PictureItem?) {
        guard isOpen else { return }
        slots[index] = item
        finished += 1
        if item != nil, firstAt == nil { firstAt = Date() }
        if finished == slots.count { isOpen = false }
    }

    func isDone(grace: Double) -> Bool {
        if !isOpen { return true }
        if let firstAt, Date().timeIntervalSince(firstAt) >= grace { return true }
        return false
    }

    func close() { isOpen = false }

    func items() -> [PictureItem] { slots.compactMap { $0 } }
}

// MARK: - Patch M4: views, zoom sources, dedup, entity pictures (SPEC §4, §6; BUILD_PLAN P3)

/// The picture view the phone put on the lens (full screen, zoom, or a text card made "bigger").
struct PictureViewSession: Sendable {
    /// The picture's key (a `pic:` entry, a fact card's `LensImageStore` key, or a magnifier photo).
    var base: LensImageRef
    var state: PictureViewState
    /// 0-based index into `PictureLookup.set`; nil for a fact card's image or the magnifier.
    var setIndex: Int?
    /// The card to restore on "close" / "smaller" when the view did not start from the picture set.
    var previous: LensContent?
    var magnifier = false
}

extension PictureLookup {
    /// Patch M4: the view the phone put on the lens (nil once the wearer left it).
    var viewSession: PictureViewSession? {
        get { lockedRead { $0.session } }
        set { lockedWrite { $0.session = newValue } }
    }

    /// Patch M4: a text card made "bigger" (the phone restores `previous` on "smaller" / "close").
    var biggerCard: BiggerCard? {
        get { lockedRead { $0.bigger } }
        set { lockedWrite { $0.bigger = newValue } }
    }

    // MARK: Sources

    /// The best source for a picture key: the zoom source, else the picture entry, else a fact card's image.
    func sourceImage(forKey key: String) -> CGImage? {
        if let z = lockedRead({ $0.zoomSources[key]?.image }) { return z }
        if let ui = image(forKey: key)?.cgImage { return ui }
        return LensImageStore.shared.image(forKey: key)?.cgImage
    }

    /// Pixel size of the best source in hand (decides the zoom ladder's end).
    func sourceSize(forKey key: String) -> (width: Int, height: Int)? {
        guard let image = sourceImage(forKey: key) else { return nil }
        return (image.width, image.height)
    }

    func saliency(forKey key: String) -> (x: Double, y: Double)? {
        lockedRead { $0.zoomSources[key]?.saliency }
    }

    /// The bitmap for `state` of picture `base`, rendered now unless already prepared (one send of a ready bitmap).
    func viewImage(base: LensImageRef, state: PictureViewState, force: Bool = false) -> LensImageRef? {
        let detail = viewDetail
        let box = Self.viewBoxHeight(state.level, lift: lensLift)
        let key = PictureZoom.viewKey(base: base.key, state: state, detail: detail, boxHeight: box)
        if !force, let hit = viewBitmap(forKey: key) {
            return LensImageRef(key: key, sourceURL: base.sourceURL, width: Int(hit.size.width), height: Int(hit.size.height))
        }
        guard let source = sourceImage(forKey: base.key),
              // Patch M4 Step 6: rendered for the box the lens draws (LensV2Composer.pictureViewBoxHeight: 388 under
              // the stacked two-button rail), so the renderer sends this bitmap as is instead of re-fitting it.
              // Review fix: with the lens-position lift too (the composer's exact height).
              let rendered = PictureZoom.render(source, state: state, detail: detail, boxHeight: box) else { return nil }
        let image = UIImage(cgImage: rendered, scale: 1, orientation: .up)
        storeView(key, image)
        return LensImageRef(key: key, sourceURL: base.sourceURL, width: rendered.width, height: rendered.height)
    }

    /// The full-screen / zoom box height the lens draws (Still; never above SPEC's 438). Review fix: `lift` is the
    /// lens-position lift the composer subtracts (Settings › Lens position; 48 for any non-low position).
    static func viewBoxHeight(_ level: PictureViewLevel, lift: Double = 0) -> Double {
        min(PictureZoom.boxHeight, LensV2Composer.pictureViewBoxHeight(mode: .still, level: max(level, .full), lift: lift))
    }

    /// Patch M4 review fix: the lens-position lift the lens draws with (set by LensController).
    var lensLift: Double {
        get { lockedRead { $0.lift } }
        set { lockedWrite { $0.lift = newValue } }
    }

    /// Patch M4 (SPEC §4.6): a magnifier photo becomes a picture source under its own key.
    func installMagnifierPhoto(_ image: CGImage) -> LensImageRef {
        let key = "mag:" + UUID().uuidString.prefix(8).lowercased()
        let saliency = PictureZoom.saliencyCentre(image)
        storeZoomSource(key, image: image, saliency: saliency)
        return LensImageRef(key: key, sourceURL: "https://glasses.camera.local/photo", width: image.width, height: image.height)
    }

    // MARK: Preparation (off the main actor)

    /// Prepares picture `index` of the set (zoom source, saliency, full and 2× bitmaps) and warms the next picture's
    /// lens bitmap. Returns at once.
    func prepareViews(at index: Int) {
        guard let set = self.set, set.items.indices.contains(index) else { return }
        let item = set.items[index].image
        let next = set.neighbour(of: index, delta: 1).map { set.items[$0].image }
        let of = set.items.count
        Task.detached(priority: .utility) { [self] in
            if let next {
                let height = self.lockedRead { $0.lastBoxHeight } ?? PictureLensSize.stillMax
                _ = self.lensBitmap(forKey: next.key, boxHeight: height)
            }
            await self.ensureZoomSource(item)
            guard !Task.isCancelled else { return }
            var state = PictureViewState(level: .full, index: index + 1, of: of)
            _ = self.viewImage(base: item, state: state)
            if let size = self.sourceSize(forKey: item.key),
               PictureZoom.maxLevel(sourceWidth: size.width, sourceHeight: size.height) >= .zoom2 {
                let centre = self.saliency(forKey: item.key) ?? (0.5, 0.5)
                state.level = .zoom2
                let c = PictureZoom.clampedCentre(x: centre.x, y: centre.y, sourceWidth: size.width, sourceHeight: size.height,
                                                  zoom: 2, boxHeight: Self.viewBoxHeight(.zoom2, lift: self.lensLift))
                state.cropCentreX = c.x
                state.cropCentreY = c.y
                _ = self.viewImage(base: item, state: state)
            }
        }
    }

    /// Fetches the larger copy of `ref` for zoom once (joined when already running); never throws.
    func ensureZoomSource(_ ref: LensImageRef) async {
        let task: Task<Void, Never>? = lockedWrite { me in
            if me.zoomSources[ref.key] != nil { return nil }
            if let running = me.zoomTasks[ref.key] { return running }
            let t = Task.detached(priority: .utility) { [self] in await self.fetchZoomSource(ref) }
            me.zoomTasks[ref.key] = t
            return t
        }
        await task?.value
    }

    /// Waits at most `seconds` for the zoom source of `ref` (a "zoom in" right after the picture went up).
    func waitForZoomSource(_ ref: LensImageRef, seconds: Double) async {
        _ = await PictureDeadline.run(seconds: seconds) { [self] in await self.ensureZoomSource(ref) }
    }

    private func fetchZoomSource(_ ref: LensImageRef) async {
        defer { lockedWrite { $0.zoomTasks[ref.key] = nil } }
        let started = Date()
        let have = sourceSize(forKey: ref.key).map { max($0.width, $0.height) } ?? 0
        for url in PictureSources.zoomSourceURLs(ref.sourceURL) {
            guard !Task.isCancelled else { return }
            do {
                let fetched = try await images.fetch(url, maxSide: LensImagePolicy.zoomSourceMaxSide,
                                                     maxBytes: LensImagePolicy.zoomSourceMaxJPEGBytes,
                                                     downloadCap: LensImagePolicy.zoomSourceMaxDownloadBytes)
                guard max(fetched.width, fetched.height) > have,
                      let decoded = PictureZoom.decode(fetched.jpeg, maxSide: LensImagePolicy.zoomSourceMaxSide) else { continue }
                let toned = PictureTone.lift(decoded) ?? decoded
                let saliency = PictureZoom.saliencyCentre(toned)
                storeZoomSource(ref.key, image: toned, saliency: saliency)
                log.log("picture_zoom_source", data: ["ok": true, "domain": .string(LensImagePolicy.logDomain(url)),
                                                      "w": .int(toned.width), "h": .int(toned.height),
                                                      "saliency": .bool(saliency != nil),
                                                      "ms": .double(Date().timeIntervalSince(started) * 1000)])
                return
            } catch {
                continue
            }
        }
        log.log("picture_zoom_source", data: ["ok": false, "domain": .string(LensImagePolicy.logDomain(ref.sourceURL)),
                                              "ms": .double(Date().timeIntervalSince(started) * 1000)])
    }

    /// At most this many zoom sources (about 10 MB each decoded) and rendered views are kept.
    static let maxZoomSources = 3
    static let maxViews = 12

    private func storeZoomSource(_ key: String, image: CGImage, saliency: (x: Double, y: Double)?) {
        let prefix = "view:" + key + ":"
        let onLens: PictureViewSession? = lockedWrite { me in
            me.zoomSources[key] = ZoomSource(image: image, width: image.width, height: image.height, saliency: saliency)
            me.zoomOrder.removeAll { $0 == key }
            me.zoomOrder.append(key)
            while me.zoomOrder.count > Self.maxZoomSources { me.zoomSources[me.zoomOrder.removeFirst()] = nil }
            // Views rendered from the smaller picture are stale now. Review fix: the view on the lens is NOT deleted
            // (the lens would draw its text twin "Picture"); it is re-rendered in place below. Re-fitted copies of
            // any view of this picture go too.
            let session = me.session.flatMap { $0.base.key == key ? $0 : nil }
            for k in me.views.keys where k.hasPrefix(prefix) && session == nil { me.views[k] = nil }
            if let session {
                let keep = PictureZoom.viewKey(base: key, state: session.state, detail: me.health.viewDetail,
                                               boxHeight: Self.viewBoxHeight(session.state.level, lift: me.lift))
                for k in me.views.keys where k.hasPrefix(prefix) && k != keep { me.views[k] = nil }
            }
            me.viewOrder.removeAll { me.views[$0] == nil }
            for k in me.bitmaps.keys where k.hasPrefix(prefix) { me.bitmaps[k] = nil }
            return session
        }
        // The view on the lens, re-rendered from the larger source under the same key (the lens keeps its key).
        if let onLens, onLens.state.level >= .full {
            _ = viewImage(base: onLens.base, state: onLens.state, force: true)
        }
    }

    private func storeView(_ key: String, _ image: UIImage) {
        lockedWrite { me in
            me.views[key] = image
            me.viewOrder.removeAll { $0 == key }
            me.viewOrder.append(key)
            while me.viewOrder.count > Self.maxViews { me.views[me.viewOrder.removeFirst()] = nil }
        }
    }

    // MARK: Double next (SPEC §4.5)

    /// Owner R's ToolDelegate calls this once per model `show_image` (Step 6): `.drop` = do not run it and answer the
    /// model with the note; `.run` = run it (a next / again that runs is remembered for the phone side).
    func decideModelCommand(_ action: PictureAction, turn: String) -> PictureCommandDedup.Decision {
        let decision: PictureCommandDedup.Decision = lockedWrite { me in
            let d = me.dedup.decide(action, turn: turn)
            if d == .run { me.dedup.noteModelCommand(action, turn: turn) }
            return d
        }
        if case .drop(let note) = decision {
            log.log("picture_cmd_dedup", data: ["side": "model", "action": .string(action.rawValue), "note": .string(note)])
        }
        return decision
    }

    /// The phone handled a picture command in `turn`; picture `index` (1-based) of `of` is on the lens.
    func notePhonePictureCommand(turn: String, index: Int, of: Int) {
        lockedWrite { $0.dedup.notePhoneCommand(turn: turn, index: index, of: of) }
    }

    /// False when the model already moved the picture in `turn` (the phone then does not move it again).
    func phoneMayRun(turn: String) -> Bool {
        lockedRead { $0.dedup.phoneMayRun(turn: turn) }
    }

    // MARK: Entity pictures (SPEC §6.4; Step 0 signature)

    /// Called with the picture for a `show_card` `entity` when it arrives (owner R / L add it to the card; Step 6).
    var entityPictureSink: (@Sendable (_ entity: String, _ item: PictureItem) -> Void)? {
        get { lockedRead { $0.entitySink } }
        set { lockedWrite { $0.entitySink = newValue } }
    }

    /// The picture found for `entity`, when it has arrived.
    func entityPicture(for entity: String) -> PictureItem? {
        guard let key = Self.entityKey(entity) else { return nil }
        return lockedRead { $0.entityItems[key] }
    }

    static func entityKey(_ entity: String) -> String? {
        PictureRequest.clean(entity, limit: VisualLimits.entity).map { $0.lowercased() }
    }

    /// Starts a Wikimedia picture lookup for a `show_card` `entity` ("who is / what is", <= `VisualLimits.entity`)
    /// and returns at once; the caller (owner R's ToolDelegate) never awaits it and checks `flagLensImages` first.
    /// Wikimedia only (no web search): the entity is the article title and the search text. The found picture is
    /// kept for the conversation (`entityPicture(for:)`) and handed to `entityPictureSink`; it never blocks speech
    /// or the card (SPEC §6.4). Logs `picture_entity {ok, ms}` (never the entity).
    func prefetchEntity(_ entity: String) {
        guard let key = Self.entityKey(entity), let title = PictureRequest.clean(entity, limit: VisualLimits.entity) else { return }
        lockedWrite { me in
            guard me.entityItems[key] == nil, me.entityTasks[key] == nil else { return }
            me.entityTasks[key] = Task.detached(priority: .userInitiated) { [self] in
                await self.runEntityLookup(key: key, title: title)
            }
        }
    }

    private func runEntityLookup(key: String, title: String) async {
        let begun = Date()
        defer { lockedWrite { $0.entityTasks[key] = nil } }
        let request = PictureRequest(action: .show, query: title,
                                     wikiTitle: DefinitionImage.summaryURL(title: title) == nil ? nil : title)
        let fetcher = self.fetcher, log = self.log
        let found = await PictureDiscovery.candidates(for: request, wikiJSON: { url in
            await Self.wikiJSON(url, fetcher: fetcher, log: log)
        }, quick: { _ in nil })
        var item: PictureItem?
        for candidate in found.candidates.prefix(2) where item == nil && !Task.isCancelled {
            item = await entityFetch(candidate)
        }
        log.log("picture_entity", data: ["ok": .bool(item != nil), "candidates": .int(found.candidates.count),
                                         "ms": .double(Date().timeIntervalSince(begun) * 1000)])
        guard let item, !Task.isCancelled else { return }
        let sink: (@Sendable (String, PictureItem) -> Void)? = lockedWrite { me in
            me.entityItems[key] = item
            return me.entitySink
        }
        sink?(title, item)
    }

    /// Patch M4 review fix (SPEC line 337): the copy of `ref` for a fact card's half panel, at most
    /// `VisualLimits.cardPanelSide` (264 px) and `LensImagePolicy.cardPictureMaxJPEGBytes`, kept under a "card:" key.
    /// The 480 px entry stays for "bigger" and zoom. nil when the picture is not in hand or cannot be downscaled.
    func cardSizedCopy(of ref: LensImageRef) -> LensImageRef? {
        let key = "card:" + ref.key
        if let hit = lockedRead({ $0.entries[key] }) {
            return LensImageRef(key: key, sourceURL: ref.sourceURL, width: hit.width, height: hit.height)
        }
        guard let jpeg = jpeg(forKey: ref.key),
              let small = try? LensImageFetcher.downscale(jpeg, maxSide: VisualLimits.cardPanelSide,
                                                          maxBytes: LensImagePolicy.cardPictureMaxJPEGBytes),
              let image = UIImage(data: small.jpeg, scale: 1) else { return nil }
        lockedWrite { $0.entries[key] = Entry(jpeg: small.jpeg, image: image, width: small.width, height: small.height) }
        return LensImageRef(key: key, sourceURL: ref.sourceURL, width: small.width, height: small.height)
    }

    /// One Wikimedia image for an entity (same caps, tone and sanity as a "show me" picture); dark ones refused.
    private func entityFetch(_ c: PictureCandidate) async -> PictureItem? {
        guard case .image(let url) = c.locator else { return nil }
        let (side, bytes) = lockedRead { ($0.health.maxSide, $0.health.maxBytes) }
        guard let fetched = try? await images.fetch(url, maxSide: side, maxBytes: bytes, sanity: true, tone: true),
              let image = UIImage(data: fetched.jpeg, scale: 1) else { return nil }
        if let luma = fetched.meanLuma, PictureTone.verdict(meanLuma: luma) == .refuse { return nil }
        let key = "pic:" + LensImagePolicy.key(for: url) + ":\(side)"
        lockedWrite { $0.entries[key] = Entry(jpeg: fetched.jpeg, image: image, width: fetched.width, height: fetched.height) }
        return PictureItem(image: LensImageRef(key: key, sourceURL: url, width: fetched.width, height: fetched.height),
                           caption: c.caption, source: c.source, meanLuma: fetched.meanLuma)
    }
}
