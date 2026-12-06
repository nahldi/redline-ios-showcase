import MapKit
import SwiftUI

enum NavigationCameraMode: Equatable {
    case follow, overview, browse
}

struct NavigationMapSurface: UIViewRepresentable {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let position: NavigationPosition?
    let routes: [DrivingRoute]
    let selectedRouteID: UUID?
    let destination: CLLocationCoordinate2D?
    let alerts: [NavigationAlert]
    let style: RouteMapStyle
    let showsTraffic: Bool
    let pitch: Double
    let guiding: Bool
    let cameraMode: NavigationCameraMode
    let cameraRequest: UUID
    let northRequest: UUID?
    var onBrowse: () -> Void
    var onBearing: (Double) -> Void
    var onPickRoute: (DrivingRoute) -> Void
    var onPickAlert: (NavigationAlert) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> MapCanvas {
        let map = MapCanvas()
        let coordinator = context.coordinator
        coordinator.attach(to: map)
        map.delegate = coordinator
        map.showsCompass = false
        map.isPitchEnabled = true
        map.isRotateEnabled = true
        map.setRegion(MKCoordinateRegion(center: CLLocationCoordinate2D(latitude: 39, longitude: -97),
                                        span: MKCoordinateSpan(latitudeDelta: 36, longitudeDelta: 66)), animated: false)
        map.didResize = { [weak coordinator, weak map] in
            guard let map else { return }
            coordinator?.refreshCamera(map, resized: true)
        }
        map.didLeaveWindow = { [weak coordinator] in
            coordinator?.settle()
        }

        let tap = UITapGestureRecognizer(target: coordinator, action: #selector(Coordinator.tappedRoute(_:)))
        let pan = UIPanGestureRecognizer(target: coordinator, action: #selector(Coordinator.gestureStarted(_:)))
        let pinch = UIPinchGestureRecognizer(target: coordinator, action: #selector(Coordinator.gestureStarted(_:)))
        let rotate = UIRotationGestureRecognizer(target: coordinator, action: #selector(Coordinator.gestureStarted(_:)))
        for recognizer in [tap, pan, pinch, rotate] {
            recognizer.delegate = coordinator
            recognizer.cancelsTouchesInView = false
            map.addGestureRecognizer(recognizer)
        }
        return map
    }

    func updateUIView(_ map: MapCanvas, context: Context) {
        let coordinator = context.coordinator
        coordinator.screen = self
        coordinator.updateConfiguration(map)
        coordinator.updateOverlays(map)
        coordinator.updateAnnotations(map)
        coordinator.updateMarker(map)
        coordinator.refreshCamera(map)
    }

    static func dismantleUIView(_ map: MapCanvas, coordinator: Coordinator) {
        coordinator.settle()
    }

    final class MapCanvas: MKMapView {
        var didResize: (() -> Void)?
        var didLeaveWindow: (() -> Void)?
        private var previousSize: CGSize = .zero

        override func layoutSubviews() {
            super.layoutSubviews()
            guard bounds.size != previousSize, bounds.width >= 100, bounds.height >= 100 else { return }
            previousSize = bounds.size
            didResize?()
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil { didLeaveWindow?() }
        }
    }

    @MainActor
    final class Coordinator: NSObject, MKMapViewDelegate, UIGestureRecognizerDelegate {
        var screen: NavigationMapSurface?
        weak var map: MKMapView?
        private var currentStyle: RouteMapStyle?
        private var currentTraffic: Bool?
        private var overlayRouteIDs: [UUID] = []
        private var overlaySelection: UUID?
        private var strokes: [ObjectIdentifier: Stroke] = [:]
        private var cameraKey: CameraKey?
        private var northRequest: UUID?
        private var lastBearing = 0.0
        private let puck = MKPointAnnotation()
        private let destination = MKPointAnnotation()
        private var alertPins: [UUID: AlertPin] = [:]

        // The car as it is drawn. The marker and the follow camera both read this one pose, so
        // they move together between GPS fixes. It is display only: the position that guidance,
        // speed and recording use is never changed here.
        private var motion = NavigationMapMotion()
        /// The pose on screen now. It keeps the last heading known, so a stopped car still faces its way.
        private var shown: NavigationMapPose?
        /// Timestamp of the fix last handed to `motion`.
        private var stamp: Date?
        /// The pose the follow camera last settled on.
        private var cameraAnchor: NavigationMapPose?
        /// A small shift of a stopped car left the camera where it was.
        private var cameraLags = false
        private var blend: CameraBlend?
        private var puckOnMap = false
        private var cameraPlaced = false
        /// A map gesture has started and SwiftUI has not switched to browse yet.
        private var handsOnMap = false
        /// The app is inactive or in the background. Nothing ticks and nothing animates.
        private var paused = false
        /// The app has just come back. The next fix is shown where it is, with no glide and no pan.
        private var reacquire = false
        private var link: CADisplayLink?

        /// Called once, when the map view is made.
        func attach(to map: MKMapView) {
            self.map = map
            paused = UIApplication.shared.applicationState == .background
            let center = NotificationCenter.default
            // Inactive covers Control Center, a permission prompt and the app switcher. The map is
            // still on screen then, so the car stays drawn at its latest place and only the motion stops.
            center.addObserver(self, selector: #selector(appPaused),
                               name: UIApplication.willResignActiveNotification, object: nil)
            center.addObserver(self, selector: #selector(appPaused),
                               name: UIApplication.didEnterBackgroundNotification, object: nil)
            center.addObserver(self, selector: #selector(appResumed),
                               name: UIApplication.didBecomeActiveNotification, object: nil)
        }

        func updateConfiguration(_ map: MKMapView) {
            guard let screen, currentStyle != screen.style || currentTraffic != screen.showsTraffic else { return }
            currentStyle = screen.style
            currentTraffic = screen.showsTraffic
            switch screen.style {
            case .standard:
                let config = MKStandardMapConfiguration(elevationStyle: .realistic, emphasisStyle: .default)
                config.showsTraffic = screen.showsTraffic
                map.preferredConfiguration = config
            case .satellite:
                let config = MKHybridMapConfiguration(elevationStyle: .realistic)
                config.showsTraffic = screen.showsTraffic
                map.preferredConfiguration = config
            }
        }

        func updateOverlays(_ map: MKMapView) {
            guard let screen else { return }
            let ids = screen.routes.map(\.id)
            guard overlayRouteIDs != ids || overlaySelection != screen.selectedRouteID else { return }
            overlayRouteIDs = ids
            overlaySelection = screen.selectedRouteID
            strokes.removeAll(keepingCapacity: true)
            map.removeOverlays(map.overlays)

            for route in screen.routes where route.id != screen.selectedRouteID {
                addRoute(route.polyline, style: .alternate, to: map)
            }
            if let selected = screen.routes.first(where: { $0.id == screen.selectedRouteID }) {
                let line = selected.polyline
                let outline = MKPolyline(points: line.points(), count: line.pointCount)
                addRoute(outline, style: .outline, to: map)
                addRoute(line, style: .selected, to: map)
            }
        }

        func updateAnnotations(_ map: MKMapView) {
            guard let screen else { return }
            set(destination, coordinate: screen.destination, title: "Destination", on: map)

            let visibleAlerts = screen.alerts.prefix(35).filter { $0.coordinate != nil }
            let ids = Set(visibleAlerts.map(\.id))
            let removed = alertPins.keys.filter { !ids.contains($0) }
            for id in removed {
                if let pin = alertPins.removeValue(forKey: id) { map.removeAnnotation(pin) }
            }
            for alert in visibleAlerts {
                guard alertPins[alert.id] == nil, let coordinate = alert.coordinate else { continue }
                let pin = AlertPin(alertID: alert.id)
                pin.coordinate = coordinate.clampedForMap
                pin.title = alert.title
                alertPins[alert.id] = pin
                map.addAnnotation(pin)
            }
        }

        // MARK: Presented pose

        /// Hands each new fix to the motion model and draws the car where the model says it is now.
        func updateMarker(_ map: MKMapView) {
            guard let screen else { return }
            let position = screen.position
            guard position?.timestamp != stamp else { return }
            stamp = position?.timestamp
            let now = CACurrentMediaTime()

            guard let position else {
                motion.reset()
                shown = nil
                cameraAnchor = nil
                cameraLags = false
                blend = nil
                stopTicking()
                showMarker(on: map)
                return
            }

            // Reduce Motion, an unseen map and the first fix after a return all show the fix as it is.
            let direct = screen.reduceMotion || paused || reacquire || map.window == nil
            reacquire = false
            motion.ingest(position, at: now, animated: !direct, from: shown)
            present(at: now, on: map)

            let gliding = motion.isAnimating(at: now)
            if following(screen), let shown {
                if gliding {
                    // The tick carries the camera with the car. A camera left a little behind eases up to it.
                    if cameraLags, blend == nil {
                        blend = CameraBlend(from: CameraState(map.camera), start: now, duration: 0.3)
                    }
                } else {
                    recentre(on: shown, direct: direct, at: now, map: map, screen: screen)
                }
            }
            if gliding || blend != nil { startTicking() } else { stopTicking() }
        }

        /// One frame of a glide or a camera blend. The pose is drawn before the check for more
        /// motion, so the last frame shows the fix itself. Then the link stops.
        fileprivate func tick(at time: CFTimeInterval) {
            guard let map, let screen, !paused else {
                stopTicking()
                return
            }
            present(at: time, on: map)
            var moving = motion.isAnimating(at: time)

            if following(screen), let shown {
                let target = followCamera(for: shown, on: map, in: screen)
                if let blend {
                    let progress = blend.progress(at: time)
                    show(blend.from.mixed(with: target, by: progress), on: map)
                    if progress >= 1 { self.blend = nil } else { moving = true }
                } else {
                    show(target, on: map)
                }
                cameraAnchor = shown
                cameraLags = false
            } else {
                blend = nil
            }
            if !moving { stopTicking() }
        }

        /// Stops all motion with the car drawn at its latest fix. Used when the map leaves the
        /// screen and when the app stops being active, so nothing ticks unseen and no half-done
        /// glide is left to replay later.
        func settle() {
            let wasMoving = link != nil
            stopTicking()
            blend = nil
            guard let map, let screen else { return }
            let now = CACurrentMediaTime()
            if let position = screen.position, position.timestamp == stamp {
                motion.ingest(position, at: now, animated: false, from: shown)
            }
            present(at: now, on: map)
            if wasMoving, following(screen), let shown {
                show(followCamera(for: shown, on: map, in: screen), on: map)
                cameraAnchor = shown
                cameraLags = false
            }
        }

        @objc private func appPaused() {
            paused = true
            settle()
        }

        /// Back on screen. If Follow is still on the camera goes straight to the car, with no
        /// catch-up pan. A browsed map and a route overview are left where the driver put them.
        @objc private func appResumed() {
            paused = false
            reacquire = true
            guard let map, let screen else { return }
            present(at: CACurrentMediaTime(), on: map)
            if following(screen), let shown {
                blend = nil
                show(followCamera(for: shown, on: map, in: screen), on: map)
                cameraAnchor = shown
                cameraLags = false
            }
        }

        private func present(at time: CFTimeInterval, on map: MKMapView) {
            if let pose = motion.pose(at: time) {
                // A slow or stopped car reports no course. It keeps the way it was last facing.
                shown = NavigationMapPose(coordinate: pose.coordinate, heading: pose.heading ?? shown?.heading,
                                          speedMPS: pose.speedMPS)
            } else {
                shown = nil
            }
            showMarker(on: map)
        }

        private func startTicking() {
            guard link == nil, !paused else { return }
            let link = CADisplayLink(target: TickRelay(self), selector: #selector(TickRelay.step(_:)))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
            link.add(to: .main, forMode: .common)
            self.link = link
        }

        private func stopTicking() {
            guard let link else { return }
            link.invalidate()
            self.link = nil
            if let map { reportBearing(of: map) }
        }

        private func showMarker(on map: MKMapView) {
            guard let shown else {
                if puckOnMap {
                    map.removeAnnotation(puck)
                    puckOnMap = false
                }
                return
            }
            let coordinate = shown.coordinate.clampedForMap
            if puck.coordinate.latitude != coordinate.latitude || puck.coordinate.longitude != coordinate.longitude {
                puck.coordinate = coordinate
            }
            if !puckOnMap {
                puck.title = "Your location"
                map.addAnnotation(puck)
                puckOnMap = true
            }
            if let view = map.view(for: puck) { pointPuck(view, in: map) }
        }

        /// Turns the arrow to the car's heading on screen. Without a heading the marker is a dot.
        private func pointPuck(_ view: MKAnnotationView, in map: MKMapView) {
            let heading = shown?.heading
            (view as? PuckView)?.directional = heading != nil
            let turn = heading.map { ($0 - map.camera.heading) * .pi / 180 } ?? 0
            view.transform = CGAffineTransform(rotationAngle: turn)
        }

        // MARK: Camera

        private func following(_ screen: NavigationMapSurface) -> Bool {
            screen.cameraMode == .follow && cameraPlaced && !handsOnMap
        }

        /// The car moved with no glide: a stopped car drifting, a long gap or a far jump.
        private func recentre(on pose: NavigationMapPose, direct: Bool, at now: CFTimeInterval,
                              map: MKMapView, screen: NavigationMapSurface) {
            let target = followCamera(for: pose, on: map, in: screen)
            guard let anchor = cameraAnchor else {
                blend = nil
                show(target, on: map)
                cameraAnchor = pose
                cameraLags = false
                return
            }
            let meters = MKMapPoint(anchor.coordinate.clampedForMap).distance(to: MKMapPoint(pose.coordinate.clampedForMap))
            let turned: Bool
            if let before = anchor.heading, let after = pose.heading {
                let turn = abs(after - before).truncatingRemainder(dividingBy: 360)
                turned = min(turn, 360 - turn) >= 8
            } else {
                turned = (anchor.heading == nil) != (pose.heading == nil)
            }
            // The camera keeps still for a shift this small, as it always has.
            if meters < 3, !turned {
                if meters > 0 || anchor.heading != pose.heading { cameraLags = true }
                return
            }
            cameraAnchor = pose
            cameraLags = false
            if direct || meters > 60 {
                blend = nil
                show(target, on: map)
            } else {
                blend = CameraBlend(from: CameraState(map.camera), start: now, duration: 0.35)
            }
        }

        func refreshCamera(_ map: MKMapView, resized: Bool = false) {
            guard let screen, map.bounds.width >= 100, map.bounds.height >= 100 else { return }
            let key = CameraKey(mode: screen.cameraMode, request: screen.cameraRequest,
                                pitch: screen.pitch, routeIDs: overlayRouteIDs, guiding: screen.guiding,
                                style: screen.style, traffic: screen.showsTraffic)
            let prior = cameraKey
            let changed = key != prior
            cameraKey = key
            // A touch keeps the map until SwiftUI has left Follow, or the driver asks for the camera
            // again. A reroute, a style or a traffic change in between must not take it back.
            if screen.cameraMode != .follow || prior?.request != screen.cameraRequest { handsOnMap = false }

            if let request = screen.northRequest, northRequest != request {
                northRequest = request
                blend = nil
                let camera = map.camera
                camera.heading = 0
                map.setCamera(camera, animated: !screen.reduceMotion)
                return
            }

            switch screen.cameraMode {
            case .browse:
                blend = nil
                if let prior, prior.pitch != screen.pitch || (prior.mode == .overview && prior.request != screen.cameraRequest) {
                    let camera = map.camera
                    camera.pitch = screen.pitch
                    map.setCamera(camera, animated: !screen.reduceMotion)
                }
            case .overview:
                blend = nil
                if changed || resized { fitRoutes(screen.routes, on: map, animated: !screen.reduceMotion && !resized) }
            case .follow:
                guard let shown, !handsOnMap else { return }
                let first = !cameraPlaced
                guard changed || resized || first else { return }
                // Recentre, a new pitch or a resize: the camera takes up the car's presented pose.
                let target = followCamera(for: shown, on: map, in: screen)
                cameraPlaced = true
                cameraAnchor = shown
                cameraLags = false
                let current = CameraState(map.camera)
                let far = MKMapPoint(x: current.x, y: current.y).distance(to: MKMapPoint(x: target.x, y: target.y)) > 3000
                if first || resized || far || paused || screen.reduceMotion || map.window == nil {
                    blend = nil
                    show(target, on: map)
                } else {
                    // A short ease that starts on this frame. The frame tick that moves the car
                    // drives it, so the two never fight.
                    blend = CameraBlend(from: current, start: CACurrentMediaTime(), duration: 0.35)
                    startTicking()
                }
            }
        }

        /// The follow camera for a presented pose: behind the car, looking a little way ahead of it,
        /// and further back at speed.
        private func followCamera(for pose: NavigationMapPose, on map: MKMapView, in screen: NavigationMapSurface) -> CameraState {
            let heading = pose.heading ?? (cameraPlaced ? map.camera.heading : 0)
            let distance = min(900, max(290, 295 + pose.speedMPS * 13))
            let focus = lookAhead(from: pose.coordinate.clampedForMap, heading: heading,
                                  distance: screen.guiding ? distance * 0.20 : distance * 0.10)
            let center = MKMapPoint(focus)
            return CameraState(x: center.x, y: center.y, distance: distance, heading: heading, pitch: screen.pitch)
        }

        private func show(_ state: CameraState, on map: MKMapView) {
            let camera = MKMapCamera(lookingAtCenter: MKMapPoint(x: state.x, y: state.y).coordinate.clampedForMap,
                                     fromDistance: state.distance, pitch: state.pitch, heading: state.heading)
            map.setCamera(camera, animated: false)
            // The arrow is turned against the camera, so it is set again for the new bearing.
            if let view = map.view(for: puck) { pointPuck(view, in: map) }
        }

        @objc func gestureStarted(_ recognizer: UIGestureRecognizer) {
            guard recognizer.state == .began else { return }
            // The driver has the map from this frame on. SwiftUI switches to browse a moment later.
            handsOnMap = true
            blend = nil
            screen?.onBrowse()
        }

        @objc func tappedRoute(_ recognizer: UITapGestureRecognizer) {
            guard let screen, !screen.guiding, screen.routes.count > 1,
                  let map = recognizer.view as? MKMapView else { return }
            let touch = recognizer.location(in: map)
            var picked: DrivingRoute?
            var best = CGFloat(22 * 22)
            for route in screen.routes {
                let line = route.polyline
                guard line.pointCount > 1 else { continue }
                let points = line.points()
                var start = map.convert(points[0].coordinate, toPointTo: map)
                for index in 1..<line.pointCount {
                    let end = map.convert(points[index].coordinate, toPointTo: map)
                    let distance = squaredDistance(from: touch, toSegment: start, end)
                    if distance < best { picked = route; best = distance }
                    start = end
                }
            }
            if let picked { screen.onPickRoute(picked) }
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            true
        }

        func mapView(_ mapView: MKMapView, regionDidChangeAnimated animated: Bool) {
            if let view = mapView.view(for: puck) { pointPuck(view, in: mapView) }
            // While the frame tick steers the camera the bearing changes on every frame.
            // It is reported once, when the tick stops.
            if link != nil, let screen, following(screen) { return }
            reportBearing(of: mapView)
        }

        private func reportBearing(of map: MKMapView) {
            let heading = map.camera.heading
            guard abs(heading - lastBearing) >= 1 else { return }
            lastBearing = heading
            Task { @MainActor [weak self] in self?.screen?.onBearing(heading) }
        }

        func mapView(_ mapView: MKMapView, rendererFor overlay: any MKOverlay) -> MKOverlayRenderer {
            guard let line = overlay as? MKPolyline else { return MKOverlayRenderer(overlay: overlay) }
            let renderer = MKPolylineRenderer(polyline: line)
            renderer.lineJoin = .round
            renderer.lineCap = .round
            switch strokes[ObjectIdentifier(line)] ?? .alternate {
            case .selected:
                renderer.strokeColor = UIColor(red: 0.94, green: 0.17, blue: 0.15, alpha: 1)
                renderer.lineWidth = 7
            case .outline:
                renderer.strokeColor = UIColor.black.withAlphaComponent(0.82)
                renderer.lineWidth = 10
            case .alternate:
                renderer.strokeColor = UIColor(red: 0.27, green: 0.39, blue: 0.53, alpha: 0.90)
                renderer.lineWidth = 5
            }
            return renderer
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: any MKAnnotation) -> MKAnnotationView? {
            if annotation === puck {
                let name = "NavigationPuck"
                let view = mapView.dequeueReusableAnnotationView(withIdentifier: name) as? PuckView
                    ?? PuckView(annotation: annotation, reuseIdentifier: name)
                view.annotation = annotation
                pointPuck(view, in: mapView)
                return view
            }

            let name = "NavigationPin"
            let view = mapView.dequeueReusableAnnotationView(withIdentifier: name) as? MKMarkerAnnotationView
                ?? MKMarkerAnnotationView(annotation: annotation, reuseIdentifier: name)
            view.annotation = annotation
            view.displayPriority = annotation === destination ? .required : .defaultHigh
            view.titleVisibility = .hidden
            view.subtitleVisibility = .hidden
            view.canShowCallout = false
            if annotation === destination {
                view.markerTintColor = UIColor(Color.redline)
                view.glyphImage = UIImage(systemName: "flag.checkered")
            } else if let marker = annotation as? AlertPin,
                      let alert = screen?.alerts.first(where: { $0.id == marker.alertID }) {
                view.markerTintColor = alert.kind == .speedCheck ? .systemIndigo : .systemOrange
                view.glyphImage = UIImage(systemName: alert.kind.mapSymbol)
            } else {
                return nil
            }
            return view
        }

        func mapView(_ mapView: MKMapView, didSelect view: MKAnnotationView) {
            guard let marker = view.annotation as? AlertPin,
                  let alert = screen?.alerts.first(where: { $0.id == marker.alertID }) else { return }
            mapView.deselectAnnotation(marker, animated: false)
            screen?.onPickAlert(alert)
        }

        private func addRoute(_ line: MKPolyline, style: Stroke, to map: MKMapView) {
            strokes[ObjectIdentifier(line)] = style
            map.addOverlay(line, level: .aboveRoads)
        }

        private func set(_ annotation: MKPointAnnotation, coordinate: CLLocationCoordinate2D?, title: String, on map: MKMapView) {
            let contained = map.annotations.contains { $0 === annotation }
            if let coordinate {
                let mapped = coordinate.clampedForMap
                if annotation.coordinate.latitude != mapped.latitude || annotation.coordinate.longitude != mapped.longitude {
                    annotation.coordinate = mapped
                }
                if !contained {
                    annotation.title = title
                    map.addAnnotation(annotation)
                }
            } else if contained {
                map.removeAnnotation(annotation)
            }
        }

        private func fitRoutes(_ routes: [DrivingRoute], on map: MKMapView, animated: Bool) {
            guard let first = routes.first else { return }
            let bounds = routes.dropFirst().reduce(first.polyline.boundingMapRect) { $0.union($1.polyline.boundingMapRect) }
            let width = max(2200, bounds.size.width)
            let height = max(2200, bounds.size.height)
            let fitted = MKMapRect(x: bounds.midX - width / 2, y: bounds.midY - height / 2, width: width, height: height)
            let camera = map.camera
            if camera.pitch != 0 || camera.heading != 0 {
                camera.pitch = 0
                camera.heading = 0
                map.setCamera(camera, animated: false)
            }
            // Clears the search row and alert pill at the top, the speed readout at the bottom
            // and the camera keys on the right. A short map gives the route the room instead.
            let roomy = map.bounds.height - map.safeAreaInsets.top - map.safeAreaInsets.bottom >= 380
            let padding = roomy
                ? UIEdgeInsets(top: 76, left: 22, bottom: 104, right: 66)
                : UIEdgeInsets(top: 60, left: 22, bottom: 44, right: 66)
            map.setVisibleMapRect(fitted, edgePadding: padding, animated: animated)
        }

        private func lookAhead(from coordinate: CLLocationCoordinate2D, heading: Double, distance: Double) -> CLLocationCoordinate2D {
            let origin = MKMapPoint(coordinate)
            let angle = heading * .pi / 180
            let length = MKMapPointsPerMeterAtLatitude(coordinate.latitude) * distance
            let worldWidth = MKMapRect.world.size.width
            let x = (origin.x + sin(angle) * length + worldWidth).truncatingRemainder(dividingBy: worldWidth)
            let shifted = MKMapPoint(x: x, y: origin.y - cos(angle) * length)
            return shifted.coordinate.clampedForMap
        }

        private func squaredDistance(from touch: CGPoint, toSegment start: CGPoint, _ end: CGPoint) -> CGFloat {
            let dx = end.x - start.x
            let dy = end.y - start.y
            let length = dx * dx + dy * dy
            guard length > 0 else { return .infinity }
            let ratio = min(1, max(0, ((touch.x - start.x) * dx + (touch.y - start.y) * dy) / length))
            let x = touch.x - (start.x + ratio * dx)
            let y = touch.y - (start.y + ratio * dy)
            return x * x + y * y
        }

        private enum Stroke { case selected, outline, alternate }

        private struct CameraKey: Equatable {
            let mode: NavigationCameraMode
            let request: UUID
            let pitch: Double
            let routeIDs: [UUID]
            let guiding: Bool
            let style: RouteMapStyle
            let traffic: Bool
        }

        private final class AlertPin: MKPointAnnotation {
            let alertID: UUID

            init(alertID: UUID) {
                self.alertID = alertID
                super.init()
            }
        }
    }
}

// MARK: Presentation

/// A map camera as plain numbers, so two of them can be mixed.
private struct CameraState {
    var x: Double
    var y: Double
    var distance: Double
    var heading: Double
    var pitch: Double

    init(x: Double, y: Double, distance: Double, heading: Double, pitch: Double) {
        self.x = x
        self.y = y
        self.distance = distance
        self.heading = heading
        self.pitch = pitch
    }

    init(_ camera: MKMapCamera) {
        let center = MKMapPoint(camera.centerCoordinate)
        self.init(x: center.x, y: center.y, distance: camera.centerCoordinateDistance,
                  heading: camera.heading, pitch: Double(camera.pitch))
    }

    func mixed(with other: CameraState, by progress: Double) -> CameraState {
        // The map wraps at the date line and a bearing wraps at north. Both take the short way
        // round, so a recentre near 180 degrees of longitude never pans across the globe.
        let world = MKMapRect.world.size.width
        let across = Self.shortest(from: x, to: other.x, around: world)
        let turn = Self.shortest(from: heading, to: other.heading, around: 360)
        // Height is mixed as a ratio, so a zoom reads as even from start to end.
        let height = distance > 0 && other.distance > 0
            ? distance * pow(other.distance / distance, progress)
            : other.distance
        return CameraState(x: Self.wrapped(x + across * progress, around: world),
                           y: y + (other.y - y) * progress,
                           distance: height,
                           heading: Self.wrapped(heading + turn * progress, around: 360),
                           pitch: pitch + (other.pitch - pitch) * progress)
    }

    /// Signed shortest way from one value to another on a circle of the given size.
    private static func shortest(from start: Double, to end: Double, around size: Double) -> Double {
        var delta = (end - start).truncatingRemainder(dividingBy: size)
        if delta > size / 2 { delta -= size }
        if delta < -size / 2 { delta += size }
        return delta
    }

    /// The value brought into zero up to, and not including, `size`.
    private static func wrapped(_ value: Double, around size: Double) -> Double {
        let remainder = value.truncatingRemainder(dividingBy: size)
        let positive = remainder < 0 ? remainder + size : remainder
        return positive >= size ? 0 : positive
    }
}

/// The camera easing back onto the car: after a recentre, a pitch change, or a small shift
/// that had left it behind. The frame tick mixes from `from` to the car's live follow camera.
private struct CameraBlend {
    let from: CameraState
    let start: CFTimeInterval
    let duration: CFTimeInterval

    func progress(at time: CFTimeInterval) -> Double {
        let linear = min(1, max(0, (time - start) / duration))
        return 1 - (1 - linear) * (1 - linear) * (1 - linear)
    }
}

/// The display link keeps its target alive, so it holds this relay and not the coordinator.
@MainActor
private final class TickRelay: NSObject {
    private weak var coordinator: NavigationMapSurface.Coordinator?

    init(_ coordinator: NavigationMapSurface.Coordinator) {
        self.coordinator = coordinator
    }

    @objc func step(_ link: CADisplayLink) {
        guard let coordinator else {
            link.invalidate()
            return
        }
        coordinator.tick(at: link.targetTimestamp)
    }
}

/// The car on the map: a compact blue arrow that points the way the car is heading, with a
/// white keyline and a soft shadow so it reads on the light map and on satellite imagery.
/// Until a heading is known it is a dot, since an arrow would claim a direction.
private final class PuckView: MKAnnotationView {
    var directional = true {
        didSet {
            if oldValue != directional { image = directional ? Self.arrow : Self.dot }
        }
    }

    override init(annotation: (any MKAnnotation)?, reuseIdentifier: String?) {
        super.init(annotation: annotation, reuseIdentifier: reuseIdentifier)
        image = Self.arrow
        displayPriority = .required
        zPriority = .max
        collisionMode = .circle
        canShowCallout = false
        // Not a touch target: a tap near the car still reaches the route under it.
        isEnabled = false
        isAccessibilityElement = true
        accessibilityLabel = "Your location"
        accessibilityIdentifier = "navigation.marker"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    private static let arrow = art(symbol: "location.north.fill", pointSize: 23)
    private static let dot = art(symbol: "circle.fill", pointSize: 14)

    /// Draws the symbol once as a plain bitmap: white keyline with one shared shadow, blue on top.
    private static func art(symbol: String, pointSize: CGFloat) -> UIImage {
        let configuration = UIImage.SymbolConfiguration(pointSize: pointSize, weight: .bold)
        guard let glyph = UIImage(systemName: symbol, withConfiguration: configuration) else { return UIImage() }
        let fill = glyph.withTintColor(UIColor(red: 0.04, green: 0.45, blue: 0.98, alpha: 1), renderingMode: .alwaysOriginal)
        let line = glyph.withTintColor(.white, renderingMode: .alwaysOriginal)
        let keyline: CGFloat = 2.5
        let margin = keyline + 4
        let size = CGSize(width: glyph.size.width + margin * 2, height: glyph.size.height + margin * 2)
        return UIGraphicsImageRenderer(size: size).image { renderer in
            let context = renderer.cgContext
            let origin = CGPoint(x: margin, y: margin)
            context.saveGState()
            context.setShadow(offset: CGSize(width: 0, height: 1), blur: 3,
                              color: UIColor.black.withAlphaComponent(0.45).cgColor)
            context.beginTransparencyLayer(auxiliaryInfo: nil)
            for step in 0..<16 {
                let angle = CGFloat(step) / 16 * 2 * .pi
                line.draw(at: CGPoint(x: origin.x + cos(angle) * keyline, y: origin.y + sin(angle) * keyline))
            }
            context.endTransparencyLayer()
            context.restoreGState()
            fill.draw(at: origin)
        }
    }
}

extension NavigationAlert.Kind {
    var mapSymbol: String {
        switch self {
        case .hazard: "exclamationmark.triangle.fill"
        case .speedCheck: "eye.fill"
        case .weather: "cloud.heavyrain.fill"
        case .roadwork: "cone.fill"
        case .advisory: "info.circle.fill"
        }
    }
}

