// Wave 2 leave-now L13 (docs/wave2/leave-now-design.md §6.11; plan L13; memory-import-m5 SPEC §2.6, T10): the optional free
// TfL key lives in the Keychain under the app-only access-group pin, on this device only, never synchronizable, and it is
// never logged or printed. Source pins, as M5EntitlementsTests pins the memory and inbox key stores (the full build also
// carries the inbox App Group, so an unpinned item could land in a shared group). Comments are left out before matching.

import XCTest

final class TfLKeyStoreTests: XCTestCase {
    private static var iosRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    }

    /// The file's code without its comment lines and trailing comments.
    private func code(_ relative: String) throws -> String {
        let text = try String(contentsOf: Self.iosRoot.appendingPathComponent(relative), encoding: .utf8)
        return text.components(separatedBy: "\n").compactMap { line -> String? in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("//") { return nil }
            if let range = line.range(of: " // ") { return String(line[..<range.lowerBound]) }
            return line
        }.joined(separator: "\n")
    }

    private func matches(_ pattern: String, in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { Range($0.range, in: text).map { String(text[$0]) } }
    }

    func testEveryQueryGoesThroughTheAppOnlyPin() throws {
        let store = try code("AsterPocket/LeaveNow/TfLKeyStore.swift")
        // One query, built in baseQuery() through the app-only pin.
        XCTAssertTrue(store.contains("KeychainGroupRule.pinned("), "pins kSecAttrAccessGroup")
        XCTAssertTrue(store.contains("group: KeychainAccessGroup.appOnly())"))
        XCTAssertEqual(store.components(separatedBy: "private func baseQuery()").count - 1, 1)
        XCTAssertEqual(store.components(separatedBy: "kSecClass as String").count - 1, 1, "the query is built in one place")
        XCTAssertNil(store.range(of: "kSecAttrAccessGroup"), "the group is set only by KeychainGroupRule.pinned")
        // Every function that calls the Keychain starts from baseQuery() (load, save and clear).
        let callers = store.components(separatedBy: "func ").dropFirst().filter { $0.contains("SecItem") }
        XCTAssertGreaterThanOrEqual(callers.count, 3)
        for body in callers {
            XCTAssertTrue(body.contains("baseQuery()"), "a Keychain call not built from baseQuery(): \(body.prefix(60))")
        }
        // This device only, after the first unlock (TfL works with the phone locked in a pocket), never synchronizable.
        XCTAssertEqual(Set(matches(#"kSecAttrAccessible\w+"#, in: store)), ["kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly"])
        let synced = matches(#"kSecAttrSynchronizable[^\n]*"#, in: store)
        XCTAssertEqual(synced.count, 1, "set once, in baseQuery()")
        XCTAssertTrue(synced.allSatisfy { $0.hasPrefix("kSecAttrSynchronizable as String: kCFBooleanFalse") }, "\(synced)")
        XCTAssertNil(store.range(of: "kCFBooleanTrue"))
        XCTAssertNil(store.range(of: "kSecAttrSynchronizableAny"))
    }

    func testTheKeyIsNeverLoggedOrPrinted() throws {
        let store = try code("AsterPocket/LeaveNow/TfLKeyStore.swift")
        let client = try code("AsterPocket/LeaveNow/TfLClient.swift")
        for (file, source) in [("TfLKeyStore", store), ("TfLClient", client)] {
            for never in ["print(", "NSLog(", "os_log(", "Logger(", "debugPrint(", "dump(", "absoluteString", ".description"] {
                XCTAssertNil(source.range(of: never), "\(file) uses \(never)")
            }
        }
        XCTAssertNil(store.range(of: ".log("), "the key store logs nothing")
        // The client logs leave_tfl only, and only TfLWire.logFields (codes and counts; never the URL that holds the key).
        let calls = client.components(separatedBy: ".log(").dropFirst()
        XCTAssertFalse(calls.isEmpty)
        for call in calls {
            XCTAssertTrue(call.hasPrefix("\"leave_tfl\", data: TfLWire.logFields("), "a log call: \(call.prefix(60))")
        }
        // The key reaches the client only from the store, and goes out only through TfLWire's URL (as app_key).
        XCTAssertTrue(client.contains("TfLKeyStore().load()"))
        XCTAssertTrue(client.contains("TfLWire.journeyURL("))
        XCTAssertNil(client.range(of: "app_key"), "the client never builds the query itself")
    }

    func testTheClientSessionStartsEphemeral() throws {
        // Design §7.2 and plan L13: an ephemeral URLSession, so nothing of a TfL call (the URL holds his rounded location and
        // the key) is kept on disk. The hosted TfLClientHostTests check the session's cookie store, URL cache and credential
        // store, which a default configuration with those three overridden would pass too; the configuration it starts from
        // is pinned here.
        let client = try code("AsterPocket/LeaveNow/TfLClient.swift")
        XCTAssertEqual(matches(#"URLSessionConfiguration\.\w+"#, in: client), ["URLSessionConfiguration.ephemeral"])
    }
}
