// Patch M4 phone intent cards (docs/visuals-m4/SPEC.md §3.4 "weather" / "time", §3.6; BUILD_PLAN P2 item 7).
// Owner: R.
//
// PURE FILE (Foundation only; compiled into AsterPocketTests).
//
// "What's the weather (here / now / later)?" and "what time is it / what's the date / what day is it" need no search:
// the phone already has the answer. As the reply starts, the phone puts a provider card up (origin `.provider`):
// - `WeatherCard`: hero "13°" · "London · cloudy" · "Later · rain from 15:00", from the City-only reading that
//   `App/WeatherProvider.swift` already holds for the "Weather:" context line (read only; never fetched here, never
//   older than `DeviceContextLines.maxAgeSeconds`). No reading -> no card (the model answers by voice as today).
// - `ClockCard`: hero "19:39" · "Thu 2 Oct · London" (or, for a date question, hero "Thu 2 Oct" · "19:39 · London").
//   Sent once; it never ticks.
// A question that names another place ("weather in Norway"), another day ("tomorrow", "this weekend") or a thing
// ("what time does Tesco close", "how long until…") is NOT a phone intent: the model and its tools answer it.
// Nothing here is logged (the caller logs codes only) and nothing here is hardware-verified.

import Foundation

enum PhoneIntent: Equatable, Sendable {
    /// Weather here; `later` = the wearer asked about later today ("later", "this afternoon", "tonight").
    case weather(later: Bool)
    case time
    case date
}

enum PhoneIntentCards {
    /// A provider card ready for the lens.
    struct Built: Equatable, Sendable {
        let content: LensContent
        let visual: VisualKind
        /// The card's text (History summary; never logged).
        let text: String
    }

    /// Review fix: model `show_card` kinds not sent while the phone's weather / time card is up for the same turn.
    static let modelCardKindsKept: Set<String> = ["fact", "answer", "figure"]
    /// The tool-output note the model gets instead.
    static let keptNote = "The phone already put the weather/time card on the lens. Do not call show_card for it; just answer."

    // MARK: Intent

    /// Weather words that mean the weather wherever they appear ("what's the weather", "will it rain"). Review fix:
    /// bare "temperature" and "how hot / cold / warm" + a noun are general-knowledge questions ("how hot is the sun",
    /// "what temperature should I cook chicken to") and are matched only in the ambient forms below.
    static let weatherWords = ["weather", "forecast", "raining", "rain later", "going to rain", "will it rain",
                               "is it rain", "umbrella", "degrees outside"]
    /// Ambient forms that count only when nothing but time/place filler follows them ("is it cold outside",
    /// "what's the temperature now"); "is it cold enough to…" or "how hot is it in a sauna" do not.
    static let ambientWeatherPhrases = ["how hot is it", "how cold is it", "how warm is it", "is it hot", "is it cold",
                                        "is it warm", "what's the temperature", "whats the temperature",
                                        "what is the temperature", "what's the temp", "whats the temp",
                                        "how many degrees is it"]
    /// Words allowed after an ambient phrase.
    static let ambientTail: Set<String> = ["outside", "out", "there", "today", "now", "right", "here", "at", "the",
                                           "moment", "this", "morning", "afternoon", "evening", "tonight", "later",
                                           "aster", "please", "currently", "like", "going", "to", "be"]
    /// A weather word followed by one of these is about something else ("temperature of", "weather to").
    static let weatherNotAfter: Set<String> = ["of", "should", "to", "for"]
    static let laterWords = ["later", "this afternoon", "this evening", "tonight", "in an hour", "in a bit"]
    /// Days other than today: the phone's reading is today's only.
    static let otherDays = ["tomorrow", "weekend", "next week", "monday", "tuesday", "wednesday", "thursday", "friday",
                            "saturday", "sunday", "yesterday", "this week"]
    /// Words that may follow "in" / "at" / "for" without naming another place.
    static let localPlaceWords = ["here", "the morning", "the afternoon", "the evening", "an hour", "a bit", "a while",
                                  "today", "now", "the moment", "my area", "this area", "town", "the city",
                                  // Review fix: "on" names a place too ("on Mars"), except on the way / walk / run.
                                  "the way", "my way", "my walk", "the walk", "my run", "the run"]
    static let timePhrases = ["what time is it", "what's the time", "whats the time", "what is the time", "tell me the time",
                              "time is it", "got the time", "the time now", "current time"]
    static let datePhrases = ["what's the date", "whats the date", "what is the date", "what date is it", "what day is it",
                              "what's today's date", "whats todays date", "what is today's date", "today's date",
                              "what day is today", "what's today", "which day is it"]

    /// Lowercased, curly apostrophes unified, punctuation to spaces, single spaces.
    static func normalise(_ text: String) -> String {
        let s = text.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
        let mapped = s.map { ch -> Character in (ch.isLetter || ch.isNumber || ch == "'") ? ch : " " }
        return String(mapped).split(separator: " ").joined(separator: " ")
    }

    /// The phone intent of the wearer's turn, or nil. `city`: the City-only place (a question naming it is local).
    static func intent(_ transcript: String, city: String? = nil) -> PhoneIntent? {
        let t = " " + normalise(transcript) + " "
        guard t.count > 2 else { return nil }
        if datePhrases.contains(where: { t.contains(" " + $0 + " ") }) { return .date }
        if timePhrases.contains(where: { t.contains(" " + $0 + " ") }) {
            // "What time is it in Tokyo?" names another place.
            return namesAnotherPlace(t, city: city) ? nil : .time
        }
        guard isWeatherQuestion(t) else { return nil }
        if otherDays.contains(where: { t.contains(" " + $0 + " ") }) { return nil }
        if namesAnotherPlace(t, city: city) { return nil }
        return .weather(later: laterWords.contains { t.contains(" " + $0 + " ") })
    }

