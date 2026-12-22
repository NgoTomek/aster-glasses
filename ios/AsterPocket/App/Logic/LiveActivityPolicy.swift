// When the Live Activity starts, updates and ends, and what it says (LENS_EXPERIENCE.md
// §11.3, §4.3, §10.2 rule 2, T3). Owner: P5.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). LiveActivityController maps
// a `LiveActivitySnapshot` onto `AsterActivityAttributes.ContentState` (SharedWidget).
//
// Rules:
// - Start on the first Talk (any state other than OFF / ENDED). End at OFF or ENDED.
// - The word is the lens rail word from the same evidence (`VoiceState.stateWord`).
// - It is one of the authoritative mic indicators while the lens sleeps (§9.3). Whether
//   it can be started or updated from a locked phone is [HW H10].
// - Big round (UI_SPEC §6.12, owner U): the state word only, with Pause · End while the glasses
//   mic is open, Resume · End when the wearer's mic is off, and no buttons otherwise. Never
//   answer content: a waiting result's topic is not carried. Resume opens the GLASSES mic
//   (a deliberate Talk, T1), never the phone's.
// - Build A (docs/BUILD_A_PLAN.md §5 U item 4, BACKLOG A14, owner U): while a voice memo records the
//   activity says "Recording" with a running timer and one Stop (the memo, not the conversation).
//   With personal quiet on, the words fold into coarse phases (mic open / task / memo / mic off) and
//   an update goes out only when one of those changes, at most once per 5 s; the mic opening and a
//   memo starting are never held back (the Lock Screen must not say "Mic off" while it is open).
//   Run 6 had 250 updates in 11 min; the target is <= 12 per minute.

import Foundation

struct LiveActivitySnapshot: Equatable, Sendable {
    /// `StateWord.rawValue` ("listening", "micOff", ...).
    var stateWord: String
    /// Display text ("Listening", "Mic off", ...).
    var stateText: String
    var micOpen: Bool
    /// "glasses mic" / "phone mic" / "earbud mic".
    var micRoute: String
    var resultReadyTopic: String?
    /// When the mic opened (Until-I-pause mode shows how long); nil when closed.
    var micOpenedAt: Date?
    var untilPause: Bool
    /// D1(d): Aster's audio session paused the wearer's own audio.
    var audioPaused: Bool
    /// Aster is talking (SPEAKING, or a line with the mic closed): Stop is offered (T4).
    var asterSpeaking = false
    /// The Lock Screen Resume must open the app (a released audio session cannot be retaken
    /// from the background until H10 proves it) [HW H10].
    var talkOpensApp = false
    /// The buttons (UI_SPEC §6.12): from the same evidence as the word.
    var controls: LiveActivityControls = .none
    /// Build A: a voice memo is recording since this wall-clock time (the Lock Screen timer); nil = none.
    var recordingSince: Date? = nil
    /// Patch A2 R4: offer "Resume on glasses" (the conversation wants a lens, no glasses session).
    var glassesResume = false
    /// Patch M4 P5 (visuals-m4 SPEC §8.3): the "Allow camera" button's URL (`CameraNotice.urlString`) while a
    /// camera notice is up; nil = no button. Carried as the URL so the widget has one spelling of it.
    var cameraAllowURL: String? = nil
}

enum LiveActivityAction: Equatable, Sendable {
    case none, start, update, end
}

/// The Live Activity's buttons (UI_SPEC §6.12). Raw values travel in the activity state.
enum LiveActivityControls: String, Equatable, Sendable, CaseIterable {
    /// Mic open (also Connecting: Pause withdraws the Talk): Pause · End.
    case pauseEnd
    /// Mic off (paused / standby): Resume · End.
    case resumeEnd
    /// Offline / reconnecting with the mic closed / anything broken: the state word only.
    case none
    /// Build A: a voice memo is recording: Stop ends the memo (never the conversation).
    case stopMemo
}

enum LiveActivityPolicy {
    /// Minimum seconds between two updates; the latest state always wins [INF].
    static let minUpdateInterval: Double = 0.5

    /// The snapshot for a voice state; nil for OFF / ENDED (no activity).
    static func snapshot(voice: VoiceState, micRoute: String, resultReadyTopic: String?,
                         micOpenedAt: Date?, untilPause: Bool, audioPaused: Bool) -> LiveActivitySnapshot? {
        guard let word = voice.stateWord else { return nil }
        // `resultReadyTopic` is answer content: never on the Lock Screen (UI_SPEC §6.12).
        return LiveActivitySnapshot(stateWord: word.rawValue, stateText: word.text, micOpen: voice.micOpen,
                                    micRoute: micRoute, resultReadyTopic: nil,
                                    micOpenedAt: voice.micOpen ? micOpenedAt : nil,
                                    untilPause: untilPause, audioPaused: voice.micOpen && audioPaused,
                                    controls: controls(voice: voice))
    }

