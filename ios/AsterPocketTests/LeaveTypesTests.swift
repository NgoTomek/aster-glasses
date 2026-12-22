// Wave 2 leave-now L1 (docs/wave2/leave-now-design.md §6.10-§6.11, §7.1, Appendix B with its critique): the pure leave
// types. The origin TfL gets is rounded to 3 decimals (about 100 m), distances are haversine metres, LeaveSettings
// mirrors the settings keys (active only with both switches on), and LeaveTiming holds the critique's values.
// Synthetic coordinates only (public landmarks, no founder data). Nothing here is hardware-verified.

import XCTest

final class LeaveTypesTests: XCTestCase {
    func testRoundedOriginAndHaversine() {
        let origin = LeaveCoordinate(51.53149, -0.12371)
        XCTAssertEqual(origin.rounded(3), LeaveCoordinate(51.531, -0.124))
        XCTAssertEqual(origin.rounded(3).latitude, 51.531)
        XCTAssertEqual(origin.rounded(3).longitude, -0.124)
        // To the nearest: 51.5316 goes up to 51.532 (toward zero would give 51.531), -0.1234 to -0.123 (down would give -0.124).
        XCTAssertEqual(LeaveCoordinate(51.5316, -0.1234).rounded(3), LeaveCoordinate(51.532, -0.123))
        // About 100 m: the rounded point is never far from the real one.
        XCTAssertLessThan(origin.distance(to: origin.rounded(3)), 80)

        // A synthetic King's Cross to Covent Garden pair: about 2.0 km (within 1 %).
        let kingsCross = LeaveCoordinate(51.5308, -0.1238)
        let coventGarden = LeaveCoordinate(51.5129, -0.1243)
        XCTAssertEqual(kingsCross.distance(to: coventGarden), 2000, accuracy: 20)
        XCTAssertEqual(kingsCross.distance(to: coventGarden), coventGarden.distance(to: kingsCross), accuracy: 0.001)
        XCTAssertEqual(kingsCross.distance(to: kingsCross), 0, accuracy: 0.001)
        // One degree of latitude on the mean Earth radius.
        XCTAssertEqual(LeaveCoordinate(51, 0).distance(to: LeaveCoordinate(52, 0)), 111_195, accuracy: 50)
        // Across the meridian, a degree of longitude at 51.5° N is about cos(51.5°) of that.
        XCTAssertEqual(LeaveCoordinate(51.5, -0.5).distance(to: LeaveCoordinate(51.5, 0.5)), 69_220, accuracy: 100)
    }

    func testLeaveSettingsProjection() {
        let d = LeaveSettings(ExperienceSettings())
        XCTAssertTrue(d.active)
        XCTAssertEqual(d.mode, .auto)
        XCTAssertEqual(d.walkMaxMinutes, 20)
        XCTAssertEqual(d.earlyMinutes, 5)
        XCTAssertEqual(d.headsUpMinutes, 5)
        XCTAssertTrue(d.tfl && d.phoneAlert && d.phoneAlertSound)
        XCTAssertFalse(d.remindAtLeaveTime)
        XCTAssertNil(d.campus)
        XCTAssertEqual(d.excludedCalendarIds, [])
        XCTAssertTrue(d.searchShortcut && d.idleCards && d.lensReplacesAlert)
        XCTAssertFalse(d.background || d.windowTracking || d.platform)

        var x = ExperienceSettings()
        x.leaveMode = .transit
        x.leaveWalkMaxMinutes = 30
        x.leaveEarlyMinutes = 10
        x.leaveHeadsUpMinutes = 2
        x.leaveTfL = false
        x.leavePhoneAlert = false
        x.leavePhoneAlertSound = false
        x.leaveRemindAtLeaveTime = true
        x.leaveCampus = "  Harland College London \n"
        x.leaveExcludedCalendarIds = ["cal-b", "cal-a", "cal-b"]
        x.flagLeaveSearchShortcut = false
        x.flagLeaveIdleCards = false
        x.flagLeaveBackground = true
        x.flagLeaveWindowTracking = true
        x.flagLeaveLensReplacesAlert = false
        x.flagLeavePlatform = true
        let s = LeaveSettings(x)
        XCTAssertTrue(s.active)
        XCTAssertEqual(s.mode, .transit)
        XCTAssertEqual(s.walkMaxMinutes, 30)
        XCTAssertEqual(s.earlyMinutes, 10)
        XCTAssertEqual(s.headsUpMinutes, 2)
        XCTAssertFalse(s.tfl || s.phoneAlert || s.phoneAlertSound)
        XCTAssertTrue(s.remindAtLeaveTime)
        XCTAssertEqual(s.campus, "Harland College London")
        XCTAssertEqual(s.excludedCalendarIds, ["cal-a", "cal-b"])
        XCTAssertFalse(s.searchShortcut || s.idleCards || s.lensReplacesAlert)
        XCTAssertTrue(s.background && s.windowTracking && s.platform)

        // The feature is active only when the user switch AND the developer kill switch are on.
        for (user, kill) in [(true, true), (true, false), (false, true), (false, false)] {
            var y = ExperienceSettings()
            y.leaveNow = user
            y.flagLeaveNow = kill
            XCTAssertEqual(LeaveSettings(y).active, user && kill, "leaveNow \(user), flagLeaveNow \(kill)")
        }

        // A blank campus is no campus; a long one keeps its first 60 characters (the screen's limit).
        var z = ExperienceSettings()
        z.leaveCampus = "   "
        XCTAssertNil(LeaveSettings(z).campus)
        z.leaveCampus = String(repeating: "Campus ", count: 20)
        XCTAssertEqual(LeaveSettings(z).campus?.count, LeaveSettings.campusMaxCharacters)
        XCTAssertEqual(LeaveSettings.campusMaxCharacters, 60)
        // Stored minutes outside what the screens offer are held to a sane range, so the planner never sees 0 or 999.
        z.leaveWalkMaxMinutes = 999
        z.leaveEarlyMinutes = -5
        z.leaveHeadsUpMinutes = 0
        let clamped = LeaveSettings(z)
        XCTAssertEqual(clamped.walkMaxMinutes, 60)
        XCTAssertEqual(clamped.earlyMinutes, 0)
        XCTAssertEqual(clamped.headsUpMinutes, 1)
        z.leaveHeadsUpMinutes = 90
        XCTAssertEqual(LeaveSettings(z).headsUpMinutes, 15)
    }

