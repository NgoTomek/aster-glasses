// Lens v2 sample screens (design/lens-v2/LENS_V2_SPEC.md §10 step 1: "send every frame to the glasses: that is
// H1"). One list, three users: Developer › Lens ruler › "Lens v2 screens" sends them to the glasses, the macOS
// preview tool (design/lens-v2/preview-built/main.swift) draws them, and LensV2Tests checks they all fit.
// Every sample is a real v1 frame from `LensFrames` plus a context, composed by the real `LensV2Composer`.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests). Sample words only: nothing personal.

import Foundation

struct LensV2Sample {
    var name: String
    var frame: LensFrame
    var context: LensV2Context

    /// Frame ids of samples on the lens: any pinch on one clears it (like a ruler page).
    static let idPrefix = "v2sample:"
    static func isSample(_ frameId: String) -> Bool { frameId.hasPrefix(idPrefix) }

    /// The frame to send: the sample's v1 frame with its v2 layout, under a sample id.
    func composed(mode: LV2Mode, lift: Double = 0) -> LensFrame? {
        var c = context
        c.mode = mode
        var f = frame
        f.lift = lift
        guard let v2 = LensV2Composer.compose(f, c) else { return nil }
        f.id = Self.idPrefix + name + ":" + mode.rawValue
        f.v2 = v2
        return f
    }
}

enum LensV2Samples {
    /// 2 Oct 2026 14:02 UTC at monotonic 1000 s (fixed, so every run draws the same times).
    static let wall0: Double = 1_790_949_720

    static func context() -> LensV2Context {
        var c = LensV2Context()
        c.now = 1000
        c.wallOffset = wall0 - 1000
        c.timeZone = TimeZone(identifier: "Europe/London") ?? .current
        c.uses24HourClock = true
        c.weather = LV2Weather(temperature: "14°", condition: "light rain", outlook: "dry from 16:00")
        c.events = [LV2Event(title: "Standup", start: Date(timeIntervalSince1970: wall0 + 1680),
                             end: Date(timeIntervalSince1970: wall0 + 3480), location: "Room 3"),
                    LV2Event(title: "Dentist", start: Date(timeIntervalSince1970: wall0 + 7080), end: nil, location: "Harley St")]
        c.recent = [LV2Recent(text: "Leeds return £28.60", at: Date(timeIntervalSince1970: wall0 - 1500)),
                    LV2Recent(text: "Lidl closes 22:00", at: Date(timeIntervalSince1970: wall0 - 600))]
        c.sources = [SearchSourceRef(id: "s1", title: "Lidl", url: "https://lidl.co.uk", domain: "lidl.co.uk"),
                     SearchSourceRef(id: "s2", title: "Sainsbury's", url: "https://sainsburys.co.uk", domain: "sainsburys.co.uk")]
        c.sourcesCheckedAt = Date(timeIntervalSince1970: wall0 - 60)
        return c
    }

    static func task(_ n: Int, _ title: String, _ state: TaskState = .running, started: Double = 990,
                     finished: Double? = nil) -> TaskItem {
        TaskItem(id: "t\(n)", number: n, kind: .quick, title: title, query: title, state: state, startedAt: started,
                 finishedAt: finished, resultRef: state == .done ? TaskResultRef(key: "r\(n)") : nil)
    }

    /// The picture sample's key (the preview tool and the Developer screen supply a picture for it).
    static let pictureKey = "v2sample-picture"

