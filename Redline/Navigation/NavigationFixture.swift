import CoreLocation
import Foundation
import MapKit

enum NavigationFixture {
    static var position: NavigationPosition {
        .init(coordinate: .init(latitude: 41.8873, longitude: -87.6244), speedMPS: 8.5,
              heading: 180, horizontalAccuracy: 4, timestamp: Date())
    }

    static var place: NavigationPlace {
        let item = MKMapItem(placemark: MKPlacemark(coordinate: .init(latitude: 41.8826, longitude: -87.6226),
                                                    addressDictionary: ["City": "Chicago", "State": "IL"]))
        item.name = "Millennium Park"
        return NavigationPlace(item)
    }

    static var routes: [DrivingRoute] {
        let start = position.coordinate
        let end = place.mapItem.placemark.coordinate
        let michigan = [start, .init(latitude: 41.8848, longitude: -87.6244), .init(latitude: 41.88255, longitude: -87.6244), end]
        let columbus = [start, .init(latitude: 41.8873, longitude: -87.6203),
                        .init(latitude: 41.8826, longitude: -87.6203), end]
        return [make(michigan, name: "Michigan Avenue", duration: 228, turn: "Turn left toward Millennium Park", hasHighways: true, hasTolls: true),
                make(columbus, name: "Columbus Drive", duration: 303, turn: "Turn right toward Millennium Park")]
    }

    private static func make(_ coords: [CLLocationCoordinate2D], name: String, duration: TimeInterval, turn: String,
                             hasHighways: Bool = false, hasTolls: Bool = false) -> DrivingRoute {
        let distances = zip(coords, coords.dropFirst()).map { NavigationLine.distance($0.0, $0.1) }
        return DrivingRoute(polyline: MKPolyline(coordinates: coords, count: coords.count),
                            distance: distances.reduce(0, +), expectedTravelTime: duration, name: name,
                            steps: [("Head toward Randolph Street", nil, coords[0], distances[0] + distances[1]),
                                    (turn, nil, coords[2], distances[2])],
                            notices: ["Use caution near the park entrance."], hasHighways: hasHighways, hasTolls: hasTolls)
    }
}

