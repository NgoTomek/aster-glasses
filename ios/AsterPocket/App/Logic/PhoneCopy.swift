// Generated phone copy and small phone-side models (LENS_EXPERIENCE.md §10.2, §10.3, §11.4,
// §11.6). Owner: U (BIG_ROUND_PLAN §4). Glasses only: no sentence offers a phone talk.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests).
// - "What leaves your phone" is generated from `PrivacyFacts`, never written as literals in a
//   view (PM 25). A fact nobody has verified says so; nothing is assumed.
// - Sentences about the glasses depend on the device-facts ledger: until a hardware test
//   proves a claim, the copy does not make it (PM 27). "On-device" is never used.

import Foundation

// MARK: - Privacy facts (§10.3)

/// The live configuration the privacy copy is generated from. Change a value here and the
/// screen changes in the same commit.
enum AsterPrivacyConfig {
    /// Memory is stored by aster-api as saved notes (MemoryStore backing, D2). The owner-facing
    /// text names what it is, not the internal service name.
    static let memoryLocation = "Stored on Aster's server as saved notes, tied to this phone's pairing"
    /// OpenAI's retention has not been verified yet (§10.3: never assumed). Said plainly, as
    /// something still being checked, without promising a period.
    static let openAIRetention = "We're still confirming how long OpenAI keeps audio, so Aster makes no promise about it yet."
    /// The aster-api research log policy has not been stated for this build.
    static let researchLogPolicy = "Not confirmed yet for this build."

    // Build A (BUILD_A_PLAN §2.3 privacy row; owner U). Where the new data goes, by name.
    /// Quick searches race OpenAI and Google from the start; Anthropic is asked only when Google's
    /// arm is unavailable or fails (founder, 1 Oct; backend/VOICE_ROUTE.md §14.4). A server without
    /// a provider's key skips it.
    static let quickSearchRecipients = "OpenAI and Google at the same time, and Anthropic only if Google is unavailable"
    /// Build B longer look (BUILD_B_PLAN §3.3.1): OpenAI and Anthropic (Claude Sonnet) race from the start. S1023 B2
    /// (backend/ai_backend.py `LONGER_GEMINI_*` and the longer look's arms): Google's Gemini 3.8 Flash backs up a dead
    /// Claude arm, as the second arm from the start when the server has no ANTHROPIC_API_KEY, or started when the Claude
    /// arm errors with at least 6 s left; only with GEMINI_API_KEY set and the race on. An older server has no backup.
    static let longerLookRecipients =
        "OpenAI and Anthropic at the same time, and Google only if Anthropic is unavailable or fails"
    /// W2 capture C9 (docs/wave2/capture-design.md §2.9 with its Critique M9: exact per route): who reads a capture's one
    /// photo. Today's import route (POST /api/device/memory/import; backend/ai_backend.py `memory_import`): Gemini reads it,
    /// OpenAI reads it too once Gemini found a schedule (its dates), Anthropic replaces a failed Gemini. After the server
    /// update (C13's capture route, behind ASTER_CAPTURE_TOOL; founder decision CAP-6): Gemini first, OpenAI only if Gemini
    /// is slow or fails. A server without a provider's key skips it.
    static let captureRecipients = "Google Gemini reads it; OpenAI checks it too when it finds dates; Anthropic only if "
        + "Gemini fails. After the server update: Gemini first, OpenAI only if Gemini is slow or fails"
    /// Voice memos: transcribed, then summarised with to-dos, by OpenAI through Aster's server,
    /// which stores nothing (D8).
    static let memoProcessor = "OpenAI"
    /// Weather: Aster's server asks Open-Meteo for the city's forecast and caches it per city for
    /// 30 minutes (D5). No coordinates leave the phone.
    static let weatherService = "Open-Meteo"
    static let weatherCacheMinutes = 30