    static func all() -> [LensV2Sample] {
        let base = context()
        var out: [LensV2Sample] = []
        func add(_ name: String, _ frame: LensFrame, _ c: LensV2Context = base) { out.append(LensV2Sample(name: name, frame: frame, context: c)) }
        let prov = LensProvenance.sources("lidl.co.uk", more: 1)

        add("01-idle", LensFrames.paused())
        var cap = base
        cap.captions = [LensCaptionLine(speaker: .you, text: "When does the Lidl in Camden close?"),
                        LensCaptionLine(speaker: .aster, text: "Ten tonight. It opens at eight tomorrow."),
                        LensCaptionLine(speaker: .you, text: "And the big Sainsbury's on the high street?")]
        add("02-listening-captions", LensFrames.state(LensFrames.listeningRail, cls: .micTruth), cap)
        var prog = base
        prog.work = LensWorkSlot(taskId: "q1", lane: .search, topic: "Leeds Saturday under £40", since: 985, bannerShown: true,
                                 phase: .comparing(count: 3), soFar: ["LNER 10:33 is £28.60 return"])
        prog.phaseLog = [LV2PhaseEntry(text: "Searching · Leeds trains", at: 986), LV2PhaseEntry(text: "Comparing 3 results", at: 995)]
        prog.tasks = [task(1, "Leeds fares", started: 985), task(2, "Earbuds", .done, finished: 960)]
        add("03-progress", LensFrames.working(id: LensFrames.workingCardId, text: "Comparing 3 results"), prog)
        add("04-answer", LensFrames.answer(id: "c_a", hero: "22:00 tonight", lines: ["Lidl Camden Town", "Sunday 10:00 to 16:00"],
                                           provenance: prov))
        add("04b-figure", LensFrames.figure(id: "c_f", value: "£4.50", caption: "Flat white · Pret",
                                            provenance: LensProvenance.sources("pret.co.uk", more: 0)))
        add("05-compare", LensFrames.compare(id: "c_c", topic: "Earbuds under £200",
                                             rows: [CompareRow(label: "Sony XM5", value: "£179"), CompareRow(label: "Jabra 10", value: "£149"),
                                                    CompareRow(label: "AirPods Pro", value: "£199")], pick: 0,
                                             provenance: LensProvenance.sources("argos.co.uk", more: 1)))
        var st = base
        let steps = ["Remove the wheel", "Deflate fully", "Lever one side off", "Pull out the old tube", "Fit the new tube", "Pump to 80 psi"]
            .enumerated().map { StepItem(doText: $0.element, expect: $0.offset == 2 ? "Start opposite the valve" : nil) }
        st.cardPages = steps.enumerated().map { .step(n: $0.offset + 1, of: steps.count, item: $0.element) }
        add("06-steps", LensFrames.card(id: "c_s", .step(n: 3, of: steps.count, item: steps[2]),
                                        rail: LensRail(.listening, primary: .next, secondary: .done)), st)
        var ck = base
        let things = ["Passport", "Charger", "Socks", "Toothbrush", "Book", "Snacks", "Headphones"]
        ck.cardPages = things.enumerated().map {
            .checklist(current: $0.element, next: $0.offset + 1 < things.count ? things[$0.offset + 1] : nil, done: 2, total: things.count)
        }
        add("06b-checklist", LensFrames.card(id: "c_k", .checklist(current: "Socks", next: "Toothbrush", done: 2, total: things.count),
                                             rail: LensRail(.listening, primary: .gotIt)), ck)
        var pic = base
        pic.imagesAllowed = true
        pic.readyPictures = [pictureKey]
        let ref = LensImageRef(key: pictureKey, sourceURL: "https://upload.wikimedia.org/sample.jpg", width: 600, height: 400)
        add("07-picture", LensFrames.card(id: "a_p", .picture(caption: "Earth from space", source: "Wikipedia", image: ref, index: 1, of: 3),
                                          rail: LensRail(.listening, primary: .done, secondary: .next)), pic)
        add("08-memory", LensFrames.card(id: "c_m", .memory(header: .recalled, fact: "Sam lives at flat 4B, 12 Camden Road",
                                                            meta: "From your note · 24 Sep"),
                                         rail: LensRail(.listening, primary: .done, secondary: .forget)))
        var rec = base
        rec.memo = MemoLensState(since: 866)
        var recFrame = LensFrames.state(LensFrames.recordingRail, cls: .micTruth)
        recFrame.note = LensFrames.recNote(elapsed: 134)
        add("09-recording", recFrame, rec)
        var act = base
        act.tasks = [task(1, "Leeds fares", started: 985), task(2, "Earbuds", .done, finished: 960),
                     task(3, "BA287 status", .failed(code: "timeout", retryable: true), finished: 970)]
        var panel = LensFrame(id: LensFrameDeriver.panelFrameId, cls: .micTruth,
                              content: .activity(lines: TaskCopy.panelLines(act.tasks, now: 1000)),
                              note: nil, rail: LensRail(.listening, primary: .pause, secondary: .open))
        panel.stackedRail = true
        add("10-activity", panel, act)
        var err = base
        err.tasks = [task(2, "Earbuds", .done, finished: 960)]
        add("11-error", LensFrames.searchFailed(), err)
        let spec = LensChartSpec(type: .trend, title: "Rain chance · today", takeaway: "Rain from 15:00",
                                 series: [10, 20, 60, 80, 70, 30, 10].enumerated().map {
                                     LensChartPoint(label: "\(13 + $0.offset):00", value: $0.element)
                                 }, unit: "%", target: nil, highlight: 2)
        add("12-chart", LensFrames.card(id: "c_ch", .chart(spec), rail: LensRail(.listening, primary: .done)))
        add("13-choices", LensFrames.card(id: "c_o", .choices(prompt: "Which train?", options: ["8:10", "8:40", "9:10"], page: 0),
                                          rail: LensRail(.listening, primary: .choiceA, secondary: .choiceB)))
        var spk = base
        spk.captions = [LensCaptionLine(speaker: .you, text: "What's the weather later?")]
        var speaking = LensFrames.speaking()
        speaking.note = LensFrames.captionNote("Dry until three, then light rain")
        add("14-speaking", speaking, spk)
        // Track cal (s1023): the calendar frame (day, week, free / busy, an empty evening with the access notice).
        let calendarRail = LensRail(.listening, primary: .done)
        for (name, agenda) in [("15-calendar-day", calendarDay()), ("16-calendar-week", calendarWeek()),
                               ("17-calendar-free", calendarFree()), ("18-calendar-empty-notice", calendarEmpty())] {
            add(name, LensFrames.card(id: "a_" + name, .agenda(agenda), rail: calendarRail))
        }
        // Wave 2 leave-now: the leave card (heads-up walking and by tube, a change, running late, asked, no travel time).
        let leaveRail = LensRail(.listening, primary: .done)
        for (name, leave) in [("19-leave-heads-up-walk", leaveHeadsUpWalk()), ("20-leave-heads-up-tube", leaveHeadsUpTube()),
                              ("21-leave-change", leaveChange()), ("22-leave-late", leaveLate()), ("23-leave-asked", leaveAsked()),
                              ("24-leave-unknown", leaveUnknown())] {
            add(name, LensFrames.card(id: "a_" + name, .leave(leave), rail: leaveRail))
        }
        // Wave 2 capture: the capture card (reading, Add, a hedged Add, the pick card, Added). No name says "calendar":
        // CalendarLensComposerTests reads those samples as calendar frames.
        for (name, card) in [("30-capture-reading", captureReading()), ("31-capture-add", captureAdd()),
                             ("32-capture-add-hedged", captureAddHedged()), ("33-capture-pick", capturePick()),
                             ("34-capture-added", captureAdded())] {
            add(name, LensFrames.card(id: CaptureCard.idPrefix + name, .capture(card), rail: card.rail(.listening)))
        }
        return out
    }