    /// Appendix B as amended by the critique (A1, A3, A4, B7, D2). Every value is [HW]-unmeasured.
    func testTimingHoldsTheCritiqueValues() {
        // D2: 6 leave lens cards a day, 2 per event; alerts 2 per event, 6 a day.
        XCTAssertEqual(LeaveTiming.lensCardsPerDay, 6)
        XCTAssertEqual(LeaveTiming.lensCardsPerEvent, 2)
        XCTAssertEqual(LeaveTiming.alertsPerDay, 6)
        XCTAssertEqual(LeaveTiming.alertsPerEvent, 2)
        // A4: the urgent line sits outside the budget and is capped.
        XCTAssertEqual(LeaveTiming.urgentLineMaxTokens, 48)
        // A1: engaged means activity within 20 s.
        XCTAssertEqual(LeaveTiming.engagedWindow, 20)
        // A3: the hold table, and the pending alert moved past the hold.
        XCTAssertEqual(LeaveTiming.floorHold, 30)
        XCTAssertEqual(LeaveTiming.busyLensHold, 60)
        XCTAssertEqual(LeaveTiming.memoHold, 0)
        XCTAssertEqual(LeaveTiming.alertAfterHold, 5)
        XCTAssertEqual(LeaveTiming.alertGrace, 20)
        // A5 / D2 of the design: about 100 m to TfL.
        XCTAssertEqual(LeaveTiming.originDecimals, 3)
        // Appendix B.
        XCTAssertEqual(LeaveTiming.lookahead, 4 * 3600)
        XCTAssertEqual(LeaveTiming.windowBeforeLeave, 30 * 60)
        XCTAssertEqual(LeaveTiming.windowAfterLeave, 15 * 60)
        XCTAssertEqual(LeaveTiming.checkActive, 60)
        XCTAssertEqual(LeaveTiming.checkWithinTwoHours, 5 * 60)
        XCTAssertEqual(LeaveTiming.checkIdle, 15 * 60)
        XCTAssertEqual(LeaveTiming.lateAfterLeave, 3 * 60)
        XCTAssertEqual(LeaveTiming.goneAfterStart, 15 * 60)
        XCTAssertEqual(LeaveTiming.transitMustBeat, 3 * 60)
        XCTAssertEqual(LeaveTiming.walkFallbackMax, 60 * 60)
        XCTAssertEqual(LeaveTiming.nowCardMinTravel, 8 * 60)
        XCTAssertEqual(LeaveTiming.followUpGap, 90)
        XCTAssertEqual(LeaveTiming.voicePlanFresh, 3 * 60)
        XCTAssertEqual(LeaveTiming.voiceRefreshBound, 3.5)
        XCTAssertEqual(LeaveTiming.lineHysteresis, 2 * 60)
        XCTAssertEqual(LeaveTiming.lineMaxCheckedAge, 10 * 60)
        XCTAssertEqual(LeaveTiming.urgentWithin, 60 * 60)
        XCTAssertEqual(LeaveTiming.tflBackoff, 60)
        // B7: an alert from a fix older than this says "· from 08:19".
        XCTAssertEqual(LeaveTiming.alertFixAgeShown, 15 * 60)
    }
}
