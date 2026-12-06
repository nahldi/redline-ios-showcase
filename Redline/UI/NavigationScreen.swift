import CoreLocation
import MapKit
import SwiftUI

// The Map tab. The map is the screen. One slim row floats at the top (search, or the next
// turn), a small speed readout and a recentre key float at the bottom, and everything
// secondary lives in the More menu. A panel docks under the map only while a route is being
// chosen or driven. Floating controls stay out of the map's bottom strip, where MapKit draws
// the Apple Maps mark and the Legal link.

struct NavigationScreen: View {
    @Environment(DriveNavigation.self) private var navigation
    @Environment(DriveController.self) private var drive
    @Environment(\.openURL) private var openURL
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.cockpit) private var palette
    @AppStorage("navigation.map.style") private var style: RouteMapStyle = .standard
    @AppStorage("navigation.map.pitch") private var pitch = 54.0
    @AppStorage("navigation.map.traffic") private var showsTraffic = true
    @State private var modal: Modal?
    @State private var cameraMode: NavigationCameraMode = .follow
    @State private var cameraRequest = UUID()
    @State private var northRequest: UUID?
    @State private var bearing = 0.0
    @State private var confirmingEnd = false
    @State private var showsRouteOptions = false
    var showDashboard: () -> Void

    private var guiding: Bool { navigation.isNavigating || navigation.hasArrived }
    private var previewing: Bool { navigation.destination != nil && !guiding }
    private var docked: Bool { guiding || previewing }

    /// The next turn always uses the night face, so it reads the same over any map style.
    private var night: CockpitPalette { CockpitPalette(scheme: .dark, contrast: contrast) }

    var body: some View {
        GeometryReader { geometry in
            VStack(spacing: 0) {
                mapSection
                    .frame(maxHeight: .infinity)

                if docked {
                    Group {
                        if typeSize.isAccessibilitySize {
                            ScrollView { dock }
                                .frame(maxHeight: max(160, geometry.size.height * 0.47))
                        } else {
                            dock.fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .background(palette.surface)
                    .overlay(alignment: .top) {
                        Rectangle()
                            .fill(palette.hairline)
                            .frame(height: 1)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
            }
        }
        .background(palette.surface)
        .modifier(TabBarBacking())
        .onChange(of: navigation.selectedRoute?.id) { _, id in
            if !navigation.isNavigating { setCamera(id == nil ? .follow : .overview) }
        }
        .onChange(of: navigation.isNavigating) { _, navigating in
            setCamera(navigating || navigation.selectedRoute == nil ? .follow : .overview)
        }
        .sheet(item: $modal) { sheet in
            switch sheet {
            case .search:
                DestinationSearchSheet()
            case .layers:
                mapLayers
            case .coverage:
                NavigationCoverageSheet()
            case .reports:
                NavigationReportSheet()
            case .alerts:
                NavigationAlertsSheet(selected: nil)
            case .alert(let alert):
                NavigationAlertsSheet(selected: alert)
            }
        }
        .alert("Navigation", isPresented: Binding(
            get: { navigation.error != nil && modal?.id != "search" && !navigation.isNavigating },
            set: { if !$0 { navigation.clearError() } }
        )) {
            Button("OK", action: navigation.clearError)
        } message: {
            Text(navigation.error ?? "")
        }
        .confirmationDialog("End navigation?", isPresented: $confirmingEnd, titleVisibility: .visible) {
            Button("End navigation", role: .destructive, action: endNavigation)
        }
    }

    // MARK: Map

    private var mapSection: some View {
        // The map runs under the status bar, and under the tab bar while nothing is docked.
        // MapKit keeps the Apple Maps mark and the Legal link inside the safe area.
        let bleed: Edge.Set = docked ? .top : [.top, .bottom]
        return ZStack {
            mapCanvas
                .ignoresSafeArea(.container, edges: bleed)

            // Keeps the clock and status icons readable over any map style.
            VStack(spacing: 0) {
                Color.clear
                    .frame(height: 0)
                    .background(.ultraThinMaterial)
                Spacer(minLength: 0)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 6) {
                topZone
                if let first = navigation.alerts.first { alertPill(first) }
                Spacer(minLength: 0)
                bottomZone
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
        }
    }

    private var mapCanvas: some View {
        NavigationMapSurface(
            position: navigation.mapPresentationPosition,
            routes: visibleRoutes,
            selectedRouteID: navigation.selectedRoute?.id,
            destination: navigation.destination?.mapItem.placemark.coordinate,
            alerts: navigation.alerts,
            style: style,
            showsTraffic: showsTraffic,
            pitch: pitch,
            guiding: navigation.isNavigating,
            cameraMode: cameraMode,
            cameraRequest: cameraRequest,
            northRequest: northRequest,
            onBrowse: {
                if cameraMode != .browse { cameraMode = .browse }
            },
            onBearing: { bearing = $0 },
            onPickRoute: navigation.selectRoute,
            onPickAlert: { modal = .alert($0) }
        )
        .accessibilityIdentifier("navigation.map")
    }

    private var visibleRoutes: [DrivingRoute] {
        if navigation.isNavigating, let selected = navigation.selectedRoute { return [selected] }
        return navigation.routes
    }

    // MARK: Top zone

    /// One slim row: search while browsing, the next turn while guiding. More sits at its end.
    @ViewBuilder
    private var topZone: some View {
        if guiding {
            // The menu sits outside the timeline so a refresh cannot close it while it is open.
            TimelineView(.periodic(from: .now, by: 2)) { context in
                maneuverBanner(hasFix: navigation.displayPosition(at: context.date) != nil)
            }
            .overlay(alignment: .trailing) {
                moreMenu(ink: night.ink)
                    .background(night.well, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                    .padding(.trailing, 9)
            }
        } else {
            HStack(spacing: 8) {
                searchControl
                moreMenu(ink: palette.ink)
                    .floatingSurface(cornerRadius: 22)
            }
        }
    }

    private var searchControl: some View {
        Button { modal = .search } label: {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(palette.signal)
                Text(navigation.destination == nil ? "Search for a destination" : "Change destination")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(palette.ink)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 15)
            .frame(minHeight: 44)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .floatingSurface(cornerRadius: 22)
        .accessibilityIdentifier("navigation.search")
    }

    /// Everything that is not needed at a glance: Dashboard, recording, reports, alerts, voice
    /// and the map's own settings.
    private func moreMenu(ink: Color) -> some View {
        Menu {
            Button(action: showDashboard) {
                Label("Dashboard", systemImage: "speedometer")
            }
            Button(action: record) {
                Label(drive.isRecording ? "End recording" : "Record trip",
                      systemImage: drive.isRecording ? "stop.fill" : "record.circle")
            }
            Button { modal = .reports } label: {
                Label("Report", systemImage: "exclamationmark.bubble")
            }
            Button { modal = .alerts } label: {
                Label("Alerts", systemImage: "exclamationmark.shield")
            }
            Picker(selection: Binding(get: { navigation.voiceMode }, set: { navigation.voiceMode = $0 })) {
                ForEach(NavigationVoiceMode.allCases) { mode in
                    Label(mode.title, systemImage: mode.symbol).tag(mode)
                }
            } label: {
                Label("Voice", systemImage: navigation.voiceMode.symbol)
            }
            .pickerStyle(.menu)

            Divider()

            Toggle(isOn: Binding(get: { tilted }, set: { _ in togglePitch() })) {
                Label("3D map", systemImage: "view.3d")
            }
            Button(action: faceNorth) {
                Label("North up", systemImage: "location.north.line")
            }
            Button { modal = .layers } label: {
                Label("Map options", systemImage: "square.3.layers.3d")
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.body.weight(.bold))
                .foregroundStyle(ink)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("More")
        .accessibilityIdentifier("navigation.more")
    }

    /// Next manoeuvre. The symbol tile is red only while there is an instruction to act on.
    /// The trailing gap is where the More key is laid over the banner.
    private func maneuverBanner(hasFix: Bool) -> some View {
        let night = self.night
        let actionable = !navigation.isRerouting && (navigation.hasArrived || hasFix)
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        return HStack(alignment: .center, spacing: 11) {
            Group {
                if navigation.isRerouting {
                    ProgressView().tint(.white)
                } else {
                    Image(systemName: maneuverSymbol(hasFix: hasFix))
                        .font(.system(size: 23, weight: .bold))
                }
            }
            .foregroundStyle(actionable ? night.onSignal : night.inkSoft)
            .frame(width: 44, height: 44)
            .background(actionable ? night.signalFill : night.well,
                        in: RoundedRectangle(cornerRadius: 13, style: .continuous))
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 1) {
                if let distance = navigation.distanceToManeuver,
                   !navigation.isRerouting, !navigation.hasArrived, hasFix {
                    Text(NavigationFormat.distance(distance))
                        .font(.system(.headline, design: .monospaced, weight: .bold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
                Text(instruction(hasFix: hasFix))
                    .font(.headline)
                    .accessibilityIdentifier("navigation.maneuver")
                    .fixedSize(horizontal: false, vertical: true)
                if let destination = navigation.destination?.title, navigation.hasArrived {
                    Text(destination).font(.subheadline).foregroundStyle(night.inkSoft)
                }
                if navigation.isNavigating, let error = navigation.error {
                    Text(error).font(.caption).foregroundStyle(night.inkSoft).lineLimit(2)
                }
            }
            Spacer(minLength: 0)
            Color.clear
                .frame(width: 44, height: 44)
                .accessibilityHidden(true)
        }
        .padding(9)
        .foregroundStyle(night.ink)
        .background(LinearGradient(colors: [night.face, night.faceEdge], startPoint: .top, endPoint: .bottom), in: shape)
        .overlay { shape.strokeBorder(Color.white.opacity(0.14), lineWidth: 1).allowsHitTesting(false) }
        .shadow(color: Color.black.opacity(0.28), radius: 12, x: 0, y: 5)
        .accessibilityElement(children: .contain)
    }

    private func instruction(hasFix: Bool) -> String {
        if navigation.hasArrived { return "You have arrived" }
        if navigation.isRerouting { return "Finding a new route" }
        if !hasFix { return "Waiting for GPS" }
        return navigation.nextInstruction ?? "Continue along the route"
    }

    private func maneuverSymbol(hasFix: Bool) -> String {
        if navigation.hasArrived { return "flag.checkered" }
        if !hasFix { return "location.slash" }
        return navigation.nextManeuverSymbol ?? "arrow.up"
    }

    /// Shown only while there is an alert. The full list and its sources open in a sheet.
    private func alertPill(_ first: NavigationAlert) -> some View {
        let more = navigation.alerts.count - 1
        return Button { modal = .alerts } label: {
            HStack(spacing: 7) {
                Image(systemName: first.kind.mapSymbol)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(palette.signal)
                Text(first.title)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(palette.ink)
                    .lineLimit(1)
                if more > 0 {
                    Text("+\(more.formatted())")
                        .font(CockpitType.unit(.caption))
                        .foregroundStyle(palette.inkSoft)
                }
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 34)
            .floatingSurface(cornerRadius: 17)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(more > 0 ? "\(first.title) and \(more.formatted()) more alerts" : first.title)
        .accessibilityHint("Shows alerts and their sources")
        .accessibilityIdentifier("navigation.alerts")
    }

    // MARK: Bottom zone

    /// Speed on the left, camera keys on the right. Both clear the Apple Maps mark and Legal.
    private var bottomZone: some View {
        HStack(alignment: .bottom, spacing: 8) {
            VStack(alignment: .leading, spacing: 8) {
                if requiresLocation { locationControl }
                speedChip
            }
            .padding(.bottom, 40)

            Spacer(minLength: 0)

            mapRail
                .padding(.bottom, 30)
        }
    }

    private var speedChip: some View {
        TimelineView(.periodic(from: .now, by: 2)) { context in
            let usable = navigation.displayPosition(at: context.date)
            HStack(alignment: .center, spacing: 9) {
                if drive.isRecording {
                    VStack(spacing: 3) {
                        StatusBeacon(active: true)
                        Text("REC")
                            .font(CockpitType.unit())
                            .foregroundStyle(palette.signal)
                            .lineLimit(1)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Recording a trip")
                }

                speedBlock(usable)

                Button { modal = .coverage } label: {
                    PostedLimitSign(limit: usable == nil ? nil : navigation.speedLimit)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("navigation.speedLimit")
            }
            .padding(.leading, 12)
            .padding(.trailing, 6)
            .padding(.vertical, 6)
            .floatingSurface(cornerRadius: 18)
        }
    }

    private func speedBlock(_ usable: NavigationPosition?) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(usable.map { TelemetryFormat.speed($0.speedMPS) } ?? TelemetryFormat.blank)
                .font(.system(.title2, design: .monospaced, weight: .semibold))
                .foregroundStyle(usable == nil ? palette.inkSoft : palette.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.64)
            Text("MPH")
                .font(CockpitType.unit())
                .foregroundStyle(palette.inkSoft)
                .lineLimit(1)
        }
        .frame(minWidth: 40, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Current speed")
        .accessibilityValue(usable.map { "\(TelemetryFormat.speed($0.speedMPS)) miles per hour" } ?? "Waiting for GPS")
        .accessibilityIdentifier("navigation.speed")
    }

    /// Camera keys. Recentre is always here. North up and the route overview appear only
    /// while they have something to do.
    private var mapRail: some View {
        let turn = abs(bearing.truncatingRemainder(dividingBy: 360))
        let offNorth = min(turn, 360 - turn) >= 2
        return VStack(spacing: 2) {
            if offNorth && cameraMode != .follow {
                MapRailButton(label: "North up", id: "navigation.compass", symbol: "location.north.line",
                              rotation: -bearing, action: faceNorth)
            }

            if navigation.selectedRoute != nil {
                MapRailButton(label: cameraMode == .overview ? "Follow route" : "Route overview",
                              id: "navigation.overview", symbol: "point.topleft.down.to.point.bottomright.curvepath",
                              tone: cameraMode == .overview ? .lit : .idle) {
                    setCamera(cameraMode == .overview ? .follow : .overview)
                }
            }

            // Recentre calls for attention once the driver has dragged the camera off the car.
            MapRailButton(label: "Follow my location", id: "navigation.follow",
                          symbol: cameraMode == .follow ? "location.fill" : "location",
                          tone: cameraMode == .follow ? .lit : (cameraMode == .browse ? .call : .idle),
                          value: cameraMode == .follow ? "Following" : "Not following") {
                if navigation.locationAuthorization == .notDetermined { navigation.requestLocationAccess() }
                setCamera(.follow)
            }
        }
        .padding(3)
        .floatingSurface(cornerRadius: 17)
        .accessibilityElement(children: .contain)
    }

    private var requiresLocation: Bool {
        switch navigation.locationAuthorization {
        case .authorizedWhenInUse, .authorizedAlways: !navigation.isPreciseLocation
        default: true
        }
    }

    private var locationControl: some View {
        let title: String = switch navigation.locationAuthorization {
        case .notDetermined: "Enable live location"
        case .authorizedWhenInUse, .authorizedAlways: "Turn on Precise Location"
        default: "Open location settings"
        }
        return Button {
            if navigation.locationAuthorization == .notDetermined {
                navigation.requestLocationAccess()
            } else if let url = URL(string: UIApplication.openSettingsURLString) {
                openURL(url)
            }
        } label: {
            Label(title, systemImage: "location.slash")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(palette.ink)
                .padding(.horizontal, 13)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .floatingSurface(cornerRadius: 22)
        .accessibilityIdentifier("navigation.permission")
    }

    // MARK: Dock

    @ViewBuilder
    private var dock: some View {
        if guiding {
            guidanceBar
        } else if let destination = navigation.destination {
            routePreview(destination)
        }
    }

    /// One row while driving a route: when and how far, voice, and End.
    private var guidanceBar: some View {
        let stacked = typeSize.isAccessibilitySize
        let rows = stacked
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 10))
        return rows {
            TimelineView(.periodic(from: .now, by: 2)) { context in
                arrivalMetrics(hasFix: navigation.displayPosition(at: context.date) != nil)
            }
            HStack(spacing: 8) {
                voiceControl
                endControl
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Arrival time and distance left. Side by side when both fit, otherwise two rows.
    /// The values shrink before they clip.
    private func arrivalMetrics(hasFix: Bool) -> some View {
        Group {
            if navigation.hasArrived {
                arrival(hasFix: hasFix)
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 14) {
                        arrival(hasFix: hasFix)
                        remaining(hasFix: hasFix)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        arrival(hasFix: hasFix)
                        remaining(hasFix: hasFix)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func arrival(hasFix: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Arrival").font(.caption2.weight(.medium)).foregroundStyle(palette.inkSoft).lineLimit(1)
            if navigation.hasArrived {
                Label("Arrived", systemImage: "checkmark.circle.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(palette.ink)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
            } else if navigation.isRerouting || (navigation.isNavigating && !hasFix) {
                Text("Updating").font(.subheadline.weight(.semibold)).foregroundStyle(palette.ink)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
            } else if let date = navigation.estimatedArrival {
                Text(date, format: .dateTime.hour().minute())
                    .font(CockpitType.value(.headline))
                    .foregroundStyle(palette.ink)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
            } else {
                Text(TelemetryFormat.blank).font(CockpitType.value(.headline)).foregroundStyle(palette.inkSoft)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("navigation.arrival")
    }

    private func remaining(hasFix: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Remaining").font(.caption2.weight(.medium)).foregroundStyle(palette.inkSoft).lineLimit(1)
            Text(navigation.isRerouting || !hasFix
                 ? TelemetryFormat.blank : (navigation.distanceRemaining.map(NavigationFormat.distance) ?? TelemetryFormat.blank))
                .font(CockpitType.value(.headline))
                .foregroundStyle(palette.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
        }
        .accessibilityElement(children: .combine)
    }

    private var voiceControl: some View {
        Menu {
            ForEach(NavigationVoiceMode.allCases) { mode in
                Button { navigation.voiceMode = mode } label: {
                    Label(mode.title, systemImage: mode == navigation.voiceMode ? "checkmark" : mode.symbol)
                }
            }
        } label: {
            Image(systemName: navigation.voiceMode.symbol)
                .font(.body.weight(.semibold))
                .foregroundStyle(palette.ink)
                .frame(width: 48, height: 48)
                .background(palette.well, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Voice mode")
        .accessibilityValue(navigation.voiceMode.title)
        .accessibilityIdentifier("navigation.voice")
    }

    private var endControl: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        return Button {
            if navigation.hasArrived { endNavigation() }
            else { confirmingEnd = true }
        } label: {
            Label("End", systemImage: "stop.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(palette.signal)
                .padding(.horizontal, 16)
                .frame(minHeight: 48)
                .background(palette.well, in: shape)
                .overlay {
                    shape
                        .strokeBorder(palette.signal.opacity(0.6), lineWidth: 1.5)
                        .allowsHitTesting(false)
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("navigation.end")
    }

    // MARK: Route preview

    private func routePreview(_ destination: NavigationPlace) -> some View {
        let stacked = typeSize.isAccessibilitySize
        let actions = stacked
            ? AnyLayout(VStackLayout(spacing: 8))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 8))
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(destination.title)
                        .font(.headline)
                        .foregroundStyle(palette.ink)
                        .lineLimit(2)
                        .accessibilityAddTraits(.isHeader)
                    if !destination.subtitle.isEmpty {
                        Text(destination.subtitle).font(.caption).foregroundStyle(palette.inkSoft).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                Button {
                    navigation.clearRoute()
                    setCamera(.follow)
                } label: {
                    Label("Clear destination", systemImage: "xmark")
                        .labelStyle(.iconOnly)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(palette.inkSoft)
                        .frame(width: 44, height: 44)
                        .background(palette.well, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("navigation.clearRoute")
            }

            if navigation.isRouting {
                ProgressView("Finding routes")
                    .foregroundStyle(palette.inkSoft)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            } else if navigation.routes.isEmpty {
                Button { navigation.route(to: destination) } label: {
                    Label("Try directions again", systemImage: "arrow.clockwise")
                }
                .buttonStyle(CockpitButtonStyle(role: .quiet))
            } else {
                ScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        ForEach(navigation.routes) { route in
                            routeButton(route)
                        }
                    }
                    .padding(.vertical, 1)
                }
                .scrollIndicators(.hidden)

                if let selected = navigation.selectedRoute,
                   let warning = navigation.routeAvoidanceWarning(for: selected) {
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(palette.signal)
                            .accessibilityHidden(true)
                        Text(warning)
                            .foregroundStyle(palette.ink)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("navigation.routeWarning")
                    }
                    .font(.footnote.weight(.medium))
                }
            }

            // Stays in place while routes are recalculated, so both preferences can be set in a row.
            if showsRouteOptions { routeOptions }

            actions {
                routeOptionsKey
                Button {
                    navigation.startNavigation()
                } label: {
                    Label("Start", systemImage: "location.north.fill")
                }
                .buttonStyle(CockpitButtonStyle(role: .engage))
                .frame(maxWidth: stacked ? .infinity : 136)
                .disabled(navigation.selectedRoute == nil || navigation.isRouting)
                .accessibilityLabel("Start guidance")
                .accessibilityIdentifier("navigation.start")
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 10)
        .padding(.bottom, 10)
        .frame(maxWidth: .infinity)
    }

    private func routeButton(_ route: DrivingRoute) -> some View {
        let selected = route.id == navigation.selectedRoute?.id
        let warning = navigation.routeAvoidanceWarning(for: route)
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        let summary = "\(route.name), \(TelemetryFormat.duration(route.expectedTravelTime)), \(TelemetryFormat.distance(route.distance)) miles"
        return Button { navigation.selectRoute(route) } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(selected ? palette.signal : palette.inkFaint)
                    Text(TelemetryFormat.duration(route.expectedTravelTime))
                        .font(CockpitType.value(.subheadline))
                        .foregroundStyle(palette.ink)
                }
                Text(route.name).font(.caption.weight(.medium)).foregroundStyle(palette.ink).lineLimit(1)
                HStack(spacing: 5) {
                    Text("\(TelemetryFormat.distance(route.distance)) mi")
                        .font(CockpitType.unit())
                        .foregroundStyle(palette.inkSoft)
                    if warning != nil {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption2)
                            .foregroundStyle(palette.signal)
                    }
                }
            }
            .frame(minWidth: 124, minHeight: 50, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(selected ? palette.face : palette.well, in: shape)
            .overlay {
                shape
                    .strokeBorder(selected ? palette.signal : palette.hairline, lineWidth: selected ? 2 : 1)
                    .allowsHitTesting(false)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(warning.map { "\(summary). \($0)" } ?? summary)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("navigation.route.\(route.name)")
    }

    private var avoidanceSummary: String {
        switch (navigation.avoidHighways, navigation.avoidTolls) {
        case (true, true): "Avoid highways, tolls"
        case (true, false): "Avoid highways"
        case (false, true): "Avoid tolls"
        case (false, false): "No preferences"
        }
    }

    /// Opens the two route preferences. It shows what is set, so the panel can stay closed.
    private var routeOptionsKey: some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        let active = navigation.avoidHighways || navigation.avoidTolls
        return Button {
            withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) { showsRouteOptions.toggle() }
        } label: {
            HStack(spacing: 9) {
                Image(systemName: "slider.horizontal.3")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(active ? palette.signal : palette.ink)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Route options")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(palette.ink)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Text(avoidanceSummary)
                        .font(.caption)
                        .foregroundStyle(palette.inkSoft)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.up")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(palette.inkSoft)
                    .rotationEffect(.degrees(showsRouteOptions ? 180 : 0))
            }
            .padding(.horizontal, 13)
            .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
            .background(palette.well, in: shape)
            .overlay {
                shape
                    .strokeBorder(active ? palette.signal.opacity(0.6) : palette.hairline, lineWidth: 1)
                    .allowsHitTesting(false)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Route options")
        .accessibilityValue("\(avoidanceSummary), \(showsRouteOptions ? "expanded" : "collapsed")")
        .accessibilityIdentifier("navigation.routeOptions")
    }

    /// Saved preferences. Changing one asks Apple Maps for new directions.
    private var routeOptions: some View {
        VStack(alignment: .leading, spacing: 0) {
            Toggle("Avoid highways", isOn: Binding(get: { navigation.avoidHighways },
                                                   set: { navigation.avoidHighways = $0 }))
                .frame(minHeight: 44)
                .accessibilityIdentifier("navigation.avoidHighways")
            InstrumentRule()
            Toggle("Avoid tolls", isOn: Binding(get: { navigation.avoidTolls },
                                                set: { navigation.avoidTolls = $0 }))
                .frame(minHeight: 44)
                .accessibilityIdentifier("navigation.avoidTolls")
            Text("These are preferences. A route can still include a highway or toll road when Apple Maps finds no other way.")
                .font(.caption)
                .foregroundStyle(palette.inkSoft)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 4)
                .padding(.bottom, 6)
        }
        .font(.subheadline.weight(.medium))
        .foregroundStyle(palette.ink)
        .padding(.horizontal, 13)
        .padding(.vertical, 2)
        .background(palette.well, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    // MARK: Map options

    private var mapLayers: some View {
        NavigationSheet(title: "Map options") {
            CockpitPage {
                InstrumentSurface {
                    VStack(alignment: .leading, spacing: 14) {
                        InstrumentHeader(title: "Map style")
                        HStack(spacing: 10) {
                            ForEach(RouteMapStyle.allCases) { option in
                                styleTile(option)
                            }
                        }
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("navigation.mapStyle")
                    }
                }

                InstrumentSurface {
                    VStack(alignment: .leading, spacing: 12) {
                        InstrumentHeader(title: "Pitch", detail: pitch == 0 ? "2D" : "\(Int(pitch))° 3D")
                        Slider(value: Binding(
                            get: { pitch },
                            set: { value in
                                if cameraMode == .overview { cameraMode = .browse }
                                pitch = value
                            }
                        ), in: 0...70, step: 1)
                        .tint(palette.signal)
                        .accessibilityLabel("Map pitch")
                        .accessibilityValue("\(pitch.formatted()) degrees")
                        InstrumentRule()
                        Toggle("Apple Maps traffic", isOn: $showsTraffic)
                            .foregroundStyle(palette.ink)
                    }
                }

                Button { modal = .coverage } label: {
                    Label("Sources and coverage", systemImage: "info.circle")
                }
                .buttonStyle(CockpitButtonStyle(role: .quiet))
            }
        }
    }

    private func styleTile(_ option: RouteMapStyle) -> some View {
        let selected = style == option
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        return Button { style = option } label: {
            VStack(spacing: 8) {
                Image(systemName: option == .standard ? "map" : "globe.americas.fill")
                    .font(.title2.weight(.medium))
                Text(option.rawValue)
                    .font(.subheadline.weight(.semibold))
            }
            .foregroundStyle(selected ? palette.signal : palette.ink)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, minHeight: 88)
            .background(selected ? palette.face : palette.well, in: shape)
            .overlay {
                shape
                    .strokeBorder(selected ? palette.signal : palette.hairline, lineWidth: selected ? 2 : 1)
                    .allowsHitTesting(false)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(option.rawValue)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    // MARK: State

    private var tilted: Bool { pitch > 0 && cameraMode != .overview }

    private func togglePitch() {
        if cameraMode == .overview {
            cameraMode = .browse
            pitch = pitch == 0 ? 54 : pitch
            cameraRequest = UUID()
        } else {
            pitch = pitch == 0 ? 54 : 0
        }
    }

    private func faceNorth() {
        cameraMode = .browse
        northRequest = UUID()
    }

    private func setCamera(_ mode: NavigationCameraMode) {
        cameraMode = mode
        cameraRequest = UUID()
    }

    private func endNavigation() {
        navigation.endNavigation()
        navigation.clearRoute()
        navigation.clearError()
        setCamera(.follow)
    }

    private func record() {
        if drive.isRecording { drive.stopTrip() } else { drive.startManualTrip() }
    }

    private enum Modal: Identifiable {
        case search, layers, coverage, reports, alerts, alert(NavigationAlert)

        var id: String {
            switch self {
            case .search: "search"
            case .layers: "layers"
            case .coverage: "coverage"
            case .reports: "reports"
            case .alerts: "alerts"
            case .alert(let alert): alert.id.uuidString
            }
        }
    }
}

/// Before iOS 26 the tab bar is a solid bar. It needs its backing while the map runs under it.
private struct TabBarBacking: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            content
        } else {
            content.toolbarBackground(.visible, for: .tabBar)
        }
    }
}

/// One key on the map rail. `lit` marks an active mode, `call` asks to be pressed.
private struct MapRailButton: View {
    enum Tone { case idle, lit, call }

    let label: String
    let id: String
    let symbol: String
    var tone: Tone = .idle
    var rotation = 0.0
    /// Spoken state, such as Following.
    var value: String? = nil
    var action: () -> Void
    @Environment(\.cockpit) private var palette

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.body.weight(.semibold))
                .rotationEffect(.degrees(rotation))
                .foregroundStyle(foreground)
                .frame(width: 44, height: 44)
                .background(fill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityValue(value ?? "")
        .accessibilityIdentifier(id)
    }

    private var foreground: Color {
        switch tone {
        case .idle: palette.ink
        case .lit: palette.signal
        case .call: palette.onSignal
        }
    }

    private var fill: Color {
        switch tone {
        case .idle: Color.clear
        case .lit: palette.well
        case .call: palette.signalFill
        }
    }
}

/// Roadside sign for the posted limit, sized to sit beside the speed on the map.
/// It keeps sign colours in both appearances.
private struct PostedLimitSign: View {
    let limit: PostedSpeedLimit?

    private var reference: Bool { limit?.isInventoryReference == true }

    var body: some View {
        VStack(spacing: 0) {
            Text(reference ? "FDOT REF" : "LIMIT").font(.system(size: 8, weight: .black)).tracking(0.5)
            Text(limit?.mph.formatted() ?? TelemetryFormat.blank).font(.system(size: 21, weight: .bold, design: .monospaced))
        }
        .foregroundStyle(.black)
        .frame(minWidth: 46, minHeight: 46)
        .background(reference ? Color(red: 1, green: 0.88, blue: 0.63) : .white, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(.black.opacity(0.85), lineWidth: 2)
                .padding(3)
        }
        .overlay {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(.black.opacity(0.18), lineWidth: 1)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(reference ? "Florida DOT inventory reference speed" : "Posted speed limit")
        .accessibilityValue(limit.map { "\($0.mph) miles per hour" } ?? "Unavailable")
        .accessibilityHint("Opens road data sources and settings")
    }
}

enum NavigationFormat {
    static func distance(_ meters: Double) -> String {
        if meters < 245 { return "\(TelemetryFormat.feet(meters)) ft" }
        return "\(TelemetryFormat.distance(meters)) mi"
    }
}

extension NavigationVoiceMode {
    var symbol: String {
        switch self {
        case .guidance: "speaker.wave.2.fill"
        case .alertsOnly: "speaker.wave.1.fill"
        case .mute: "speaker.slash.fill"
        }
    }
}

