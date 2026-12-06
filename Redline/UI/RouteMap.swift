import MapKit
import SwiftUI

extension TripPoint {
    var mapCoordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude).clampedForMap
    }
}

extension CLLocationCoordinate2D {
    var clampedForMap: Self {
        // Apple Maps uses a Mercator projection, which has no finite coordinate at the poles.
        let edge = 85.051_128_78
        return Self(latitude: min(edge, max(-edge, latitude)), longitude: longitude)
    }
}

enum RouteMapStyle: String, CaseIterable, Identifiable {
    case standard = "Standard"
    case satellite = "Satellite"

    var id: Self { self }
}

enum RouteMapLayer: String, CaseIterable, Identifiable {
    case speed = "Speed"
    case routes = "Routes"
    case heat = "Heatmap"

    var id: Self { self }
}

struct RouteMapControls: View {
    @Binding var style: RouteMapStyle
    @Binding var pitched: Bool
    @Environment(\.cockpit) private var palette

    var body: some View {
        Menu {
            Picker("Map style", selection: $style) {
                ForEach(RouteMapStyle.allCases) { Text($0.rawValue).tag($0) }
            }
            Toggle("3D map", isOn: $pitched)
        } label: {
            // Opaque key, so it stays legible over satellite imagery.
            Label("Map options", systemImage: "square.3.layers.3d")
                .labelStyle(.iconOnly)
                .font(.body.weight(.semibold))
                .foregroundStyle(palette.ink)
                .frame(width: 44, height: 44)
                .floatingSurface(cornerRadius: 14)
        }
        .accessibilityIdentifier("map.options")
    }
}

