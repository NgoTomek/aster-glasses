// Build B seams (docs/BUILD_B_PLAN.md §3). Owner: coordinator. These pin the shared contracts the
// four packages (T, R, G, O) build on; package tests live in their own files. The stub bodies are
// deliberately NOT pinned here (packages replace them); only names, defaults and shapes are.

import XCTest

final class BuildBSeamTests: XCTestCase {
    func testBuildBSettingsDefaults() {
        let x = ExperienceSettings()
        XCTAssertTrue(x.flagTaskBoard)
        XCTAssertTrue(x.flagLongerLook)
        XCTAssertTrue(x.flagRenewalHandover)
        XCTAssertTrue(x.flagLensIdleStart, "Foundation patch F2-4: the resting frame is on")
        XCTAssertFalse(x.voiceInvocationConfigured)
        XCTAssertFalse(x.flagVoiceInvocation)
        XCTAssertTrue(x.flagMemoryEmbeddings, "B-D8 gate passed at integration")
        XCTAssertFalse(x.flagMemoLocalTranscription)
    }

    func testOldSettingsDecodeWithBuildBDefaults() throws {
        // A Build A settings blob (no Build B keys): new keys take their defaults, stored values stay.
        let old = #"{"flagVoiceInvocation":true,"voiceMemos":false,"personalProfileApplied":1}"#
        let x = try JSONDecoder().decode(ExperienceSettings.self, from: Data(old.utf8))
        XCTAssertTrue(x.flagVoiceInvocation)
        XCTAssertFalse(x.voiceMemos)
        XCTAssertTrue(x.flagTaskBoard && x.flagLongerLook && x.flagRenewalHandover && x.flagMemoryEmbeddings)
        XCTAssertTrue(x.flagLensIdleStart, "F2-4 default (the stored-value move is LensLifecycleMigration's)")
        XCTAssertFalse(x.voiceInvocationConfigured || x.flagMemoLocalTranscription)
        let round = try JSONDecoder().decode(ExperienceSettings.self, from: JSONEncoder().encode(x))
        XCTAssertEqual(round, x)
    }

    func testTaskLimitsMatchTheFounderBrief() {
        XCTAssertEqual(TaskLimits.maxRunning, 3)
        XCTAssertEqual(TaskLimits.panelLines, 3)
        XCTAssertEqual(TaskLimits.panelMinInterval, 5)
        XCTAssertEqual(TaskLimits.titleMaxCharacters, 18)
        XCTAssertEqual(TaskLimits.lineMaxCharacters, 34)
        // Speed over depth (AGENTS.md): the longer look is 10-20 s on the server, never minutes.
        XCTAssertGreaterThanOrEqual(TaskLimits.longerLookServerBudget, 10)
        XCTAssertLessThanOrEqual(TaskLimits.longerLookServerBudget, 20)
        XCTAssertGreaterThan(TaskLimits.longerLookPhoneDeadline, TaskLimits.longerLookServerBudget)
        XCTAssertLessThan(TaskLimits.longerLookPhoneDeadline, 30)
        XCTAssertEqual(TaskLimits.longerLookMaxSearches, 3)
    }

    func testTaskKindWireValuesAndStates() {
        // Wave 2 cloud bridge (P2): machine jobs are a task kind, appended last.
        XCTAssertEqual(TaskKind.allCases.map(\.rawValue), ["quick", "longer_look", "look", "memo", "job"])
        XCTAssertFalse(TaskState.running.isTerminal)
        XCTAssertTrue(TaskState.done.isTerminal)
        XCTAssertTrue(TaskState.failed(code: "search_timeout", retryable: true).isTerminal)
        XCTAssertTrue(TaskState.cancelled(.wearer).isTerminal)
        let item = TaskItem(id: "call_1", number: 1, kind: .longerLook, title: "Trains to Leeds",
                            query: "trains to Leeds on Friday", startedAt: 10)
        XCTAssertTrue(item.isRunning)
        XCTAssertFalse(item.opened)
        XCTAssertNil(item.promotedFrom)
    }

    func testBoardLookupsByNumberAndId() {
        let board = TaskBoard()
        XCTAssertTrue(board.items.isEmpty)
        XCTAssertEqual(board.nextNumber, 1)
        XCTAssertNil(board.task(number: 1))
        XCTAssertNil(board.task(id: "x"))
    }

    func testActivityPanelContentAndOpenAction() {
        let line = ActivityLine(taskId: "call_1", glyph: .globeWesternHemisphere, text: "Trains to Leeds · 1m")
        let content = LensContent.activity(lines: [line])
        XCTAssertEqual(content.kindName, "activity")
        XCTAssertFalse(content.isPinnedKind)
        XCTAssertEqual(CardText.lines(of: content), ["Trains to Leeds · 1m"])
        XCTAssertEqual(LensAction.open.label, "Open")
        XCTAssertNotNil(LensAction.open.glyph)
        XCTAssertLessThanOrEqual(LensAction.open.label.count, 10)
    }

    func testTalkWithdrawnDirectiveExists() {
        XCTAssertNotEqual(GlassesDirective.talkWithdrawn(.voiceInvocation), GlassesDirective.talkRequested(.voiceInvocation))
    }

    func testVoiceInvocationSetupStateNeverClaimsAnUnconfiguredPhrase() {
        XCTAssertEqual(VoiceInvocationPolicy.setupState(enabled: false, configured: true, streamRunning: true), .off)
        XCTAssertEqual(VoiceInvocationPolicy.setupState(enabled: true, configured: false, streamRunning: true),
                       .needsDeveloperCenter)
        XCTAssertEqual(VoiceInvocationPolicy.setupState(enabled: true, configured: true, streamRunning: true), .listening)
        XCTAssertEqual(VoiceInvocationPolicy.setupState(enabled: true, configured: true, streamRunning: false), .unavailable)
        XCTAssertEqual(VoiceInvocationPolicy.micWaitSeconds, 8)
    }

    func testRenewalConstantsStayInsideTheServerOverlap() {
        XCTAssertLessThanOrEqual(RenewalHandover.maxOverlapSeconds, 10)
        XCTAssertGreaterThan(RenewalHandover.preOpenLeadSeconds, RenewalHandover.hardSwapBeforeCapSeconds)
        XCTAssertLessThan(RenewalHandover.preOpenLeadSeconds, 120)
    }

    func testMemoryHybridConstants() {
        XCTAssertEqual(MemoryHybrid.keywordWeight, 0.55)
        XCTAssertEqual(MemoryHybrid.cosineWeight, 0.35)
        XCTAssertEqual(MemoryHybrid.maxTokens, 64)
        XCTAssertTrue(MemoryHybrid.queryPrefix.hasPrefix("Represent this sentence"))
    }
}
