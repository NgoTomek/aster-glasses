// Patch M5 "Aster" share extension: attachments into the encrypted inbox (docs/memory-import-m5/SPEC.md rev 2
// §3.1, §3.4). Owner P1. Extension-only.
//
// The extension holds no secret: it reads the app's inbox PUBLIC key (`inbox-key.pub`) from the App Group and seals
// every item to it (`InboxJobWriter`, InboxFormat.swift). It can never read back what it wrote.
// - Files (images, PDFs, .ics) are copied INSIDE the `loadFileRepresentation` handler, 1 MiB at a time; the
//   provider deletes the temporary URL when the handler returns.
// - Images over 4,096 px on the long side are downscaled with ImageIO thumbnailing first (JPEG q0.9, in memory).
// - Text and URLs use `loadItem`; a Safari page arrives as `AsterPreprocess.js`'s result.
// - More than 10 images or 3 PDFs, or a PDF over 25 MB, is refused with its line before anything is written.
// Memory: about 120 MB for a share extension [M]; a whole large file is never held (a downscaled image is).

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// What the sheet shows.
enum ShareOutcome: Sendable {
    case sent(thumbnail: Data?)
    case failed(InboxFormatError)
}

/// One attachment, classified once on the main actor.
struct SharePlanItem: @unchecked Sendable {
    enum Source: Sendable {
        case file(kind: String, uti: String)
        case image(uti: String)
        case webPage
        case text
        case url
    }
    let provider: NSItemProvider
    let source: Source
}

enum SharePlan {
    static let ics = "com.apple.ical.ics"

    /// Order matters: a PDF or an .ics also conforms to broader types.
    static func classify(_ provider: NSItemProvider) -> SharePlanItem.Source? {
        let types = provider.registeredTypeIdentifiers
        func first(conformingTo id: String) -> String? {
            types.first { UTType($0)?.conforms(to: UTType(id) ?? .data) == true || $0 == id }
        }
        if let uti = first(conformingTo: UTType.pdf.identifier) { return .file(kind: "pdf", uti: uti) }
        if let uti = first(conformingTo: ics) { return .file(kind: "ical", uti: uti) }
        if let uti = first(conformingTo: UTType.image.identifier) { return .image(uti: uti) }
        if provider.hasItemConformingToTypeIdentifier(UTType.propertyList.identifier) { return .webPage }
        if first(conformingTo: UTType.plainText.identifier) != nil { return .text }
        if first(conformingTo: UTType.url.identifier) != nil { return .url }
        return nil
    }

    /// SPEC §3.1: refuse more than 10 images or 3 PDFs before writing anything.
    static func countAllowed(_ sources: [SharePlanItem.Source]) -> Bool {
        var images = 0, pdfs = 0
        for s in sources {
            switch s {
            case .image: images += 1
            case .file(let kind, _) where kind == "pdf": pdfs += 1
            default: break
            }
        }
        return images <= InboxFormat.maxImages && pdfs <= InboxFormat.maxPDFs
    }
}

/// Copies and seals the attachments one by one, then commits the job and posts the Darwin notification.
final class InboxWriter: @unchecked Sendable {
    private var textTruncated = false
    private var thumbnail: Data?

