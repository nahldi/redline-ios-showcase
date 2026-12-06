#if DEBUG && targetEnvironment(simulator)
import Foundation

@MainActor
enum PreviewDrives {
    static func seed(_ store: TripStore) throws {
        let route: [(Double, Double)] = [
            (41.88188, -87.62793), (41.88237, -87.62794), (41.88330, -87.62794), (41.88442, -87.62794),
            (41.88563, -87.62794), (41.88660, -87.62795), (41.88772, -87.62795), (41.88870, -87.62796),
            (41.88870, -87.62796), (41.88870, -87.62796), (41.88870, -87.62796), (41.88870, -87.62910),
            (41.88871, -87.63018), (41.88872, -87.63115), (41.88872, -87.63209), (41.88872, -87.63305),
            (41.88976, -87.63305), (41.89074, -87.63306), (41.89191, -87.63306), (41.89302, -87.63306),
            (41.89303, -87.63184), (41.89303, -87.63074), (41.89303, -87.62981), (41.89303, -87.62853),
            (41.89303, -87.62715), (41.89303, -87.62622), (41.89303, -87.62472), (41.89303, -87.62472)
        ]
        let now = Date()
        for (tripIndex, age) in [1800.0, 5100, 86400, 172800, 432000, 1209600].enumerated() {
            let start = now.addingTimeInterval(-age)
            var state = TripAccumulator(startedAt: start)
            var points: [TripPoint] = []
            let longitudeShift = Double(tripIndex) * 0.0013
            for (index, coordinate) in route.enumerated() {
                let point = TripPoint(timestamp: start.addingTimeInterval(Double(index) * 11), latitude: coordinate.0,
                                      longitude: coordinate.1 - longitudeShift, speedMPS: [0, 8, 9, 10, 27].contains(index) ? 0 : Double(7 + index % 12),
                                      altitude: 183, horizontalAccuracy: 5, heading: index < 8 ? 0 : 270,
                                      verticalAccuracy: 4, accelerationMPS2: index == 2 ? 3.6 : index == 8 ? -4.1 : nil,
                                      isSegmentStart: index == 0)
                points.append(point)
                state.append(point)
            }
            state.finish(at: state.last?.timestamp ?? start, interrupted: tripIndex == 3)
            try store.saveRecording(state, newPoints: points, automatic: true, finished: true)
            try store.rename(state.summary.id, to: ["Chicago River Loop", "Morning commute", "West Loop", "After work", "Saturday drive", "River North"][tripIndex])
            try store.cacheAddresses(state.summary.id, start: "100 S Wabash Ave, Chicago", end: "40 E Ontario St, Chicago")
        }
    }
}
#endif

