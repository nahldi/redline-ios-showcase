import Foundation
import XCTest
@testable import Redline

final class NavigationMapMotionTests: XCTestCase {
    private let epoch = Date(timeIntervalSinceReferenceDate: 100_000)

    private func fix(_ seconds: TimeInterval, latitude: Double = 41.88, longitude: Double = -87.62,
                     speed: Double = 12, heading: Double? = 0) -> NavigationPosition {
        NavigationPosition(coordinate: .init(latitude: latitude, longitude: longitude), speedMPS: speed, heading: heading,
                           horizontalAccuracy: 5, timestamp: epoch.addingTimeInterval(seconds))
    }

    func testInBetweenFramesReachExactLatestFixAndStop() throws {
        var motion = NavigationMapMotion()
        let first = fix(0)
        let next = fix(1, latitude: 41.8802, speed: 16, heading: 20)
        motion.ingest(first, at: 100, now: first.timestamp)
        XCTAssertFalse(motion.isAnimating(at: 100))
        motion.ingest(next, at: 101, now: next.timestamp)

        XCTAssertTrue(motion.isAnimating(at: 101.5))
        let midpoint = try XCTUnwrap(motion.pose(at: 101.5))
        XCTAssertEqual(midpoint.coordinate.latitude, 41.8801, accuracy: 0.000_000_001)
        XCTAssertEqual(midpoint.speedMPS, 14, accuracy: 0.000_001)
        XCTAssertEqual(try XCTUnwrap(midpoint.heading), 10, accuracy: 0.000_001)

        XCTAssertFalse(motion.isAnimating(at: 102))
        let settled = try XCTUnwrap(motion.pose(at: 110))
        XCTAssertEqual(settled.coordinate.latitude, next.coordinate.latitude)
        XCTAssertEqual(settled.coordinate.longitude, next.coordinate.longitude)
        XCTAssertEqual(settled.speedMPS, next.speedMPS)
        XCTAssertEqual(settled.heading, next.heading)

        let slowerCadence = fix(3, latitude: 41.8804)
        motion.ingest(slowerCadence, at: 103, now: slowerCadence.timestamp)
        XCTAssertTrue(motion.isAnimating(at: 104))
        XCTAssertFalse(motion.isAnimating(at: 104.21))
        XCTAssertEqual(motion.pose(at: 104.21)?.coordinate.latitude, slowerCadence.coordinate.latitude)
    }

    func testAnInterruptedTransitionStartsAtTheLastDisplayedPose() throws {
        var motion = NavigationMapMotion()
        let first = fix(0)
        let second = fix(1, latitude: 41.8801)
        let latest = fix(1.5, latitude: 41.8802)
        motion.ingest(first, at: 0, now: first.timestamp)
        motion.ingest(second, at: 1, now: second.timestamp)
        let presented = try XCTUnwrap(motion.pose(at: 1.35))

        motion.ingest(latest, at: 1.5, from: presented, now: latest.timestamp)
        XCTAssertEqual(motion.pose(at: 1.5)?.coordinate.latitude, presented.coordinate.latitude)
        let halfway = try XCTUnwrap(motion.pose(at: 1.75))
        XCTAssertEqual(halfway.coordinate.latitude, (presented.coordinate.latitude + latest.coordinate.latitude) / 2,
                       accuracy: 0.000_000_001)
        XCTAssertEqual(motion.pose(at: 2)?.coordinate.latitude, latest.coordinate.latitude)
    }

    func testOldDuplicateAndInvalidFixesDoNotRetarget() {
        var motion = NavigationMapMotion()
        let first = fix(0)
        let target = fix(1, latitude: 41.8802)
        let invalid = fix(1.1, speed: .infinity)
        let stale = fix(1.2, latitude: 41.8803)
        motion.ingest(first, at: 0, now: first.timestamp)
        motion.ingest(target, at: 1, now: target.timestamp)
        motion.ingest(first, at: 1.1, now: target.timestamp)
        motion.ingest(target, at: 1.2, now: target.timestamp)
        motion.ingest(invalid, at: 1.3, now: invalid.timestamp)
        motion.ingest(stale, at: 1.4, now: epoch.addingTimeInterval(20))
        XCTAssertTrue(motion.isAnimating(at: 1.4))
        XCTAssertFalse(motion.isAnimating(at: 2))
        XCTAssertEqual(motion.pose(at: 2)?.coordinate.latitude, target.coordinate.latitude)

        motion.ingest(target, at: 1.5, animated: false, now: target.timestamp)
        XCTAssertFalse(motion.isAnimating(at: 1.5))
        XCTAssertEqual(motion.pose(at: 1.5)?.coordinate.latitude, target.coordinate.latitude)
        motion.ingest(nil, at: 1.6)
        XCTAssertNil(motion.pose(at: 1.6))
    }

    func testHeadingAndLongitudeTakeTheShortestWrappedPath() throws {
        var motion = NavigationMapMotion()
        let west = fix(0, latitude: 0, longitude: 179.9999, heading: 359)
        let east = fix(1, latitude: 0, longitude: -179.9999, heading: 1)
        motion.ingest(west, at: 0, now: west.timestamp)
        motion.ingest(east, at: 1, now: east.timestamp)

        let midpoint = try XCTUnwrap(motion.pose(at: 1.5))
        XCTAssertEqual(abs(midpoint.coordinate.longitude), 180, accuracy: 0.000_000_001)
        XCTAssertEqual(try XCTUnwrap(midpoint.heading), 0, accuracy: 0.000_001)
        XCTAssertEqual(motion.pose(at: 2)?.coordinate.longitude, east.coordinate.longitude)
        XCTAssertEqual(motion.pose(at: 2)?.heading, east.heading)
    }

    func testLongGapsImplausibleJumpsAndStationaryUpdatesReanchor() {
        var motion = NavigationMapMotion()
        let first = fix(0)
        let late = fix(1, latitude: 41.8801)
        let gap = fix(4, latitude: 41.8802)
        let jump = fix(5, latitude: 41.89, speed: 0)
        let parked = fix(6, latitude: 41.89001, speed: 0, heading: nil)
        motion.ingest(first, at: 0, now: first.timestamp)
        for (time, position) in [(3.0, late), (4, gap), (5, jump), (6, parked)] {
            motion.ingest(position, at: time, now: position.timestamp)
            XCTAssertFalse(motion.isAnimating(at: time))
            XCTAssertEqual(motion.pose(at: time)?.coordinate.latitude, position.coordinate.latitude)
        }
    }
}