struct RouteMap: UIViewRepresentable {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let routes: [[TripPoint]]
    let revision: UUID
    let layer: RouteMapLayer
    let style: RouteMapStyle
    let pitched: Bool
    var selectedPoint: TripPoint? = nil
    var followSelection = false
    var focus: MapFocus? = nil
    var onPick: ((TripPoint) -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> MKMapView {
        let map = MKMapView()
        map.delegate = context.coordinator
        map.showsCompass = true
        map.isPitchEnabled = true
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tapped(_:)))
        tap.delegate = context.coordinator
        tap.cancelsTouchesInView = false
        map.addGestureRecognizer(tap)
        return map
    }

    func updateUIView(_ map: MKMapView, context: Context) {
        let coordinator = context.coordinator
        coordinator.onPick = onPick

        if coordinator.style != style {
            coordinator.style = style
            switch style {
            case .standard:
                let config = MKStandardMapConfiguration(elevationStyle: .realistic, emphasisStyle: .muted)
                config.pointOfInterestFilter = .excludingAll
                map.preferredConfiguration = config
            case .satellite:
                let config = MKHybridMapConfiguration(elevationStyle: .realistic)
                config.pointOfInterestFilter = .excludingAll
                map.preferredConfiguration = config
            }
        }

        let dataChanged = coordinator.revision != revision
        if dataChanged || coordinator.layer != layer {
            let overlays = coordinator.prepare(routes: routes, newData: dataChanged, layer: layer)
            coordinator.revision = revision
            coordinator.layer = layer
            map.removeOverlays(map.overlays)
            map.addOverlays(overlays, level: .aboveRoads)

            if dataChanged, let bounds = coordinator.routeBounds {
                let expectedRevision = revision
                Task { @MainActor [weak map, weak coordinator] in
                    guard let map, coordinator?.revision == expectedRevision else { return }
                    map.setVisibleMapRect(bounds, edgePadding: UIEdgeInsets(top: 56, left: 32, bottom: 44, right: 32), animated: false)
                    if pitched { setPitch(map, animated: false) }
                }
            }
        }

        if coordinator.pitched != pitched {
            coordinator.pitched = pitched
            setPitch(map, animated: !dataChanged && !reduceMotion)
        }

        if coordinator.selectedID != selectedPoint?.id {
            coordinator.selectedID = selectedPoint?.id
            if let selectedPoint {
                if map.annotations.contains(where: { $0 === coordinator.marker }) {
                    coordinator.marker.coordinate = selectedPoint.mapCoordinate
                } else {
                    coordinator.marker.coordinate = selectedPoint.mapCoordinate
                    coordinator.marker.title = "Recorded point"
                    map.addAnnotation(coordinator.marker)
                }
                if followSelection && !map.bounds.insetBy(dx: 34, dy: 34).contains(
                    map.convert(selectedPoint.mapCoordinate, toPointTo: map)
                ) {
                    map.setCenter(selectedPoint.mapCoordinate, animated: !reduceMotion)
                }
            } else {
                map.removeAnnotation(coordinator.marker)
            }
        }

        if let focus, coordinator.focusID != focus.id {
            coordinator.focusID = focus.id
            let coordinate = focus.coordinate.clampedForMap
            let camera = MKMapCamera(lookingAtCenter: coordinate, fromDistance: 900,
                                     pitch: pitched ? 50 : 0, heading: map.camera.heading)
            map.setCamera(camera, animated: !reduceMotion)
            if onPick == nil {
                coordinator.marker.title = "Frequent place"
                coordinator.marker.coordinate = coordinate
                if !map.annotations.contains(where: { $0 === coordinator.marker }) {
                    map.addAnnotation(coordinator.marker)
                }
            }
        } else if focus == nil && onPick == nil && coordinator.focusID != nil {
            coordinator.focusID = nil
            map.removeAnnotation(coordinator.marker)
        }
    }

    private func setPitch(_ map: MKMapView, animated: Bool) {
        let camera = map.camera
        camera.pitch = pitched ? 50 : 0
        map.setCamera(camera, animated: animated)
    }

    struct MapFocus {
        let id = UUID()
        let coordinate: CLLocationCoordinate2D
    }

    @MainActor
    final class Coordinator: NSObject, MKMapViewDelegate, UIGestureRecognizerDelegate {
        var revision: UUID?
        var layer: RouteMapLayer?
        var style: RouteMapStyle?
        var pitched = false
        var selectedID: UUID?
        var focusID: UUID?
        var routeBounds: MKMapRect?
        var onPick: ((TripPoint) -> Void)?
        let marker = MKPointAnnotation()

        private var routes: [[TripPoint]] = []
        private var heat: HeatOverlay?
        private var lineStyles: [ObjectIdentifier: (color: UIColor, width: CGFloat)] = [:]

        func prepare(routes: [[TripPoint]], newData: Bool, layer: RouteMapLayer) -> [any MKOverlay] {
            if newData {
                self.routes = routes
                routeBounds = bounds(for: routes.flatMap { $0 })
                heat = nil
            }
            lineStyles.removeAll(keepingCapacity: true)

            if layer == .heat {
                if heat == nil { heat = HeatOverlay(routes: routes) }
                if let heat { return [heat] }
                return []
            }

            let outline = routes.flatMap { route -> [MKPolyline] in
                var segments: [MKPolyline] = []
                var batch: [CLLocationCoordinate2D] = []
                for sample in route {
                    if sample.isSegmentStart {
                        appendLine(batch, to: &segments)
                        batch.removeAll(keepingCapacity: true)
                    }
                    batch.append(sample.mapCoordinate)
                }
                appendLine(batch, to: &segments)
                return segments
            }

            var overlays: [any MKOverlay] = []
            if !outline.isEmpty {
                let overlay = MKMultiPolyline(outline)
                lineStyles[ObjectIdentifier(overlay)] = layer == .routes
                    ? (UIColor(Color.redline).withAlphaComponent(0.65), 5)
                    : (UIColor.black.withAlphaComponent(0.8), 8)
                overlays.append(overlay)
            }
            if layer == .speed {
                var lines: [SpeedBand: [MKPolyline]] = [:]
                for route in routes {
                    var band: SpeedBand?
                    var batch: [CLLocationCoordinate2D] = []
                    for (previous, sample) in zip(route, route.dropFirst()) {
                        let nextBand = SpeedBand(speedMPS: (sample.speedMPS + previous.speedMPS) / 2)
                        if sample.isSegmentStart || band != nextBand {
                            if let band {
                                var bucket = lines.removeValue(forKey: band) ?? []
                                appendLine(batch, to: &bucket)
                                lines[band] = bucket
                            }
                            batch.removeAll(keepingCapacity: true)
                        }
                        if sample.isSegmentStart {
                            band = nil
                            continue
                        }
                        if batch.isEmpty { batch.append(previous.mapCoordinate) }
                        batch.append(sample.mapCoordinate)
                        band = nextBand
                    }
                    if let band {
                        var bucket = lines.removeValue(forKey: band) ?? []
                        appendLine(batch, to: &bucket)
                        lines[band] = bucket
                    }
                }
                for band in SpeedBand.allCases {
                    guard let polylines = lines[band], !polylines.isEmpty else { continue }
                    let overlay = MKMultiPolyline(polylines)
                    lineStyles[ObjectIdentifier(overlay)] = (UIColor(band.color), 5)
                    overlays.append(overlay)
                }
            }
            return overlays
        }

        private func appendLine(_ coordinates: [CLLocationCoordinate2D], to lines: inout [MKPolyline]) {
            if coordinates.count >= 2 {
                lines.append(MKPolyline(coordinates: coordinates, count: coordinates.count))
            }
        }

        private func bounds(for points: [TripPoint]) -> MKMapRect? {
            guard let first = points.first else { return nil }
            let origin = MKMapPoint(first.mapCoordinate)
            var minX = origin.x, minY = origin.y, maxX = origin.x, maxY = origin.y
            for point in points.dropFirst() {
                let position = MKMapPoint(point.mapCoordinate)
                minX = min(minX, position.x)
                minY = min(minY, position.y)
                maxX = max(maxX, position.x)
                maxY = max(maxY, position.y)
            }
            let minimum = MKMapPointsPerMeterAtLatitude(first.mapCoordinate.latitude) * 220
            let width = max(maxX - minX, minimum)
            let height = max(maxY - minY, minimum)
            return MKMapRect(x: (minX + maxX - width) / 2, y: (minY + maxY - height) / 2,
                             width: width, height: height)
        }

        @objc func tapped(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended,
                  let onPick, let map = recognizer.view as? MKMapView else { return }
            let touch = recognizer.location(in: map)
            var nearest: TripPoint?
            var bestDistanceSquared = 28.0 * 28.0
            var nearestAlongRoute: TripPoint?
            var routeDistanceSquared = 14.0 * 14.0

            for route in routes {
                var previous: (point: TripPoint, pixel: CGPoint)?
                for point in route {
                    let pixel = map.convert(point.mapCoordinate, toPointTo: map)
                    let distanceSquared = squaredDistance(touch, pixel)
                    if distanceSquared < bestDistanceSquared {
                        nearest = point
                        bestDistanceSquared = distanceSquared
                    }
                    if let previous, !point.isSegmentStart {
                        let distanceToLine = squaredDistance(touch, toSegmentFrom: previous.pixel, to: pixel)
                        if distanceToLine < routeDistanceSquared {
                            routeDistanceSquared = distanceToLine
                            nearestAlongRoute = distanceSquared <= squaredDistance(touch, previous.pixel)
                                ? point : previous.point
                        }
                    }
                    previous = (point, pixel)
                }
            }
            if let nearest = nearest ?? nearestAlongRoute { onPick(nearest) }
        }

        private func squaredDistance(_ a: CGPoint, _ b: CGPoint) -> CGFloat {
            let dx = a.x - b.x
            let dy = a.y - b.y
            return dx * dx + dy * dy
        }

        private func squaredDistance(_ touch: CGPoint, toSegmentFrom start: CGPoint, to end: CGPoint) -> CGFloat {
            let dx = end.x - start.x
            let dy = end.y - start.y
            let lengthSquared = dx * dx + dy * dy
            guard lengthSquared > 0 else { return squaredDistance(touch, start) }
            let dot = (touch.x - start.x) * dx + (touch.y - start.y) * dy
            let t = min(1, max(0, dot / lengthSquared))
            return squaredDistance(touch, CGPoint(x: start.x + dx * t, y: start.y + dy * t))
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            true
        }

        func mapView(_ mapView: MKMapView, rendererFor overlay: any MKOverlay) -> MKOverlayRenderer {
            if let heat = overlay as? HeatOverlay { return HeatRenderer(overlay: heat) }
            guard let line = overlay as? MKMultiPolyline else { return MKOverlayRenderer(overlay: overlay) }
            let renderer = MKMultiPolylineRenderer(multiPolyline: line)
            let style = lineStyles[ObjectIdentifier(line)]
            renderer.strokeColor = style?.color ?? UIColor(Color.redline)
            renderer.lineWidth = style?.width ?? 5
            renderer.lineCap = .round
            renderer.lineJoin = .round
            return renderer
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: any MKAnnotation) -> MKAnnotationView? {
            guard annotation === marker else { return nil }
            let name = "SamplePin"
            let view = mapView.dequeueReusableAnnotationView(withIdentifier: name) as? MKMarkerAnnotationView
                ?? MKMarkerAnnotationView(annotation: annotation, reuseIdentifier: name)
            view.annotation = annotation
            view.markerTintColor = UIColor(Color.redline)
            view.glyphImage = UIImage(systemName: "location.fill")
            view.displayPriority = .required
            view.titleVisibility = .hidden
            view.canShowCallout = false
            return view
        }
    }
}