    // MARK: Wave 2 leave-now samples (sample words only)
    // The builder's own copy at the samples' clock (15:02 in London); LeaveLensComposerTests checks they match
    // LeaveCardBuilder. Written out here so this file needs nothing from LeaveNow/.

    /// `minutes` after the samples' 15:02 London clock.
    static func sampleTime(_ minutes: Double) -> Date { Date(timeIntervalSince1970: wall0 + minutes * 60) }

    static func leaveHeadsUpWalk() -> LensLeave {
        LensLeave(kind: .headsUp, hero: "Leave in 6 min", sub: ["by 15:08 · 17 min walk", "by 15:08 · 17 min", "by 15:08"],
                  eventTime: "15:30", title: "ML lecture", place: "Bush House", source: "Apple Maps · 15:01", leaveClock: "15:08",
                  leaveAt: sampleTime(6), reshowHero: "Leave by 15:08", reshowSub: ["17 min walk", "17 min"], summaryTail: "by 15:08")
    }

    static func leaveHeadsUpTube() -> LensLeave {
        LensLeave(kind: .headsUp, hero: "Leave in 5 min", sub: ["by 15:07 · Piccadilly 26 min", "by 15:07 · 26 min", "by 15:07"],
                  eventTime: "15:40", title: "Seminar", place: "Covent Garden", status: "Piccadilly: minor delays", statusAlert: true,
                  platform: "Platform 6 · King's Cross 15:10", source: "TfL · 15:01", leaveClock: "15:07", leaveAt: sampleTime(5),
                  reshowHero: "Leave by 15:07", reshowSub: ["26 min · Piccadilly", "26 min"], summaryTail: "by 15:07")
    }

