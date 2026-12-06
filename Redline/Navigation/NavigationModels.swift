import CoreLocation
import Foundation
import MapKit

struct NavigationPosition: Sendable {
    let coordinate: CLLocationCoordinate2D
    let speedMPS: Double
    let heading: Double?
    let horizontalAccuracy: Double
    let timestamp: Date

    init(coordinate: CLLocationCoordinate2D, speedMPS: Double, heading: Double?, horizontalAccuracy: Double, timestamp: Date) {
        self.coordinate = coordinate
        self.speedMPS = speedMPS
        self.heading = heading
        self.horizontalAccuracy = horizontalAccuracy
        self.timestamp = timestamp
    }

    init(_ point: TripPoint) {
        self.init(coordinate: .init(latitude: point.latitude, longitude: point.longitude), speedMPS: point.speedMPS,
                  heading: point.speedMPS >= 2 ? point.heading : nil, horizontalAccuracy: point.horizontalAccuracy,
                  timestamp: point.timestamp)
    }
}

struct NavigationPlace: Identifiable {
    let id = UUID()
    let title: String
    let subtitle: String
    let mapItem: MKMapItem

    init(_ item: MKMapItem) {
        mapItem = item
        title = item.name ?? "Destination"
        subtitle = [item.placemark.locality, item.placemark.administrativeArea].compactMap { $0 }.joined(separator: ", ")
    }
}

enum NavigationVoiceMode: String, CaseIterable, Identifiable {
    case guidance, alertsOnly, mute
    var id: Self { self }

    var title: String {
        switch self {
        case .guidance: "Guidance"
        case .alertsOnly: "Alerts only"
        case .mute: "Mute"
        }
    }
}

struct PostedSpeedLimit: Equatable, Sendable {
    let mph: Int
    let source: String
    var isInventoryReference = false
}

struct NavigationAlert: Identifiable {
    enum Kind: String, CaseIterable, Identifiable, Codable, Sendable {
        case hazard, speedCheck, weather, roadwork, advisory
        var id: Self { self }

        var title: String {
            switch self {
            case .hazard: "Road hazard"
            case .speedCheck: "Speed check"
            case .weather: "Severe weather"
            case .roadwork: "Road work"
            case .advisory: "Route advisory"
            }
        }
    }

    let id: UUID
    let kind: Kind
    let title: String
    let detail: String
    let coordinate: CLLocationCoordinate2D?
    let source: String

    init(id: UUID = UUID(), kind: Kind, title: String, detail: String, coordinate: CLLocationCoordinate2D?, source: String) {
        self.id = id
        self.kind = kind
        self.title = title
        self.detail = detail
        self.coordinate = coordinate
        self.source = source
    }
}

struct NavigationManeuver {
    let instruction: String
    let meters: Double
    let symbol: String
    var notice: String? = nil

    static func explicitSymbol(for instruction: String) -> String? {
        let words = instruction.lowercased().split { !$0.isLetter }.map(String.init)
        for direction in ["left", "right"] {
            if words.starts(with: ["turn", direction]) { return "arrow.turn.up.\(direction)" }
            if words.starts(with: ["keep", direction]) || words.starts(with: ["bear", direction])
                || words.starts(with: ["take", "the", direction, "fork"])
                || words.starts(with: ["use", "the", direction, "lane"])
                || words.starts(with: ["stay", "in", "the", direction, "lane"]) {
                return "arrow.up.\(direction)"
            }
        }
        return nil
    }
}

struct RouteAvoidance {
    var highways: Bool
    var tolls: Bool

    var isRequested: Bool { highways || tolls }

    func configure(_ request: MKDirections.Request, reroute: Bool) {
        request.highwayPreference = highways ? .avoid : .any
        request.tollPreference = tolls ? .avoid : .any
        request.requestsAlternateRoutes = !reroute || isRequested
    }

    func preferredRoute(in routes: [DrivingRoute]) -> DrivingRoute? {
        routes.first { (!highways || !$0.hasHighways) && (!tolls || !$0.hasTolls) } ?? routes.first
    }

    func warning(for route: DrivingRoute) -> String? {
        switch (highways && route.hasHighways, tolls && route.hasTolls) {
        case (true, true): "This route includes highways and tolls."
        case (true, false): "This route includes highways."
        case (false, true): "This route includes tolls."
        case (false, false): nil
        }
    }
}

