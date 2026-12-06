import CoreLocation
import Foundation
import MapKit
import Observation

@MainActor @Observable
final class DriveNavigation {
    private static let avoidHighwaysKey = "navigation.avoidHighways"
    private static let avoidTollsKey = "navigation.avoidTolls"

    private(set) var position: NavigationPosition?
    private(set) var results: [NavigationPlace] = []
    private(set) var routes: [DrivingRoute] = []
    private(set) var selectedRoute: DrivingRoute?
    private(set) var destination: NavigationPlace?
    private(set) var isSearching = false
    private(set) var isRouting = false
    private(set) var isNavigating = false
    private(set) var isRerouting = false
    private(set) var hasArrived = false
    private(set) var error: String?
    private(set) var nextInstruction: String?
    private(set) var nextManeuverSymbol: String?
    private(set) var distanceToManeuver: Double?
    private(set) var distanceRemaining: Double?
    private(set) var estimatedArrival: Date?

    var voiceMode: NavigationVoiceMode {
        didSet {
            if oldValue != voiceMode { speech.stop() }
            if !fixture { defaults.set(voiceMode.rawValue, forKey: "navigation.voiceMode") }
        }
    }

    var avoidHighways: Bool {
        didSet {
            guard oldValue != avoidHighways else { return }
            if !fixture { defaults.set(avoidHighways, forKey: Self.avoidHighwaysKey) }
            routePreferencesChanged()
        }
    }

    var avoidTolls: Bool {
        didSet {
            guard oldValue != avoidTolls else { return }
            if !fixture { defaults.set(avoidTolls, forKey: Self.avoidTollsKey) }
            routePreferencesChanged()
        }
    }

    var isSpeedLimitLookupEnabled: Bool {
        get { live.isSpeedLimitLookupEnabled }
        set { live.setSpeedLimitLookupEnabled(newValue) }
    }

    var isLiveAlertsEnabled: Bool {
        get { live.isLiveAlertsEnabled }
        set { live.setLiveAlertsEnabled(newValue) }
    }

    var speedLimit: PostedSpeedLimit? { live.speedLimit }
    var alerts: [NavigationAlert] { live.alerts }
    var dataStatus: String { live.dataStatus }
    var locationAuthorization: CLAuthorizationStatus { drive.authorization }
    var isPreciseLocation: Bool { drive.isPrecise }

    var mapPresentationPosition: NavigationPosition? {
        if fixture { return position }
        guard let position, let mapFreshSince, position.timestamp >= mapFreshSince else { return nil }
        if isNavigating, !isRerouting, isSpeedLimitLookupEnabled || isLiveAlertsEnabled,
           let mapAlignedPosition, mapAlignedPosition.timestamp == position.timestamp { return mapAlignedPosition }
        return position
    }

    private var mapFreshSince: Date?
    private var mapAlignedPosition: NavigationPosition?
    private var routeAvoidance: RouteAvoidance { .init(highways: avoidHighways, tolls: avoidTolls) }

    @ObservationIgnored private let drive: DriveController
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let fixture: Bool
    @ObservationIgnored private let speech = NavigationVoice()
    @ObservationIgnored private let live: NavigationLiveData
    @ObservationIgnored private var mapVisible = false
    @ObservationIgnored private var foreground = false
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var activeSearch: MKLocalSearch?
    @ObservationIgnored private var routeTask: Task<Void, Never>?
    @ObservationIgnored private var directions: MKDirections?
    @ObservationIgnored private var routeToken = UUID()
    @ObservationIgnored private var searchToken = UUID()
    @ObservationIgnored private var awaitingRouteOrigin = false
    @ObservationIgnored private var guidance = GuidanceProgress()
    @ObservationIgnored private var nextReroute = Date.distantPast
    @ObservationIgnored private var lastApproach: Double?
    @ObservationIgnored private var lastTurn: Double?
    @ObservationIgnored private var routeAdvisories: [NavigationAlert] = []
    @ObservationIgnored private var stepAdvisories: [String: NavigationAlert] = [:]

    init(drive: DriveController, defaults: UserDefaults = .standard, fixture: Bool = false) {
        self.drive = drive
        self.defaults = defaults
        self.fixture = fixture
        live = NavigationLiveData(defaults: defaults, fixture: fixture)
        voiceMode = fixture ? .guidance : NavigationVoiceMode(rawValue: defaults.string(forKey: "navigation.voiceMode") ?? "") ?? .guidance
        avoidHighways = !fixture && defaults.bool(forKey: Self.avoidHighwaysKey)
        avoidTolls = !fixture && defaults.bool(forKey: Self.avoidTollsKey)
        if fixture { position = NavigationFixture.position }
        drive.navigationFix = { [weak self] point in self?.receive(point) }
        live.speak = { [weak self] text in
            guard let self, !self.fixture, self.voiceMode != .mute, self.isNavigating || (self.mapVisible && self.foreground) else { return false }
            return self.speech.speak(text)
        }
    }

