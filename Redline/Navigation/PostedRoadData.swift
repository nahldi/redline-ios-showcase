import CoreLocation
import Foundation

enum NavigationSourceError: Error {
    case unavailable
}

struct RoadMatch {
    let id: Int64?
    let limit: PostedSpeedLimit?
    let heading: Double?
    let coordinate: CLLocationCoordinate2D
}

struct PostedRoadData {
    struct Road {
        enum Source: String {
            case openStreetMap = "OpenStreetMap"
            case floridaDOT = "Florida DOT"
        }

        let id: Int64
        let tags: [String: String]
        let geometry: NavigationLine
        var source: Source = .openStreetMap

        func limit(forward: Bool?) -> PostedSpeedLimit? {
            guard tags["maxspeed:variable"] == nil, tags["maxspeed:lanes"] == nil,
                  tags["maxspeed:lanes:forward"] == nil, tags["maxspeed:lanes:backward"] == nil,
                  tags["maxspeed:conditional"] == nil else { return nil }
            let base = Self.parseLimit(tags["maxspeed"])
            func limit(in direction: String) -> Int? {
                if tags["maxspeed:\(direction):conditional"] != nil { return nil }
                if let value = tags["maxspeed:\(direction)"] { return Self.parseLimit(value) }
                return base
            }
            let forwards = limit(in: "forward")
            let backwards = limit(in: "backward")
            let posted = forward.map { $0 ? forwards : backwards } ?? (forwards == backwards ? forwards : nil)
            return posted.map { PostedSpeedLimit(mph: $0, source: source.rawValue, isInventoryReference: source == .floridaDOT) }
        }

        private static func parseLimit(_ raw: String?) -> Int? {
            guard let raw else { return nil }
            let value = raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            let pieces = value.split(whereSeparator: \.isWhitespace)
            guard let first = pieces.first, pieces.count <= 2, let number = Double(first), number.isFinite, (3...200).contains(number) else { return nil }
            if pieces.count == 1 { return Int((number / 1.609344).rounded()) }
            if pieces[1] == "mph", number <= 130 { return Int(number.rounded()) }
            if ["km/h", "kph", "kmh"].contains(String(pieces[1])) { return Int((number / 1.609344).rounded()) }
            return nil
        }
    }

    struct Camera {
        let nodeID: Int64
        let coordinate: CLLocationCoordinate2D
        let heading: Double?
        let id = UUID()
    }

    let roads: [Road]
    let cameras: [Camera]
    var isFloridaInventory: Bool { roads.first?.source == .floridaDOT }

    func match(_ coordinate: CLLocationCoordinate2D, accuracy: Double, heading: Double?) -> RoadMatch? {
        guard (0...24).contains(accuracy) else { return nil }
        var candidates: [(score: Double, id: Int64, limit: PostedSpeedLimit?, heading: Double?, coordinate: CLLocationCoordinate2D)] = []
        for road in roads {
            // The state network omits some parallel local roads. Require a closer, moving fix.
            let stateInventory = road.source == .floridaDOT
            if stateInventory && (accuracy > 7 || heading == nil) { continue }
            guard let match = road.geometry.match(coordinate, heading: heading, undirected: true),
                  match.offsetFromLine <= (stateInventory ? 5 : min(28, max(15, accuracy + 6))) else { continue }
            let angle = heading.map { NavigationLine.angle($0, match.heading) }
            let forward = angle.map { $0 < 90 }
            let deviation = angle.map { min($0, 180 - $0) } ?? 0
            guard deviation <= (stateInventory ? 18 : 36) else { continue }
            if let forward {
                let oneWay = road.tags["oneway"]
                if (oneWay == "yes" || oneWay == "1" || oneWay == "true" || (oneWay == nil && road.tags["junction"] == "roundabout")) && !forward { continue }
                if oneWay == "-1" && forward { continue }
            }
            let roadHeading = forward.map { NavigationLine.normalized(match.heading + ($0 ? 0 : 180)) }
            candidates.append((match.offsetFromLine + deviation * 0.5, road.id, road.limit(forward: forward), roadHeading, match.coordinate))
        }

        guard let best = candidates.min(by: { $0.score < $1.score }) else { return nil }
        let competitors = candidates.filter { $0.id != best.id && $0.score - best.score <= max(5, accuracy * 0.75) }
        let confirmed = competitors.allSatisfy { $0.limit == best.limit }
        return RoadMatch(id: competitors.isEmpty && !isFloridaInventory ? best.id : nil, limit: confirmed ? best.limit : nil,
                         heading: best.heading, coordinate: best.coordinate)
    }