    static func facts(historyRetention: HistoryRetention) -> PrivacyFacts {
        PrivacyFacts(memoryLocation: memoryLocation, transcriptRetentionDays: historyRetention.days,
                     openAIRetention: openAIRetention, researchLogPolicy: researchLogPolicy)
    }

    /// Memory v2 (MEMORY_SPEC §12 step 10, §11.1 "Copy"; BUILD_PLAN §6 M4 item 4): the memory
    /// location follows the LIVE path and backup mode, so the copy changes in the same change as
    /// the switch-over. The 5-note path keeps the server sentence above.
    static func facts(historyRetention: HistoryRetention, memoryPath: MemoryPath, backup: MemoryBackupMode) -> PrivacyFacts {
        PrivacyFacts(memoryLocation: MemoryPhoneCopy.location(path: memoryPath, backup: backup),
                     transcriptRetentionDays: historyRetention.days,
                     openAIRetention: openAIRetention, researchLogPolicy: researchLogPolicy)
    }
}

/// Build A settings that change what leaves the phone (shipping-safe defaults: all off).
struct PrivacyPersonal: Equatable, Sendable {
    var voiceMemos = false
    var weather = false
    var cameraLook = false
    /// Probe V2 (capture light during a look); the light is named only as far as it is proven.
    var captureLight: FactStatus = .notRun
    /// F2: the City-only city goes with quick searches.
    var quickSearchPlace = false
    /// Definition pictures (`flagDefinitionImages` AND `flagLensImages`): the phone asks Wikipedia /
    /// Wikimedia directly for a "what is X" picture.
    var definitionPictures = false
    /// Patch A2: "Remember conversations" is in effect (`memoryAutoActive`).
    var rememberConversations = false
    /// Patch A2 X2: "show me…" pictures (`flagLensImages` AND Personal use).
    var askedPictures = false
    /// Wave 2 cloud bridge (design §5.10): Aster's machine is switched on, or a machine was ever paired. Set by the
    /// "What leaves your phone" builder (P9), not derived from ExperienceSettings.
    var machineJobs = false
    /// s1023 journal (critique C14a): the conversation journal is on, and how many conversations it holds. The row shows
    /// while it is on or still holds files.
    var journalOn = false
    var journalConversations = 0
    /// W2 leave-now L11 (design §6.11): Time to leave is on, so its location row shows. Off in the struct, so the 10-row
    /// pins hold; WhatLeavesView's builder sets it from the live settings (schedule.json's PhoneCopy row).
    var leaveNow = false
    /// W2 capture C9 (critique M9): Settings › Personal › Add from camera is on, so its Calendar captures row shows. Off in
    /// the struct, so the 10-row pins hold; WhatLeavesView's builder sets it from the live settings.
    var captureCalendar = false

    init(voiceMemos: Bool = false, weather: Bool = false, cameraLook: Bool = false,
         captureLight: FactStatus = .notRun, quickSearchPlace: Bool = false, definitionPictures: Bool = false,
         rememberConversations: Bool = false, askedPictures: Bool = false) {
        self.rememberConversations = rememberConversations
        self.askedPictures = askedPictures
        self.voiceMemos = voiceMemos
        self.weather = weather
        self.cameraLook = cameraLook
        self.captureLight = captureLight
        self.quickSearchPlace = quickSearchPlace
        self.definitionPictures = definitionPictures
    }

    /// From the live settings.
    init(_ x: ExperienceSettings, captureLight: FactStatus) {
        self.init(voiceMemos: x.voiceMemos, weather: x.deviceWeather, cameraLook: PersonalSettingsCopy.cameraLookOn(x),
                  captureLight: captureLight, quickSearchPlace: x.quickSearchPlace,
                  definitionPictures: x.flagDefinitionImages && x.flagLensImages,
                  rememberConversations: x.memoryAutoActive && x.flagMemoryVault,
                  askedPictures: x.flagLensImages && x.personalUse)
    }
}

