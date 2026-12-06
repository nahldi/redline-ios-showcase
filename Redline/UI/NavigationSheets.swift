import SwiftUI

struct NavigationSheet<Content: View>: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.cockpit) private var palette
    let title: String
    @ViewBuilder var content: Content

    var body: some View {
        NavigationStack {
            content
                .background(palette.backdrop)
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                            .accessibilityIdentifier("navigation.sheetDone")
                    }
                }
        }
        .presentationDragIndicator(.visible)
    }
}

struct DestinationSearchSheet: View {
    @Environment(DriveNavigation.self) private var navigation
    @Environment(\.dismiss) private var dismiss
    @Environment(\.cockpit) private var palette
    @FocusState private var editing: Bool
    @State private var query = ""
    @State private var choseDestination = false

    private var cleanQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationSheet(title: "Destination") {
            VStack(spacing: 0) {
                searchField
                    .padding(.horizontal, 14)
                    .padding(.top, 12)
                    .padding(.bottom, 10)

                if navigation.results.isEmpty {
                    if navigation.isSearching {
                        ProgressView("Searching Apple Maps")
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                            .padding(20)
                    } else if let error = navigation.error {
                        ContentUnavailableView {
                            Label("Search unavailable", systemImage: "wifi.slash")
                        } description: {
                            Text(error)
                        } actions: {
                            Button("Try again") { navigation.search(cleanQuery) }
                        }
                    } else if cleanQuery.count < 2 {
                        emptyState("Find a place", symbol: "map", detail: "Search for a street address, city or place name.")
                    } else {
                        emptyState("No matches", symbol: "magnifyingglass", detail: "Try a nearby town, a landmark or the full address.")
                    }
                } else {
                    Text("Results from Apple Maps")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(palette.inkSoft)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 20)
                        .padding(.bottom, 4)

                    List(navigation.results) { place in
                        Button {
                            choseDestination = true
                            navigation.route(to: place)
                            dismiss()
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "mappin")
                                    .font(.body.weight(.semibold))
                                    .foregroundStyle(palette.signal)
                                    .frame(width: 38, height: 38)
                                    .background(palette.well, in: Circle())
                                    .accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(place.title).font(.headline).foregroundStyle(palette.ink)
                                    if !place.subtitle.isEmpty {
                                        Text(place.subtitle).font(.subheadline).foregroundStyle(palette.inkSoft)
                                    }
                                }
                                Spacer(minLength: 0)
                                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(palette.inkFaint)
                            }
                            .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(Color.clear)
                        .listRowSeparatorTint(palette.hairline)
                        .accessibilityIdentifier("navigation.destination.\(place.title)")
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                    .scrollDismissesKeyboard(.interactively)
                }
            }
            .background(palette.backdrop)
            .onChange(of: query) {
                if cleanQuery.count >= 2 {
                    navigation.search(cleanQuery)
                } else {
                    navigation.clearSearch()
                    navigation.clearError()
                }
            }
            .onAppear {
                navigation.clearError()
                editing = true
            }
            .onDisappear {
                navigation.clearSearch()
                if !choseDestination { navigation.clearError() }
            }
        }
    }

    private var searchField: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        return HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.body.weight(.semibold))
                .foregroundStyle(palette.signal)
                .accessibilityHidden(true)
            TextField("Address or place", text: $query)
                .focused($editing)
                .submitLabel(.search)
                .onSubmit { editing = false }
                .foregroundStyle(palette.ink)
                .accessibilityIdentifier("navigation.searchField")
            if !query.isEmpty {
                Button { query = "" } label: {
                    Label("Clear search", systemImage: "xmark.circle.fill")
                        .labelStyle(.iconOnly)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(palette.inkSoft)
            }
        }
        .padding(.leading, 15)
        .padding(.trailing, query.isEmpty ? 15 : 4)
        .frame(minHeight: 52)
        .background(palette.surface, in: shape)
        .overlay {
            shape
                .strokeBorder(editing ? palette.signal : palette.hairline, lineWidth: editing ? 1.5 : 1)
                .allowsHitTesting(false)
        }
    }

    private func emptyState(_ title: String, symbol: String, detail: String) -> some View {
        ContentUnavailableView(title, systemImage: symbol, description: Text(detail))
            .frame(maxHeight: .infinity, alignment: .top)
    }
}

struct NavigationCoverageSheet: View {
    @Environment(DriveNavigation.self) private var navigation
    @Environment(\.cockpit) private var palette

