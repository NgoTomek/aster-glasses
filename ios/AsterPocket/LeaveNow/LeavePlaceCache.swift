// Wave 2 leave-now L10 (docs/wave2/leave-now-design.md §6.4, §6.11): where event places were found, kept on this phone.
//
// App-only. Application Support/LeaveNow/places.json: the normalised query to the place (`LeavePlaceBook`), 30 days and 200
// places at most, file protection complete until first unlock, excluded from backup. "Clear saved places" (Settings, L11)
// and Forget everything remove the file. Only event places are kept: never his location. Nothing is logged from here.
// Nothing here is hardware-verified.

import Foundation

@MainActor
final class LeavePlaceCache {
    static let fileName = "places.json"
    /// Class C, like the other on-phone stores: the folder is created with it and the file written with it.
    static let protection = FileProtectionType.completeUntilFirstUserAuthentication
    /// What `write()` creates the folder with.
    static var folderAttributes: [FileAttributeKey: Any] { [.protectionKey: protection] }
    /// What `write()` writes the file with: atomically, class C.
    static let writeOptions: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]

    /// Application Support/LeaveNow.
    static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LeaveNow", isDirectory: true)
    }

    let directory: URL
    var fileURL: URL { directory.appendingPathComponent(Self.fileName) }
    private var book: LeavePlaceBook

    init(directory: URL = LeavePlaceCache.defaultDirectory) {
        self.directory = directory
        let url = directory.appendingPathComponent(Self.fileName)
        book = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(LeavePlaceBook.self, from: $0) } ?? LeavePlaceBook()
    }

    var count: Int { book.count }

    /// The place found for `query` within the last 30 days.
    func place(for query: String, now: Date) -> LeavePlace? {
        book.place(for: query, now: now)
    }

    func save(_ place: LeavePlace, for query: String, now: Date) {
        book.save(place, for: query, now: now)
        write()
    }

    /// Clear saved places: the file goes.
    func clear() {
        book = LeavePlaceBook()
        try? FileManager.default.removeItem(at: fileURL)
    }

    private func write() {
        let fm = FileManager.default
        var excluded = URLResourceValues()
        excluded.isExcludedFromBackup = true
        do {
            if !fm.fileExists(atPath: directory.path) {
                try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: Self.folderAttributes)
            }
            var folder = directory
            try? folder.setResourceValues(excluded)
            let data = try JSONEncoder().encode(book)
            try data.write(to: fileURL, options: Self.writeOptions)
            var file = fileURL
            try? file.setResourceValues(excluded)
        } catch {
            // A failed write keeps the places in memory for this run; the next save tries again.
        }
    }
}