struct DataFlowRow: Equatable, Sendable, Identifiable {
    var id: String { data }
    let data: String
    let goesTo: String
    let when: String
    let kept: String
    let control: String
}

enum PrivacyCopy {
    /// OpenAI's own policies apply to what is sent to it (linked, not summarised).
    static let openAIPolicyURL = URL(string: "https://openai.com/policies/")!
    static let openAIPolicyLinkTitle = "OpenAI's own policies"
    static let openAIPolicyNote = "What Aster sends to OpenAI is also covered by OpenAI's policies."

    /// s1023 (critique C14c): through the one retention helper (Keep all included).
    static func retentionText(_ days: Int?) -> String { HistoryRetention.keptText(days: days, .privacy) }

    /// The §10.3 table, generated. `memoryOnPhone` = the memory v2 vault is the live path
    /// (`MemoryPath.vault`); otherwise the row describes the 5 saved notes on Aster's server.
    static func rows(_ f: PrivacyFacts, location: LocationMode, memoryEnabled: Bool, memoryOnPhone: Bool = false,
                     personal: PrivacyPersonal = PrivacyPersonal()) -> [DataFlowRow] {
        let history = retentionText(f.transcriptRetentionDays)
        let city = location == .cityOnly
        let rows: [DataFlowRow] = [
            DataFlowRow(data: "Your voice (audio)", goesTo: "OpenAI, streamed live, so Aster can understand you and reply",
                        when: "Only while the mic is open", kept: "Aster doesn't keep your voice. \(f.openAIRetention)",
                        control: "Pause or End closes the mic. Settings \u{203A} Mic stays open sets how long it stays open."),
            DataFlowRow(data: "Transcripts", goesTo: "Made by OpenAI for the live turn; saved on this phone",
                        when: "Each turn", kept: history, control: "History: delete one or all; \u{201C}forget this conversation\u{201D}"),
            DataFlowRow(data: "Search queries",
                        goesTo: "Aster's server, then a web search by \(AsterPrivacyConfig.quickSearchRecipients)"
                            + "; a longer look asks \(AsterPrivacyConfig.longerLookRecipients)"
                            + (personal.quickSearchPlace && city ? ", with your city name" : ""),
                        // Wave 2 fast answers FA1-7 (FA-D8): Fast answers sends a lookup-like question before Aster asks.
                        when: "When Aster searches, and with Fast answers when your question sounds like a lookup",
                        kept: f.researchLogPolicy, control: "Cancel; History"),
            memoryRow(f, memoryEnabled: memoryEnabled, onPhone: memoryOnPhone, auto: personal.rememberConversations),
            DataFlowRow(data: "Camera", goesTo: "One photo from your glasses to OpenAI, so Aster can answer",
                        when: "Only when you ask, like \u{201C}what am I looking at?\u{201D}" + cameraLight(personal),
                        kept: "Photos aren't saved",
                        control: "Don't ask, and nothing is taken"),
            memoRow(f, personal: personal),
            weatherRow(personal: personal, cityOnly: city),
            DataFlowRow(data: "Lens cards", goesTo: "Built on this phone, sent to your glasses over Bluetooth",
                        when: "Each card", kept: "Card log on this phone: \(history)", control: "History"),
            DataFlowRow(data: "Time zone, units, rough place", goesTo: "OpenAI, as context with each turn",
                        when: city ? (personal.weather ? "Each turn (city name and its weather)" : "Each turn (city name only)")
                                   : "Each turn (time zone and units; no place, Location is off)",
                        kept: "Not stored by Aster beyond the transcript", control: "Settings › Location"),
            DataFlowRow(data: "Diagnostics", goesTo: "Nowhere unless you export them",
                        when: "\u{2014}", kept: "On this phone; no audio", control: "Export · delete"),
        ]
        var out = rows
        if personal.rememberConversations && memoryEnabled { out.insert(conversationMemoryRow, at: 4) }
        if personal.definitionPictures { out.append(definitionPicturesRow) }
        if personal.askedPictures { out.append(askedPicturesRow) }
        if personal.machineJobs { out.append(machineJobsRow) }
        if let journal = journalRow(on: personal.journalOn, conversations: personal.journalConversations) { out.append(journal) }
        // W2 leave-now L11: rows are appended in landing order.
        if personal.leaveNow { out.append(leaveNowRow) }
        // W2 capture C9 (critique M9), while Add from camera is on.
        if personal.captureCalendar { out.append(captureRow) }
        return out
    }