struct DrivingRoute: Identifiable {
    let id = UUID()
    let polyline: MKPolyline
    let distance: CLLocationDistance
    let expectedTravelTime: TimeInterval
    let name: String
    let geometry: NavigationLine
    let maneuvers: [NavigationManeuver]
    let notices: [String]
    let hasHighways: Bool
    let hasTolls: Bool

    init(_ route: MKRoute) {
        self.init(polyline: route.polyline, distance: route.distance, expectedTravelTime: route.expectedTravelTime,
                  name: route.name.isEmpty ? "Driving route" : route.name,
                  steps: route.steps.map { ($0.instructions, $0.notice, NavigationLine.coordinates(of: $0.polyline).first, $0.distance) },
                  notices: route.advisoryNotices, hasHighways: route.hasHighways, hasTolls: route.hasTolls)
    }

    init(polyline: MKPolyline, distance: CLLocationDistance, expectedTravelTime: TimeInterval, name: String,
         steps: [(String, String?, CLLocationCoordinate2D?, Double)], notices: [String],
         hasHighways: Bool = false, hasTolls: Bool = false) {
        self.polyline = polyline
        self.distance = distance
        self.expectedTravelTime = expectedTravelTime
        self.name = name
        self.notices = notices
        self.hasHighways = hasHighways
        self.hasTolls = hasTolls
        let line = NavigationLine(NavigationLine.coordinates(of: polyline))
        geometry = line
        var lowerBound = 0.0
        var previousDistance = 0.0
        var items: [NavigationManeuver] = []
        for (instruction, notice, coordinate, distance) in steps {
            let expected = line.length * previousDistance / max(1, self.distance)
            previousDistance += distance
            // Limit projection around the expected step offset so a loop cannot match an earlier visit.
            let start = coordinate.flatMap {
                line.match($0, meters: max(lowerBound, expected - 500)...max(lowerBound, expected + 500))
            }
            let meters = start.flatMap { $0.offsetFromLine <= 60 ? $0.distanceAlong : nil } ?? max(lowerBound, expected)
            lowerBound = meters
            let text = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                let symbol = NavigationManeuver.explicitSymbol(for: text) ?? line.turnSymbol(at: meters)
                items.append(NavigationManeuver(instruction: text, meters: min(meters, line.length),
                                                symbol: symbol, notice: notice))
            }
        }
        maneuvers = items
    }
}

/// A projected route with a meter offset per segment. Moving GPS fixes search a bounded interval.
struct NavigationLine {
    private struct Edge {
        let start: MKMapPoint
        let dx: Double
        let dy: Double
        let scale: Double
        let offset: Double
        let meters: Double
        let heading: Double
    }

    struct Match {
        let coordinate: CLLocationCoordinate2D
        let distanceAlong: Double
        let offsetFromLine: Double
        let heading: Double
    }

    private static let world = MKMapRect.world.size.width
    private let edges: [Edge]
    let length: Double

    init(_ coordinates: [CLLocationCoordinate2D]) {
        let valid = coordinates.filter { CLLocationCoordinate2DIsValid($0) && abs($0.latitude) < 86 }
        var total = 0.0
        var kept: [Edge] = []
        for (a, b) in zip(valid, valid.dropFirst()) {
            let start = MKMapPoint(a)
            let end = MKMapPoint(b)
            let dx = Self.wrap(end.x - start.x)
            let dy = end.y - start.y
            let scale = MKMapPointsPerMeterAtLatitude((a.latitude + b.latitude) / 2)
            let meters = hypot(dx, dy) / scale
            guard meters.isFinite, meters > 0.05 else { continue }
            kept.append(Edge(start: start, dx: dx, dy: dy, scale: scale, offset: total, meters: meters,
                             heading: Self.normalized(atan2(dx, -dy) * 180 / .pi)))
            total += meters
        }
        edges = kept
        length = total
    }

    static func coordinates(of polyline: MKPolyline) -> [CLLocationCoordinate2D] {
        guard polyline.pointCount > 0 else { return [] }
        var points = Array(repeating: CLLocationCoordinate2D(latitude: 0, longitude: 0), count: polyline.pointCount)
        polyline.getCoordinates(&points, range: NSRange(location: 0, length: points.count))
        return points
    }

