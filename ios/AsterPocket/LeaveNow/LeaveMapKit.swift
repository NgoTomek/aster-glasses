// Wave 2 leave-now L10 (docs/wave2/leave-now-design.md §6.4, §6.5, critique B5, D3): Apple Maps for leave-now.
//
// App-only. Walking and transit ETAs (`MKDirections.calculateETA`), place search (`MKLocalSearch`, points of interest and
// addresses in a region around the fix) and geocoding (`CLGeocoder`). Everything comes back as plain values; failures are
// MapKit or geocoder error codes ("mk_4", "geo_8"), which is all the probe log gets. The controller bounds every call (6 s,
// design §6.1) and applies the place rules (LeaveShell.pick, critique B5). Apple gets his location and the event's place
// from this phone (the "What leaves your phone" row, L11); aster-api never does. MapKit transit fails for some London
// routes (D3); in London TfL plans first (L13). Nothing here is hardware-verified.

import CoreLocation
import Foundation
import MapKit

@MainActor
final class LeaveMapKit: LeaveRouting {
    init() {}

    func walk(from: LeaveCoordinate, to: LeaveCoordinate) async -> LeaveFetch<LeaveETA> {
        let request = Self.request(from: from, to: to)
        request.transportType = .walking
        return await Self.eta(request)
    }

    func transit(from: LeaveCoordinate, to: LeaveCoordinate, arriveBy: Date) async -> LeaveFetch<LeaveETA> {
        let request = Self.request(from: from, to: to)
        request.transportType = .transit
        request.arrivalDate = arriveBy
        return await Self.eta(request)
    }

    func search(_ text: String, near center: LeaveCoordinate, spanDegrees: Double) async -> LeaveFetch<[LeavePlaceCandidate]> {
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = text
        request.resultTypes = [.pointOfInterest, .address]
        request.region = MKCoordinateRegion(center: CLLocationCoordinate2D(latitude: center.latitude, longitude: center.longitude),
                                            span: MKCoordinateSpan(latitudeDelta: spanDegrees, longitudeDelta: spanDegrees))
        let search = MKLocalSearch(request: request)
        return await withCheckedContinuation { (c: CheckedContinuation<LeaveFetch<[LeavePlaceCandidate]>, Never>) in
            search.start { response, error in
                guard let response else {
                    c.resume(returning: .failed(Self.code(error, prefix: "mk")))
                    return
                }
                c.resume(returning: .ok(response.mapItems.map { item in
                    let p = item.placemark
                    return LeavePlaceCandidate(name: item.name, address: Self.address(p),
                                               coordinate: LeaveCoordinate(p.coordinate.latitude, p.coordinate.longitude))
                }))
            }
        }
    }

    func geocode(_ text: String) async -> LeaveFetch<[LeavePlaceCandidate]> {
        let geocoder = CLGeocoder()
        return await withCheckedContinuation { (c: CheckedContinuation<LeaveFetch<[LeavePlaceCandidate]>, Never>) in
            geocoder.geocodeAddressString(text) { placemarks, error in
                guard let placemarks else {
                    // "No result" is an answer, not a failure: nothing found.
                    if let e = error as? CLError, e.code == .geocodeFoundNoResult {
                        c.resume(returning: .ok([]))
                    } else {
                        c.resume(returning: .failed(Self.code(error, prefix: "geo")))
                    }
                    return
                }
                c.resume(returning: .ok(placemarks.compactMap { p in
                    guard let location = p.location else { return nil }
                    return LeavePlaceCandidate(name: p.name, address: Self.address(p),
                                               coordinate: LeaveCoordinate(location.coordinate.latitude, location.coordinate.longitude))
                }))
            }
        }
    }

    // MARK: Helpers

    private static func request(from: LeaveCoordinate, to: LeaveCoordinate) -> MKDirections.Request {
        let request = MKDirections.Request()
        request.source = MKMapItem(placemark: MKPlacemark(coordinate: CLLocationCoordinate2D(latitude: from.latitude,
                                                                                            longitude: from.longitude)))
        request.destination = MKMapItem(placemark: MKPlacemark(coordinate: CLLocationCoordinate2D(latitude: to.latitude,
                                                                                                 longitude: to.longitude)))
        return request
    }

    private static func eta(_ request: MKDirections.Request) async -> LeaveFetch<LeaveETA> {
        let directions = MKDirections(request: request)
        return await withCheckedContinuation { (c: CheckedContinuation<LeaveFetch<LeaveETA>, Never>) in
            directions.calculateETA { response, error in
                guard let response else {
                    c.resume(returning: .failed(code(error, prefix: "mk")))
                    return
                }
                c.resume(returning: .ok(LeaveETA(travelSeconds: response.expectedTravelTime,
                                                 distance: response.distance > 0 ? response.distance : nil,
                                                 departAt: response.expectedDepartureDate, arriveAt: response.expectedArrivalDate)))
            }
        }
    }

    /// The error's code only ("mk_4"): never its description, which may hold a place.
    nonisolated private static func code(_ error: Error?, prefix: String) -> String {
        guard let error else { return prefix + "_none" }
        return prefix + "_" + String((error as NSError).code)
    }

    /// The placemark's address in one line (street, area, postcode), for the token overlap rule.
    nonisolated private static func address(_ p: CLPlacemark) -> String? {
        let parts = [p.subThoroughfare.map { $0 + " " + (p.thoroughfare ?? "") } ?? p.thoroughfare, p.subLocality, p.locality,
                     p.postalCode].compactMap { $0?.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }
}