    func send(_ plan: [SharePlanItem]) async -> ShareOutcome {
        guard !plan.isEmpty else { return .failed(.nothingToSend) }
        guard SharePlan.countAllowed(plan.map(\.source)) else { return .failed(.tooMany) }
        guard let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: InboxFormat.appGroup)
        else { return .failed(.ioFailed) }
        let writer: InboxJobWriter
        do {
            let key = try InboxJobWriter.publicKey(container: container)
            writer = try InboxJobWriter(container: container, recipient: key)
        } catch let e as InboxFormatError {
            return .failed(e)
        } catch {
            return .failed(.ioFailed)
        }
        do {
            for item in plan {
                try await copy(item, into: writer)
            }
            try writer.commit(timezone: TimeZone.current.identifier, textTruncated: textTruncated)
        } catch let e as InboxFormatError {
            writer.abandon()
            return .failed(e)
        } catch {
            writer.abandon()
            return .failed(.ioFailed)
        }
        // Only after the rename: tell a running app.
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             CFNotificationName(InboxFormat.darwinName as CFString), nil, nil, true)
        return .sent(thumbnail: thumbnail)
    }

    private func copy(_ item: SharePlanItem, into writer: InboxJobWriter) async throws {
        switch item.source {
        case .file(let kind, let uti):
            try await loadFile(item.provider, uti: uti) { url in
                // Review fix: every file over 25 MB is refused up front (the app would refuse to open it).
                let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                guard size <= InboxFormat.maxPDFBytes else {
                    throw kind == "pdf" ? InboxFormatError.pdfTooLarge : InboxFormatError.fileTooLarge
                }
                try writer.addFile(at: url, kind: kind, uti: uti, name: url.lastPathComponent)
            }
        case .image(let uti):
            try await loadFile(item.provider, uti: uti) { url in
                if self.thumbnail == nil { self.thumbnail = Self.thumbnailJPEG(url, maxPixels: 160) }
                if let scaled = Self.downscaledJPEG(url) {
                    try writer.addData(scaled, kind: "image", uti: UTType.jpeg.identifier, name: url.lastPathComponent)
                } else {
                    let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                    guard size <= InboxFormat.maxPDFBytes else { throw InboxFormatError.fileTooLarge }
                    try writer.addFile(at: url, kind: "image", uti: uti, name: url.lastPathComponent)
                }
            }
        case .webPage:
            guard let page = await loadWebPage(item.provider) else { return }
            var page2 = page
            if page2.text.count > InboxFormat.maxTextChars {
                page2.text = String(page2.text.prefix(InboxFormat.maxTextChars))
                textTruncated = true
            }
            let data = try JSONEncoder().encode(page2)
            try writer.addData(data, kind: "url", uti: page2.hasPassword ? InboxFormat.webPageSignInUTI : InboxFormat.webPageUTI,
                               name: nil)
        case .text:
            guard var text = await loadString(item.provider, uti: UTType.plainText.identifier) else {
                throw InboxFormatError.ioFailed
            }
            if text.count > InboxFormat.maxTextChars {
                text = String(text.prefix(InboxFormat.maxTextChars))
                textTruncated = true
            }
            try writer.addData(Data(text.utf8), kind: "text", uti: UTType.plainText.identifier, name: nil)
        case .url:
            guard let url = await loadURL(item.provider), !url.isFileURL,
                  let scheme = url.scheme?.lowercased(), ["https", "http", "webcal"].contains(scheme) else { return }
            try writer.addData(Data(url.absoluteString.utf8), kind: "url", uti: UTType.url.identifier, name: nil)
        }
    }

    // MARK: Provider loading

    /// Runs `body` inside the provider's handler, while the temporary file still exists.
    private func loadFile(_ provider: NSItemProvider, uti: String,
                          _ body: @escaping @Sendable (URL) throws -> Void) async throws {
        let result: Result<Void, InboxFormatError> = await withCheckedContinuation { cont in
            _ = provider.loadFileRepresentation(forTypeIdentifier: uti) { url, _ in
                guard let url else { cont.resume(returning: .failure(.ioFailed)); return }
                do {
                    try body(url)
                    cont.resume(returning: .success(()))
                } catch let e as InboxFormatError {
                    cont.resume(returning: .failure(e))
                } catch {
                    cont.resume(returning: .failure(.ioFailed))
                }
            }
        }
        try result.get()
    }

    private func loadString(_ provider: NSItemProvider, uti: String) async -> String? {
        await withCheckedContinuation { cont in
            provider.loadItem(forTypeIdentifier: uti, options: nil) { item, _ in
                var text: String?
                if let s = item as? String { text = s }
                else if let s = item as? NSAttributedString { text = s.string }
                else if let d = item as? Data { text = String(data: d, encoding: .utf8) }
                else if let u = item as? URL, u.isFileURL, let d = try? Data(contentsOf: u),
                        d.count <= InboxFormat.maxTextChars * 4 { text = String(data: d, encoding: .utf8) }
                cont.resume(returning: text)
            }
        }
    }

    private func loadURL(_ provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { cont in
            provider.loadItem(forTypeIdentifier: UTType.url.identifier, options: nil) { item, _ in
                var url: URL?
                if let u = item as? URL { url = u }
                else if let d = item as? Data { url = URL(dataRepresentation: d, relativeTo: nil) }
                else if let s = item as? String { url = URL(string: s) }
                cont.resume(returning: url)
            }
        }
    }

    private func loadWebPage(_ provider: NSItemProvider) async -> InboxWebPage? {
        await withCheckedContinuation { cont in
            provider.loadItem(forTypeIdentifier: UTType.propertyList.identifier, options: nil) { item, _ in
                guard let dict = item as? NSDictionary,
                      let results = dict[NSExtensionJavaScriptPreprocessingResultsKey] as? NSDictionary else {
                    cont.resume(returning: nil); return
                }
                let page = InboxWebPage(title: results["title"] as? String ?? "",
                                        url: results["url"] as? String ?? "",
                                        text: results["text"] as? String ?? "",
                                        hasPassword: (results["hasPassword"] as? Bool) ?? false)
                cont.resume(returning: page)
            }
        }
    }

    // MARK: ImageIO

    /// A JPEG of the image with its long side at `InboxFormat.maxImagePixels`, or nil when it is already small enough
    /// (then the original file is streamed unchanged).
    static func downscaledJPEG(_ url: URL) -> Data? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return nil }
        let w = (props[kCGImagePropertyPixelWidth] as? Int) ?? 0
        let h = (props[kCGImagePropertyPixelHeight] as? Int) ?? 0
        guard max(w, h) > InboxFormat.maxImagePixels else { return nil }
        return jpeg(source, maxPixels: InboxFormat.maxImagePixels, quality: 0.9)
    }

    static func thumbnailJPEG(_ url: URL, maxPixels: Int) -> Data? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return jpeg(source, maxPixels: maxPixels, quality: 0.8)
    }

    private static func jpeg(_ source: CGImageSource, maxPixels: Int, quality: Double) -> Data? {
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceShouldCacheImmediately: true,
                                        kCGImageSourceThumbnailMaxPixelSize: maxPixels]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }
}