    func setMapVisible(_ visible: Bool) {
        mapVisible = visible
        if fixture && visible { position = NavigationFixture.position }
        synchronizeLocationDemand()
        refreshMapReception()
    }

    func sceneChanged(active: Bool) {
        foreground = active
        synchronizeLocationDemand()
        refreshMapReception()
    }

    func requestLocationAccess() { drive.requestLocationAccess() }

    func clearError() { error = nil }

    func search(_ query: String) {
        clearSearch()
        let query = String(query.trimmingCharacters(in: .whitespacesAndNewlines).prefix(160))
        guard query.count >= 2 else { return }
        error = nil
        if fixture {
            results = "millennium park".contains(query.lowercased()) || query.lowercased().contains("millennium") ? [NavigationFixture.place] : []
            return
        }
        isSearching = true
        let token = searchToken
        searchTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(280)) } catch { return }
            guard let self, self.searchToken == token else { return }
            let request = MKLocalSearch.Request()
            request.naturalLanguageQuery = query
            request.resultTypes = [.pointOfInterest, .address]
            if let current = self.position, self.isFresh(current) {
                request.region = MKCoordinateRegion(center: current.coordinate, latitudinalMeters: 32_000, longitudinalMeters: 32_000)
            }
            let search = MKLocalSearch(request: request)
            self.activeSearch = search
            defer {
                if self.searchToken == token {
                    self.isSearching = false
                    self.activeSearch = nil
                    self.searchTask = nil
                }
            }
            do {
                let response = try await search.start()
                guard !Task.isCancelled, self.searchToken == token else { return }
                self.results = response.mapItems.prefix(12).map(NavigationPlace.init)
            } catch {
                guard !Task.isCancelled, self.searchToken == token else { return }
                if (error as? MKError)?.code != .placemarkNotFound {
                    self.error = "Apple Maps search is unavailable. Check your connection and try again."
                }
            }
        }
    }

    func clearSearch() {
        searchToken = UUID()
        activeSearch?.cancel()
        searchTask?.cancel()
        activeSearch = nil
        searchTask = nil
        results = []
        isSearching = false
    }

    func route(to place: NavigationPlace) {
        guard !isNavigating else { return }
        clearSearch()
        destination = place
        loadRoutePreview(to: place)
    }

    func routeAvoidanceWarning(for route: DrivingRoute) -> String? { routeAvoidance.warning(for: route) }

    private func routePreferencesChanged() {
        if isNavigating {
            // Keep the chosen route during guidance. The next off-route fix can retry an invalidated request.
            if isRerouting {
                cancelRouteRequest()
                nextReroute = .distantPast
            }
        } else if !hasArrived, let destination {
            loadRoutePreview(to: destination)
        }
    }

    private func loadRoutePreview(to place: NavigationPlace) {
        resetRoutePreview()
        error = nil
        if fixture {
            position = NavigationFixture.position
            routes = NavigationFixture.routes
            selectedRoute = routeAvoidance.preferredRoute(in: routes)
            rebuildAdvisories()
            updateLive()
            return
        }
        guard let position, isFresh(position), position.horizontalAccuracy <= 35 else {
            awaitingRouteOrigin = true
            error = "Waiting for a precise GPS fix to start the route."
            return
        }
        requestRoute(to: place, from: position.coordinate, reroute: false)
    }

    func selectRoute(_ route: DrivingRoute) {
        guard !isNavigating, routes.contains(where: { $0.id == route.id }) else { return }
        selectedRoute = route
        rebuildAdvisories()
        updateLive()
    }

    func startNavigation() {
        guard !isNavigating, selectedRoute != nil else { return }
        if fixture { position = NavigationFixture.position }
        guard let position, isFresh(position), position.horizontalAccuracy <= 35 else {
            error = "Waiting for a precise GPS fix before starting guidance."
            return
        }
        hasArrived = false
        error = nil
        resetGuidance()
        nextReroute = .distantPast
        isNavigating = true
        synchronizeLocationDemand()
        applyPosition(position)
    }

    func endNavigation() {
        isNavigating = false
        hasArrived = false
        cancelRouteRequest()
        resetGuidance()
        speech.stop()
        synchronizeLocationDemand()
        updateLive()
    }

    func clearRoute() {
        guard !isNavigating else { return }
        destination = nil
        resetRoutePreview()
    }

    private func resetRoutePreview() {
        cancelRouteRequest()
        awaitingRouteOrigin = false
        selectedRoute = nil
        routes = []
        hasArrived = false
        resetGuidance()
        rebuildAdvisories()
        updateLive()
    }

    func addReport(_ kind: NavigationAlert.Kind) {
        guard kind == .hazard || kind == .speedCheck else { return }
        guard let position, isFresh(position), position.horizontalAccuracy <= 22 else {
            error = "A precise GPS fix is needed to save a road report."
            return
        }
        live.addReport(kind, at: position, route: selectedRoute, progress: isNavigating && guidance.isOnRoute ? guidance.progress : nil)
        updateLive()
    }

    private func synchronizeLocationDemand() {
        drive.setNavigationDemand(preview: mapVisible, active: isNavigating)
        if !isNavigating && (!mapVisible || !foreground) {
            live.suspend()
            speech.stop()
            if !fixture { position = nil }
        } else { updateLive() }
    }

    func displayPosition(at date: Date) -> NavigationPosition? {
        if fixture { return NavigationFixture.position }
        return position.flatMap { (-5...14).contains(date.timeIntervalSince($0.timestamp)) ? $0 : nil }
    }

    private func isFresh(_ position: NavigationPosition) -> Bool {
        fixture || (-5...14).contains(Date().timeIntervalSince(position.timestamp))
    }

    private func refreshMapReception() {
        guard !fixture else { return }
        guard mapVisible, foreground else { mapFreshSince = nil; return }
        let cutoff = Date().addingTimeInterval(-3)
        mapFreshSince = cutoff
        guard let latest = drive.latestPoint, latest.timestamp >= cutoff,
              position.map({ latest.timestamp > $0.timestamp }) ?? true else { return }
        receive(latest)
    }

    private func receive(_ point: TripPoint?) {
        guard !fixture, isNavigating || (mapVisible && foreground) else { return }
        guard let point else {
            position = nil
            mapAlignedPosition = nil
            live.clearPosition(advisories: routeAdvisories)
            return
        }
        let fix = NavigationPosition(point)
        guard isFresh(fix) else { return }
        applyPosition(fix)
    }

    private func applyPosition(_ fix: NavigationPosition) {
        let previous = position
        position = fix
        if awaitingRouteOrigin, let destination, mapVisible, foreground, fix.horizontalAccuracy <= 35 {
            awaitingRouteOrigin = false
            error = nil
            requestRoute(to: destination, from: fix.coordinate, reroute: false)
        }
        let projection: NavigationLine.Match?
        if isNavigating, let route = selectedRoute {
            projection = updateGuidance(on: route, with: fix, previous: previous)
        } else {
            projection = nil
        }
        let road = updateLive()
        mapAlignedPosition = RouteMapAlignment.position(fix, on: projection, independentlyMatchedRoad: road)
    }

    private func updateGuidance(on route: DrivingRoute, with fix: NavigationPosition,
                                previous: NavigationPosition?) -> NavigationLine.Match? {
        let previousProgress = guidance.isOnRoute ? guidance.progress : nil
        switch guidance.process(fix, on: route) {
        case .waiting:
            if !guidance.isOnRoute { nextInstruction = "Checking your location" }
        case .reroute:
            nextInstruction = "Recalculating route"
            if let destination, !fixture, !isRerouting, Date() >= nextReroute {
                nextReroute = Date().addingTimeInterval(30)
                requestRoute(to: destination, from: fix.coordinate, reroute: true)
            }
        case let .matched(snapshot):
            let remainingFraction = max(0, 1 - snapshot.progress / max(1, route.geometry.length))
            nextInstruction = snapshot.next.instruction
            nextManeuverSymbol = snapshot.next.symbol
            distanceToManeuver = snapshot.distanceToNext
            distanceRemaining = route.distance * remainingFraction
            estimatedArrival = Date().addingTimeInterval(route.expectedTravelTime * remainingFraction)
            if snapshot.arrived {
                endNavigation()
                hasArrived = true
                if !fixture && voiceMode == .guidance { speech.speak("You have arrived.") }
                return nil
            }
            speakGuidance(snapshot, speed: fix.speedMPS)
            return RouteMapAlignment.candidate(for: snapshot, position: fix, previous: previous, previousProgress: previousProgress)
        }
        return nil
    }

    private func speakGuidance(_ snapshot: GuidanceProgress.Snapshot, speed: Double) {
        guard !fixture, voiceMode == .guidance else { return }
        let immediate = min(135, max(27, speed * 4.5))
        let early = min(520, max(125, speed * 15))
        let meters = snapshot.next.meters
        if snapshot.distanceToNext <= immediate, lastTurn != meters {
            if speech.speak(snapshot.next.instruction) { lastTurn = meters; lastApproach = meters }
        } else if snapshot.distanceToNext <= early, lastApproach != meters {
            let distance = spokenDistance(snapshot.distanceToNext)
            if speech.speak("In \(distance), \(snapshot.next.instruction)") { lastApproach = meters }
        }
    }

    private func spokenDistance(_ meters: Double) -> String {
        if meters >= 260 { return "\((meters / 1609.344).formatted(.number.precision(.fractionLength(1)))) miles" }
        return "\(max(50, Int((meters / 15.24).rounded()) * 50)) feet"
    }

    @discardableResult
    private func updateLive() -> RoadMatch? {
        var advisories = routeAdvisories
        if isNavigating, let route = selectedRoute, guidance.isOnRoute {
            for maneuver in route.maneuvers where maneuver.meters >= guidance.progress && maneuver.meters - guidance.progress <= 850 {
                guard let notice = maneuver.notice, !notice.isEmpty, !advisories.contains(where: { $0.title == notice }) else { continue }
                if stepAdvisories[notice] == nil {
                    stepAdvisories[notice] = NavigationAlert(kind: .advisory, title: notice, detail: "Along your route",
                        coordinate: route.geometry.coordinate(at: maneuver.meters), source: "Apple Maps")
                }
                if let alert = stepAdvisories[notice] { advisories.append(alert) }
            }
        }
        let active = isNavigating || (mapVisible && foreground)
        let fresh = position.flatMap { isFresh($0) ? $0 : nil }
        return live.update(position: active ? fresh : nil, route: isNavigating ? selectedRoute : nil,
                           progress: isNavigating && guidance.isOnRoute ? guidance.progress : nil, advisories: advisories)
    }

    private func rebuildAdvisories() {
        stepAdvisories = [:]
        routeAdvisories = (selectedRoute?.notices ?? []).prefix(10).map {
            NavigationAlert(kind: .advisory, title: $0, detail: "Apple Maps route notice", coordinate: nil, source: "Apple Maps")
        }
    }

    private func resetGuidance() {
        guidance = GuidanceProgress()
        mapAlignedPosition = nil
        nextInstruction = nil
        nextManeuverSymbol = nil
        distanceToManeuver = nil
        distanceRemaining = nil
        estimatedArrival = nil
        lastApproach = nil
        lastTurn = nil
    }

    private func cancelRouteRequest() {
        routeToken = UUID()
        directions?.cancel()
        routeTask?.cancel()
        directions = nil
        routeTask = nil
        isRouting = false
        isRerouting = false
    }

    private func requestRoute(to place: NavigationPlace, from coordinate: CLLocationCoordinate2D, reroute: Bool) {
        cancelRouteRequest()
        isRouting = !reroute
        isRerouting = reroute
        let token = routeToken
        let avoidance = routeAvoidance
        let request = MKDirections.Request()
        request.source = MKMapItem(placemark: MKPlacemark(coordinate: coordinate))
        request.destination = place.mapItem
        request.transportType = .automobile
        avoidance.configure(request, reroute: reroute)
        request.departureDate = Date()
        let directions = MKDirections(request: request)
        self.directions = directions
        routeTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.routeToken == token {
                    self.isRouting = false
                    self.isRerouting = false
                    self.directions = nil
                    self.routeTask = nil
                }
            }
            do {
                let response = try await directions.calculate()
                guard !Task.isCancelled, self.routeToken == token else { return }
                let candidates = response.routes.prefix(avoidance.isRequested ? response.routes.count : 3)
                let available = candidates.map(DrivingRoute.init).filter { $0.geometry.length > 0 }
                guard let best = avoidance.preferredRoute(in: available) else {
                    self.error = reroute ? "A new route is unavailable. Guidance will retry." : "Apple Maps found no driving route to this destination."
                    return
                }
                self.error = nil
                let preview = available.prefix(3)
                self.routes = preview.contains { $0.id == best.id } ? Array(preview) : Array(preview.prefix(2)) + [best]
                self.selectedRoute = best
                self.resetGuidance()
                self.rebuildAdvisories()
                if reroute, let fix = self.position, self.isFresh(fix) { self.applyPosition(fix) }
                else { self.updateLive() }
            } catch {
                guard !Task.isCancelled, self.routeToken == token else { return }
                self.error = reroute ? "Could not reroute. Guidance will retry when Apple Maps is available." : "Could not load directions from Apple Maps. Check your connection and retry."
            }
        }
    }
}

