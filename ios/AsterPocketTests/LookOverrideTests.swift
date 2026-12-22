// Build A A11: camera look on for the founder's personal build. The personal override lifts the V6
// probe gate on C1 (the capture light is the indicator); C2 keeps its probes; C4/C5 never. Owner: C.
//
// Hostless, pure. Whether the look works on the glasses is exactly what is NOT known [HW V6].

import XCTest

final class LookOverrideTests: XCTestCase {
    func testC1NeedsV6WithoutTheOverride() {
        XCTAssertFalse(LookRoute.allowed(config: "C1", v3: .notRun, v6: .notRun, v8: .notRun))
        XCTAssertTrue(LookRoute.allowed(config: "C1", v3: .notRun, v6: .proven, v8: .notRun))
    }

    func testPersonalOverrideLiftsTheV6Gate() {
        XCTAssertTrue(LookRoute.allowed(config: "C1", v3: .notRun, v6: .notRun, v8: .notRun, personalOverride: true))
    }

    func testRefutedV6StillBlocks() {
        XCTAssertFalse(LookRoute.allowed(config: "C1", v3: .notRun, v6: .refuted, v8: .notRun, personalOverride: true),
                       "a route the probe showed broken stays off")
    }

    /// Review fix: the override rests on the capture light; a refuted V2 withdraws it.
    func testRefutedCaptureLightWithdrawsTheOverride() {
        XCTAssertFalse(LookRoute.allowed(config: "C1", v3: .notRun, v6: .notRun, v8: .notRun,
                                         personalOverride: true, v2: .refuted))
        XCTAssertTrue(LookRoute.allowed(config: "C1", v3: .notRun, v6: .notRun, v8: .notRun,
                                        personalOverride: true, v2: .notRun))
        XCTAssertTrue(LookRoute.allowed(config: "C1", v3: .notRun, v6: .proven, v8: .notRun,
                                        personalOverride: true, v2: .refuted), "a proven V6 route needs no override")
    }

    func testC2KeepsItsProbes() {
        XCTAssertFalse(LookRoute.allowed(config: "C2", v3: .notRun, v6: .proven, v8: .notRun, personalOverride: true))
        XCTAssertTrue(LookRoute.allowed(config: "C2", v3: .proven, v6: .notRun, v8: .proven, personalOverride: false))
    }

    func testPhoneMicAndEarbudsNever() {
        for config in ["C4", "C5", "", "C3"] {
            XCTAssertFalse(LookRoute.allowed(config: config, v3: .proven, v6: .proven, v8: .proven, personalOverride: true))
        }
    }

    /// The override is read through `ExperienceSettings.cameraOverrideActive` (personal use AND the
    /// override); turning personal use off restores the probe gate.
    func testOverrideFollowsPersonalUse() {
        var x = ExperienceSettings()
        x.personalUse = true
        x.cameraPersonalOverride = true
        XCTAssertTrue(LookRoute.allowed(config: "C1", v3: .notRun, v6: .notRun, v8: .notRun,
                                        personalOverride: x.cameraOverrideActive))
        x.personalUse = false
        XCTAssertFalse(LookRoute.allowed(config: "C1", v3: .notRun, v6: .notRun, v8: .notRun,
                                         personalOverride: x.cameraOverrideActive))
    }
}
