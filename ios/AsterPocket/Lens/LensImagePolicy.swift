// Source images for fact cards: URL rules, size caps, downscale maths and the fetcher
// (BIG_ROUND_PLAN §2 (3), §5 V task 2; AGENTS.md "Visual answers"). Owner: V.
//
// Compiled into AsterPocketTests (Foundation + ImageIO + CoreGraphics only; no UIKit, no SwiftUI,
// never MWDATDisplay). `LensImagePolicy` is pure. `LensImageFetcher` does the one network call and
// the ImageIO thumbnail; it lives here (not in Visual/) so the hostless test bundle can drive it
// with a stub URLProtocol. The per-turn cache and the UIImage live in Visual/LensImageStore.swift.
//
// Rules (D8: images come from the search, never from the model):
// - https only, a host, <= 2048 bytes, no IP literals, no `localhost` / `.local` / `.internal`,
//   no user info, default port only. A redirect must satisfy the same rules.
// - Ephemeral URLSession, no cookies, no cache, no credentials, 3 s timeout.
// - <= 1 MB downloaded, `image/*` only, <= 4096 px per side before decoding.
// - Output <= 160 × 160 px (ImageIO thumbnail), JPEG <= 16 KB.
// - Never blocks speech: the caller waits at most 600 ms after the result arrives.
// - Logs carry the source domain only, never the URL.
// Patch M2 V3 (audit-images F3: a logo, crest or placeholder passed every rule; wikipedia.org's og:image is the
// Wikipedia globe as a rendered `.svg.png`): `logoSuspect` refuses such URLs before any fetch, and
// `PictureSanity` refuses, after decode, an image whose shorter side is under 200 px, whose aspect is beyond
// 3:1, that is more than 60 % transparent, or that is a flat colour (pictures only, not the fact-card icon).
// Nothing here is hardware-verified: whether `Image(image:)` renders at all is CHART_SPEC C1.

import CoreGraphics
import Foundation
import ImageIO

enum LensImagePolicy {
    static let maxURLBytes = 2048
    static let maxDownloadBytes = 1_000_000
    static let maxSourceSide = 4096
    static let maxOutputSide = 160
    static let maxJPEGBytes = 16_000
    /// Patch M4 review fix: an entity picture on a fact card's 264 × 264 half panel (SPEC line 337), JPEG <= 32 KB.
    static let cardPictureMaxJPEGBytes = 32_000
    static let fetchTimeout: Double = 3
    /// How long a card waits for its image after the result arrived; then it goes up without it.
    static let cardWait: Double = 0.6
    static let jpegQualities: [Double] = [0.7, 0.55, 0.4]
    // Patch A2 X2 "show me…" pictures (PATCH_A2_PLAN P3). The large lens picture: <= 360 px per side,
    // JPEG <= 40 KB. [HW: whether a 360 px / 40 KB image sends in time and renders at all is unproven
    // (CHART_SPEC C1).] After two picture sends in a row fail, the conversation falls back to the
    // fact-card size (160 px / 16 KB) and logs `picture_downsized`.
    // Patch M3 (N1 df751234: `picture_sent` 87x160 and 80x160 on a 600 x 600 lens): the picture is kept at
    // up to 480 px on its long side (the DAT docs: the display is 600 x 600 and larger images bring no benefit,
    // only Bluetooth lag), JPEG <= 64 KB in RAM. What goes over Bluetooth is the lens bitmap, a canvas the size
    // of the picture box (552 px wide, Lens v2 box <= 400 px high), not this JPEG. Two REAL send failures in a
    // row (the lens was up and the send failed; a lens that was off is not a failure: that is what switched N1
    // to 160 px) step down to 320 px / 32 KB, never to the 160 px fact-card size. [HW]
    static let pictureMaxSide = 480
    static let pictureMaxJPEGBytes = 64_000
    static let pictureDownsizedSide = 320
    static let pictureDownsizedJPEGBytes = 32_000
    // Patch M4 (SPEC §4.3.3): the zoom source kept in RAM for 2× / 3× (the lens never receives it; it is cropped on
    // the phone into a 552 × 438 bitmap). Up to 1920 px on its long side, <= 4 MB downloaded, JPEG <= 1.2 MB in RAM.
    static let zoomSourceMaxSide = 1920
    static let zoomSourceMaxDownloadBytes = 4_000_000
    static let zoomSourceMaxJPEGBytes = 1_200_000

