// Patch A2 X1 voice wire (PATCH_A2_PLAN.md §2 M8-M10, P1): the new VAD presets and "Waiting for you",
// memory "auto" and images on the voice/call body, the free old-server fallbacks, and the one-time move
// of an install still on server300 to Patient. Pure; no network.

import XCTest

/// The fields `VoiceCallFallback` may change (VoiceCallOptions itself lives in the app target).
private struct CallOptions: VoiceCallFallbackOptions, Equatable {
    var images = true
    var memoryAuto = true
    var memorySuggestions = true
    var vad: VADPreset = .recommended
    var voiceMemos = true
    var memoryEnabled = true
    var memoryV2 = true
    var memoryWireValue: String? {
        VoiceMemoryWire.value(memoryEnabled: memoryEnabled, memoryV2: memoryV2, memoryAuto: memoryAuto, suggestions: memorySuggestions)
    }
}

final class A2VoiceTests: XCTestCase {
    private func options(vad: VADPreset = .recommended, auto: Bool = true, images: Bool = true, memo: Bool = true) -> CallOptions {
        CallOptions(images: images, memoryAuto: auto, vad: vad, voiceMemos: memo)
    }
    func testSemanticPresetsMirrorTheServer() {
        XCTAssertEqual(VADPreset.semanticAuto.turnDetection(), ["type": "semantic_vad", "eagerness": "auto",
                                                                 "create_response": true, "interrupt_response": true])
        XCTAssertEqual(VADPreset.semanticLow.turnDetection(createResponse: false)["eagerness"], "low")
        XCTAssertEqual(VADPreset.semanticLow.turnDetection(createResponse: false)["create_response"], .bool(false))
        XCTAssertEqual(VADPreset.semanticHigh.turnDetection()["eagerness"], "high")
        XCTAssertEqual(VADPreset.allCases.map(\.rawValue),
                       ["server500", "server300", "server450", "semanticHigh", "semanticAuto", "semanticLow"])
    }

    func testWaitingForYouChoices() {
        XCTAssertEqual(TurnTaking.patient.preset, .semanticAuto)
        XCTAssertEqual(TurnTaking.snappy.preset, .semanticHigh)
        XCTAssertEqual(TurnTaking(preset: .semanticAuto), .patient)
        XCTAssertEqual(TurnTaking(preset: .semanticHigh), .snappy)
        XCTAssertNil(TurnTaking(preset: .server300), "server_vad stays a Developer option")
        XCTAssertEqual(TurnTaking.migrated(.server300), .semanticAuto)
        XCTAssertEqual(TurnTaking.migrated(.semanticHigh), .semanticHigh, "a Snappy choice is kept")
        XCTAssertEqual(TurnTaking.migrated(.server500), .server500, "a developer choice is kept")
        XCTAssertTrue(SettingsCopy.waitingForYou(.semanticAuto).hasPrefix("Patient"))
        XCTAssertTrue(SettingsCopy.waitingForYou(.semanticHigh).hasPrefix("Snappy"))
        XCTAssertTrue(SettingsCopy.waitingForYou(.server300).contains("Developer"))
    }

    func testSnappyIsNotListedAsADeveloperOverride() {
        let x = ExperienceSettings()
        XCTAssertEqual(PersonalSettingsCopy.shownOverrides(["turn detection semanticHigh", "turn detection server300"], x),
                       ["turn detection server300"])
    }

    func testMemoryWireValue() {
        XCTAssertEqual(VoiceMemoryWire.value(memoryEnabled: true, memoryV2: true, memoryAuto: true, suggestions: true), "auto")
        XCTAssertEqual(VoiceMemoryWire.value(memoryEnabled: true, memoryV2: true, memoryAuto: false, suggestions: true), "v2")
        XCTAssertEqual(VoiceMemoryWire.value(memoryEnabled: true, memoryV2: true, memoryAuto: false, suggestions: false), "v2-nooffer")
        XCTAssertNil(VoiceMemoryWire.value(memoryEnabled: true, memoryV2: false, memoryAuto: true, suggestions: true),
                     "auto needs the vault: the legacy path sends nothing")
        XCTAssertEqual(VoiceMemoryWire.value(memoryEnabled: false, memoryV2: true, memoryAuto: true, suggestions: true), "off")
    }

