// Patch M5 PDF handling (docs/memory-import-m5/SPEC.md rev 2 §4.1, §4.3). Owner P5. App-only (PDFKit).
//
// - Raw PDF <= 6 MB and <= 20 pages -> one `pdf` part. Otherwise page renders (2x, <= 2,048 px, PDFKit honours
//   `/Rotate` so rotated pages arrive upright) plus the text layer as a `text` part, in further requests of the SAME job.
// - Locked PDFs: "Locked PDF · Unlock" on the phone only, status `locked`. After `unlock(withPassword:)` the phone checks
//   that `PDFDocument(data: dataRepresentation())` is NOT encrypted [M] before sending it as a PDF; otherwise it sends
//   page renders plus `page.string`.
// Nothing here logs text or passwords. Nothing here is hardware-verified.

import CoreGraphics
import Foundation
import PDFKit

enum ImportPDF {
    struct Info: Equatable, Sendable {
        var pageCount: Int
        /// Encrypted with an open password and not unlocked.
        var isLocked: Bool
        var isEncrypted: Bool
        /// Any page has a text layer.
        var hasText: Bool
    }

    static let renderScale: CGFloat = 2
    static let renderMaxPixels: CGFloat = 2_048
    /// Pages rendered at most (renders go 6 per request; a 6-page 130-entry rota is the bench's large case).
    static let maxRenderedPages = 20

    static func info(_ data: Data) -> Info? {
        guard let doc = PDFDocument(data: data) else { return nil }
        var hasText = false
        if !doc.isLocked {
            for i in 0..<min(doc.pageCount, 5) where (doc.page(at: i)?.string?.isEmpty == false) { hasText = true; break }
        }
        return Info(pageCount: doc.pageCount, isLocked: doc.isLocked, isEncrypted: doc.isEncrypted, hasText: hasText)
    }

    /// Unlocks with the wearer's password. Returns the bytes to send as a PDF only when the re-written document is no
    /// longer encrypted; `.rendersOnly` when it unlocked but stays encrypted (send renders + text); nil = wrong password.
    enum Unlocked { case pdf(Data), rendersOnly(PDFDocument) }

    static func unlock(_ data: Data, password: String) -> Unlocked? {
        guard let doc = PDFDocument(data: data), doc.unlock(withPassword: password) else { return nil }
        if let rewritten = doc.dataRepresentation(), let check = PDFDocument(data: rewritten), !check.isEncrypted, !check.isLocked {
            return .pdf(rewritten)
        }
        return .rendersOnly(doc)
    }

    /// The text layer (`page.string`), pages joined, capped at `MemoryLimits.docTextChars`.
    static func text(_ doc: PDFDocument) -> String {
        var parts: [String] = []
        var total = 0
        for i in 0..<doc.pageCount {
            guard let s = doc.page(at: i)?.string, !s.isEmpty else { continue }
            parts.append(s)
            total += s.count
            if total >= MemoryLimits.docTextChars { break }
        }
        return String(parts.joined(separator: "\n").prefix(MemoryLimits.docTextChars))
    }

    /// Page renders at 2x (long side <= 2,048 px), upright.
    static func renders(_ doc: PDFDocument, maxPages: Int = maxRenderedPages) -> [CGImage] {
        var out: [CGImage] = []
        for i in 0..<min(doc.pageCount, maxPages) {
            guard let page = doc.page(at: i), let image = render(page) else { continue }
            out.append(image)
        }
        return out
    }

    static func render(_ page: PDFPage) -> CGImage? {
        let bounds = page.bounds(for: .mediaBox)
        let rotated = page.rotation % 180 != 0
        let w = rotated ? bounds.height : bounds.width
        let h = rotated ? bounds.width : bounds.height
        guard w > 0, h > 0 else { return nil }
        let scale = min(renderScale, renderMaxPixels / max(w, h))
        let size = CGSize(width: max(1, (w * scale).rounded()), height: max(1, (h * scale).rounded()))
        guard let ctx = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(origin: .zero, size: size))
        ctx.scaleBy(x: scale, y: scale)
        // `transform(for:)` applies the page's rotation and crop so the render is upright.
        ctx.concatenate(page.transform(for: .mediaBox))
        page.draw(with: .mediaBox, to: ctx)
        return ctx.makeImage()
    }

    /// What the importer sends for one PDF (built off the main actor by `prepare`).
    struct Prepared: @unchecked Sendable {
        var pageCount: Int
        /// The raw PDF goes as one part (<= 5.9 MB, <= 20 pages, not encrypted).
        var sendRaw: Bool
        /// Page renders as upload JPEGs (when not `sendRaw`).
        var pageJPEGs: [Data]
        var text: String
        /// Renders for the phone's OCR (<= 6 pages, only when there is no text layer).
        var ocrRenders: [CGImage]
    }

    enum Preparation: @unchecked Sendable {
        case unreadable
        case locked
        case ready(Prepared)
    }

    /// Opens, unlocks (with a password the wearer gave), renders and encodes one PDF. Pure work, no actor: the
    /// importer runs it in a detached task. Pages are rendered and encoded one at a time.
    static func prepare(_ data: Data, password: String?) -> Preparation {
        guard let info = info(data), let pdf = PDFDocument(data: data) else { return .unreadable }
        if info.isLocked {
            guard let password, pdf.unlock(withPassword: password) else { return .locked }
        }
        let text = Self.text(pdf)
        let sendRaw = !info.isLocked && !info.isEncrypted
            && ImportRequestBuilder.pdfFitsAsOnePart(rawBytes: data.count, pages: info.pageCount)
        var jpegs: [Data] = []
        if !sendRaw {
            for i in 0..<min(pdf.pageCount, maxRenderedPages) {
                autoreleasepool {
                    if let page = pdf.page(at: i), let image = render(page), let jpeg = ImportImaging.uploadJPEG(image) {
                        jpegs.append(jpeg)
                    }
                }
            }
        }
        var ocr: [CGImage] = []
        if text.isEmpty {
            for i in 0..<min(pdf.pageCount, 6) {
                if let page = pdf.page(at: i), let image = render(page) { ocr.append(image) }
            }
        }
        return .ready(Prepared(pageCount: info.pageCount, sendRaw: sendRaw, pageJPEGs: jpegs, text: text, ocrRenders: ocr))
    }

    /// The first page as a thumbnail source.
    static func firstPageImage(_ data: Data) -> CGImage? {
        guard let doc = PDFDocument(data: data), !doc.isLocked, let page = doc.page(at: 0) else { return nil }
        return render(page)
    }
}