    /// W2 capture C9 (docs/wave2/capture-design.md §2.9 with its Critique M9): a capture's one photo, exactly per route
    /// (AsterPrivacyConfig.captureRecipients). It goes from the phone to Aster's server, is read and released there, and is
    /// never written, cached or kept by Aster. Shown while Add from camera is on; its name stays distinct from
    /// meeting-brief's "Calendar" row.
    static let captureRow = DataFlowRow(
        data: "Calendar captures",
        goesTo: "One photo to Aster's server. " + AsterPrivacyConfig.captureRecipients,
        when: "Only when you ask Aster to add what you\u{2019}re looking at to your calendar or reminders",
        kept: "Aster doesn't keep the photo",
        control: "Settings \u{203A} Personal \u{203A} Add from camera")

    /// Wave 2 cloud bridge (design §5.10, the plan's privacy risk): machine jobs go through Aster's server, in plaintext for
    /// now, to his own machine and back. Shown while the feature is on or a machine was ever paired.
    static let machineJobsRow = DataFlowRow(
        data: "Machine jobs",
        goesTo: "Aster's server, then your machine in the cloud: the job in words, what you said for it (codes hidden), "
            + "your time zone (and your city with City only), and back the steps, the results, your answers and approvals",
        when: "Only when you ask Aster to do something on your machine, or answer one of its questions",
        kept: "On Aster's server until 24 h after a job ends, not end-to-end encrypted yet. Your machine keeps its own copy; "
            + "the Jobs list stays on this phone for 30 days",
        control: "Settings \u{203A} Personal \u{203A} Aster's machine; Jobs: Stop everything, Remove from phone")

    /// s1023 journal (critique C14a): History Off says transcripts are not kept, so the journal's plaintext files get their
    /// own row whenever it is on or holds any.
    static func journalRow(on: Bool, conversations: Int) -> DataFlowRow? {
        guard on || conversations > 0 else { return nil }
        let n = conversations == 1 ? "1 conversation" : "\(conversations) conversations"
        return DataFlowRow(data: "Conversation journal",
                           goesTo: "Only this phone (Files \u{203A} Aster \u{203A} conversations); a Mac only when the phone is "
                               + "plugged in and pulled",
                           when: on ? "Every conversation, with what others nearby say marked as side talk. Never off the record"
                                    : "Off: nothing new is kept",
                           kept: "\(n) on this phone, until you delete them; codes read [sealed]",
                           control: "Settings \u{203A} Developer \u{203A} Delete the conversation journal")
    }

    /// W2 leave-now L11 (docs/wave2/leave-now-design.md §6.11 with critique A5): Time to leave's location, shown while it
    /// is on. Apple and, with TfL on, TfL get his location (TfL rounded to about 100 m) and both ends of the trip; Aster's
    /// server never does, and the voice model gets the leave time, the event and the travel time, not where he is.
    static let leaveNowRow = DataFlowRow(
        data: "Your location (Time to leave)",
        goesTo: "Apple Maps, from this phone, to work out walking and transit times; with TfL on, rounded to about 100 m, to "
            + "TfL for tube and bus routes and their line status. TfL and Apple also get the place of your next event and "
            + "when you need to be there. Never to Aster\u{2019}s server; the voice model gets the leave time, the event and "
            + "the travel time, not where you are",
        when: "While an event with a place is coming up (from about 4 hours before)",
        kept: "Your location isn\u{2019}t stored. Event places are kept on this phone for 30 days",
        control: "Settings \u{203A} Personal \u{203A} Time to leave; iOS Settings \u{203A} Location")

