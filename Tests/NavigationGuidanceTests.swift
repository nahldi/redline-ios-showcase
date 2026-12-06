import CoreLocation
import Foundation
import MapKit
import XCTest
@testable import Redline

final class NavigationGuidanceTests: XCTestCase {
    private let epoch = Date(timeIntervalSinceReferenceDate: 100_000)

    private func coordinate(_ north: Double, _ east: Double = 0) -> CLLocationCoordinate2D {
        .init(latitude: 41.8 + north / 111_195, longitude: -87.6 + east / 82_898)
    }

    private func fix(_ seconds: Double, _ north: Double, east: Double = 0,
                     heading: Double? = 0, accuracy: Double = 4) -> NavigationPosition {
        NavigationPosition(coordinate: coordinate(north, east), speedMPS: 13, heading: heading,
                           horizontalAccuracy: accuracy, timestamp: epoch.addingTimeInterval(seconds))
    }

    private func makeRoute() -> DrivingRoute {
        let points = [coordinate(0), coordinate(100), coordinate(200)]
        return DrivingRoute(polyline: MKPolyline(coordinates: points, count: points.count), distance: 200,
                            expectedTravelTime: 25, name: "Test route",
                            steps: [("Head north", nil, points[0], 100), ("Continue straight", nil, points[1], 100)],
                            notices: [])
    }

    func testCourseProgressAndArrivalRequireDistinctFixes() {
        let route = makeRoute()
        var guidance = GuidanceProgress()
        guard case let .matched(start) = guidance.process(fix(0, 0), on: route) else { return XCTFail("Expected route origin") }
        XCTAssertEqual(start.next.instruction, "Continue straight")
        XCTAssertEqual(start.distanceToNext, 100, accuracy: 2)
        guard case let .matched(moving) = guidance.process(fix(5, 70), on: route) else { return XCTFail("Expected progress") }
        XCTAssertEqual(moving.progress, 70, accuracy: 2)
        if case .waiting = guidance.process(fix(5, 190), on: route) {} else { XCTFail("Duplicate timestamp changed navigation") }
        guard case let .matched(nearEnd) = guidance.process(fix(12, 180), on: route) else { return XCTFail("Expected approach") }
        XCTAssertFalse(nearEnd.arrived)
        guard case let .matched(finish) = guidance.process(fix(14, 200), on: route) else { return XCTFail("Expected arrival") }
        XCTAssertTrue(finish.arrived)
    }

    func testRerouteIgnoresWeakFixAndRequiresSustainedDeparture() {
        let route = makeRoute()
        var guidance = GuidanceProgress()
        _ = guidance.process(fix(0, 0), on: route)
        if case .waiting = guidance.process(fix(1, 20, east: 100, accuracy: 42), on: route) {} else { XCTFail("Weak fix must be ignored") }
        XCTAssertFalse(guidance.isOnRoute)
        for seconds in [2.0, 4.0] {
            if case .waiting = guidance.process(fix(seconds, 50, east: 110), on: route) {} else { XCTFail("Departure not yet confirmed") }
        }
        if case .reroute = guidance.process(fix(8, 80, east: 110), on: route) {} else { XCTFail("Expected confirmed departure") }
    }

    func testExplicitTurnInstructionAndArrowAgree() {
        let points = [coordinate(0), coordinate(100), coordinate(100, 100)]
        let route = DrivingRoute(polyline: MKPolyline(coordinates: points, count: points.count), distance: 200,
                                 expectedTravelTime: 25, name: "Test route",
                                 steps: [("Head north", nil, points[0], 100), ("Turn left at Main Street", nil, points[1], 100)],
                                 notices: [])
        XCTAssertEqual(route.geometry.turnSymbol(at: 100), "arrow.turn.up.right")
        XCTAssertEqual(route.maneuvers.last?.symbol, "arrow.turn.up.left")
    }

    func testKeepLeftInstructionHasADirectionalCueOnStraightGeometry() {
        let points = [coordinate(0), coordinate(100), coordinate(200)]
        let instruction = "Keep left onto Perry Ave SE"
        let route = DrivingRoute(polyline: MKPolyline(coordinates: points, count: points.count), distance: 200,
                                 expectedTravelTime: 25, name: "Test route",
                                 steps: [("Head north", nil, points[0], 100), (instruction, nil, points[1], 100)],
                                 notices: [])
        XCTAssertEqual(route.geometry.turnSymbol(at: 100), "arrow.up")
        XCTAssertEqual(route.maneuvers.last?.instruction, instruction)
        XCTAssertEqual(route.maneuvers.last?.symbol, "arrow.up.left")
        XCTAssertEqual(NavigationManeuver.explicitSymbol(for: "Take the right fork"), "arrow.up.right")
        XCTAssertEqual(NavigationManeuver.explicitSymbol(for: "Use the right lane to continue"), "arrow.up.right")
        XCTAssertNil(NavigationManeuver.explicitSymbol(for: "Continue onto Left Street"))
    }

