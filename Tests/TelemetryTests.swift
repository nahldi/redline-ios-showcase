import Foundation
import XCTest
@testable import Redline

final class TelemetryTests: XCTestCase {
    private let epoch = Date(timeIntervalSinceReferenceDate: 100_000)

    private func fix(_ seconds: Double, _ meters: Double, _ speed: Double, accuracy: Double = 4) -> GPSFix {
        GPSFix(timestamp: epoch.addingTimeInterval(seconds), latitude: 41.8 + meters / 111_195, longitude: -87.6,
               altitude: 180, horizontalAccuracy: accuracy, verticalAccuracy: 5, speed: speed, speedAccuracy: 1, heading: 0)
    }

    func testRejectsBadFixesAndSplitsGaps() throws {
        var filter = TelemetryFilter()
        XCTAssertTrue(try XCTUnwrap(filter.ingest(fix(0, 0, 10))).isSegmentStart)
        XCTAssertNil(filter.ingest(fix(1, 400, 10)))
        XCTAssertNil(filter.ingest(fix(1, 10, 10, accuracy: 125)))
        XCTAssertNil(filter.ingest(fix(1, 10, 65)))
        XCTAssertNil(filter.ingest(fix(0, 0, 10)))
        XCTAssertEqual(try XCTUnwrap(filter.ingest(fix(1, 10, 14))).accelerationMPS2, 4)
        XCTAssertEqual(try XCTUnwrap(filter.ingest(fix(2, 20, 190))).speedMPS, 10, accuracy: 0.1)
        XCTAssertTrue(try XCTUnwrap(filter.ingest(fix(81, 600, 12))).isSegmentStart)
        var recovered = TelemetryFilter(last: filter.last, markNextSegment: true)
        XCTAssertTrue(try XCTUnwrap(recovered.ingest(fix(83, 620, 12))).isSegmentStart)
        XCTAssertFalse(try XCTUnwrap(recovered.ingest(fix(85, 645, 12))).isSegmentStart)
    }

    func testDriveConfirmationRequiresSustainedMotionAndRejectsPedestrians() throws {
        var filter = TelemetryFilter()
        var detector = DriveStartDetector()
        for i in 0...2 {
            let point = try XCTUnwrap(filter.ingest(fix(Double(i) * 3, Double(i) * 33, 11)))
            XCTAssertNil(detector.consider(point, automotive: false, pedestrian: true))
        }
        for i in 3...5 {
            let point = try XCTUnwrap(filter.ingest(fix(Double(i) * 3, Double(i) * 33, 11)))
            let result = detector.consider(point, automotive: false, pedestrian: false)
            if i == 5 {
                XCTAssertEqual(result?.count, 3)
                XCTAssertEqual(result?.first?.timestamp, epoch.addingTimeInterval(9))
                XCTAssertEqual(result?.first?.isSegmentStart, true)
            } else { XCTAssertNil(result) }
        }
    }

    func testAccumulatesStopAndEventsWithoutBridgingGPSGap() throws {
        var filter = TelemetryFilter()
        var trip = TripAccumulator(startedAt: epoch)
        for fix in [fix(0, 0, 2), fix(1, 5, 6), fix(2, 8, 0), fix(20, 8, 0), fix(22, 24, 8), fix(200, 500, 9)] {
            trip.append(try XCTUnwrap(filter.ingest(fix)))
        }
        trip.finish(at: epoch.addingTimeInterval(200), interrupted: true)
        XCTAssertEqual(trip.summary.distanceMeters, 24, accuracy: 0.25)
        XCTAssertEqual(trip.summary.movingDuration, 4, accuracy: 0.01)
        XCTAssertEqual(trip.summary.movingAverageSpeedMPS, 6, accuracy: 0.1)
        XCTAssertEqual(trip.summary.maximumSpeedMPS, 9)
        XCTAssertEqual(trip.stops.first?.duration, 20)
        XCTAssertEqual(trip.events.map(\.kind), [.acceleration, .braking, .acceleration])
        XCTAssertTrue(trip.summary.interrupted)
    }
}