enum SpeedBand: CaseIterable {
    case slow, city, open, fast

    init(speedMPS: Double) {
        switch TelemetryFormat.mph(speedMPS) {
        case ..<20: self = .slow
        case ..<40: self = .city
        case ..<60: self = .open
        default: self = .fast
        }
    }

    var color: Color {
        switch self {
        case .slow: Color(red: 0.21, green: 0.74, blue: 0.95)
        case .city: Color(red: 0.30, green: 0.80, blue: 0.49)
        case .open: Color(red: 1, green: 0.74, blue: 0.25)
        case .fast: .instrumentRed
        }
    }

    var label: String {
        switch self {
        case .slow: "Below 20"
        case .city: "20 to 39"
        case .open: "40 to 59"
        case .fast: "60 and up"
        }
    }
}

private final class HeatOverlay: NSObject, MKOverlay {
    struct Cell: Hashable {
        let x: Int
        let y: Int

        init(_ point: MKMapPoint) {
            x = Int(floor(point.x / HeatOverlay.cellSize))
            y = Int(floor(point.y / HeatOverlay.cellSize))
        }

        var center: MKMapPoint {
            MKMapPoint(x: (Double(x) + 0.5) * HeatOverlay.cellSize,
                       y: (Double(y) + 0.5) * HeatOverlay.cellSize)
        }
    }