    /// True for weather here and now, in the ambient phrasing only (review fix: no general-knowledge questions).
    static func isWeatherQuestion(_ padded: String) -> Bool {
        let words = padded.split(separator: " ").map(String.init)
        func matches(_ phrase: String) -> [Int] {
            // Indices just past each whole-word occurrence of `phrase`.
            let p = phrase.split(separator: " ").map(String.init)
            guard !p.isEmpty, words.count >= p.count else { return [] }
            return (0...(words.count - p.count)).compactMap { i in Array(words[i..<(i + p.count)]) == p ? i + p.count : nil }
        }
        let placeWords: Set<String> = ["in", "at", "for", "near", "around", "on"]
        for phrase in ambientWeatherPhrases {
            for end in matches(phrase) {
                var ok = true
                for w in words[end...] {
                    if placeWords.contains(w) { break }          // "in London": namesAnotherPlace decides
                    if !ambientTail.contains(w) { ok = false; break }
                }
                if ok { return true }
            }
        }
        for phrase in weatherWords {
            for end in matches(phrase) {
                guard end < words.count, weatherNotAfter.contains(words[end]) else { return true }
                // "weather for today" / "for later" stays local; "weather to fly", "forecast of" do not.
                let rest = words[(end + 1)...].joined(separator: " ")
                if words[end] == "for", localPlaceWords.contains(where: { rest.hasPrefix($0) })
                    || laterWords.contains(where: { rest.hasPrefix($0) }) { return true }
            }
        }
        return false
    }

    /// True when "in / at / for <words>" names a place other than here or the wearer's city.
    static func namesAnotherPlace(_ padded: String, city: String?) -> Bool {
        let words = padded.split(separator: " ").map(String.init)
        let cityKey = city.map(normalise)
        for (i, w) in words.enumerated() where ["in", "at", "for", "near", "around", "on"].contains(w) && i + 1 < words.count {
            let rest = words[(i + 1)...].joined(separator: " ")
            if localPlaceWords.contains(where: { rest.hasPrefix($0) }) { continue }
            if let cityKey, !cityKey.isEmpty, rest.hasPrefix(cityKey) { continue }
            // "for later", "at the moment" and similar are covered above; anything else names somewhere.
            if laterWords.contains(where: { rest.hasPrefix($0) }) { continue }
            return true
        }
        return false
    }

    // MARK: Cards

    /// The card for `intent`, or nil (weather without a fresh reading).
    static func build(_ intent: PhoneIntent, reading: WeatherReading?, city: String?, now: Date, locale: Locale,
                      timeZone: TimeZone, uses24Hour: Bool) -> Built? {
        switch intent {
        case .weather(let later):
            return WeatherCard.build(reading, city: city, now: now, later: later)
        case .time:
            return ClockCard.build(now: now, city: city, date: false, locale: locale, timeZone: timeZone, uses24Hour: uses24Hour)
        case .date:
            return ClockCard.build(now: now, city: city, date: true, locale: locale, timeZone: timeZone, uses24Hour: uses24Hour)
        }
    }
}

/// SPEC §3.4 "weather": hero "13°" · "London · cloudy" · "Later · rain from 15:00". From the phone's reading only.
enum WeatherCard {
    static func build(_ reading: WeatherReading?, city: String?, now: Date, later: Bool) -> PhoneIntentCards.Built? {
        guard let r = reading, now.timeIntervalSince(r.fetchedAt) <= DeviceContextLines.maxAgeSeconds,
              r.temperature.isFinite, abs(r.temperature) < 200 else { return nil }
        let hero = "\(Int(r.temperature.rounded()))°"
        let place = city.map { LensText.clean($0) }.flatMap { $0.isEmpty ? nil : $0 } ?? "Here"
        let condition = LensText.clean(r.condition)
        var lines: [String] = []
        let first = condition.isEmpty ? place : place + " · " + condition
        lines.append(LensText.cutAtWord(first, limit: LensBudget.line).text)
        if let outlook = r.outlook.map(LensText.clean), !outlook.isEmpty {
            lines.append(LensText.cutAtWord("Later · " + outlook, limit: LensBudget.line).text)
        } else if later {
            lines.append("Later · no change")
        }
        let content = LensContent.answer(hero: hero, lines: lines, provenance: nil)
        return PhoneIntentCards.Built(content: content, visual: .weather, text: ([hero] + lines).joined(separator: " · "))
    }
}

/// SPEC §3.4 "time": hero "19:39" · "Thu 2 Oct · London"; a date question puts the date in the hero.
enum ClockCard {
    static func build(now: Date, city: String?, date: Bool, locale: Locale, timeZone: TimeZone,
                      uses24Hour: Bool) -> PhoneIntentCards.Built? {
        let clock = LensFrames.clockTime(now, uses24Hour: uses24Hour, locale: locale, timeZone: timeZone)
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_GB")
        f.timeZone = timeZone
        f.dateFormat = "EEE d MMM"
        let day = f.string(from: now)
        let place = city.map { LensText.clean($0) }.flatMap { $0.isEmpty ? nil : $0 }
        let hero = date ? day : clock
        let label = ([date ? clock : day] + (place.map { [$0] } ?? [])).joined(separator: " · ")
        guard LensText.visibleLength(hero) <= VisualLimits.hero else { return nil }
        let shown = LensText.cutAtWord(label, limit: CardValidator.factLabelLimit).text
        let content = LensContent.fact(value: hero, label: shown, provenance: nil, image: nil)
        return PhoneIntentCards.Built(content: content, visual: .time, text: "\(hero) · \(shown)")
    }
}