    func testMapAlignmentRequiresFreshFixAndIndependentRoadAgreement() throws {
        let route = makeRoute()
        let original = fix(0, 20, east: 3)
        let moving = fix(1, 33, east: 3)
        var guidance = GuidanceProgress()
        _ = guidance.process(original, on: route)
        let prior = guidance.progress
        guard case let .matched(snapshot) = guidance.process(moving, on: route) else {
            return XCTFail("Expected forward progress")
        }
        let candidate = try XCTUnwrap(RouteMapAlignment.candidate(for: snapshot, position: moving,
                                                                 previous: original, previousProgress: prior))
        let confirmingRoad = RoadMatch(id: 12, limit: nil, heading: 0, coordinate: candidate.coordinate)
        let aligned = try XCTUnwrap(RouteMapAlignment.position(moving, on: candidate, independentlyMatchedRoad: confirmingRoad,
                                                                now: moving.timestamp))
        XCTAssertEqual(aligned.coordinate.longitude, coordinate(33).longitude, accuracy: 0.000_000_01)
        XCTAssertEqual(aligned.timestamp, moving.timestamp)
        XCTAssertEqual(aligned.speedMPS, moving.speedMPS)
        XCTAssertEqual(aligned.heading, moving.heading)
        XCTAssertEqual(aligned.horizontalAccuracy, moving.horizontalAccuracy)

        let ambiguous = RoadMatch(id: nil, limit: nil, heading: 0, coordinate: candidate.coordinate)
        let parallel = RoadMatch(id: 13, limit: nil, heading: 0, coordinate: coordinate(33, 7))
        let wrongCourse = RoadMatch(id: 12, limit: nil, heading: 180, coordinate: candidate.coordinate)
        for road in [nil, ambiguous, parallel, wrongCourse] {
            XCTAssertNil(RouteMapAlignment.position(moving, on: candidate, independentlyMatchedRoad: road, now: moving.timestamp))
        }
        let lowAccuracy = fix(1, 33, east: 3, accuracy: 12)
        XCTAssertNil(RouteMapAlignment.position(lowAccuracy, on: candidate, independentlyMatchedRoad: confirmingRoad,
                                                 now: lowAccuracy.timestamp))
        XCTAssertNil(RouteMapAlignment.position(moving, on: candidate, independentlyMatchedRoad: confirmingRoad,
                                                 now: moving.timestamp.addingTimeInterval(4)))
    }

    func testMapAlignmentHoldsOffNearAManeuverAndOnFirstMatch() {
        let route = makeRoute()
        let first = fix(0, 75)
        let nearTurn = fix(1, 88)
        var guidance = GuidanceProgress()
        guard case let .matched(start) = guidance.process(first, on: route) else { return XCTFail("Expected route match") }
        XCTAssertNil(RouteMapAlignment.candidate(for: start, position: first, previous: nil, previousProgress: nil))
        let prior = guidance.progress
        guard case let .matched(approach) = guidance.process(nearTurn, on: route) else { return XCTFail("Expected approach") }
        XCTAssertLessThan(approach.distanceToNext, 25)
        XCTAssertNil(RouteMapAlignment.candidate(for: approach, position: nearTurn, previous: first, previousProgress: prior))
    }

    func testPostedLimitsRequireDirectionAndSuppressCompetingRoads() throws {
        let northbound = NavigationLine([coordinate(0), coordinate(200)])
        let road = PostedRoadData.Road(id: 10, tags: ["maxspeed:forward": "45 mph", "maxspeed:backward": "50"], geometry: northbound)
        XCTAssertEqual(road.limit(forward: true)?.mph, 45)
        XCTAssertEqual(road.limit(forward: false)?.mph, 31)
        XCTAssertNil(road.limit(forward: nil))
        let conditional = PostedRoadData.Road(id: 11, tags: ["maxspeed": "30 mph", "maxspeed:conditional": "20 mph @ (school)"], geometry: northbound)
        XCTAssertNil(conditional.limit(forward: true))
        let divided = PostedRoadData.Road(id: 12, tags: ["maxspeed": "30 mph", "oneway": "yes"],
                                          geometry: NavigationLine([coordinate(0, 5), coordinate(200, 5)]))
        let roads = PostedRoadData(roads: [road, divided], cameras: [])
        let north = try XCTUnwrap(roads.match(coordinate(85), accuracy: 8, heading: 0))
        XCTAssertNil(north.id)
        XCTAssertNil(north.limit)
        let south = try XCTUnwrap(roads.match(coordinate(85), accuracy: 8, heading: 180))
        XCTAssertEqual(south.id, 10)
        XCTAssertEqual(south.limit?.mph, 31)
        XCTAssertNil(roads.match(coordinate(85), accuracy: 27, heading: 180))
    }