    static func lookup(near coordinate: CLLocationCoordinate2D, allowFloridaInventory: Bool, session: URLSession) async throws -> PostedRoadData {
        // Quantized centers let nearby fixes share one answer and avoid sending their exact samples.
        let locale = Locale(identifier: "en_US_POSIX")
        let latitude = (coordinate.latitude * 1_000).rounded() / 1_000
        let longitude = (coordinate.longitude * 1_000).rounded() / 1_000
        let longitudeRadius = 0.012 / max(0.1, cos(latitude * .pi / 180))
        func value(_ coordinate: Double) -> String { String(format: "%.3f", locale: locale, coordinate) }
        let area: String
        if abs(longitude) + longitudeRadius < 180 && abs(latitude) < 85 {
            area = [latitude - 0.012, longitude - longitudeRadius, latitude + 0.012, longitude + longitudeRadius]
                .map(value).joined(separator: ",")
        } else {
            area = "around:1250,\(value(latitude)),\(value(longitude))"
        }
        let query = """
        [out:json][timeout:9][maxsize:33554432];
        (way[highway~"^(motorway|trunk|primary|secondary|tertiary|unclassified|residential|service|living_street|road|motorway_link|trunk_link|primary_link|secondary_link|tertiary_link)$"](\(area));
        node[highway=speed_camera](\(area)););
        out body geom;
        """
        func fetch(_ endpoint: String) async throws -> PostedRoadData {
            var url = URLComponents(string: endpoint)!
            url.queryItems = [URLQueryItem(name: "data", value: query)]
            let request = URLRequest(url: url.url!, timeoutInterval: 12)
            let data = try await NavigationNetwork.response(request, session: session, maxBytes: 4_000_000)
            return try parse(data)
        }
        do { return try await fetch("https://overpass-api.de/api/interpreter") }
        catch let error as URLError where error.code == .notConnectedToInternet || error.code == .cancelled { throw error }
        catch {
            try Task.checkCancellation()
            do { return try await fetch("https://overpass.private.coffee/api/interpreter") }
            catch let error as URLError where error.code == .notConnectedToInternet || error.code == .cancelled { throw error }
            catch {
                try Task.checkCancellation()
                guard allowFloridaInventory, (24.2...31.1).contains(latitude), (-87.7 ... -79.8).contains(longitude) else { throw error }
                let bounds = [longitude - longitudeRadius, latitude - 0.012, longitude + longitudeRadius, latitude + 0.012].map(value)
                return try await floridaLookup(bounds: bounds, session: session)
            }
        }
    }

    private static func floridaLookup(bounds: [String], session: URLSession) async throws -> PostedRoadData {
        guard var endpoint = URLComponents(string: "https://services1.arcgis.com/O1JpcwDW8sjYuddV/arcgis/rest/services/Maximum_Speed_Limit_TDA/FeatureServer/0/query") else {
            throw NavigationSourceError.unavailable
        }
        endpoint.queryItems = [
            URLQueryItem(name: "f", value: "json"), URLQueryItem(name: "where", value: "1=1"),
            URLQueryItem(name: "geometry", value: bounds.joined(separator: ",")),
            URLQueryItem(name: "geometryType", value: "esriGeometryEnvelope"),
            URLQueryItem(name: "inSR", value: "4326"), URLQueryItem(name: "outSR", value: "4326"),
            URLQueryItem(name: "spatialRel", value: "esriSpatialRelIntersects"),
            URLQueryItem(name: "outFields", value: "FID,SPEED,ROAD_SIDE"),
            URLQueryItem(name: "returnGeometry", value: "true"), URLQueryItem(name: "resultRecordCount", value: "400")
        ]
        guard let url = endpoint.url else { throw NavigationSourceError.unavailable }
        let request = URLRequest(url: url, timeoutInterval: 6)
        let data = try await NavigationNetwork.response(request, session: session, maxBytes: 2_000_000)
        return try parseFlorida(data)
    }

