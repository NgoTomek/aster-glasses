// Patch M5 P1 (docs/memory-import-m5 SPEC §2.6, §3.1, T10): entitlements, the Keychain access-group pin, and the
// share extension's Info.plist / JavaScript preprocessing. Project-file tests read the sources next to this file.

import Security
import XCTest

final class M5EntitlementsTests: XCTestCase {
    private static var iosRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    }

    private func plist(_ relative: String) throws -> [String: Any] {
        let data = try Data(contentsOf: Self.iosRoot.appendingPathComponent(relative))
        return try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    }

    private func text(_ relative: String) throws -> String {
        try String(contentsOf: Self.iosRoot.appendingPathComponent(relative), encoding: .utf8)
    }

    // MARK: T10 entitlements

    func testAppEntitlementsHaveTheAppGroupAndNoKeychainAccessGroups() throws {
        let app = try plist("AsterPocket/AsterPocket.entitlements")
        XCTAssertNil(app["keychain-access-groups"], "the default Keychain group must stay the app identifier")
        XCTAssertTrue(KeychainGroupRule.entitlementsAllowed(app))
        XCTAssertEqual(app["com.apple.security.application-groups"] as? [String], ["group.app.aster.pocket.inbox"])
        XCTAssertEqual(app["com.apple.developer.usernotifications.time-sensitive"] as? Bool, true, "M4 P5 kept")
    }

    func testExtensionEntitlementsAreTheAppGroupOnly() throws {
        let ext = try plist("AsterShareExtension/AsterShareExtension.entitlements")
        XCTAssertEqual(Set(ext.keys), ["com.apple.security.application-groups"])
        XCTAssertEqual(ext["com.apple.security.application-groups"] as? [String], [InboxFormat.appGroup])
    }

    func testProjectWritesTheSameEntitlementsAndEmbedsTheExtension() throws {
        let yml = try text("project.yml")
        let properties = yml.components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("#") }
        XCTAssertFalse(properties.contains { $0.contains("keychain-access-groups") }, "no keychain-access-groups in project.yml")
        let app = try XCTUnwrap(M5InboxTests.targetSection(yml, "AsterPocket"))
        let ext = try XCTUnwrap(M5InboxTests.targetSection(yml, "AsterShareExtension"))
        for section in [app, ext] {
            XCTAssertTrue(section.contains("com.apple.security.application-groups:\n          - group.app.aster.pocket.inbox"))
        }
        XCTAssertTrue(app.contains("com.apple.developer.usernotifications.time-sensitive: true"))
        XCTAssertTrue(app.contains("- target: AsterShareExtension\n        embed: true"))
        XCTAssertTrue(ext.contains("type: app-extension"))
    }

    func testEntitlementsRuleAppGroupFirstIfEverAdded() {
        XCTAssertTrue(KeychainGroupRule.entitlementsAllowed([:]))
        XCTAssertTrue(KeychainGroupRule.entitlementsAllowed(
            ["keychain-access-groups": ["$(AppIdentifierPrefix)app.aster.pocket", "$(AppIdentifierPrefix)app.aster.shared"]]))
        XCTAssertFalse(KeychainGroupRule.entitlementsAllowed(
            ["keychain-access-groups": ["$(AppIdentifierPrefix)app.aster.shared", "$(AppIdentifierPrefix)app.aster.pocket"]]))
        XCTAssertFalse(KeychainGroupRule.entitlementsAllowed(["keychain-access-groups": [String]()]))
    }

    // MARK: T10 the access-group pin

    func testAppGroupDerivedFromTheProbeItem() {
        XCTAssertEqual(KeychainGroupRule.appGroup(fromProbeGroup: "TEAMID1234.app.aster.pocket"), "TEAMID1234.app.aster.pocket")
        // A shared group added first later still pins the app's own group.
        XCTAssertEqual(KeychainGroupRule.appGroup(fromProbeGroup: "TEAMID1234.app.aster.shared"), "TEAMID1234.app.aster.pocket")
        XCTAssertNil(KeychainGroupRule.appGroup(fromProbeGroup: nil))
        XCTAssertNil(KeychainGroupRule.appGroup(fromProbeGroup: ""))
        XCTAssertNil(KeychainGroupRule.appGroup(fromProbeGroup: ".app.aster.pocket"))
        XCTAssertTrue(KeychainGroupRule.isAppOnly("TEAMID1234.app.aster.pocket"))
        XCTAssertFalse(KeychainGroupRule.isAppOnly("TEAMID1234.group.app.aster.pocket.inbox"))
        XCTAssertFalse(KeychainGroupRule.isAppOnly(nil))
    }

    func testPinnedQuerySetsTheAccessGroup() {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "s"]
        let pinned = KeychainGroupRule.pinned(base, group: "TEAMID1234.app.aster.pocket")
        XCTAssertEqual(pinned[kSecAttrAccessGroup as String] as? String, "TEAMID1234.app.aster.pocket")
        XCTAssertEqual(pinned[kSecAttrService as String] as? String, "s")
        XCTAssertNil(KeychainGroupRule.pinned(base, group: nil)[kSecAttrAccessGroup as String], "unknown group: unpinned")
    }

    func testBothKeyStoresBuildEveryQueryThroughThePin() throws {
        for file in ["AsterPocket/Memory/MemoryKeychain.swift", "AsterPocket/Memory/InboxKeyStore.swift"] {
            let source = try text(file)
            XCTAssertTrue(source.contains("KeychainGroupRule.pinned("), "\(file) pins kSecAttrAccessGroup")
            XCTAssertTrue(source.contains("group: KeychainAccessGroup.appOnly())"), file)
            // Every item query (other than the probe that discovers the group) starts from baseQuery.
            let calls = source.components(separatedBy: "SecItem").count - 1
            let viaBase = source.components(separatedBy: "baseQuery(").count - 1
            XCTAssertGreaterThanOrEqual(viaBase, 1, file)
            XCTAssertGreaterThan(calls, 0, file)
            XCTAssertNil(source.range(of: "kSecAttrSynchronizable as String: kCFBooleanTrue"), "\(file): the inbox/master device items are never synchronizable by default")
        }
        let inbox = try text("AsterPocket/Memory/InboxKeyStore.swift")
        XCTAssertTrue(inbox.contains("kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly"))
        XCTAssertTrue(inbox.contains("static let service = \"app.aster.pocket.inbox\""))
    }

    // MARK: Share extension Info.plist and preprocessing (SPEC §3.1, §3.4)

    func testExtensionInfoPlistActivationRule() throws {
        let info = try plist("AsterShareExtension/Info.plist")
        let ext = try XCTUnwrap(info["NSExtension"] as? [String: Any])
        XCTAssertEqual(ext["NSExtensionPointIdentifier"] as? String, "com.apple.share-services")
        XCTAssertEqual(ext["NSExtensionPrincipalClass"] as? String, "$(PRODUCT_MODULE_NAME).ShareViewController")
        let attrs = try XCTUnwrap(ext["NSExtensionAttributes"] as? [String: Any])
        XCTAssertEqual(attrs["NSExtensionJavaScriptPreprocessingFile"] as? String, "AsterPreprocess")
        let rule = try XCTUnwrap(attrs["NSExtensionActivationRule"] as? String, "a predicate string, not a dictionary")
        for uti in ["public.image", "com.adobe.pdf", "public.plain-text", "public.url", "com.apple.ical.ics"] {
            XCTAssertTrue(rule.contains("UTI-CONFORMS-TO \"\(uti)\""), uti)
        }
        for never in ["public.movie", "public.audio", "public.vcard", "public.data", "TRUEPREDICATE"] {
            XCTAssertNil(rule.range(of: never), never)
        }
        XCTAssertTrue(rule.hasPrefix("SUBQUERY(extensionItems"))
        XCTAssertNotNil(NSPredicate(format: rule), "the rule parses as a predicate")
        XCTAssertEqual(info["CFBundleDisplayName"] as? String, "Aster")
    }

    func testPreprocessingReturnsOnlyTheFourFields() throws {
        let js = try text("AsterShareExtension/AsterPreprocess.js")
        XCTAssertTrue(js.contains("var ExtensionPreprocessingJS = new AsterPreprocess()"))
        for field in ["\"title\": document.title", "\"url\": location.href", "\"text\": body.slice(0, 200000)",
                      "\"hasPassword\": !!document.querySelector(\"input[type=password]\")"] {
            XCTAssertTrue(js.contains(field), field)
        }
        XCTAssertEqual(InboxFormat.maxTextChars, 200_000)
        for never in ["XMLHttpRequest", "fetch(", "cookie", "localStorage", ".value"] {
            XCTAssertNil(js.range(of: never), "preprocessing never reads \(never)")
        }
    }
}
