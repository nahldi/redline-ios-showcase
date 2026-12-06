import XCTest
import CoreLocation
import UIKit

/// The car marker on the live map, driven by simulated GPS fixes with no fixture.
/// The frame by frame glide between fixes is proved by NavigationMapMotionTests. This test
/// proves the renderer on the real map: the camera rides with the car while Follow is on,
/// leaves a browsed map alone, and comes straight back after the app has been away.
@MainActor
final class NavigationMarkerTests: XCTestCase {
    private var latitude = 41.88188
    private var track: [String] = []

    func testLiveMarkerFollowsBrowsesAndReturnsAfterBackground() {
        continueAfterFailure = false
        let app = XCUIApplication()
        defer { XCUIDevice.shared.location = nil }
        XCUIDevice.shared.location = fix()
        app.launch()

        let follow = app.buttons["navigation.follow"]
        XCTAssertTrue(follow.waitForExistence(timeout: 12))
        XCTAssertEqual(follow.value as? String, "Following")
        let marker = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier == %@ OR label == %@", "navigation.marker", "Your location"))
            .firstMatch
        XCTAssertTrue(arrives(within: 25) { self.place(of: marker) != nil }, "The live map never drew the car")
        guard let home = rest(of: marker) else { return XCTFail("The car did not hold a place on the map") }
        note("home", marker)
        capture("16-Live marker following")

        // Follow: the map moves under the car, so the car keeps its place on screen.
        drive(steps: 5, watching: marker, as: "follow")
        XCTAssertTrue(settles { self.near(self.place(of: marker), home) },
                      "The follow camera did not stay with the car")
        XCTAssertEqual(follow.value as? String, "Following")

        // Browse: a drag hands the map to the driver. The car then moves across a still map.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.38))
            .press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.50)))
        XCTAssertTrue(settles(within: 4) { follow.value as? String == "Not following" }, "A drag did not stop Follow")
        guard let parked = rest(of: marker) else { return XCTFail("The car left the browsed map") }
        note("browse start", marker)
        drive(steps: 4, watching: marker, as: "browse")
        XCTAssertTrue(settles { (self.place(of: marker)?.y).map { parked.y - $0 >= 12 } ?? false },
                      "The car did not move across the browsed map")
        XCTAssertEqual(follow.value as? String, "Not following")
        capture("17-Live marker browsing")

        // Away and back while browsing: the car shows a fresh fix, the map stays where it was put.
        guard let before = rest(of: marker) else { return XCTFail("The car left the browsed map") }
        XCUIDevice.shared.press(.home)
        Thread.sleep(forTimeInterval: 1.5)
        latitude += 0.0004
        XCUIDevice.shared.location = fix()
        app.activate()
        XCTAssertTrue(follow.waitForExistence(timeout: 8))
        XCTAssertTrue(arrives(within: 15) { (self.place(of: marker)?.y).map { before.y - $0 >= 8 } ?? false },
                      "The car did not show a fresh fix after the app came back")
        XCTAssertEqual(follow.value as? String, "Not following")
        note("browse after return", marker)

        // Recentre answers at once.
        follow.tap()
        XCTAssertTrue(settles(within: 4) { follow.value as? String == "Following" && self.near(self.place(of: marker), home) },
                      "Recentre did not bring the camera back to the car")
        note("recentred", marker)

        // Away and back while following: the camera is on the car again with no pan to catch up.
        let away = signature()
        XCUIDevice.shared.press(.home)
        Thread.sleep(forTimeInterval: 1.5)
        latitude += 0.0006
        XCUIDevice.shared.location = fix()
        app.activate()
        XCTAssertTrue(follow.waitForExistence(timeout: 8))
        let returned = Date()
        XCTAssertTrue(arrives(within: 15) { self.near(self.place(of: marker), home) },
                      "The follow camera did not come back to the car after the app returned")
        XCTAssertEqual(follow.value as? String, "Following")
        track.append(String(format: "follow after return: on the car %.1f s after activate", Date().timeIntervalSince(returned)))
        note("follow after return", marker)
        Thread.sleep(forTimeInterval: 1)
        // Not asserted, since it depends on map tiles: how much of the map changed while away.
        // A camera that had stayed on the stale fix would leave this near zero.
        track.append(String(format: "map changed while away: %.0f%% of cells", changed(from: away, to: signature()) * 100))
        capture("18-Live marker after return")

        let log = XCTAttachment(string: track.joined(separator: "\n"))
        log.name = "Live marker track"
        log.lifetime = .keepAlways
        add(log)
    }

    // MARK: Simulated GPS

    private func fix() -> XCUILocation {
        XCUILocation(location: CLLocation(coordinate: CLLocationCoordinate2D(latitude: latitude, longitude: -87.62793),
                                          altitude: 184, horizontalAccuracy: 6, verticalAccuracy: 4,
                                          course: 0, courseAccuracy: 2, speed: 12, speedAccuracy: 1, timestamp: Date()))
    }

    /// Drives north about 11 metres a fix, at the two fixes a second the app accepts.
    private func drive(steps: Int, watching marker: XCUIElement, as name: String) {
        for step in 1...steps {
            latitude += 0.0001
            XCUIDevice.shared.location = fix()
            Thread.sleep(forTimeInterval: 0.25)
            note("\(name) \(step) mid", marker)
            Thread.sleep(forTimeInterval: 0.35)
            note("\(name) \(step) end", marker)
        }
    }

    // MARK: Marker

    private func place(of marker: XCUIElement) -> CGPoint? {
        guard marker.exists else { return nil }
        let frame = marker.frame
        guard frame.width > 0, frame.height > 0 else { return nil }
        return CGPoint(x: frame.midX, y: frame.midY)
    }

    private func near(_ point: CGPoint?, _ other: CGPoint, within reach: CGFloat = 18) -> Bool {
        guard let point else { return false }
        return abs(point.x - other.x) <= reach && abs(point.y - other.y) <= reach
    }

    /// The marker's place once it has stopped moving on screen.
    private func rest(of marker: XCUIElement) -> CGPoint? {
        var last: CGPoint?
        let deadline = Date().addingTimeInterval(6)
        while Date() < deadline {
            Thread.sleep(forTimeInterval: 0.3)
            let now = place(of: marker)
            if let now, let last, self.near(now, last, within: 1.5) { return now }
            last = now
        }
        return last
    }

    private func note(_ name: String, _ marker: XCUIElement) {
        guard marker.exists else { return track.append("\(name): no marker") }
        let frame = marker.frame
        track.append(String(format: "%@: x %.1f y %.1f, %.0f by %.0f pt", name, frame.midX, frame.midY, frame.width, frame.height))
    }

    // MARK: Waiting

    private func settles(within timeout: TimeInterval = 8, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if condition() { return true }
            if Date() >= deadline { return false }
            Thread.sleep(forTimeInterval: 0.2)
        }
    }

    /// Like `settles`, and sends a fix two metres further on every second and a half while it waits.
    /// The simulator only reports a location when one is set, and the app wants one newer than its return.
    private func arrives(within timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        var nextFix = Date()
        while true {
            if condition() { return true }
            if Date() >= deadline { return false }
            if Date() >= nextFix {
                latitude += 0.00002
                XCUIDevice.shared.location = fix()
                nextFix = Date().addingTimeInterval(1.5)
            }
            Thread.sleep(forTimeInterval: 0.2)
        }
    }

    // MARK: Evidence

    /// The middle of the screen as a 32 by 32 grid of grey levels.
    private func signature() -> [Int] {
        let side = 32
        guard let image = XCUIScreen.main.screenshot().image.cgImage else { return [] }
        let crop = CGRect(x: CGFloat(image.width) * 0.10, y: CGFloat(image.height) * 0.22,
                          width: CGFloat(image.width) * 0.62, height: CGFloat(image.height) * 0.26)
        guard let middle = image.cropping(to: crop) else { return [] }
        var pixels = [UInt8](repeating: 0, count: side * side)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: side, height: side,
                                          bitsPerComponent: 8, bytesPerRow: side,
                                          space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.interpolationQuality = .medium
            context.draw(middle, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        return drawn ? pixels.map { Int($0) } : []
    }

    private func changed(from first: [Int], to second: [Int]) -> Double {
        guard !first.isEmpty, first.count == second.count else { return 0 }
        let moved = zip(first, second).filter { abs($0 - $1) > 12 }.count
        return Double(moved) / Double(first.count)
    }

    private func capture(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