    /// The URL if it may be fetched, else nil.
    static func allowedURL(_ raw: String?) -> URL? {
        guard let raw, !raw.isEmpty, raw.utf8.count <= maxURLBytes,
              let c = URLComponents(string: raw), c.scheme?.lowercased() == "https",
              c.user == nil, c.password == nil,
              let host = c.host?.lowercased(), !host.isEmpty,
              c.port == nil || c.port == 443,
              isPublicHostName(host), let url = c.url else { return nil }
        return url
    }

    /// A DNS name that is not an IP literal and not a local / internal name.
    static func isPublicHostName(_ host: String) -> Bool {
        let h = host.hasSuffix(".") ? String(host.dropLast()) : host
        guard h.contains("."), !h.hasPrefix("["), !h.contains(":") else { return false }
        // Dotted digits (IPv4 literal, also short forms like 127.1).
        if h.split(separator: ".").allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }) { return false }
        // Hex / octal forms ("0x7f.0.0.1") are IP literals too.
        if h.split(separator: ".").contains(where: { $0.lowercased().hasPrefix("0x") && $0.count > 2
            && $0.dropFirst(2).allSatisfy(\.isHexDigit) }) { return false }
        let blocked = ["localhost", ".local", ".localhost", ".internal", ".lan", ".home", ".arpa", ".test", ".invalid"]
        for b in blocked where h == b || h.hasSuffix(b) { return false }
        return h.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "." }
    }

    /// Only `image/*` (parameters ignored); a missing type is refused.
    static func isImageMIME(_ mime: String?) -> Bool {
        guard let m = mime?.lowercased().split(separator: ";").first?.trimmingCharacters(in: .whitespaces) else { return false }
        return m.hasPrefix("image/") && m != "image/svg+xml"
    }

    /// A declared length over the cap is refused before any byte is read (-1 = unknown).
    static func lengthAllowed(_ expected: Int64) -> Bool { expected < 0 || expected <= Int64(maxDownloadBytes) }

    static func sourceSizeAllowed(width: Int, height: Int) -> Bool {
        width > 0 && height > 0 && width <= maxSourceSide && height <= maxSourceSide
    }

    /// Output size keeping the aspect ratio; the longer side <= `maxSide`, never upscaled.
    static func outputSize(width: Int, height: Int, maxSide: Int = maxOutputSide) -> (width: Int, height: Int) {
        guard width > 0, height > 0 else { return (0, 0) }
        let longer = max(width, height)
        guard longer > maxSide else { return (width, height) }
        let scale = Double(maxSide) / Double(longer)
        return (max(1, Int((Double(width) * scale).rounded())), max(1, Int((Double(height) * scale).rounded())))
    }

    /// Stable cache key for a URL (FNV-1a 64, hex). Not a secret: it only avoids carrying the URL.
    static func key(for url: String) -> String {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in url.utf8 { h ^= UInt64(b); h = h &* 0x100_0000_01b3 }
        return "img:" + String(h, radix: 16)
    }

    /// What may be logged about an image: the registrable domain, never the URL.
    static func logDomain(_ url: String) -> String { LensText.registrableDomain(url) }

    // MARK: Patch M2 V3: logos, icons and rendered SVGs

    /// Whole tokens of a URL path that mark a logo / icon / placeholder rather than a picture of the thing.
    static let logoTokens: [String] = ["logo", "logos", "icon", "icons", "favicon", "crest", "emblem", "placeholder",
                                       "flag_of", "sprite", "sprites", "wordmark", "avatar", "coat_of_arms", "seal_of",
                                       "locator_map", "no_image", "noimage", "og_default"]

    /// Why the image URL looks like a logo rather than a picture, or nil: "svg" (the original file is an SVG:
    /// a `.svg/` thumb path or a `.svg.png` rendering) or the matching token. Matched on the decoded path,
    /// lower-cased, with `-`, `.`, spaces and `/` treated as `_`, as whole tokens ("iconic" is not "icon").
    static func logoSuspect(_ raw: String) -> String? {
        guard let c = URLComponents(string: raw.hasPrefix("//") ? "https:" + raw : raw) else { return nil }
        let path = c.path.lowercased()
        if path.contains(".svg/") || path.hasSuffix(".svg.png") || path.hasSuffix(".svg") || path.contains(".svg.") {
            return "svg"
        }
        let normal = "_" + String(path.map { ($0.isLetter || $0.isNumber) ? $0 : "_" }) + "_"
        for token in logoTokens where normal.contains("_" + token + "_") { return token }
        return nil
    }
}

// MARK: - Patch M2 V3: pixel sanity for pictures