    /// Patch A2 (PATCH_A2_PLAN §2 M1-M2, D-X1-3): what "Remember conversations" sends and keeps.
    static let conversationMemoryRow = DataFlowRow(
        data: "Conversations for memory",
        goesTo: "Your words to Aster and its replies stay encrypted on this phone. To learn from them, they go to Aster\u{2019}s "
            + "server and on to OpenAI, with codes and account numbers hidden; Aster\u{2019}s server keeps none of it",
        when: "After a conversation, a pause or every 10 turns. Never what other people say or anything off the record",
        kept: "On this phone until you forget the conversation; not in the memory backup",
        control: "History: forget this conversation; \u{201C}off the record\u{201D}; Settings \u{203A} Memory \u{203A} Remember conversations")

    /// Patch A2 X2 (PATCH_A2_PLAN §2 P5, text fixed there).
    static let askedPicturesRow = DataFlowRow(
        data: "Pictures you ask for",
        goesTo: "The phone asks Wikipedia/Wikimedia, or opens the top search result's page to find its picture. Only the "
            + "request is sent; nothing is stored there.",
        when: "Only when you ask to see something (\u{201C}show me\u{2026}\u{201D})",
        kept: "Nothing kept by Aster",
        control: "Settings \u{203A} Personal")

    /// Build A (review fix): definition pictures. The phone itself asks Wikipedia for the article the
    /// model named and loads its thumbnail from Wikimedia: the topic of the question leaves this phone,
    /// from its IP address. Shown only while the feature is on.
    static let definitionPicturesRow = DataFlowRow(
        data: "Definition pictures",
        goesTo: "The article name goes from this phone to Wikipedia (Wikimedia), which sends back a small picture",
        when: "Only for \u{201C}what is X\u{201D} cards",
        kept: "Nothing kept by Aster",
        control: "Developer \u{203A} Lens stability \u{203A} Pictures for \u{201C}what is\u{201D}")

    /// Build A: the capture-light clause on the Camera row, only with the personal camera on.
    static func cameraLight(_ p: PrivacyPersonal) -> String {
        guard p.cameraLook else { return "" }
        switch p.captureLight {
        case .proven: return ". The glasses capture light shows while it looks"
        case .refuted: return ". The capture light did not show in the glasses check, so camera look stays off on the glasses mic"
        case .notRun: return ". The glasses capture light is meant to show while it looks (not checked on your glasses yet)"
        }
    }

    /// Build A: voice memos (glasses mic only; transcribed and summarised by OpenAI via Aster's server).
    static func memoRow(_ f: PrivacyFacts, personal p: PrivacyPersonal) -> DataFlowRow {
        DataFlowRow(data: "Voice memos",
                    goesTo: "The glasses mic recording goes in 1-minute parts to Aster's server and on to "
                        + AsterPrivacyConfig.memoProcessor + ", which writes it down; the words then go to "
                        + AsterPrivacyConfig.memoProcessor + " once more for a summary and to-dos. Aster's server keeps none of it",
                    when: p.voiceMemos ? "Only while you record (Record on the lens, or \u{201C}Aster, record\u{201D})"
                                       : "Never (Voice memos are off)",
                    kept: "Encrypted on this phone with your memory, until you delete it. \(f.openAIRetention)",
                    control: "Memory \u{203A} Voice memos: delete; Settings \u{203A} Personal")
    }