    /// The buttons for a voice state: the same evidence as the word.
    static func controls(voice: VoiceState) -> LiveActivityControls {
        if voice.micOpen { return .pauseEnd }
        switch voice {
        case .paused, .standby: return .resumeEnd
        default: return .none
        }
    }

    static func action(running: Bool, voice: VoiceState) -> LiveActivityAction {
        let wanted = voice.stateWord != nil
        switch (running, wanted) {
        case (false, true): return .start
        case (true, true): return .update
        case (true, false): return .end
        case (false, false): return .none
        }
    }
}

// MARK: - Build A (A14 throttle, memo Recording state)

extension LiveActivityPolicy {
    /// A14: with personal quiet on, at most one update per this many seconds [M].
    static let quietUpdateInterval: Double = 5

    /// The snapshot as shown: a recording memo replaces the word, and personal quiet folds the
    /// words into coarse phases so Hearing / Thinking / Speaking churn sends nothing.
    /// `recordingSince`: the memo's start as a wall-clock date (nil = no memo recording).
    static func shown(_ snapshot: LiveActivitySnapshot, recordingSince: Date?, quiet: Bool) -> LiveActivitySnapshot {
        var s = snapshot
        if let since = recordingSince {
            // The glasses mic is recording (HFP); Aster's model hears nothing meanwhile (D7).
            s.stateWord = StateWord.recording.rawValue
            s.stateText = StateWord.recording.text
            s.micOpen = true
            s.recordingSince = since
            s.controls = .stopMemo
            s.asterSpeaking = false
            s.audioPaused = false
            s.glassesResume = false   // a memo uses glasses audio only; the lens is not asked for
            return s
        }
        s.recordingSince = nil
        guard quiet else { return s }
        switch s.stateWord {
        case StateWord.hearing.rawValue, StateWord.thinking.rawValue, StateWord.speaking.rawValue:
            // Mic open, nothing running: one phase.
            s.stateWord = StateWord.listening.rawValue
            s.stateText = StateWord.listening.text
        default:
            break
        }
        // Not drawn by the widget; in quiet mode it must not cause an update on its own.
        s.asterSpeaking = false
        return s
    }

    /// When to send `next` (seconds from now; 0 = at once), or nil when nothing changed.
    /// `last`: what the activity shows now; `elapsed`: seconds since that was sent.
    static func updateDelay(last: LiveActivitySnapshot?, next: LiveActivitySnapshot, elapsed: Double,
                            quiet: Bool, alert: Bool) -> Double? {
        if !alert, let last, last == next { return nil }
        // Never hold back the mic opening or a memo starting: the Lock Screen is a mic indicator.
        if let last {
            if next.micOpen && !last.micOpen { return 0 }
            if next.recordingSince != nil && last.recordingSince == nil { return 0 }
            // Patch M4 P5: the Allow camera button appears or goes at once (never held by quiet's throttle).
            if next.cameraAllowURL != last.cameraAllowURL { return 0 }
        } else {
            return 0
        }
        let interval = quiet ? quietUpdateInterval : minUpdateInterval
        return elapsed >= interval ? 0 : interval - elapsed
    }

    /// A monotonic start (ProbeClock seconds) as a wall-clock date, for the Lock Screen timer.
    static func wallClock(monotonicSince since: Double, monotonicNow: Double, now: Date) -> Date {
        now.addingTimeInterval(-(max(0, monotonicNow - since)))
    }
}

// MARK: - Patch A2 X3 R4: "Resume on glasses"

extension LiveActivityPolicy {
    /// The Lock Screen offers "Resume on glasses" only while a conversation is running (the
    /// activity exists only then), the glasses app is registered and there is no usable glasses
    /// session (stopped, refused, or a dead one waiting to be stopped). A starting / started /
    /// PAUSED session hides it (PAUSED is the glasses' own pause: wait, never recreate).
    static func showsGlassesResume(voice: VoiceState, registered: Bool, sessionStatus: String,
                                   sessionDead: Bool) -> Bool {
        guard voice.stateWord != nil, registered else { return false }
        if sessionDead { return true }
        return !["starting", "started", "paused"].contains(sessionStatus)
    }
}

// MARK: - Patch M4 P5: the Lock Screen "Allow camera" button (visuals-m4 SPEC §8.3)

extension LiveActivityPolicy {
    /// The snapshot with the camera notice's button laid over it (after `shown`). nil `url` removes it.
    /// The button is a way into Aster, not answer content, so it is shown in every state, memo included.
    static func withCameraNotice(_ snapshot: LiveActivitySnapshot, url: String?) -> LiveActivitySnapshot {
        var s = snapshot
        s.cameraAllowURL = url
        return s
    }
}