/// The pixel rules a picture must pass after decode (audit-images F3, "Picture rules" §3). Pure (ImageIO +
/// CoreGraphics). Applied to "show me…" and definition pictures, not to the small fact-card source icon.
enum PictureSanity {
    /// Patch M2 review: size is judged on the LONGER side (the app asks Wikimedia for 330 px-wide thumbnails, so
    /// a 16:9 lead arrives 330 x 186 and a short-side rule refused it). A source needs a longer side of at least
    /// `minLongSide` and a shorter side of at least `minShortSide` (thin strips fail `maxAspect` anyway).
    static let minLongSide = 300
    static let minShortSide = 100
    /// Width / height (or height / width) beyond this is a banner or a strip.
    static let maxAspect: Double = 3
    /// More than this share of transparent pixels (alpha < 50 %) is an emblem on nothing.
    static let maxTransparent: Double = 0.6
    /// A 16 x 16 sample with this many distinct colour buckets or fewer is flat artwork.
    static let flatBuckets = 6
    static let sampleSide = 16

    /// The rule the image breaks ("small", "aspect", "transparent", "flat"), or nil when it is a usable picture.
    static func rule(width: Int, height: Int, sample: CGImage?) -> String? {
        guard width > 0, height > 0 else { return "small" }
        if max(width, height) < minLongSide || min(width, height) < minShortSide { return "small" }
        let aspect = Double(max(width, height)) / Double(min(width, height))
        if aspect > maxAspect + 1e-9 { return "aspect" }
        guard let sample, let stats = sampleStats(sample) else { return nil }
        if stats.transparent > maxTransparent { return "transparent" }
        if stats.buckets <= flatBuckets { return "flat" }
        return nil
    }

    /// Transparent share and distinct colour buckets (3 bits per channel, opaque pixels only) of a 16 x 16 draw.
    static func sampleStats(_ image: CGImage) -> (transparent: Double, buckets: Int)? {
        let n = sampleSide
        var pixels = [UInt8](repeating: 0, count: n * n * 4)
        let ok: Bool = pixels.withUnsafeMutableBytes { buf in
            guard let ctx = CGContext(data: buf.baseAddress, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.interpolationQuality = .medium
            ctx.clear(CGRect(x: 0, y: 0, width: n, height: n))
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: n, height: n))
            return true
        }
        guard ok else { return nil }
        var transparent = 0
        var buckets = Set<Int>()
        for i in 0..<(n * n) {
            let a = pixels[i * 4 + 3]
            if a < 128 { transparent += 1; continue }
            // Un-premultiply before bucketing.
            func ch(_ v: UInt8) -> Int { min(255, Int(v) * 255 / max(1, Int(a))) >> 5 }
            buckets.insert(ch(pixels[i * 4]) << 6 | ch(pixels[i * 4 + 1]) << 3 | ch(pixels[i * 4 + 2]))
        }
        return (Double(transparent) / Double(n * n), buckets.count)
    }

    /// The rule for encoded image bytes (ImageIO; the 16 x 16 sample is a thumbnail, never a full decode).
    static func rule(data: Data) -> String? {
        guard let src = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(src) > 0 else { return "decode" }
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let w = (props?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let h = (props?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                     kCGImageSourceCreateThumbnailWithTransform: true,
                                     kCGImageSourceThumbnailMaxPixelSize: 64]
        let thumb = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
        return rule(width: w, height: h, sample: thumb)
    }
}

/// A picture refused by `PictureSanity` (`picture_image {error:"logo_suspect", rule}`).
struct PictureSanityError: Error, Equatable, Sendable {
    let rule: String
}

// MARK: - Fetch + downscale

enum LensImageFetchError: String, Error, Sendable {
    case urlRefused = "url_refused"
    case transport
    case httpStatus = "http_status"
    case notImage = "not_image"
    case tooLarge = "too_large"
    case decode
    case tooManyPixels = "too_many_pixels"
    case encode
    case redirectRefused = "redirect_refused"
}

/// One small image, ready for the lens and the phone history.
struct LensFetchedImage: Sendable, Equatable {
    let jpeg: Data
    let width: Int
    let height: Int
    /// Patch M4 (SPEC §4.3.2): the source's mean luma before the tone lift, when the fetch asked for `tone`.
    var meanLuma: Double? = nil
}

/// The one network call for a source image. Ephemeral session, no cookies / cache / credentials,
/// https-only redirects, <= 1 MB, then an ImageIO thumbnail <= 160 px and a JPEG <= 16 KB.
final class LensImageFetcher: NSObject, @unchecked Sendable {
    private let session: URLSession
    private let lock = NSLock()
    private var buffers: [Int: Data] = [:]
    private var continuations: [Int: CheckedContinuation<Data, Error>] = [:]
    private var failures: [Int: LensImageFetchError] = [:]
    /// Patch M4: a per-request download cap (the zoom source may be larger than a lens picture).
    private var caps: [Int: Int] = [:]

