// Contract tests for the shared seams the coordinator added for the big round
// (docs/BIG_ROUND_PLAN.md §3). Owner: coordinator. They pin SHAPES only (wire keys, defaults,
// names), not behaviour that a package will change. A package that must change one of these
// needs the coordinator and an update to BIG_ROUND_PLAN.md §3 in the same change.

import XCTest

final class BigRoundSeamTests: XCTestCase {
    func testShowCardArgsDecodesFactAndChartKeys() throws {
        let fact = try XCTUnwrap(ShowCardArgs.decode(#"{"kind":"fact","title":"£4.50","label":"Flat white · Pret","source_ids":["s1"],"image":false}"#))
        XCTAssertEqual(fact.kind, ShowCardKind.fact.rawValue)
        XCTAssertEqual(fact.label, "Flat white · Pret")
        XCTAssertEqual(fact.sourceIds, ["s1"])
        XCTAssertEqual(fact.image, false)

        let chart = try XCTUnwrap(ShowCardArgs.decode(#"{"kind":"chart","title":"Temperature · today","chart_type":"trend","takeaway":"Peaks 19° at 3 pm","series":[{"label":"9am","value":11},{"label":"3pm","value":19},{"label":"9pm","value":12}],"unit":"°","highlight":1}"#))
        XCTAssertEqual(chart.chartType, "trend")
        XCTAssertEqual(chart.series?.count, 3)
        XCTAssertEqual(chart.highlight, 1)
        guard case .success(let v) = LensChartValidator.validate(chart.chartArgs) else { return XCTFail("chart rejected") }
        XCTAssertEqual(v.spec.type, .trend)
        XCTAssertEqual(v.spec.highlight, 1)
    }

    func testContentKindNamesAreStableLogValues() {
        XCTAssertEqual(LensContent.fact(value: "£4.50", label: "Flat white", provenance: nil, image: nil).kindName, "fact")
        XCTAssertEqual(LensContent.pairingApprove(code: "123456").kindName, "pairing_approve")
        let frame = LensFrame(id: "pairing:123456", cls: .content, content: .pairingApprove(code: "123456"), note: nil, rail: nil)
        XCTAssertEqual(frame.buttonCount, 2)
    }

    func testPairingActionsOnTheLens() {
        XCTAssertEqual(LensAction.approve.label, "Approve")
        XCTAssertEqual(LensAction.decline.label, "Decline")
        // Lens polish rule (DiscretionTests.testIcons): ✓ only on Done and Got it.
        XCTAssertNil(LensAction.approve.glyph)
    }

    func testEndCauseRenamedWithoutTapHoldAssumption() {
        XCTAssertNil(EndCause(rawValue: "glassesTapHold"))
        XCTAssertNotNil(EndCause(rawValue: "glassesStopped"))
    }

    func testNewSettingsFlagsDefaultOffAndDecodeFromOldJSON() throws {
        let old = try JSONDecoder().decode(ExperienceSettings.self, from: Data(#"{"quietMode":true}"#.utf8))
        XCTAssertTrue(old.quietMode)
        XCTAssertFalse(old.flagLensCharts)
        XCTAssertFalse(old.flagLensImages)
        XCTAssertFalse(old.keepGlassesAudioWhilePaused)
    }

    func testStatusLineSameWordsOnBothSurfaces() {
        let line = TaskStatusLine(id: "c1", kind: .search, phase: .failed(retryable: true), topic: "trains", startedAt: 0,
                                  endedAt: 1)
        XCTAssertEqual(TaskStatusCopy.lensText(line), TaskStatusCopy.phoneText(line))
        XCTAssertTrue(TaskStatusCopy.offersTryAgain(line))
        XCTAssertTrue(line.isTerminal)
    }

    func testNowInputCarriesTheNewSeams() {
        var i = NowInput()
        i.lensCause = .glassesAppStuck
        i.connectStage = .stillConnecting
        XCTAssertEqual(i.lensCause, .glassesAppStuck)
        XCTAssertFalse(VoiceConnectStage.retrying.phoneText.isEmpty)
    }
}