    func testReportsRequireTheRoadAheadAndCorrectDirection() {
        let route = makeRoute()
        let ahead = coordinate(80)
        XCTAssertNotNil(RelevantRoadAlert.route(ahead, direction: 0, route: route, progress: 20, limit: 100))
        XCTAssertNil(RelevantRoadAlert.route(ahead, direction: 180, route: route, progress: 20, limit: 100))
        XCTAssertNil(RelevantRoadAlert.route(ahead, direction: 0, route: route, progress: 100, limit: 100))
        XCTAssertNil(RelevantRoadAlert.route(coordinate(80, 30), direction: 0, route: route, progress: 20, limit: 100))
        XCTAssertNotNil(RelevantRoadAlert.ahead(ahead, direction: 0, from: fix(0, 0), limit: 100))
        XCTAssertNil(RelevantRoadAlert.ahead(ahead, direction: 0, from: fix(0, 0, heading: 180), limit: 100))
        XCTAssertNil(RelevantRoadAlert.ahead(coordinate(80, 30), direction: 0, from: fix(0, 0), limit: 100))
    }

    func testOverpassGeometryAndFixedCameraParseThroughSameDecoder() throws {
        let bytes = Data(#"""
        {"elements":[{"type":"way","id":4,"geometry":[{"lat":41.80,"lon":-87.6},{"lat":41.802,"lon":-87.6}],"tags":{"maxspeed":"35 mph","highway":"primary"}},{"type":"node","id":5,"lat":41.801,"lon":-87.6,"tags":{"highway":"speed_camera","direction":"north"}}]}
        """#.utf8)
        let result = try PostedRoadData.parse(bytes)
        XCTAssertEqual(result.match(coordinate(85), accuracy: 6, heading: 0)?.limit?.mph, 35)
        XCTAssertEqual(result.cameras.map(\.nodeID), [5])
        XCTAssertEqual(result.cameras.first?.heading, 0)
    }

    func testFloridaDOTRequiresTightMovingMatchAndAnUnambiguousCenterline() throws {
        let bytes = Data(#"""
        {"features":[{"attributes":{"FID":12,"SPEED":35,"ROAD_SIDE":"C"},"geometry":{"paths":[[[-87.6,41.8],[-87.6,41.802]]]}},
                     {"attributes":{"FID":13,"SPEED":30,"ROAD_SIDE":"R"},"geometry":{"paths":[[[-87.6,41.803],[-87.6,41.805]]]}}]}
        """#.utf8)
        let roads = try PostedRoadData.parseFlorida(bytes)
        let reference = try XCTUnwrap(roads.match(coordinate(80), accuracy: 5, heading: 0))
        XCTAssertEqual(reference.limit, PostedSpeedLimit(mph: 35, source: "Florida DOT", isInventoryReference: true))
        XCTAssertNil(reference.id)
        XCTAssertNil(roads.match(coordinate(80, 10), accuracy: 5, heading: 0))
        XCTAssertNil(roads.match(coordinate(80), accuracy: 11, heading: 0))
        XCTAssertNil(roads.match(coordinate(80), accuracy: 5, heading: nil))
        XCTAssertNil(roads.match(coordinate(430), accuracy: 5, heading: 0)?.limit)
    }

    func testWorkZoneFeedRequiresFreshActiveDrivingEvents() throws {
        let feed = WorkZoneFeed("Fixture DOT", 40...42, -89 ... -86, "https://example.org/wzdx")
        let time = ISO8601DateFormatter()
        func stamp(_ offset: Double) -> String { time.string(from: epoch.addingTimeInterval(offset)) }
        func feature(id: Int, status: String) -> [String: Any] {
            ["id": id, "properties": ["event_status": status, "start_date": stamp(-90), "end_date": stamp(90),
                "vehicle_impact": "all-lanes-closed", "core_details": ["event_type": "work-zone", "direction": "northbound", "road_names": ["Main Street"]]],
             "geometry": ["type": "LineString", "coordinates": [[-87.6, 41.8], [-87.6, 41.802]]]]
        }
        func body(updated: Double) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["feed_info": ["update_date": stamp(updated)],
                "features": [feature(id: 10, status: "active"), feature(id: 11, status: "pending")]])
        }
        let data = try feed.parse(body(updated: -10), now: epoch)
        XCTAssertEqual(data.map(\.title), ["Road closure"])
        XCTAssertEqual(data.first?.source, "Fixture DOT")
        XCTAssertEqual(data.first?.heading, 0)
        XCTAssertThrowsError(try feed.parse(body(updated: -8_000), now: epoch))
    }
}