    /// `protocolClasses` lets tests stub the network (URLProtocol); nil in the app.
    init(protocolClasses: [AnyClass]? = nil) {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = LensImagePolicy.fetchTimeout
        config.timeoutIntervalForResource = LensImagePolicy.fetchTimeout
        config.httpMaximumConnectionsPerHost = 2
        config.waitsForConnectivity = false
        if let protocolClasses { config.protocolClasses = protocolClasses }
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        // The delegate is retained by the session until invalidated (deinit never runs before that).
        let box = DelegateBox()
        session = URLSession(configuration: config, delegate: box, delegateQueue: queue)
        super.init()
        box.owner = self
    }

    deinit { session.invalidateAndCancel() }

    /// Downloads and downscales. Throws `LensImageFetchError`; cancelling the task cancels the request.
    func fetch(_ raw: String) async throws -> LensFetchedImage {
        try await fetch(raw, maxSide: LensImagePolicy.maxOutputSide, maxBytes: LensImagePolicy.maxJPEGBytes)
    }

    /// The same fetch with another output cap (Patch A2 pictures: 360 px / 40 KB, or 160 px / 16 KB).
    /// `sanity` (Patch M2 V3, pictures): a logo-like URL or an image that breaks `PictureSanity` throws
    /// `PictureSanityError` (the URL before any byte is fetched, the pixels after the download).
    /// Patch M4: `tone` lifts shadows / stretches contrast before the JPEG encode and reports the source's mean
    /// luma (SPEC §4.3.2); `downloadCap` raises the download cap for the zoom source (SPEC §4.3.3).
    func fetch(_ raw: String, maxSide: Int, maxBytes: Int, sanity: Bool = false, tone: Bool = false,
               downloadCap: Int = LensImagePolicy.maxDownloadBytes) async throws -> LensFetchedImage {
        guard let url = LensImagePolicy.allowedURL(raw) else { throw LensImageFetchError.urlRefused }
        if sanity, let rule = LensImagePolicy.logoSuspect(raw) { throw PictureSanityError(rule: rule) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: LensImagePolicy.fetchTimeout)
        request.httpShouldHandleCookies = false
        request.setValue("image/*", forHTTPHeaderField: "Accept")
        let task = session.dataTask(with: request)
        let data: Data = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Data, Error>) in
                lock.lock()
                continuations[task.taskIdentifier] = c
                buffers[task.taskIdentifier] = Data()
                caps[task.taskIdentifier] = downloadCap
                lock.unlock()
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
        if sanity, let rule = PictureSanity.rule(data: data) {
            if rule == "decode" { throw LensImageFetchError.decode }
            throw PictureSanityError(rule: rule)
        }
        return try Self.downscale(data, maxSide: maxSide, maxBytes: maxBytes, tone: tone)
    }

    /// ImageIO thumbnail (no full decode of a large image) and JPEG encode within the caps.
    static func downscale(_ data: Data) throws -> LensFetchedImage {
        try downscale(data, maxSide: LensImagePolicy.maxOutputSide, maxBytes: LensImagePolicy.maxJPEGBytes)
    }

    /// `downscale` with a caller-chosen longest side and JPEG cap; a second, 75 % smaller side is
    /// tried before giving up (the fact card's 160 -> 120 step).
    static func downscale(_ data: Data, maxSide: Int, maxBytes: Int) throws -> LensFetchedImage {
        try downscale(data, maxSide: maxSide, maxBytes: maxBytes, tone: false)
    }

    /// Patch M4: `tone` (SPEC §4.3.2) measures the thumbnail's mean luma and lifts it (`PictureTone.lift`) before
    /// the JPEG encode; a lift that fails keeps the thumbnail as it is.
    static func downscale(_ data: Data, maxSide: Int, maxBytes: Int, tone: Bool) throws -> LensFetchedImage {
        guard let src = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetType(src) != nil, CGImageSourceGetCount(src) > 0
        else { throw LensImageFetchError.decode }
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let w = (props?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let h = (props?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        guard w > 0, h > 0 else { throw LensImageFetchError.decode }
        guard LensImagePolicy.sourceSizeAllowed(width: w, height: h) else { throw LensImageFetchError.tooManyPixels }
        for side in [maxSide, max(1, maxSide * 3 / 4)] {
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: side,
            ]
            guard let raw = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else {
                throw LensImageFetchError.decode
            }
            var thumb = raw
            var luma: Double?
            if tone {
                luma = PictureTone.meanLuma(raw)
                if let lifted = PictureTone.lift(raw) { thumb = lifted }
            }
            for q in LensImagePolicy.jpegQualities {
                if let jpeg = jpegData(thumb, quality: q), jpeg.count <= maxBytes {
                    return LensFetchedImage(jpeg: jpeg, width: thumb.width, height: thumb.height, meanLuma: luma)
                }
            }
        }
        throw LensImageFetchError.encode
    }

    static func jpegData(_ image: CGImage, quality: Double) -> Data? {
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out as CFMutableData, "public.jpeg" as CFString, 1, nil)
        else { return nil }
        // Flatten any alpha onto black (black is see-through on the additive lens).
        var img = image
        if image.alphaInfo != .none, image.alphaInfo != .noneSkipFirst, image.alphaInfo != .noneSkipLast,
           let ctx = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                               space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) {
            ctx.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: image.width, height: image.height))
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            if let flat = ctx.makeImage() { img = flat }
        }
        CGImageDestinationAddImage(dest, img, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    // MARK: Session delegate (called on the session's serial queue)

    fileprivate func receive(_ task: URLSessionDataTask, response: URLResponse) -> URLSession.ResponseDisposition {
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            return refuse(task, .httpStatus)
        }
        guard LensImagePolicy.isImageMIME(response.mimeType) else { return refuse(task, .notImage) }
        lock.lock()
        let cap = caps[task.taskIdentifier] ?? LensImagePolicy.maxDownloadBytes
        lock.unlock()
        guard response.expectedContentLength < 0 || response.expectedContentLength <= Int64(cap) else { return refuse(task, .tooLarge) }
        return .allow
    }

    fileprivate func receive(_ task: URLSessionDataTask, data: Data) {
        lock.lock()
        var buffer = buffers[task.taskIdentifier] ?? Data()
        buffer.append(data)
        let over = buffer.count > (caps[task.taskIdentifier] ?? LensImagePolicy.maxDownloadBytes)
        buffers[task.taskIdentifier] = over ? Data() : buffer
        if over { failures[task.taskIdentifier] = .tooLarge }
        lock.unlock()
        if over { task.cancel() }
    }

    fileprivate func redirect(_ task: URLSessionTask, to request: URLRequest) -> URLRequest? {
        guard let raw = request.url?.absoluteString, LensImagePolicy.allowedURL(raw) != nil else {
            lock.lock(); failures[task.taskIdentifier] = .redirectRefused; lock.unlock()
            return nil
        }
        var r = request
        r.httpShouldHandleCookies = false
        return r
    }

    fileprivate func complete(_ task: URLSessionTask, error: Error?) {
        lock.lock()
        let c = continuations.removeValue(forKey: task.taskIdentifier)
        let data = buffers.removeValue(forKey: task.taskIdentifier) ?? Data()
        let failure = failures.removeValue(forKey: task.taskIdentifier)
        caps.removeValue(forKey: task.taskIdentifier)
        lock.unlock()
        guard let c else { return }
        if let failure { c.resume(throwing: failure); return }
        if error != nil { c.resume(throwing: LensImageFetchError.transport); return }
        // A redirect refused by `redirect` ends as a 3xx with no error: never decode its body.
        if let http = task.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            c.resume(throwing: (300...399).contains(http.statusCode) ? LensImageFetchError.redirectRefused
                                                                       : LensImageFetchError.httpStatus)
            return
        }
        guard !data.isEmpty else { c.resume(throwing: LensImageFetchError.transport); return }
        c.resume(returning: data)
    }

    private func refuse(_ task: URLSessionDataTask, _ why: LensImageFetchError) -> URLSession.ResponseDisposition {
        lock.lock()
        if failures[task.taskIdentifier] == nil { failures[task.taskIdentifier] = why }
        lock.unlock()
        return .cancel
    }
}

/// Session delegate held by the session (weakly back to the fetcher, so the fetcher can deinit).
private final class DelegateBox: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    weak var owner: LensImageFetcher?

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        completionHandler(owner?.receive(dataTask, response: response) ?? .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        owner?.receive(dataTask, data: data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(owner?.redirect(task, to: request))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        owner?.complete(task, error: error)
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        // Default TLS evaluation only; never answer a credential challenge.
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
            completionHandler(.performDefaultHandling, nil)
        } else {
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }
}