    static func leaveChange() -> LensLeave {
        LensLeave(kind: .change, hero: "Leave now",
                  sub: ["4 min earlier · severe delays", "severe delays · by 15:02", "severe delays · 15:02", "by 15:02"],
                  eventTime: "15:30", title: "Seminar", place: "Covent Garden", status: "Piccadilly: severe delays", statusAlert: true,
                  source: "TfL · 15:01", leaveClock: "15:02", leaveAt: sampleTime(0), reshowHero: "Leave by 15:02",
                  reshowSub: ["4 min earlier · severe delays", "severe delays"], summaryTail: "by 15:02")
    }

    static func leaveLate() -> LensLeave {
        LensLeave(kind: .late, hero: "Running late", sub: ["arrive 15:38 · 8 min late", "arrive 15:38", "8 min late"],
                  eventTime: "15:30", title: "ML lecture", place: "Bush House", source: "Apple Maps · 15:02", leaveAt: sampleTime(-4),
                  summaryTail: "arrive 15:38")
    }

    static func leaveAsked() -> LensLeave {
        LensLeave(kind: .asked, hero: "Leave by 15:41", sub: ["14 min walk", "14 min"], eventTime: "16:00", title: "Lab session",
                  place: "Strand Campus", source: "Apple Maps · 15:01", leaveClock: "15:41", leaveAt: sampleTime(39),
                  summaryTail: "14 min walk")
    }

    static func leaveUnknown() -> LensLeave {
        LensLeave(kind: .asked, hero: "No travel time", sub: ["Location off for Aster"], eventTime: "16:00", title: "Lab session",
                  summaryTail: "Location off for Aster")
    }

    // MARK: Wave 2 capture samples (sample words only)
    // Built by the card's own builders at the samples' clock (Fri 2 Oct 2026, 15:02 in London).

    static func captureContext() -> CaptureCard.Context {
        CaptureCard.Context(now: Date(timeIntervalSince1970: wall0), zone: TimeZone(identifier: "Europe/London") ?? .current,
                            uses24h: true)
    }

    /// A resolved event on `y`-`m`-`d`, its times in minutes after midnight.
    static func captureEvent(_ title: String, _ y: Int, _ m: Int, _ d: Int, start: Int?, end: Int? = nil, place: String? = nil,
                             hedges: [CaptureHedge] = []) -> CaptureEvent {
        CaptureEvent(index: 0, title: title, kind: .event, day: LocalDay(year: y, month: m, day: d), start: start, end: end,
                     place: place, hedges: hedges)
    }

    static func captureReading() -> CaptureCard {
        .reading(want: .calendar, since: Date(timeIntervalSince1970: wall0), in: captureContext())
    }

    static func captureAdd() -> CaptureCard {
        .confirm(captureEvent("Northbridge Hackathon", 2026, 10, 10, start: 600, end: 1080, place: "Shoreditch Town Hall"),
                 want: .calendar, in: captureContext())
    }

