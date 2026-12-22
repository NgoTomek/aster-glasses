// ConversationController: device context lines (Build A A8, docs/BUILD_A_PLAN.md §5 package Q).
// Owner: Q.
//
// Time, date and the city are already in the "Now:" / "Near:" lines (ConversationContext). Package Q
// adds the weather line ("Weather: 14°C, light rain; rain from 15:00.") from WeatherProvider, city-level
// only, refreshed off the turn path (never a network call while the wearer waits): building the context
// may START a fetch, and the line joins the next context update once the reading is in. Needs the
// Personal "Weather in answers" setting (`deviceWeather`) and Location "City only". Never logged beyond
// counts (WeatherProvider logs status and ms).

import Foundation

extension ConversationController {
    /// Extra context lines rendered right after "Near:" (`ConversationContext.deviceLines`).
    func deviceContextLines() -> [String] {
        let provider = WeatherProvider.shared
        guard experience.deviceWeather, experience.location == .cityOnly,
              let city = nearCity, let country = nearCountry,
              WeatherWire.body(city: city, country: country, timeZone: TimeZone.current.identifier) != nil else {
            if !experience.deviceWeather || experience.location != .cityOnly { provider.clear() }
            return []
        }
        provider.refreshIfNeeded(api: tools.api, city: city, country: country, timeZone: TimeZone.current.identifier,
                                 celsius: Self.usesCelsius(.current)) { [weak self] in
            self?.scheduleContextUpdate()
        }
        return DeviceContextLines.weatherLine(provider.reading(city: city, country: country), now: Date()).map { [$0] } ?? []
    }

    /// The same rule as the "Units:" line (ConversationContext.unitsLine): °F only for the US system.
    static func usesCelsius(_ locale: Locale) -> Bool { locale.measurementSystem != .us }
}
