// "What is X" pictures (Build A A21; docs/BUILD_A_PLAN.md D10). Owner: L.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). The model names an English Wikipedia
// article title in `show_card` `picture` (never a URL). The phone asks the Wikimedia REST summary
// for that title and uses `thumbnail.source` only when it is https on a Wikimedia image host. The
// image then goes through the existing source-image rules (LensImagePolicy: downscale, size cap,
// per-turn cache, never blocking speech). Provenance "Wikipedia". Needs `flagDefinitionImages` and
// `flagLensImages`. Whether a lens image renders at all is unproven (CHART_SPEC C1) [HW].
// Wikimedia images carry their own licences (personal use; attribution in THIRD_PARTY_NOTICES.md).
// Patch M2 V1 (audit-images F1: every summary since the host change answers on thumb.wikimedia.org, and the
// old rule refused 100 % of them): the image hosts are {upload, thumb}.wikimedia.org, https, default port,
// a `/wikipedia/` path; the URL is kept exactly as the API gave it (its utm_* query too); a thumb width is
// snapped to a standard bucket (330 / 500 / 960) because Wikimedia answers 400 for other widths.

import Foundation

enum DefinitionImage {
    /// The only host the summary is asked from.
    static let summaryHost = "en.wikipedia.org"
    /// The classic image host (kept for the existing callers and logs).
    static let imageHost = "upload.wikimedia.org"
    /// Patch M2 V1: every Wikimedia image host accepted (the API now answers on `thumb.`).
    static let imageHosts: Set<String> = ["upload.wikimedia.org", "thumb.wikimedia.org"]
    /// Patch M2 V1: the thumbnail widths Wikimedia serves (any other width is a 400).
    static let standardWidths = [330, 500, 960]
    /// Model budget for the title (the show_card schema).
    static let maxTitleCharacters = 80
    /// The summary JSON is small; anything larger is refused.
    static let maxSummaryBytes = 64_000
    /// The whole picture path (summary + image) waits at most this long; then the card goes without
    /// it (BACKLOG A21: "a small picture within 1 s of the card").
    static let cardWait: Double = 1.0
    static let summaryTimeout: Double = 2

    /// The REST summary URL for an article title, or nil when the title is unusable. The title is
    /// model text: control characters, URLs, path separators and over-long titles are refused.
    static func summaryURL(title raw: String) -> URL? {
        let title = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, title.count <= maxTitleCharacters else { return nil }
        guard !title.unicodeScalars.contains(where: { $0.value < 0x20 || (0x7F...0x9F).contains($0.value) }) else { return nil }
        let lower = title.lowercased()
        guard !lower.contains("://"), !lower.hasPrefix("www."), !title.contains("/"), !title.contains("\\"),
              !title.contains("?"), !title.contains("#"), !title.contains("%") else { return nil }
        // Wikipedia titles use underscores for spaces; the first letter is case-insensitive there.
        let underscored = title.split(whereSeparator: { $0.isWhitespace }).joined(separator: "_")
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#%;")
        guard let encoded = underscored.addingPercentEncoding(withAllowedCharacters: allowed) else { return nil }
        return URL(string: "https://\(summaryHost)/api/rest_v1/page/summary/\(encoded)")
    }

    /// The image host rule (Patch M2 V1): https, a Wikimedia image host (`imageHosts`), default port, no
    /// user info, a path under `/wikipedia/`, and the general source-image rules (LensImagePolicy.allowedURL).
    static func isAllowedImage(_ raw: String?) -> Bool {
        guard let raw, let url = LensImagePolicy.allowedURL(raw),
              let host = url.host?.lowercased() else { return false }
        return imageHosts.contains(host) && url.path.hasPrefix("/wikipedia/")
    }

    /// The nearest standard thumbnail width (330 / 500 / 960); a tie goes to the smaller one.
    static func snappedWidth(_ width: Int) -> Int {
        standardWidths.min { a, b in
            let da = abs(a - width), db = abs(b - width)
            return da != db ? da < db : a < b
        } ?? standardWidths[0]
    }

    /// A Wikimedia image URL with its thumb width (`<N>px-` in the last path segment) set to `width` snapped
    /// to a standard bucket, or to the URL's own width snapped when `width` is nil. The query string (utm_*)
    /// and everything else are kept as given. A non-thumb file URL is returned unchanged; a refused URL is nil.
    static func standardThumb(_ raw: String, width: Int? = nil) -> String? {
        guard isAllowedImage(raw), var c = URLComponents(string: raw) else { return nil }
        let path = c.percentEncodedPath
        guard path.contains("/thumb/") else { return raw }
        var parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard let last = parts.last, let px = last.range(of: "px-") else { return raw }
        let digits = last[..<px.lowerBound]
        guard !digits.isEmpty, digits.allSatisfy(\.isNumber), let own = Int(digits) else { return raw }
        let target = snappedWidth(width ?? own)
        guard target != own else { return raw }
        parts[parts.count - 1] = "\(target)" + last[px.lowerBound...]
        c.percentEncodedPath = parts.joined(separator: "/")
        guard let out = c.string, isAllowedImage(out) else { return nil }
        return out
    }

    /// The thumbnail to fetch from a summary JSON: `thumbnail.source` when allowed and not a logo / rendered SVG
    /// (Patch M2 V3: a company article's lead image is its logo), its width snapped to a standard bucket; nil
    /// otherwise. Disambiguation pages and missing articles have no picture.
    static func thumbnail(fromSummary data: Data) -> String? {
        guard let source = summaryThumbnailSource(data), isAllowedImage(source),
              LensImagePolicy.logoSuspect(source) == nil else { return nil }
        return standardThumb(source)
    }

    /// The raw `thumbnail.source` of a summary JSON (allowed or not), for the `thumb_refused` log and the
    /// `wiki_contract` check; nil for no picture (disambiguation, missing article, no thumbnail).
    static func summaryThumbnailSource(_ data: Data) -> String? {
        guard data.count <= maxSummaryBytes,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let type = obj["type"] as? String, type == "disambiguation" || type == "no-extract" { return nil }
        guard let thumb = obj["thumbnail"] as? [String: Any], let source = thumb["source"] as? String else { return nil }
        return source
    }

    /// The host of an image URL for logs (`wiki_contract.host`): the host only, never the path.
    static func logHost(_ raw: String?) -> String {
        guard let raw, let host = URLComponents(string: raw.hasPrefix("//") ? "https:" + raw : raw)?.host else { return "none" }
        return host.lowercased()
    }

    /// The provenance row under a definition picture. Patch M2 V5: the provenance keeps its web glyph as a
    /// MARKER only (`hasSourceProvenance`); the lens draws it as plain meta text, never as a globe.
    static let provenance = LensProvenance(glyph: .globeWesternHemisphere, text: "Wikipedia", isMemoryDisclosure: false)

    /// The fact card with its picture: the value and label as validated, the image, and "Wikipedia"
    /// as the source line (the picture never shows without its source). Without an image the card is
    /// unchanged (no "Wikipedia" line: the label is the model's words, not the article's).
    static func content(_ content: LensContent, image: LensImageRef?) -> LensContent {
        guard let image, case .fact(let value, let label, let prov, _) = content else { return content }
        if prov?.isMemoryDisclosure == true { return content }
        return .fact(value: value, label: label, provenance: provenance, image: image)
    }

    /// The picture is asked for only with both switches on and a picture title from the model.
    static func wanted(picture: String?, flagDefinitionImages: Bool, flagLensImages: Bool) -> Bool {
        guard flagDefinitionImages, flagLensImages, let p = picture else { return false }
        return summaryURL(title: p) != nil
    }
}