    /// Build A: the city for the weather line (BUILD_A_PLAN D5). No coordinates leave the phone.
    static func weatherRow(personal p: PrivacyPersonal, cityOnly: Bool) -> DataFlowRow {
        DataFlowRow(data: "City for weather",
                    goesTo: "Aster's server, which asks \(AsterPrivacyConfig.weatherService) for its forecast. Your exact location stays on this phone",
                    when: p.weather && cityOnly ? "During conversations (city name only)"
                                                : "Never (needs Weather in answers and Location set to City only)",
                    kept: "Aster's server keeps a city's forecast up to \(AsterPrivacyConfig.weatherCacheMinutes) minutes, not linked to you",
                    control: "Settings \u{203A} Personal \u{203A} Weather in answers; Settings \u{203A} Location")
    }

    /// The Memory row. Vault path (MEMORY_SPEC §2.4, §3, D4, D7): encrypted on this phone, only
    /// what a turn needs goes to OpenAI with codes and account numbers hidden, the save turn
    /// itself reaches OpenAI, and forgetting does NOT change History. Legacy path: the S0 copy.
    static func memoryRow(_ f: PrivacyFacts, memoryEnabled: Bool, onPhone: Bool, auto: Bool = false) -> DataFlowRow {
        let when = !memoryEnabled ? "Never (Memory is off)"
            : auto ? "After \u{201C}remember\u{2026}\u{201D}, and learned by itself from your conversations"
            : "After \u{201C}remember\u{2026}\u{201D} or an offer you accept"
        guard onPhone else {
            return DataFlowRow(data: "Memory", goesTo: f.memoryLocation + ". Relevant items are sent to OpenAI as context when used",
                               when: when,
                               kept: "Until you forget them. Forgotten notes are " + MemoryPhoneCopy.legacyDeletedClause,
                               control: "Saved notes; \u{201C}forget that\u{201D}; Settings \u{203A} Saved notes")
        }
        return DataFlowRow(data: "Memory",
                           goesTo: f.memoryLocation + ". Only the notes a turn needs are sent to OpenAI, with codes and account numbers hidden until you ask to hear them",
                           when: memoryEnabled ? when + ". What you say while saving reaches OpenAI in that turn" : when,
                           kept: "Until you forget them, or until an expiry you saw. Forgetting doesn\u{2019}t change History",
                           control: "Memory; \u{201C}forget that\u{201D}; Settings \u{203A} Memory")
    }
}

// MARK: - Setup "What Aster can't do" (§10.2 rule 7, D1(f))

enum SetupCopy {
    /// The onboarding sentences. The first one is a device claim, so it is made only when the
    /// ledger has H14 proven ("no light while the glasses mic is open").
    static func cantDoLines(noMicLight: FactStatus, micWindow: MicWindow) -> [String] {
        var lines: [String] = []
        if noMicLight == .proven {
            lines.append("Your glasses have no microphone light. People near you can't tell when Aster is listening.")
        } else {
            lines.append("Don't count on your glasses to show people when Aster is listening. Assume they can't tell.")
        }
        if let seconds = micWindow.seconds {
            lines.append("After you start a conversation, the mic stays open until you pause, or for \(MicWindow.spoken(seconds)) after the conversation goes quiet.")
        } else {
            lines.append("After you start a conversation, the mic stays open until you pause or end it.")
        }
        lines.append("Keep conversations short in company, or turn on \u{201C}Answer only when named\u{201D}.")
        lines.append("The camera works only when you ask. Aster can't send messages, call, buy or book anything.")
        lines.append("Pause really closes the mic: Aster can't hear \u{201C}resume\u{201D}. Pinch Talk on your glasses to open it again.")
        return lines
    }
}

extension MicWindow {
    /// "30 seconds", "2 minutes" for sentences.
    static func spoken(_ seconds: Double) -> String {
        if seconds < 90 { return "\(Int(seconds)) seconds" }
        let m = Int(seconds / 60)
        return m == 1 ? "1 minute" : "\(m) minutes"
    }
}

// MARK: - Dates (§11.4)