    func match(_ coordinate: CLLocationCoordinate2D, meters: ClosedRange<Double>? = nil,
               heading: Double? = nil, undirected: Bool = false) -> Match? {
        guard CLLocationCoordinate2DIsValid(coordinate), abs(coordinate.latitude) < 86, !edges.isEmpty else { return nil }
        let target = MKMapPoint(coordinate)
        let start = meters.map { segmentIndex(for: $0.lowerBound) } ?? 0
        let end = meters.map { segmentIndex(for: $0.upperBound) } ?? edges.count - 1
        let rangeLow = meters?.lowerBound ?? 0
        let rangeHigh = meters?.upperBound ?? length
        var best: Match?
        var score = Double.infinity
        for edge in edges[start...end] where edge.offset <= rangeHigh && edge.offset + edge.meters >= rangeLow {
            let dx = Self.wrap(target.x - edge.start.x)
            let dy = target.y - edge.start.y
            let low = max(0, (rangeLow - edge.offset) / edge.meters)
            let high = min(1, (rangeHigh - edge.offset) / edge.meters)
            let dot = (dx * edge.dx + dy * edge.dy) / (edge.dx * edge.dx + edge.dy * edge.dy)
            let t = min(high, max(low, dot))
            let offset = hypot(dx - t * edge.dx, dy - t * edge.dy) / edge.scale
            let angle = heading.map { Self.angle($0, edge.heading) } ?? 0
            let deviation = undirected ? min(angle, abs(180 - angle)) : angle
            let candidateScore = offset + deviation * 0.3
            if candidateScore < score {
                score = candidateScore
                best = Match(coordinate: Self.coordinate(on: edge, fraction: t), distanceAlong: edge.offset + t * edge.meters,
                             offsetFromLine: offset, heading: edge.heading)
            }
        }
        return best
    }

    func coordinate(at meters: Double) -> CLLocationCoordinate2D? {
        guard !edges.isEmpty else { return nil }
        let edge = edges[segmentIndex(for: meters)]
        return Self.coordinate(on: edge, fraction: min(1, max(0, (meters - edge.offset) / edge.meters)))
    }

    func turnSymbol(at meters: Double) -> String {
        guard !edges.isEmpty, meters > 10, meters < length - 5 else { return "arrow.up" }
        let before = edges[segmentIndex(for: max(0, meters - 15))].heading
        let after = edges[segmentIndex(for: min(length, meters + 15))].heading
        let difference = Self.normalized(after - before + 180) - 180
        if abs(difference) > 152 { return "arrow.uturn.up" }
        if difference > 29 { return "arrow.turn.up.right" }
        if difference < -29 { return "arrow.turn.up.left" }
        return "arrow.up"
    }

    private func segmentIndex(for meters: Double) -> Int {
        var low = 0
        var high = edges.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if edges[mid].offset <= meters { low = mid } else { high = mid - 1 }
        }
        return low
    }

    private static func coordinate(on edge: Edge, fraction: Double) -> CLLocationCoordinate2D {
        let x = (edge.start.x + fraction * edge.dx + world).truncatingRemainder(dividingBy: world)
        return MKMapPoint(x: x, y: edge.start.y + fraction * edge.dy).coordinate
    }

    private static func wrap(_ delta: Double) -> Double {
        if delta > world / 2 { return delta - world }
        if delta < -world / 2 { return delta + world }
        return delta
    }

    static func normalized(_ heading: Double) -> Double {
        (heading.truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360)
    }

    static func angle(_ first: Double, _ second: Double) -> Double {
        abs(normalized(first - second + 180) - 180)
    }

    static func heading(from first: CLLocationCoordinate2D, to second: CLLocationCoordinate2D) -> Double? {
        guard distance(first, second) >= 2 else { return nil }
        let a = MKMapPoint(first)
        let b = MKMapPoint(second)
        return normalized(atan2(wrap(b.x - a.x), a.y - b.y) * 180 / .pi)
    }

    static func distance(_ first: CLLocationCoordinate2D, _ second: CLLocationCoordinate2D) -> Double {
        Geo.distance(first.latitude, first.longitude, second.latitude, second.longitude)
    }
}

