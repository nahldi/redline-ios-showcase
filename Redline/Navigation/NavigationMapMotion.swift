import CoreLocation
import Foundation

struct NavigationMapPose {
    let coordinate: CLLocationCoordinate2D
    let heading: Double?
    let speedMPS: Double

    fileprivate var isValid: Bool {
        Geo.valid(latitude: coordinate.latitude, longitude: coordinate.longitude)
            && speedMPS.isFinite && speedMPS >= 0
            && (heading.map { (0..<360).contains($0) } ?? true)
    }

    fileprivate func matches(_ other: Self) -> Bool {
        coordinate.latitude == other.coordinate.latitude && coordinate.longitude == other.coordinate.longitude
            && heading == other.heading && speedMPS == other.speedMPS
    }

    fileprivate func interpolated(to target: Self, progress: Double) -> Self {
        let longitudeOffset = Self.wrap(target.coordinate.longitude - coordinate.longitude, startingAt: -180)
        let longitude = Self.wrap(coordinate.longitude + longitudeOffset * progress, startingAt: -180)
        let latitude = coordinate.latitude + (target.coordinate.latitude - coordinate.latitude) * progress
        let course: Double?
        if let heading, let targetHeading = target.heading {
            let shortestTurn = Self.wrap(targetHeading - heading, startingAt: -180)
            course = Self.wrap(heading + shortestTurn * progress, startingAt: 0)
        } else {
            course = heading ?? target.heading
        }
        return Self(coordinate: .init(latitude: latitude, longitude: longitude), heading: course,
                    speedMPS: speedMPS + (target.speedMPS - speedMPS) * progress)
    }

    private static func wrap(_ angle: Double, startingAt minimum: Double) -> Double {
        let wrapped = (angle - minimum).truncatingRemainder(dividingBy: 360)
        return minimum + (wrapped < 0 ? wrapped + 360 : wrapped)
    }
}

/// Display-only motion over received fixes. The clock passed by the renderer is monotonic.
struct NavigationMapMotion {
    private struct Sample {
        let pose: NavigationMapPose
        let timestamp: Date
        let receivedAt: TimeInterval
        let accuracy: Double
    }

    private struct Transition {
        let start: NavigationMapPose
        let beganAt: TimeInterval
        let duration: TimeInterval
    }

    private var latest: Sample?
    private var transition: Transition?

    mutating func ingest(_ position: NavigationPosition?, at time: TimeInterval, animated: Bool = true,
                         from displayedPose: NavigationMapPose? = nil, now: Date = .now) {
        guard let position else { reset(); return }
        guard time.isFinite, (-5...14).contains(now.timeIntervalSince(position.timestamp)),
              position.horizontalAccuracy.isFinite, position.horizontalAccuracy >= 0 else { return }

        let heading = position.heading.flatMap { (0..<360).contains($0) ? $0 : nil }
        let target = NavigationMapPose(coordinate: position.coordinate, heading: heading, speedMPS: position.speedMPS)
        guard target.isValid else { return }
        if let previous = latest {
            guard position.timestamp >= previous.timestamp, time >= previous.receivedAt else { return }
            if position.timestamp == previous.timestamp {
                if !animated { transition = nil }
                return
            }
        }

        let previous = latest
        let start = (displayedPose?.isValid == true ? displayedPose : nil) ?? pose(at: time)
        latest = Sample(pose: target, timestamp: position.timestamp, receivedAt: time, accuracy: position.horizontalAccuracy)
        transition = nil

        guard animated, let previous, let start, !start.matches(target) else { return }
        let interval = position.timestamp.timeIntervalSince(previous.timestamp)
        guard interval <= 2.5, time - previous.receivedAt <= 2.5,
              previous.pose.speedMPS > 0 || target.speedMPS > 0 else { return }

        let before = previous.pose.coordinate
        let after = target.coordinate
        let distance = Geo.distance(before.latitude, before.longitude, after.latitude, after.longitude)
        let speed = max(previous.pose.speedMPS, target.speedMPS)
        let uncertainty = max(previous.accuracy, position.horizontalAccuracy)
        let plausibleDistance = max(40, (speed + 12) * interval + uncertainty)
        guard distance <= plausibleDistance else { return }

        transition = Transition(start: start, beganAt: time, duration: min(1.2, max(0.2, interval)))
    }

    func pose(at time: TimeInterval) -> NavigationMapPose? {
        guard time.isFinite, let target = latest?.pose else { return nil }
        guard let transition else { return target }
        let progress = (time - transition.beganAt) / transition.duration
        if progress <= 0 { return transition.start }
        if progress >= 1 { return target }
        return transition.start.interpolated(to: target, progress: progress)
    }

    func isAnimating(at time: TimeInterval) -> Bool {
        guard time.isFinite, let transition else { return false }
        return time - transition.beganAt < transition.duration
    }

    mutating func reset() {
        latest = nil
        transition = nil
    }
}