    /// No year on the poster: next year's date, and the notice says so.
    static func captureAddHedged() -> CaptureCard {
        .confirm(captureEvent("Robotics society talk", 2027, 1, 14, start: 1170, place: "Bush House", hedges: [.noYear]),
                 want: .calendar, in: captureContext())
    }

    static func capturePick() -> CaptureCard {
        .choose([captureEvent("Hackathon", 2026, 10, 10, start: 600, end: 1080), captureEvent("Demo day", 2026, 10, 11, start: 840),
                 captureEvent("Social", 2026, 10, 12, start: 1110)], more: 4, want: .calendar, in: captureContext())
    }

    static func captureAdded() -> CaptureCard {
        .added([captureEvent("Northbridge Hackathon", 2026, 10, 10, start: 600, end: 1080, place: "Shoreditch Town Hall")],
               want: .calendar, in: captureContext(), target: CaptureTarget(name: "Home", writable: 2))
    }

    // MARK: Track cal samples (sample words only)

    static func calendarDay() -> LensAgenda {
        var a = LensAgenda(layout: .day, title: "Today · Thu 2 Oct", signature: "sample:day")
        a.hero = LensAgenda.Hero(kind: .next, label: "Next", heading: "14:30", title: "Dentist", detail: "Harley St", time: nil)
        a.rows = [LensAgenda.Row(lead: "09:00", title: "Standup", trailing: "Room 3", past: true),
                  LensAgenda.Row(lead: "16:00", title: "Lab session", trailing: "1.12?"),
                  LensAgenda.Row(lead: "19:00", title: "Dinner with Sam"),
                  LensAgenda.Row(lead: "21:00", title: "Call home")]
        a.freeLine = "Free 17:00-19:00"
        a.counts.items = 5
        return a
    }

    static func calendarWeek() -> LensAgenda {
        var a = LensAgenda(layout: .week, title: "This week · 29 Sep-5 Oct", signature: "sample:week")
        a.hero = LensAgenda.Hero(kind: .next, label: "Next", heading: "14:30", title: "Dentist", time: nil)
        let rows: [(String, String, String?)] = [("Mon 29", "Algorithms", "09:00 +1"), ("Tue 30", "Computer Systems", "10:00 +1"),
                                                 ("Wed 1", "Discrete Maths", "09:00 +1"), ("Thu 2", "Standup", "09:00 +3"),
                                                 ("Fri 3", "Machine Learning Lab", "10:00 +1"), ("Sat 4", "Free", nil),
                                                 ("Sun 5", "Brunch", "11:00")]
        a.days = rows.enumerated().map { i, r in
            LensAgenda.Day(label: r.0, first: r.1, trailing: r.2, today: i == 3, past: i < 3, free: r.2 == nil)
        }
        a.counts.items = 12
        return a
    }

    static func calendarFree() -> LensAgenda {
        var a = LensAgenda(layout: .free, title: "Today · 15:00", signature: "sample:free")
        a.hero = LensAgenda.Hero(kind: .busy, label: "", heading: "Busy", title: "Dentist", detail: "14:30-15:30 · Harley St",
                                 time: nil)
        a.rows = [LensAgenda.Row(lead: "13:00", title: "Lunch", past: true), LensAgenda.Row(lead: "16:00", title: "Lab session")]
        a.counts.items = 3
        return a
    }

    static func calendarEmpty() -> LensAgenda {
        var a = LensAgenda(layout: .day, title: "Today · Thu 2 Oct", emptyLine: "Nothing else today", signature: "sample:empty")
        a.aheadTitle = "Tomorrow · Fri 3 Oct"
        a.ahead = [LensAgenda.Row(lead: "10:00", title: "Machine Learning Lab", trailing: "6.01"),
                   LensAgenda.Row(lead: "14:00", title: "Ethics in Computing")]
        a.notice = CalendarAgendaBuilder.undeterminedNotice
        return a
    }
}
