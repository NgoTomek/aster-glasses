// The companion's address. The pairing link, the host in
// the pairing copy and on the lens code frame come from `PairingCopy.companionURL`; the API client's
// `Origin` header stays on the Firebase origin that ASTER_ALLOWED_ORIGINS already holds.

import XCTest

final class CompanionHostTests: XCTestCase {
    func testCompanionURLIsTheHost() {
        XCTAssertEqual(PairingCopy.companionURL.absoluteString, "https://aster.example/")
        XCTAssertEqual(PairingCopy.companionURL.scheme, "https")
        XCTAssertEqual(PairingCopy.host(PairingCopy.companionURL), "aster.example")
    }

    func testLensCodeFrameShowsTheHostWhole() {
        let host = PairingCopy.host(PairingCopy.companionURL)
        XCTAssertLessThanOrEqual(host.count, LensBudget.meta)
        let frame = PairingLensFrames.codeFrame(code: "482913", host: host, attempt: "a1b2c3d4")
        XCTAssertEqual(frame.note?.text, "aster.example")
        XCTAssertNotEqual(frame.note?.text, PairingLensFrames.Copy.hostTooLong)
    }

    func testSetupStepFiveUsesTheCompanionHost() {
        var c = SetupFlowContext()
        c.pairing = .codeOnLens(expiresIn: 48)
        c.host = PairingCopy.host(PairingCopy.companionURL)
        XCTAssertEqual(SetupFlow.page(.look, SetupEvidence(), c).host, "aster.example")
    }
}