    static let cellSize = 1_024.0
    let counts: [Cell: Int]
    let maximum: Int
    let coordinate: CLLocationCoordinate2D
    let boundingMapRect: MKMapRect

    init?(routes: [[TripPoint]]) {
        var counts: [Cell: Int] = [:]
        for route in routes {
            var visited: Set<Cell> = []
            var last: MKMapPoint?
            for point in route {
                let current = MKMapPoint(point.mapCoordinate)
                visited.insert(Cell(current))
                if let last, !point.isSegmentStart {
                    let dx = current.x - last.x
                    let dy = current.y - last.y
                    // Interpolate normal gaps without bridging unrecorded stretches.
                    if max(abs(dx), abs(dy)) < 64 * Self.cellSize {
                        let steps = Int(ceil(max(abs(dx), abs(dy)) / (Self.cellSize / 2)))
                        if steps > 1 {
                            for step in 1..<steps {
                                let fraction = Double(step) / Double(steps)
                                visited.insert(Cell(MKMapPoint(x: last.x + fraction * dx,
                                                                y: last.y + fraction * dy)))
                            }
                        }
                    }
                }
                last = current
            }
            for cell in visited { counts[cell, default: 0] += 1 }
        }
        guard let maximum = counts.values.max(), let first = counts.keys.first else { return nil }
        let size = Self.cellSize * 3
        var bounds = MKMapRect(x: first.center.x - size / 2, y: first.center.y - size / 2, width: size, height: size)
        for cell in counts.keys {
            bounds = bounds.union(MKMapRect(x: cell.center.x - size / 2, y: cell.center.y - size / 2,
                                           width: size, height: size))
        }
        self.counts = counts
        self.maximum = maximum
        boundingMapRect = bounds
        coordinate = MKMapPoint(x: bounds.midX, y: bounds.midY).coordinate
        super.init()
    }
}

private final class HeatRenderer: MKOverlayRenderer {
    override func draw(_ mapRect: MKMapRect, zoomScale: MKZoomScale, in context: CGContext) {
        guard let heat = overlay as? HeatOverlay else { return }
        let radius = HeatOverlay.cellSize * 1.5
        let visible = mapRect.insetBy(dx: -radius, dy: -radius)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        for (cell, count) in heat.counts where visible.contains(cell.center) {
            let ratio = (log(Double(count)) + 1) / (log(Double(max(4, heat.maximum))) + 1)
            let green = 0.70 - ratio * 0.43
            let components: [CGFloat] = [1, green, 0.10, 0.32 + ratio * 0.45, 1, green, 0.10, 0]
            guard let gradient = CGGradient(colorSpace: colorSpace, colorComponents: components,
                                            locations: [0, 1], count: 2) else { continue }
            let center = point(for: cell.center)
            context.drawRadialGradient(gradient, startCenter: center, startRadius: 0,
                                       endCenter: center, endRadius: radius, options: [])
        }
    }
}