    func testOldServerFallbackOrderIsNewestFirst() {
        var o = options()
        var steps: [VoiceCallFallback.Step] = []
        while let (step, next) = VoiceCallFallback.next(o) {
            steps.append(step)
            o = next
        }
        XCTAssertEqual(steps, [.images, .memoryAuto, .vad, .memo])
        XCTAssertEqual(o, CallOptions(images: false, memoryAuto: false, memorySuggestions: false, vad: .semanticHigh, voiceMemos: false),
                       "the old server's accepted body: v2 without offers (nothing is ever offered) and semanticHigh")
        XCTAssertEqual(o.memoryWireValue, "v2-nooffer")
        XCTAssertNil(VoiceCallFallback.next(o))
    }

    func testFallbackSkipsStepsThatDoNotApply() {
        let plain = CallOptions(images: false, memoryAuto: false, vad: .server300, voiceMemos: false)
        XCTAssertNil(VoiceCallFallback.next(plain), "nothing new to drop: the 400 stands")
        let snappy = options(vad: .semanticHigh, auto: false, images: false, memo: false)
        XCTAssertNil(VoiceCallFallback.next(snappy))
        let low = options(vad: .semanticLow, auto: false, images: false, memo: false)
        XCTAssertEqual(VoiceCallFallback.next(low)?.0, .vad)
        XCTAssertEqual(VoiceCallFallback.next(low)?.1.vad, .semanticHigh)
    }

    func testPersonalProfileV2TurnsOnAutomaticMemory() {
        var fresh = ExperienceSettings()
        XCTAssertTrue(PersonalProfile.applyIfNeeded(&fresh))
        XCTAssertEqual(fresh.personalProfileApplied, 2)
        XCTAssertTrue(fresh.memoryRemembersEverything && fresh.flagMemoryProactive && fresh.flagMemoryContextItems)
        XCTAssertTrue(fresh.memoryAutoActive)
        XCTAssertFalse(fresh.flagMemoryExtractOnDevice, "the on-device extractor stays a dev flag (D-X1-1)")
        // A v1 install gets only v2's changes: a camera it turned off stays off.
        var v1 = ExperienceSettings()
        PersonalProfile.applyV1(to: &v1)
        v1.personalProfileApplied = 1
        v1.glassesCamera = false
        v1.flagMemoryProactive = false
        XCTAssertTrue(PersonalProfile.applyIfNeeded(&v1))
        XCTAssertFalse(v1.glassesCamera)
        XCTAssertTrue(v1.flagMemoryProactive)
        XCTAssertFalse(PersonalProfile.applyIfNeeded(&v1))
        var notPersonal = ExperienceSettings()
        notPersonal.personalUse = false
        XCTAssertFalse(notPersonal.memoryAutoActive)
    }

    func testOldSettingsDecodeWithA2Defaults() throws {
        let data = try JSONEncoder().encode(["personalUse": true])
        let x = try JSONDecoder().decode(ExperienceSettings.self, from: data)
        XCTAssertTrue(x.memoryRemembersEverything)
        XCTAssertFalse(x.flagMemoryExtractOnDevice)
        XCTAssertFalse(x.turnTakingMigrated)
    }

    func testPrivacyRowsFollowTheSettings() {
        var x = ExperienceSettings()
        _ = PersonalProfile.applyIfNeeded(&x)
        let personal = PrivacyPersonal(x, captureLight: .notRun)
        XCTAssertTrue(personal.rememberConversations && personal.askedPictures)
        let rows = PrivacyCopy.rows(AsterPrivacyConfig.facts(historyRetention: .d7), location: .off, memoryEnabled: true,
                                    memoryOnPhone: true, personal: personal)
        XCTAssertTrue(rows.contains(PrivacyCopy.conversationMemoryRow))
        XCTAssertEqual(rows.last, PrivacyCopy.askedPicturesRow)
        XCTAssertEqual(PrivacyCopy.askedPicturesRow.goesTo,
                       "The phone asks Wikipedia/Wikimedia, or opens the top search result's page to find its picture. "
                       + "Only the request is sent; nothing is stored there.")
        let plain = PrivacyCopy.rows(AsterPrivacyConfig.facts(historyRetention: .d7), location: .off, memoryEnabled: true)
        XCTAssertFalse(plain.contains(PrivacyCopy.conversationMemoryRow))
        XCTAssertFalse(plain.contains(PrivacyCopy.askedPicturesRow))
    }
}