    var body: some View {
        @Bindable var model = navigation

        NavigationSheet(title: "Sources and coverage") {
            Form {
                Section("Map and directions") {
                    Text("Apple Maps provides map detail, road traffic colors, destination search and driving directions.")
                }
                .listRowBackground(palette.surface)

                Section {
                    Toggle("Look up posted speed limits", isOn: $model.isSpeedLimitLookupEnabled)
                        .accessibilityIdentifier("navigation.limitLookup")
                    LabeledContent("Posted limit", value: postedLimit)
                    if let limit = navigation.speedLimit {
                        if limit.isInventoryReference { LabeledContent("Inventory reference", value: "\(limit.mph) mph") }
                        LabeledContent("Source", value: limit.source)
                    }
                } header: {
                    Text("Speed limits")
                } footer: {
                    Text("Redline shows published numeric limits from matched roads. When OpenStreetMap is unavailable, the FDOT REF badge shows a Florida DOT inventory value for some roads. Follow the signs you see on the road.")
                }
                .listRowBackground(palette.surface)

                Section {
                    Toggle("Live road and weather alerts", isOn: $model.isLiveAlertsEnabled)
                        .accessibilityIdentifier("navigation.liveAlerts")
                    Text("Alerts may include National Weather Service warnings, state transportation agency work zones, and cameras mapped in OpenStreetMap. Your reports appear on this device only.")
                    Text(navigation.dataStatus)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } header: {
                    Text("Alerts")
                } footer: {
                    Text("Live lookups use your location. Turn them off here at any time.")
                }
                .listRowBackground(palette.surface)
            }
            .scrollContentBackground(.hidden)
        }
    }

    private var postedLimit: String {
        guard let speedLimit = navigation.speedLimit, !speedLimit.isInventoryReference else { return "Unavailable" }
        return "\(speedLimit.mph) mph"
    }
}

struct NavigationReportSheet: View {
    @Environment(DriveNavigation.self) private var navigation
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.cockpit) private var palette

    var body: some View {
        // Two large keys: quick to hit from the driving seat. They stack at very large type.
        let keys = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: 10))
            : AnyLayout(HStackLayout(spacing: 10))
        NavigationSheet(title: "Report an alert") {
            CockpitPage {
                InstrumentSurface {
                    VStack(alignment: .leading, spacing: 14) {
                        InstrumentHeader(title: "At your current location")
                        keys {
                            report(.hazard, title: "Hazard")
                            report(.speedCheck, title: "Speed check")
                        }
                        Text(navigation.position == nil
                             ? "Redline needs a GPS fix to attach a location."
                             : "Reports appear in Redline on this iPhone only.")
                            .font(.footnote)
                            .foregroundStyle(palette.inkSoft)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func report(_ kind: NavigationAlert.Kind, title: String) -> some View {
        let unavailable = navigation.position == nil
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        return Button {
            navigation.addReport(kind)
            dismiss()
        } label: {
            VStack(spacing: 10) {
                Image(systemName: kind.mapSymbol)
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(palette.signal)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.headline)
                    .foregroundStyle(palette.ink)
                    .multilineTextAlignment(.center)
            }
            .padding(.vertical, 14)
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: 104)
            .background(palette.well, in: shape)
            .overlay {
                shape
                    .strokeBorder(palette.hairline, lineWidth: 1)
                    .allowsHitTesting(false)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(unavailable)
        .opacity(unavailable ? 0.45 : 1)
        .accessibilityIdentifier(kind == .hazard ? "navigation.reportHazard" : "navigation.reportSpeedCheck")
    }
}

struct NavigationAlertsSheet: View {
    @Environment(DriveNavigation.self) private var navigation
    @Environment(\.cockpit) private var palette
    let selected: NavigationAlert?

    var body: some View {
        NavigationSheet(title: selected?.title ?? (navigation.isNavigating ? "Alerts ahead" : "Nearby alerts")) {
            if let selected {
                detail(selected)
            } else if navigation.alerts.isEmpty {
                ContentUnavailableView("No alerts available", systemImage: "exclamationmark.shield",
                                       description: Text(navigation.dataStatus))
            } else {
                List(navigation.alerts) { alert in
                    NavigationLink {
                        detail(alert).navigationTitle(alert.title).navigationBarTitleDisplayMode(.inline)
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: alert.kind.mapSymbol)
                                .font(.body.weight(.semibold))
                                .foregroundStyle(palette.signal)
                                .frame(width: 38, height: 38)
                                .background(palette.well, in: Circle())
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(alert.title).font(.headline).foregroundStyle(palette.ink)
                                Text(alert.source).font(.subheadline).foregroundStyle(palette.inkSoft)
                            }
                        }
                        .frame(minHeight: 48)
                    }
                    .listRowBackground(palette.surface)
                    .listRowSeparatorTint(palette.hairline)
                }
                .scrollContentBackground(.hidden)
            }
        }
    }

    private func detail(_ alert: NavigationAlert) -> some View {
        CockpitPage {
            InstrumentSurface {
                VStack(alignment: .leading, spacing: 12) {
                    Label {
                        Text(alert.title)
                            .foregroundStyle(palette.ink)
                    } icon: {
                        Image(systemName: alert.kind.mapSymbol)
                            .foregroundStyle(palette.signal)
                    }
                    .font(.title2.weight(.bold))
                    .accessibilityAddTraits(.isHeader)
                    if !alert.detail.isEmpty {
                        Text(alert.detail)
                            .foregroundStyle(palette.ink)
                            .textSelection(.enabled)
                    }
                    InstrumentRule()
                    LabeledContent("Source", value: alert.source).font(.subheadline)
                }
            }
        }
    }
}

