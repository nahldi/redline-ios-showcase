import CoreLocation
import Foundation
import MapKit

struct GuidanceProgress {
    struct Snapshot {
        let progress: Double
        let next: NavigationManeuver
        let distanceToNext: Double
        let arrived: Bool
        let match: NavigationLine.Match
    }

    enum Result {
        case waiting
        case matched(Snapshot)
        case reroute
    }

    private(set) var progress = 0.0
    private(set) var isOnRoute = false
    private var nextIndex = 0
    private var lastFix: Date?
    private var offRouteSince: Date?
    private var offRouteFixes = 0
    private var nearEndSince: Date?

    mutating func process(_ position: NavigationPosition, on route: DrivingRoute) -> Result {
        guard lastFix.map({ $0 < position.timestamp }) ?? true else { return .waiting }
        guard (0...35).contains(position.horizontalAccuracy) else {
            isOnRoute = false
            offRouteSince = nil
            offRouteFixes = 0
            nearEndSince = nil
            return .waiting
        }
        let elapsed = lastFix.map { min(20, position.timestamp.timeIntervalSince($0)) } ?? 0
        lastFix = position.timestamp
        let forward = max(165, max(10, position.speedMPS) * elapsed * 1.7 + 85)
        let start = max(0, progress - 105)
        let end = min(route.geometry.length, progress + (isOnRoute ? forward : max(forward, 650)))
        let match = route.geometry.match(position.coordinate, meters: min(start, end)...end, heading: position.heading)
        let threshold = max(42, position.horizontalAccuracy * 1.7)
        let headingMatches = match.flatMap { m in position.heading.map { NavigationLine.angle($0, m.heading) <= 115 } } ?? true
        guard let match, match.offsetFromLine <= threshold, (headingMatches || position.speedMPS < 5) else {
            if offRouteSince == nil { offRouteSince = position.timestamp }
            offRouteFixes += 1
            nearEndSince = nil
            isOnRoute = false
            if let since = offRouteSince, offRouteFixes >= 3, position.timestamp.timeIntervalSince(since) >= 5 { return .reroute }
            return .waiting
        }
        offRouteSince = nil
        offRouteFixes = 0
        isOnRoute = true
        // Allow measurement jitter, while keeping progress and issued steps monotonic.
        progress = max(progress, match.distanceAlong)
        let endDistance = route.geometry.coordinate(at: route.geometry.length).map { NavigationLine.distance($0, position.coordinate) }
        let remaining = max(0, route.geometry.length - progress)
        let approachingEnd = (endDistance ?? .infinity) <= 35 && remaining <= 45 && position.horizontalAccuracy <= 22
        if approachingEnd && nearEndSince == nil { nearEndSince = position.timestamp }
        if !approachingEnd { nearEndSince = nil }
        let arrived = nearEndSince.map { position.timestamp.timeIntervalSince($0) >= 1.5 } ?? false

        while let maneuver = route.maneuvers[safe: nextIndex], maneuver.meters < progress - 12 || maneuver.meters < 8 { nextIndex += 1 }
        let next = route.maneuvers[safe: nextIndex] ?? NavigationManeuver(instruction: "Arrive at your destination", meters: route.geometry.length, symbol: "flag.checkered")
        return .matched(Snapshot(progress: progress, next: next, distanceToNext: max(0, next.meters - progress),
                                 arrived: arrived, match: match))
    }
}

enum RouteMapAlignment {
    static func candidate(for snapshot: GuidanceProgress.Snapshot, position: NavigationPosition,
                          previous: NavigationPosition?, previousProgress: Double?) -> NavigationLine.Match? {
        guard let previous, let previousProgress else { return nil }
        let elapsed = position.timestamp.timeIntervalSince(previous.timestamp)
        let advance = snapshot.progress - previousProgress
        guard (0.5...2.5).contains(elapsed), (1...max(15, position.speedMPS * elapsed * 1.6 + 8)).contains(advance),
              snapshot.distanceToNext > max(25, position.speedMPS * 1.7) else { return nil }
        return snapshot.match
    }

    static func position(_ fix: NavigationPosition, on projection: NavigationLine.Match?,
                         independentlyMatchedRoad road: RoadMatch?, now: Date = .now) -> NavigationPosition? {
        guard let projection, let road, road.id != nil, let heading = fix.heading, let roadHeading = road.heading,
              fix.speedMPS >= 5, (0...6).contains(fix.horizontalAccuracy),
              (-1...3).contains(now.timeIntervalSince(fix.timestamp)),
              projection.offsetFromLine <= min(5, fix.horizontalAccuracy),
              NavigationLine.angle(heading, projection.heading) <= 16,
              NavigationLine.angle(roadHeading, projection.heading) <= 16,
              NavigationLine.distance(projection.coordinate, road.coordinate) <= 3 else { return nil }
        return NavigationPosition(coordinate: projection.coordinate, speedMPS: fix.speedMPS, heading: fix.heading,
                                  horizontalAccuracy: fix.horizontalAccuracy, timestamp: fix.timestamp)
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}

struct LocalNavigationReport: Codable {
    let id: UUID
    let kind: NavigationAlert.Kind
    let latitude: Double
    let longitude: Double
    let heading: Double?
    let roadID: Int64?
    let created: Date
    let expires: Date

    init(kind: NavigationAlert.Kind, position: NavigationPosition, heading: Double?, roadID: Int64?, snap: CLLocationCoordinate2D?) {
        id = UUID()
        self.kind = kind
        latitude = (snap ?? position.coordinate).latitude
        longitude = (snap ?? position.coordinate).longitude
        self.heading = heading
        self.roadID = roadID
        created = Date()
        expires = created.addingTimeInterval(kind == .speedCheck ? 30 * 60 : 90 * 60)
    }

    var coordinate: CLLocationCoordinate2D { .init(latitude: latitude, longitude: longitude) }

    var alert: NavigationAlert {
        NavigationAlert(id: id, kind: kind, title: kind.title, detail: "Your temporary report", coordinate: coordinate, source: "On this iPhone")
    }
}

enum RelevantRoadAlert {
    static func route(_ coordinate: CLLocationCoordinate2D, direction: Double?, route: DrivingRoute,
                      progress: Double, limit: Double, maxOffset: Double = 19) -> Double? {
        let end = min(route.geometry.length, progress + limit)
        guard end > progress,
              let match = route.geometry.match(coordinate, meters: progress...end, heading: direction),
              match.offsetFromLine <= maxOffset, match.distanceAlong > progress + 4,
              direction.map({ NavigationLine.angle($0, match.heading) <= 45 }) ?? true else { return nil }
        return match.distanceAlong - progress
    }

    static func ahead(_ coordinate: CLLocationCoordinate2D, direction: Double?, from position: NavigationPosition,
                      limit: Double, maxCrossTrack: Double = 19) -> Double? {
        guard position.horizontalAccuracy <= 20, let travel = position.heading,
              direction.map({ NavigationLine.angle(travel, $0) <= 38 }) ?? true,
              let relative = NavigationLine.heading(from: position.coordinate, to: coordinate) else { return nil }
        let angularDistance = NavigationLine.angle(travel, relative)
        let distance = NavigationLine.distance(position.coordinate, coordinate)
        guard distance <= limit, angularDistance < 50,
              sin(angularDistance * .pi / 180) * distance <= maxCrossTrack else { return nil }
        return distance
    }
}

