// The boot log's first line names the exact build (version, build number, executable UUID), inside the real app
// process. tools/session_scorecard.py keys its history by it and ties crash reports (`slice_uuid`) to boots.

import XCTest
@testable import AsterPocket

final class ProbeHeaderHostTests: XCTestCase {
    func testBootFileHeaderCarriesVersionAndBuildUUID() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("probe-header-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = ProbeLog(directory: dir)
        log.log("app_launch", data: [:])
        let url = try XCTUnwrap(log.exportURL())
        let firstLine = try XCTUnwrap(String(contentsOf: url, encoding: .utf8).split(separator: "\n").first)
        let record = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(firstLine.utf8)) as? [String: Any])
        XCTAssertEqual(record["ev"] as? String, "header")
        let header = try XCTUnwrap((record["data"] as? [String: Any])?["header"] as? [String: Any])
        XCTAssertEqual(header["auto"] as? Bool, true)
        XCTAssertNotNil(header["appVersion"] as? String)
        XCTAssertNotNil(header["appBuild"] as? String)
        let uuid = try XCTUnwrap(header["buildUUID"] as? String)
        XCTAssertNotNil(UUID(uuidString: uuid), "buildUUID \(uuid)")
        XCTAssertEqual(uuid, ProbeBuildInfo.mainExecutableUUID())
        XCTAssertNotNil(header["buildDate"] as? String)
    }

    @MainActor
    func testOperatorRunHeaderCarriesBuildUUID() throws {
        let header = ProbeHeader.current(model: "m", vad: "v", audioConfig: "C1", baseURLHost: "h", voiceProcessing: true,
                                         metaAIAppVersion: "", glassesFirmware: "", datGlassesAppVersion: "")
        XCTAssertEqual(header.buildUUID, ProbeBuildInfo.mainExecutableUUID())
        XCTAssertNotNil(header.buildUUID)
        guard case .object(let fields) = header.asJSON() else { return XCTFail("header is not an object") }
        XCTAssertNotNil(fields["buildUUID"])
    }
}