enum DayLabel {
    /// "Today", "Yesterday", or a short date ("24 Sep").
    static func label(for date: Date, now: Date, calendar: Calendar = .current) -> String {
        if calendar.isDate(date, inSameDayAs: now) { return "Today" }
        if let y = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: y) { return "Yesterday" }
        return shortDate(date, calendar: calendar)
    }

    /// Memory list date: "today", "24 Sep"; "Saved earlier" when the phone never saw it saved (D2).
    static func memoryLabel(for date: Date?, now: Date, calendar: Calendar = .current) -> String {
        guard let date else { return "Saved earlier" }
        if calendar.isDate(date, inSameDayAs: now) { return "today" }
        return shortDate(date, calendar: calendar)
    }

    private static func shortDate(_ date: Date, calendar: Calendar) -> String {
        let f = DateFormatter()
        f.calendar = calendar
        f.timeZone = calendar.timeZone
        f.locale = calendar.locale ?? Locale(identifier: "en_GB")
        f.setLocalizedDateFormatFromTemplate("d MMM")
        return f.string(from: date)
    }
}

// MARK: - Latency (§9.4, §11.6)

enum LatencyStats {
    /// Nearest-rank percentile (p in 0...100) of the values; nil when empty.
    static func percentile(_ values: [Double], _ p: Double) -> Double? {
        let sorted = values.filter { $0.isFinite }.sorted()
        guard !sorted.isEmpty else { return nil }
        let rank = Int((p / 100 * Double(sorted.count)).rounded(.up))
        return sorted[min(max(rank, 1), sorted.count) - 1]
    }

    /// p50 / p95 over the last `window` values (§11.6: last 50 turns).
    static func summary(_ values: [Double], window: Int = 50) -> (p50: Double, p95: Double, count: Int)? {
        let recent = Array(values.suffix(window))
        guard let p50 = percentile(recent, 50), let p95 = percentile(recent, 95) else { return nil }
        return (p50, p95, recent.count)
    }
}

// MARK: - Device-facts ledger (§11.6, §13)

struct DeviceFactLedger: Codable, Equatable, Sendable {
    private(set) var facts: [DeviceFact]

    init(facts: [DeviceFact] = []) {
        var byTest: [HardwareTest: DeviceFact] = [:]
        for f in facts { byTest[f.test] = f }
        self.facts = HardwareTest.allCases.map { byTest[$0] ?? DeviceFact(test: $0) }
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(facts: (try? c.decode([DeviceFact].self, forKey: .facts)) ?? [])
    }

    func status(_ test: HardwareTest) -> FactStatus { facts.first { $0.test == test }?.status ?? .notRun }

    mutating func set(_ fact: DeviceFact) {
        if let i = facts.firstIndex(where: { $0.test == fact.test }) { facts[i] = fact }
    }

    var provenCount: Int { facts.filter { $0.status == .proven }.count }
}

extension HardwareTest {
    /// What the test asks, in one line (§13.1).
    var question: String {
        switch self {
        case .h0: return "Glasses mic and lens work together (no call screen over cards)"
        case .h1: return "Characters per line, line heights and bottom anchoring"
        case .h2: return "Comparison and memory cards at max content"
        case .h3: return "Focus lands on the primary button; swipe order"
        case .h4: return "send() resets the 20 s dim; what shows on wake"
        case .h5: return "send() to visible latency; card vs first audio"
        case .h6: return "No echo self-triggers on each route"
        case .h7: return "Earcons audible, onsets not clipped"
        case .h8: return "Temple tap and notifications vs session pause"
        case .h9: return "Colour image star survives; minimum size"
        case .h10: return "30-min locked-phone walk; cold Action Button start"
        case .h11: return "Two-finger Back and band back gesture"
        case .h12: return "Idle started display leaves system UI working"
        case .h13: return "Battery over 1 h with keep-alive on/off"
        case .h14: return "No light on the glasses while the mic is open"
        case .h15: return "\u{201C}Hey Meta, start Aster\u{201D} hand-off"
        case .v1: return "Look timing: camera start to photo, unlocked and locked"
        case .v2: return "Capture light and sound during a look"
        case .v3: return "Glasses speech (C2): answer heard after the camera stops"
        case .v4: return "Photo without a video stream (experimental)"
        case .v5: return "Lens keeps rendering and Cancel works during capture"
        case .v6: return "Glasses mic (C1): no call screen, frame fallback works"
        case .v7: return "Camera frame decodes with the phone locked"
        case .v8: return "Glasses speech (C2) keeps transcribing after a capture"
        case .t1: return "Photo message size the phone can send (150-300 KB)"
        case .t2: return "Real glasses photo: size, bytes, transfer time"
        case .t3: return "Photo send on cellular: time and mic audio"
        case .t4: return "Photo then answer without waiting for the server ack"
        }
    }
}

