// Wave 2 leave-now L13 (docs/wave2/leave-now-design.md Appendix A, §12): synthetic TfL Journey Planner answers, trimmed and
// shaped like the anonymous public-landmark sample of 24 Oct 2026 (King's Cross to the Strand, arriving by 09:55 on Mon
// 26 Oct 2026). Public stations, stops and lines only; no founder data, nothing key-shaped, never a live TfL call. Times are
// London local with no zone, as TfL sends them. Nothing here is hardware-verified.

import Foundation

enum TfLSamples {
    /// Mon 26 Oct 2026, arriving by 09:55: the tube at 09:24, the 26 bus at 09:25, the tube at 09:28 and Thameslink at
    /// 09:20, arriving 09:51, 09:52, 09:54 and 09:49. The lines' statuses come with them: Piccadilly good service, the 26
    /// a special service, Thameslink minor delays.
    static let journeys26Oct = #"""
    {
      "$type": "Tfl.Api.Presentation.Entities.JourneyPlanner.ItineraryResult, Tfl.Api.Presentation.Entities",
      "journeys": [
        {
          "startDateTime": "2026-10-26T09:24:00",
          "duration": 27,
          "arrivalDateTime": "2026-10-26T09:51:00",
          "legs": [
            {
              "duration": 6,
              "instruction": {"summary": "Walk to King's Cross St. Pancras Underground Station", "detailed": "Walk to King's Cross St. Pancras Underground Station"},
              "departureTime": "2026-10-26T09:24:00",
              "arrivalTime": "2026-10-26T09:30:00",
              "departurePoint": {"commonName": "Euston Road", "platformName": "", "placeType": "StopPoint", "lat": 51.531, "lon": -0.124},
              "arrivalPoint": {"commonName": "King's Cross St. Pancras Underground Station", "naptanId": "940GZZLUKSX", "platformName": "", "lat": 51.5308, "lon": -0.1238},
              "routeOptions": [{"name": "", "directions": [""]}],
              "mode": {"id": "walking", "name": "walking", "type": "Mode"},
              "isDisrupted": false,
              "distance": 410.0
            },
            {
              "duration": 9,
              "instruction": {"summary": "Piccadilly line to Covent Garden", "detailed": "Piccadilly line towards Heathrow Terminal 5"},
              "departureTime": "2026-10-26T09:31:00",
              "arrivalTime": "2026-10-26T09:40:00",
              "scheduledDepartureTime": "2026-10-26T09:31:00",
              "departurePoint": {"commonName": "King's Cross St. Pancras Underground Station", "naptanId": "940GZZLUKSX", "platformName": "", "icsCode": "1000129", "lat": 51.5308, "lon": -0.1238},
              "arrivalPoint": {"commonName": "Covent Garden Underground Station", "naptanId": "940GZZLUCGN", "platformName": "", "lat": 51.5129, "lon": -0.1243},
              "routeOptions": [{"name": "Piccadilly", "directions": ["Heathrow Terminal 5 Underground Station"], "lineIdentifier": {"id": "piccadilly", "name": "Piccadilly", "type": "Line"}}],
              "mode": {"id": "tube", "name": "tube", "type": "Mode"},
              "isDisrupted": false,
              "disruptions": [],
              "plannedWorks": []
            },
            {
              "duration": 11,
              "instruction": {"summary": "Walk to Strand", "detailed": "Walk to Strand"},
              "departureTime": "2026-10-26T09:40:00",
              "arrivalTime": "2026-10-26T09:51:00",
              "departurePoint": {"commonName": "Covent Garden Underground Station", "naptanId": "940GZZLUCGN", "platformName": "", "lat": 51.5129, "lon": -0.1243},
              "arrivalPoint": {"commonName": "Strand", "platformName": "", "lat": 51.513, "lon": -0.117},
              "routeOptions": [{"name": "", "directions": [""]}],
              "mode": {"id": "walking", "name": "walking", "type": "Mode"},
              "isDisrupted": false,
              "distance": 690.0
            }
          ]
        },
        {
          "startDateTime": "2026-10-26T09:25:00",
          "duration": 27,
          "arrivalDateTime": "2026-10-26T09:52:00",
          "legs": [
            {
              "duration": 3,
              "departureTime": "2026-10-26T09:25:00",
              "departurePoint": {"commonName": "Euston Road", "platformName": "", "lat": 51.531, "lon": -0.124},
              "routeOptions": [{"name": "", "directions": [""]}],
              "mode": {"id": "walking", "name": "walking", "type": "Mode"}
            },
            {
              "duration": 20,
              "instruction": {"summary": "26 bus to Aldwych", "detailed": "26 bus towards Waterloo"},
              "departureTime": "2026-10-26T09:29:00",
              "scheduledDepartureTime": "2026-10-26T09:29:00",
              "departurePoint": {"commonName": "King's Cross Station", "naptanId": "490000129F", "platformName": "F", "stopLetter": "F", "lat": 51.5307, "lon": -0.1226},
              "routeOptions": [{"name": "26", "directions": ["Waterloo Station / Waterloo Road"], "lineIdentifier": {"id": "26", "name": "26", "type": "Line"}}],
              "mode": {"id": "bus", "name": "bus", "type": "Mode"},
              "isDisrupted": false
            },
            {
              "duration": 3,
              "departureTime": "2026-10-26T09:49:00",
              "departurePoint": {"commonName": "Aldwych", "platformName": "", "lat": 51.5124, "lon": -0.1167},
              "routeOptions": [{"name": "", "directions": [""]}],
              "mode": {"id": "walking", "name": "walking", "type": "Mode"}
            }
          ]
        },
        {
          "startDateTime": "2026-10-26T09:28:00",
          "duration": 26,
          "arrivalDateTime": "2026-10-26T09:54:00",
          "legs": [
            {
              "duration": 5,
              "departureTime": "2026-10-26T09:28:00",
              "departurePoint": {"commonName": "Euston Road", "platformName": "", "lat": 51.531, "lon": -0.124},
              "routeOptions": [{"name": "", "directions": [""]}],
              "mode": {"id": "walking", "name": "walking", "type": "Mode"}
            },
            {
              "duration": 9,
              "instruction": {"summary": "Piccadilly line to Covent Garden", "detailed": "Piccadilly line towards Heathrow Terminal 5"},
              "departureTime": "2026-10-26T09:35:00",
              "scheduledDepartureTime": "2026-10-26T09:35:00",
              "departurePoint": {"commonName": "King's Cross St. Pancras Underground Station", "naptanId": "940GZZLUKSX", "platformName": "", "lat": 51.5308, "lon": -0.1238},
              "routeOptions": [{"name": "Piccadilly", "directions": ["Heathrow Terminal 5 Underground Station"], "lineIdentifier": {"id": "piccadilly", "name": "Piccadilly", "type": "Line"}}],
              "mode": {"id": "tube", "name": "tube", "type": "Mode"},
              "isDisrupted": false
            },
            {
              "duration": 10,
              "departureTime": "2026-10-26T09:44:00",
              "departurePoint": {"commonName": "Covent Garden Underground Station", "naptanId": "940GZZLUCGN", "platformName": "", "lat": 51.5129, "lon": -0.1243},
              "routeOptions": [{"name": "", "directions": [""]}],
              "mode": {"id": "walking", "name": "walking", "type": "Mode"}
            }
          ]
        },
        {
          "startDateTime": "2026-10-26T09:20:00",
          "duration": 29,
          "arrivalDateTime": "2026-10-26T09:49:00",
          "legs": [
            {
              "duration": 7,
              "departureTime": "2026-10-26T09:20:00",
              "departurePoint": {"commonName": "Euston Road", "platformName": "", "lat": 51.531, "lon": -0.124},
              "routeOptions": [{"name": "", "directions": [""]}],
              "mode": {"id": "walking", "name": "walking", "type": "Mode"}
            },
            {
              "duration": 8,
              "instruction": {"summary": "Thameslink to City Thameslink", "detailed": "Thameslink towards Sutton (Surrey)"},
              "departureTime": "2026-10-26T09:28:00",
              "departurePoint": {"commonName": "St Pancras International", "platformName": "", "icsCode": "1000227", "lat": 51.5310, "lon": -0.1260},
              "routeOptions": [{"name": "Thameslink", "directions": ["Sutton (Surrey) Rail Station"], "lineIdentifier": {"id": "thameslink", "name": "Thameslink", "type": "Line"}}],
              "mode": {"id": "national-rail", "name": "national-rail", "type": "Mode"},
              "isDisrupted": false
            },
            {
              "duration": 13,
              "departureTime": "2026-10-26T09:36:00",
              "departurePoint": {"commonName": "City Thameslink", "platformName": "", "lat": 51.5138, "lon": -0.1036},
              "routeOptions": [{"name": "", "directions": [""]}],
              "mode": {"id": "walking", "name": "walking", "type": "Mode"}
            }
          ]
        }
      ],
      "lines": [
        {"id": "piccadilly", "name": "Piccadilly", "modeName": "tube", "disruptions": [], "lineStatuses": [{"id": 0, "statusSeverity": 10, "statusSeverityDescription": "Good Service", "validityPeriods": []}]},
        {"id": "26", "name": "26", "modeName": "bus", "disruptions": [], "lineStatuses": [{"id": 0, "statusSeverity": 0, "statusSeverityDescription": "Special Service", "validityPeriods": []}]},
        {"id": "thameslink", "name": "Thameslink", "modeName": "national-rail", "disruptions": [], "lineStatuses": [{"id": 0, "statusSeverity": 9, "statusSeverityDescription": "Minor Delays", "validityPeriods": []}]}
      ],
      "stopMessages": [],
      "recommendedMaxAgeMinutes": 5,
      "searchCriteria": {"dateTime": "2026-10-26T09:55:00", "dateTimeType": "Arriving"},
      "journeyVector": {"from": "51.531,-0.124", "to": "51.513,-0.117", "via": "", "uri": "/journey/journeyresults/51.531,-0.124/to/51.513,-0.117"}
    }
    """#

    /// Sun 25 Oct 2026, the day the UK clocks go back at 02:00 BST: the tube at 09:24 and at 09:28 (GMT by then), arriving
    /// by 09:55.
    static let journeysDSTEnd = #"""
    {
      "journeys": [
        {
          "startDateTime": "2026-10-25T09:24:00",
          "duration": 27,
          "arrivalDateTime": "2026-10-25T09:51:00",
          "legs": [
            {"duration": 6, "departureTime": "2026-10-25T09:24:00", "mode": {"id": "walking"}, "routeOptions": [{"name": "", "directions": [""]}], "departurePoint": {"commonName": "Euston Road", "platformName": ""}},
            {"duration": 9, "departureTime": "2026-10-25T09:31:00", "mode": {"id": "tube"}, "routeOptions": [{"name": "Piccadilly", "directions": ["Heathrow Terminal 5 Underground Station"], "lineIdentifier": {"id": "piccadilly", "name": "Piccadilly"}}], "departurePoint": {"commonName": "King's Cross St. Pancras Underground Station", "naptanId": "940GZZLUKSX", "platformName": ""}},
            {"duration": 11, "departureTime": "2026-10-25T09:40:00", "mode": {"id": "walking"}, "routeOptions": [{"name": "", "directions": [""]}], "departurePoint": {"commonName": "Covent Garden Underground Station", "platformName": ""}}
          ]
        },
        {
          "startDateTime": "2026-10-25T09:28:00",
          "duration": 26,
          "arrivalDateTime": "2026-10-25T09:54:00",
          "legs": [
            {"duration": 5, "departureTime": "2026-10-25T09:28:00", "mode": {"id": "walking"}, "routeOptions": [{"name": "", "directions": [""]}], "departurePoint": {"commonName": "Euston Road", "platformName": ""}},
            {"duration": 9, "departureTime": "2026-10-25T09:35:00", "mode": {"id": "tube"}, "routeOptions": [{"name": "Piccadilly", "directions": ["Heathrow Terminal 5 Underground Station"], "lineIdentifier": {"id": "piccadilly", "name": "Piccadilly"}}], "departurePoint": {"commonName": "King's Cross St. Pancras Underground Station", "naptanId": "940GZZLUKSX", "platformName": ""}},
            {"duration": 10, "departureTime": "2026-10-25T09:44:00", "mode": {"id": "walking"}, "routeOptions": [{"name": "", "directions": [""]}], "departurePoint": {"commonName": "Covent Garden Underground Station", "platformName": ""}}
          ]
        }
      ],
      "lines": [
        {"id": "piccadilly", "name": "Piccadilly", "modeName": "tube", "lineStatuses": [{"statusSeverity": 10, "statusSeverityDescription": "Good Service"}]}
      ],
      "recommendedMaxAgeMinutes": 5
    }
    """#

    /// Sun 25 Oct 2026, across the clock change, arriving by 01:15 (GMT, the second 01:15). A night tube leaves at 01:40 BST
    /// (00:40 UTC) and arrives at 01:10 GMT (01:10 UTC), 30 minutes later, though its wall times go backwards; a night bus
    /// leaves at 01:20 BST (00:20 UTC) and arrives at 01:10 GMT, 50 minutes later.
    static let journeyAcrossTheChange = #"""
    {
      "journeys": [
        {
          "startDateTime": "2026-10-25T01:40:00",
          "duration": 30,
          "arrivalDateTime": "2026-10-25T01:10:00",
          "legs": [
            {"duration": 5, "departureTime": "2026-10-25T01:40:00", "mode": {"id": "walking"}, "routeOptions": [{"name": "", "directions": [""]}], "departurePoint": {"commonName": "Euston Road", "platformName": ""}},
            {"duration": 18, "departureTime": "2026-10-25T01:47:00", "mode": {"id": "tube"}, "routeOptions": [{"name": "Piccadilly", "directions": ["Heathrow Terminal 5 Underground Station"], "lineIdentifier": {"id": "piccadilly", "name": "Piccadilly"}}], "departurePoint": {"commonName": "King's Cross St. Pancras Underground Station", "naptanId": "940GZZLUKSX", "platformName": ""}},
            {"duration": 5, "departureTime": "2026-10-25T01:05:00", "mode": {"id": "walking"}, "routeOptions": [{"name": "", "directions": [""]}], "departurePoint": {"commonName": "Covent Garden Underground Station", "platformName": ""}}
          ]
        },
        {
          "startDateTime": "2026-10-25T01:20:00",
          "duration": 50,
          "arrivalDateTime": "2026-10-25T01:10:00",
          "legs": [
            {"duration": 5, "departureTime": "2026-10-25T01:20:00", "mode": {"id": "walking"}, "routeOptions": [{"name": "", "directions": [""]}], "departurePoint": {"commonName": "Euston Road", "platformName": ""}},
            {"duration": 40, "departureTime": "2026-10-25T01:25:00", "mode": {"id": "bus"}, "routeOptions": [{"name": "N91", "directions": ["Trafalgar Square / Charing Cross Station"], "lineIdentifier": {"id": "n91", "name": "N91"}}], "departurePoint": {"commonName": "King's Cross Station", "platformName": "F"}},
            {"duration": 5, "departureTime": "2026-10-25T01:05:00", "mode": {"id": "walking"}, "routeOptions": [{"name": "", "directions": [""]}], "departurePoint": {"commonName": "Aldwych", "platformName": ""}}
          ]
        }
      ],
      "lines": [],
      "recommendedMaxAgeMinutes": 5
    }
    """#

    /// A line with two statuses at once (part suspended, good service on the rest); one journey whose arrival time is
    /// missing (dropped); a leg in a mode the planner does not know (the cable car).
    static let partSuspended = #"""
    {
      "journeys": [
        {
          "startDateTime": "2026-10-26T09:10:00",
          "duration": 40,
          "legs": [
            {"duration": 40, "departureTime": "2026-10-26T09:10:00", "mode": {"id": "tube"}, "routeOptions": [{"name": "Piccadilly", "lineIdentifier": {"id": "piccadilly"}}]}
          ]
        },
        {
          "startDateTime": "2026-10-26T09:15:00",
          "duration": 35,
          "arrivalDateTime": "2026-10-26T09:50:00",
          "legs": [
            {"duration": 10, "departureTime": "2026-10-26T09:15:00", "mode": {"id": "walking"}, "routeOptions": [{"name": "", "directions": [""]}]},
            {"duration": 10, "departureTime": "2026-10-26T09:25:00", "mode": {"id": "cable-car"}, "routeOptions": [{"name": "IFS Cloud Cable Car", "directions": ["Royal Victoria"], "lineIdentifier": {"id": "london-cable-car", "name": "IFS Cloud Cable Car"}}], "departurePoint": {"commonName": "Greenwich Peninsula", "platformName": ""}},
            {"duration": 15, "departureTime": "2026-10-26T09:35:00", "mode": {"id": "walking"}, "routeOptions": [{"name": "", "directions": [""]}]}
          ]
        }
      ],
      "lines": [
        {"id": "Piccadilly", "name": "Piccadilly", "modeName": "tube", "lineStatuses": [
          {"statusSeverity": 3, "statusSeverityDescription": "Part Suspended"},
          {"statusSeverity": 10, "statusSeverityDescription": "Good Service"},
          {"statusSeverity": 10, "statusSeverityDescription": "Good Service"}
        ]},
        {"id": "london-cable-car", "name": "IFS Cloud Cable Car", "modeName": "cable-car", "lineStatuses": [{"statusSeverityDescription": "No severity"}]}
      ]
    }
    """#

    /// A short trip TfL plans on foot only: an answer (the planner rides nothing, so MapKit walking decides).
    static let walkingOnly = #"""
    {
      "journeys": [
        {
          "startDateTime": "2026-10-26T09:40:00",
          "duration": 9,
          "arrivalDateTime": "2026-10-26T09:49:00",
          "legs": [{"duration": 9, "departureTime": "2026-10-26T09:40:00", "mode": {"id": "walking"}, "routeOptions": [{"name": "", "directions": [""]}]}]
        }
      ],
      "lines": [],
      "recommendedMaxAgeMinutes": 5
    }
    """#

    /// A 200 with no journey at all.
    static let noJourneys = #"{"journeys": [], "lines": [], "stopMessages": [], "recommendedMaxAgeMinutes": 5}"#

    /// TfL's rate limit (429, or 420 in forum reports).
    static let rateLimited = #"{"statusCode": 429, "message": "Rate limit is exceeded. Try again in 60 seconds."}"#

    /// TfL's "did you mean" list (300).
    static let disambiguation = #"""
    {"$type": "Tfl.Api.Presentation.Entities.JourneyPlanner.DisambiguationResult, Tfl.Api.Presentation.Entities",
     "toLocationDisambiguation": {"disambiguationOptions": [{"parameterValue": "1000129", "place": {"commonName": "King's Cross"}}], "matchStatus": "list"},
     "recommendedMaxAgeMinutes": 0}
    """#

    /// A server error (500).
    static let serverError = #"{"message": "An error has occurred."}"#
}
