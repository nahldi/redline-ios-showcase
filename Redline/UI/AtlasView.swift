import MapKit
import SwiftUI

struct AtlasView: View {
    @Environment(TripStore.self) private var store
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.cockpit) private var palette
    @AppStorage("map.style") private var style: RouteMapStyle = .standard
    @AppStorage("map.pitch") private var pitched = false
    @State private var layer: RouteMapLayer = .routes
    @State private var revision = UUID()
    @State private var routes: [[TripPoint]] = []
    @State private var places: [Place] = []
    @State private var focus: RouteMap.MapFocus?
    @State private var selectedPlace: UUID?
    @State private var loaded = false
    @State private var error: String?

    var body: some View {
        Group {
            if let error {
                ContentUnavailableView {
                    Label("Atlas unavailable", systemImage: "exclamationmark.circle")
                } description: {
                    Text(error)
                } actions: {
                    Button("Try again") { Task { await load() } }
                }
            } else if !loaded {
                ProgressView("Loading routes")
            } else if routes.isEmpty {
                ContentUnavailableView("No routes yet", systemImage: "map",
                                       description: Text("Save a trip with GPS points to start your driving atlas."))
            } else {
                ScrollViewReader { proxy in
                    CockpitPage {
                        CockpitSegments("Map layer", selection: $layer,
                                        options: [RouteMapLayer.routes, RouteMapLayer.heat]) { $0.rawValue }
                            .accessibilityIdentifier("atlas.layer")

                        RouteMap(routes: routes, revision: revision, layer: layer, style: style, pitched: pitched, focus: focus)
                            .frame(height: 370)
                            .clipShape(.rect(cornerRadius: 22))
                            .overlay {
                                RoundedRectangle(cornerRadius: 22)
                                    .strokeBorder(palette.hairline, lineWidth: 1)
                                    .allowsHitTesting(false)
                            }
                            .overlay(alignment: .topLeading) {
                                RouteMapControls(style: $style, pitched: $pitched).padding(12)
                            }
                            .accessibilityIdentifier("atlas.map")
                            .id("atlas.camera")

                        legend
                        frequentPlaces { place in
                            focus = .init(coordinate: place.coordinate)
                            selectedPlace = place.id
                            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.3)) {
                                proxy.scrollTo("atlas.camera", anchor: .top)
                            }
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.backdrop)
        .navigationTitle("Atlas")
        .task(id: store.trips.map { TripRevision(id: $0.id, start: $0.startAddress, end: $0.endAddress) }) { await load() }
    }

    /// What the map is showing: totals for routes, or the scale the heatmap is drawn with.
    private var legend: some View {
        let stacked = typeSize.isAccessibilitySize
        let figures = stacked
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 14))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 10))
        return InstrumentSurface {
            if layer == .heat {
                VStack(alignment: .leading, spacing: 10) {
                    InstrumentHeader(title: "Trip density")
                    // The same ramp the heat overlay is drawn with.
                    Capsule()
                        .fill(LinearGradient(colors: [Color(red: 1, green: 0.70, blue: 0.10),
                                                      Color(red: 1, green: 0.27, blue: 0.10)],
                                             startPoint: .leading, endPoint: .trailing))
                        .frame(height: 8)
                        .accessibilityHidden(true)
                    HStack {
                        Text("Fewer trips")
                        Spacer(minLength: 8)
                        Text("More trips")
                    }
                    .font(CockpitType.label)
                    .foregroundStyle(palette.inkSoft)
                    .accessibilityHidden(true)
                    Label("Warmer areas have more recorded trips", systemImage: "flame")
                        .font(.footnote)
                        .foregroundStyle(palette.inkSoft)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                figures {
                    InstrumentReadout(title: "Routes on the map", value: routes.count.formatted())
                    InstrumentReadout(title: "Frequent places", value: places.count.formatted())
                }
            }
        }
    }

    private func frequentPlaces(onPick: @escaping (Place) -> Void) -> some View {
        InstrumentSurface {
            VStack(alignment: .leading, spacing: 10) {
                InstrumentHeader(title: "Frequent places")
                if places.isEmpty {
                    Text("Places show up after two trips start, end or stop nearby.")
                        .font(.subheadline)
                        .foregroundStyle(palette.inkSoft)
                        .fixedSize(horizontal: false, vertical: true)
                }
                ForEach(places) { place in
                    InstrumentRule()
                    Button {
                        onPick(place)
                    } label: {
                        HStack(alignment: .center, spacing: 12) {
                            Image(systemName: selectedPlace == place.id ? "mappin.circle.fill" : "mappin")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(selectedPlace == place.id ? palette.signal : palette.ink)
                                .frame(width: 38, height: 38)
                                .background(palette.well, in: Circle())
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(place.address ?? coordinateLabel(latitude: place.coordinate.latitude,
                                                                      longitude: place.coordinate.longitude))
                                    .font(.subheadline.weight(.semibold)).foregroundStyle(palette.ink)
                                    .multilineTextAlignment(.leading)
                                Text("\(place.trips.count) trips")
                                    .font(CockpitType.unit(.caption)).foregroundStyle(palette.inkSoft)
                            }
                            Spacer(minLength: 0)
                            Image(systemName: "scope")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(palette.inkSoft)
                                .accessibilityHidden(true)
                        }
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityElement(children: .combine)
                    .accessibilityHint("Centers the map on this place")
                    .accessibilityAddTraits(selectedPlace == place.id ? .isSelected : [])
                }
            }
        }
    }

    private func load() async {
        do {
            let trips = try await store.mapData()
            try Task.checkCancellation()
            routes = trips.map(\.points).filter { !$0.isEmpty }
            places = nearbyPlaces(trips)
            revision = UUID()
            selectedPlace = nil
            focus = nil
            loaded = true
            error = nil
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }
    }

    private func nearbyPlaces(_ trips: [TripDetail]) -> [Place] {
        var places: [Place] = []
        // The grid narrows the search; the final comparison uses geodesic meters.
        var cells: [Cell: [Int]] = [:]
        for trip in trips {
            let stops = trip.stops.map {
                Candidate(coordinate: CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude), address: nil)
            }
            let endpoints = [trip.points.first.map { Candidate(coordinate: CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude), address: trip.summary.startAddress) },
                             trip.points.last.map { Candidate(coordinate: CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude), address: trip.summary.endAddress) }]
                .compactMap { $0 }
            for candidate in endpoints + stops {
                let coordinate = candidate.coordinate.clampedForMap
                let location = MKMapPoint(coordinate)
                let cell = Cell(location)
                var best: Int?
                var closest = 150.0
                let range = Int(ceil(MKMapPointsPerMeterAtLatitude(coordinate.latitude) * closest / Cell.size))
                let searchRadius = min(max(1, range), 8)
                for x in -searchRadius...searchRadius {
                    for y in -searchRadius...searchRadius {
                        let nearby = Cell(x: cell.x + x, y: cell.y + y)
                        for index in cells[nearby] ?? [] {
                            let distance = location.distance(to: places[index].position)
                            if distance < closest {
                                best = index
                                closest = distance
                            }
                        }
                    }
                }
                if let best {
                    places[best].trips.insert(trip.summary.id)
                    if places[best].address == nil { places[best].address = candidate.address }
                } else {
                    cells[cell, default: []].append(places.count)
                    places.append(Place(position: location, coordinate: candidate.coordinate,
                                        address: candidate.address, trips: [trip.summary.id]))
                }
            }
        }
        return Array(places.filter { $0.trips.count >= 2 }
            .sorted {
                if $0.trips.count != $1.trips.count { return $0.trips.count > $1.trips.count }
                if $0.position.x != $1.position.x { return $0.position.x < $1.position.x }
                return $0.position.y < $1.position.y
            }
            .prefix(15))
    }

    private struct TripRevision: Hashable {
        let id: UUID
        let start: String?
        let end: String?
    }

    private struct Candidate {
        let coordinate: CLLocationCoordinate2D
        let address: String?
    }

    private struct Place: Identifiable {
        let id = UUID()
        let position: MKMapPoint
        let coordinate: CLLocationCoordinate2D
        var address: String?
        var trips: Set<UUID>
    }

    private struct Cell: Hashable {
        static let size = 4_096.0
        let x: Int
        let y: Int

        init(x: Int, y: Int) {
            self.x = x
            self.y = y
        }

        init(_ point: MKMapPoint) {
            x = Int(floor(point.x / Self.size))
            y = Int(floor(point.y / Self.size))
        }
    }
}