// MARK: - Lens self-test (§11.6, G5)

/// One card of the self-test: sent (Display.send succeeded) and confirmed (its button's
/// onClick came back). Only `confirmed` counts as evidence the card rendered (PM 2).
struct LensSelfTestItem: Equatable, Sendable, Identifiable {
    var id: String { frameId }
    let kind: String
    let frameId: String
    var sent = false
    var confirmed = false
}

struct LensSelfTestRun: Equatable, Sendable {
    var items: [LensSelfTestItem]
    var finished = false

    var sentCount: Int { items.filter(\.sent).count }
    var confirmedCount: Int { items.filter(\.confirmed).count }
    /// G5: every card nonce-confirmed.
    var passed: Bool { finished && !items.isEmpty && confirmedCount == items.count }
    var summary: String { "sent \(sentCount) · confirmed \(confirmedCount)" }

    /// The 8 model card kinds with sample content, each framed with an "I see it" rail.
    /// The rail word is "Mic off": the self-test runs only with no voice session (T2).
    static func plan(code: String, lift: Double = 0) -> [(LensSelfTestItem, LensFrame)] {
        let samples: [LensContent] = [
            .answer(hero: "Platform 4", lines: ["Doors close 2 min before"], provenance: nil),
            .figure(value: "£24.60", caption: "Two tickets, return", provenance: .checked),
            .compare(topic: "Trains to Leeds", rows: [CompareRow(label: "09:10", value: "£24 · 2h10"),
                                                       CompareRow(label: "09:40", value: "£31 · 1h55")],
                     pick: 0, provenance: nil),
            .list(topic: "Shopping", page: nil, items: ["Milk", "Eggs", "Bread"]),
            .checklist(current: "Pack charger", next: "Passport", done: 1, total: 4),
            .step(n: 1, of: 3, item: StepItem(doText: "Unplug the router", expect: "Lights go off")),
            .sources(domains: ["bbc.co.uk", "nationalrail.co.uk"], checkedAt: "14:02"),
            .memory(header: .recalled, fact: "Locker 214, 2nd floor", meta: nil),
        ]
        let rail = LensRail(.micOff, primary: .confirmSeen)
        let note = LensNote(nil, "Test \(code) · pinch I see it", channel: .info)
        return samples.map { content in
            let id = "selftest:\(code):\(content.kindName)"
            let frame = LensFrame(id: id, cls: .content, content: content, note: note, rail: rail, lift: lift)
            return (LensSelfTestItem(kind: content.kindName, frameId: id), frame)
        }
    }

    /// A short readable code ("K7"): letter + digit, no look-alikes.
    static func makeCode<G: RandomNumberGenerator>(using g: inout G) -> String {
        let letters = Array("ACDEFHJKMNPRTUVWXY")
        let digits = Array("2345679")
        return String(letters.randomElement(using: &g)!) + String(digits.randomElement(using: &g)!)
    }

    static func makeCode() -> String {
        var g = SystemRandomNumberGenerator()
        return makeCode(using: &g)
    }
}