    static func parseFlorida(_ data: Data) throws -> PostedRoadData {
        let response = try JSONDecoder().decode(FloridaResponse.self, from: data)
        guard response.exceededTransferLimit != true else { throw NavigationSourceError.unavailable }
        var roads: [Road] = []
        for feature in response.features {
            let attributes = feature.attributes
            guard attributes.FID > 0, let geometry = feature.geometry else { continue }
            var tags: [String: String] = [:]
            if attributes.ROAD_SIDE == "C", let speed = attributes.SPEED, (5...100).contains(speed), speed.rounded() == speed {
                tags["maxspeed"] = "\(Int(speed)) mph"
            }
            // Side-specific records compete with the centerline instead of supplying an assumed direction.
            for path in geometry.paths {
                let points = path.compactMap { point -> CLLocationCoordinate2D? in
                    guard point.count >= 2 else { return nil }
                    let coordinate = CLLocationCoordinate2D(latitude: point[1], longitude: point[0])
                    return CLLocationCoordinate2DIsValid(coordinate) ? coordinate : nil
                }
                guard points.count == path.count, points.count > 1 else { continue }
                roads.append(Road(id: -attributes.FID, tags: tags, geometry: NavigationLine(points), source: .floridaDOT))
            }
        }
        guard !roads.isEmpty else { throw NavigationSourceError.unavailable }
        return PostedRoadData(roads: roads, cameras: [])
    }

    private struct FloridaResponse: Decodable {
        struct Feature: Decodable {
            struct Attributes: Decodable {
                let FID: Int64
                let SPEED: Double?
                let ROAD_SIDE: String?
            }

            struct Geometry: Decodable {
                let paths: [[[Double]]]
            }

            let attributes: Attributes
            let geometry: Geometry?
        }

        let exceededTransferLimit: Bool?
        let features: [Feature]
    }

    static func parse(_ data: Data) throws -> PostedRoadData {
        let response = try JSONDecoder().decode(OverpassResponse.self, from: data)
        guard response.remark == nil else { throw NavigationSourceError.unavailable }
        let roadways = response.elements.compactMap { element -> Road? in
            guard element.type == "way", let tags = element.tags, tags["area"] != "yes",
                  let coordinates = element.geometry, coordinates.count > 1 else { return nil }
            return Road(id: element.id, tags: tags, geometry: NavigationLine(coordinates.map(\.coordinate)))
        }
        let cameras = response.elements.compactMap { element -> Camera? in
            guard element.type == "node", let tags = element.tags, tags["highway"] == "speed_camera",
                  let lat = element.lat, let lon = element.lon else { return nil }
            let coordinate = CLLocationCoordinate2D(latitude: lat, longitude: lon)
            guard CLLocationCoordinate2DIsValid(coordinate) else { return nil }
            let heading = tags["direction"].flatMap(Double.init).flatMap { (0...360).contains($0) ? $0 : nil }
                ?? NavigationNetwork.heading(tags["direction"])
            if tags["direction"] != nil && heading == nil { return nil }
            return Camera(nodeID: element.id, coordinate: coordinate, heading: heading)
        }
        return PostedRoadData(roads: roadways, cameras: cameras)
    }

    private struct OverpassResponse: Decodable {
        struct Element: Decodable {
            let type: String
            let id: Int64
            let lat: Double?
            let lon: Double?
            let tags: [String: String]?
            let geometry: [Point]?
        }
        struct Point: Decodable {
            let lat: Double
            let lon: Double
            var coordinate: CLLocationCoordinate2D { .init(latitude: lat, longitude: lon) }
        }
        let elements: [Element]
        let remark: String?
    }
}

