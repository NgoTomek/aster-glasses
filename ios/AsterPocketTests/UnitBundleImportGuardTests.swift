// Wipe fixes round (26 Oct), item 3: the hostless unit bundle never imports the app module. AsterPocketTests compiles its
// pure sources itself (project.yml) and does not depend on the app target, so `import AsterPocket` or `@testable import
// AsterPocket` in any file it compiles resolves only against an app module that an earlier build left in derived data.
// Every gate runs on warm derived data, so such an import passes them all, and only a build on empty derived data fails
// ("Unable to resolve module dependency: 'AsterPocket'"; 0871d82 removed the one such import). This scan fails instead and
// names the file and line. It reads the bundle's sources from project.yml, so a folder added there is scanned too, and it
// fails on a source entry it cannot read (the skeptic's nit: plain entries, `;` and `@_spi(...)` forms went unscanned).

import XCTest

final class UnitBundleImportGuardTests: XCTestCase {
    /// The ios folder (project.yml, AsterPocketTests, AsterPocket).
    private var root: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent() }

    /// A line that imports the app module in any form: `import AsterPocket`, `@testable import AsterPocket`, a scoped
    /// `import class AsterPocket.X`, or with any other attribute, one with arguments (`@_spi(Internal)`) included, and with
    /// an access level (`internal import AsterPocket`, `@testable public import AsterPocket`: Swift's access-level imports,
    /// which this compiler accepts in Swift 5 mode too; the skeptic's nit, fix-up). Each statement of the line counts
    /// (`import Foundation; import AsterPocket`, or one ended by `;`). Comments and other modules (`AsterPocketTests`) never
    /// count.
    static func importsAppModule(_ line: String) -> Bool {
        let code = line.components(separatedBy: "//").first ?? line
        return code.split(separator: ";").contains { statement in
            String(statement).range(of: #"^\s*(@[A-Za-z_]+(\([^)]*\))?\s*)*((public|package|internal|fileprivate|private)\s+)?import\s+((typealias|struct|class|enum|protocol|let|var|func)\s+)?AsterPocket(\.|\s|$)"#,
                                    options: .regularExpression) != nil
        }
    }

    /// The AsterPocketTests target's sources in project.yml (`spec`): `- path: X` and plain `- X` entries under its
    /// `sources:`, quotes and trailing comments dropped. Any other entry there (a flow map, a scalar `sources: X`) is
    /// returned in `unrecognized`: a form this reader skipped would leave its files unscanned (the skeptic's nit).
    static func unitBundleSources(spec: String) -> (sources: [String], unrecognized: [String]) {
        var inTarget = false, inSources = false
        var itemIndent: Int?
        var sources: [String] = [], unrecognized: [String] = []
        for line in spec.components(separatedBy: "\n") {
            let indent = line.prefix { $0 == " " }.count
            var body = line.trimmingCharacters(in: .whitespaces)
            if let comment = body.range(of: " #") { body = String(body[..<comment.lowerBound]) }
            guard !body.isEmpty, !body.hasPrefix("#") else { continue }
            if indent <= 2 {   // a section, or a target's name
                inTarget = indent == 2 && body == "AsterPocketTests:"
                inSources = false
                continue
            }
            guard inTarget else { continue }
            if indent == 4 {   // one of the target's keys
                inSources = body.hasPrefix("sources:")
                itemIndent = nil
                if inSources, body != "sources:" { unrecognized.append(line) }
                continue
            }
            guard inSources, body.hasPrefix("-") else { continue }
            if itemIndent == nil { itemIndent = indent }
            guard indent == itemIndent else { continue }   // a list nested in an entry (`excludes:`)
            let entry = body.dropFirst().trimmingCharacters(in: .whitespaces)
            let path: String
            if entry.hasPrefix("path:") {
                path = entry.dropFirst(5).trimmingCharacters(in: .whitespaces)
            } else if !entry.isEmpty, !entry.contains(":"), !entry.contains("{"), !entry.contains("[") {
                path = entry
            } else {
                unrecognized.append(line)
                continue
            }
            sources.append(path.trimmingCharacters(in: CharacterSet(charactersIn: "\"'")))
        }
        return (sources, unrecognized)
    }

    /// The AsterPocketTests target's sources in this project.yml; a source entry the reader cannot read fails the test.
    private func unitBundleSources() throws -> [String] {
        let spec = try String(contentsOf: root.appendingPathComponent("project.yml"), encoding: .utf8)
        let read = Self.unitBundleSources(spec: spec)
        XCTAssertEqual(read.unrecognized, [], "project.yml names AsterPocketTests sources this scan cannot read")
        return read.sources
    }

    /// Every Swift file the hostless unit bundle compiles (relative to the ios folder).
    private func unitBundleFiles() throws -> [String] {
        var files: [String] = []
        let fm = FileManager.default
        for source in try unitBundleSources() {
            var isDirectory: ObjCBool = false
            let url = root.appendingPathComponent(source)
            guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
                XCTFail("project.yml names \(source), which is not on disk")
                continue
            }
            if isDirectory.boolValue {
                files += try fm.subpathsOfDirectory(atPath: url.path).filter { $0.hasSuffix(".swift") }.map { source + "/" + $0 }
            } else {
                files.append(source)
            }
        }
        return files.sorted()
    }

    func testNoFileOfTheUnitBundleImportsTheAppModule() throws {
        let sources = try unitBundleSources()
        XCTAssertTrue(sources.contains("AsterPocketTests"), "the scan read the AsterPocketTests target: \(sources)")
        XCTAssertGreaterThanOrEqual(sources.count, 10, "\(sources)")
        let files = try unitBundleFiles()
        XCTAssertGreaterThan(files.filter { $0.hasPrefix("AsterPocketTests/") }.count, 100, "the scan sees the test files")
        XCTAssertTrue(files.contains("AsterPocketTests/UnitBundleImportGuardTests.swift"))
        var offenders: [String] = []
        for file in files {
            let text = try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)
            for (index, line) in text.components(separatedBy: "\n").enumerated() where Self.importsAppModule(line) {
                offenders.append("\(file):\(index + 1): \(line.trimmingCharacters(in: .whitespaces))")
            }
        }
        XCTAssertEqual(offenders, [], "the hostless unit bundle must not import the app module (it passes only on warm "
                       + "derived data); use the pure sources it compiles, or move the test to AsterPocketHostTests")
    }

    func testTheRuleMatchesEveryFormOfTheImport() {
        for line in ["import AsterPocket", "@testable import AsterPocket", "  @testable   import   AsterPocket  ",
                     "import class AsterPocket.LensController", "@_implementationOnly import AsterPocket",
                     "import AsterPocket // the app", "@testable @preconcurrency import AsterPocket",
                     // The skeptic's nit: a statement ended by `;`, an attribute with arguments, a second statement.
                     "import AsterPocket;", "@_spi(Internal) import AsterPocket", "@_spi(Internal) @testable import AsterPocket",
                     "import Foundation; import AsterPocket", "@testable import AsterPocket; import XCTest",
                     // The skeptic's nit (fix-up): Swift's access-level imports, which this compiler accepts in Swift 5 mode.
                     "internal import AsterPocket", "@testable internal import AsterPocket", "public import AsterPocket",
                     "package import AsterPocket", "fileprivate import AsterPocket", "private import AsterPocket",
                     "@_spi(Internal) public import AsterPocket", "internal import class AsterPocket.LensController",
                     "import Foundation; internal import AsterPocket"] {
            XCTAssertTrue(Self.importsAppModule(line), line)
        }
        for line in ["import XCTest", "import AsterPocketTests", "import AsterPocketNoShareKit", "// @testable import AsterPocket",
                     "/// import AsterPocket", #"let s = "@testable import AsterPocket""#, "importAsterPocket()",
                     "import AsterPocketTests;", "import Foundation; // import AsterPocket", "/* import AsterPocket */",
                     "@_spi(Internal) import AsterPocketTests", "// the old form; import AsterPocket",
                     "internal import Foundation", "public import AsterPocketTests", "// internal import AsterPocket",
                     "internalimport AsterPocket"] {
            XCTAssertFalse(Self.importsAppModule(line), line)
        }
    }

    /// The skeptic's nit: the reader takes every source form the target can name, plain `- AsterPocket/X.swift` entries
    /// included (they went unscanned), and refuses a form it cannot read, so the guard fails instead of skipping it.
    func testTheProjectReaderReadsEverySourceFormAndRefusesTheRest() {
        let spec = """
        targets:
          AsterPocket:
            sources:
              - path: AsterPocket
          AsterPocketTests:
            type: bundle.unit-test
            sources:
              - path: AsterPocketTests
              # a comment
              - AsterPocket/Visual/PictureZoom.swift
              - path: "AsterPocket/Probe/LensTextLog.swift" # quoted
              - path: AsterPocket/Memory
                excludes:
                  - "*.md"
              - {path: AsterPocket/Lens}
            settings:
              base:
                PRODUCT_BUNDLE_IDENTIFIER: app.aster.pocket.tests
          AsterPocketHostTests:
            sources:
              - path: AsterPocketHostTests
        """
        let read = Self.unitBundleSources(spec: spec)
        XCTAssertEqual(read.sources, ["AsterPocketTests", "AsterPocket/Visual/PictureZoom.swift", "AsterPocket/Probe/LensTextLog.swift",
                                      "AsterPocket/Memory"])
        XCTAssertEqual(read.unrecognized.map { $0.trimmingCharacters(in: .whitespaces) }, ["- {path: AsterPocket/Lens}"])
        let scalar = Self.unitBundleSources(spec: "targets:\n  AsterPocketTests:\n    sources: AsterPocketTests\n")
        XCTAssertEqual(scalar.sources, [])
        XCTAssertEqual(scalar.unrecognized.count, 1, "a scalar sources form is refused, not skipped")
    }
}
