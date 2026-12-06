import AVFAudio
import Foundation
import Observation

@MainActor @Observable
final class VehicleAutomation {
    private(set) var state = VehicleAutomationState()
    private(set) var audioNames: [String] = []

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let fixture: Bool
    @ObservationIgnored private var audioObserver: (any NSObjectProtocol)?
    @ObservationIgnored private var deadlineTask: Task<Void, Never>?
    @ObservationIgnored private var watching = false
    @ObservationIgnored private var foreground = false
    @ObservationIgnored var onChange: (() -> Void)?
    @ObservationIgnored var onConfirmed: ((VehicleTransition) -> Void)?
    @ObservationIgnored var archiveIsReady: (() -> Bool)?

    private static let stateKey = "vehicleAutomation.v1"

    init(defaults: UserDefaults, fixture: Bool) {
        self.defaults = defaults
        self.fixture = fixture
        if !fixture, let data = defaults.data(forKey: Self.stateKey),
           let saved = try? JSONDecoder().decode(VehicleAutomationState.self, from: data) {
            state = saved
            if state.mode == .bluetoothAudio { state.signal = VehicleSignal() }
        }
    }

    var mode: VehicleAutomationMode { state.mode }
    var name: String { state.name }
    var pending: VehicleTransition? { state.signal.pending }
    var enabled: Bool { mode != .off && !name.isEmpty }

    func start() {
        guard !watching else { return }
        watching = true
        observeAudioIfNeeded()
        scheduleDeadline()
    }

    func setMode(_ mode: VehicleAutomationMode) {
        guard mode != state.mode else { return }
        state.mode = mode
        state.signal = VehicleSignal()
        observeAudioIfNeeded()
        changed()
    }

    func setName(_ name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name != state.name else { return }
        state.name = name
        state.signal = VehicleSignal()
        observeAudioIfNeeded()
        changed()
    }

    func sceneChanged(active: Bool) {
        foreground = active
        if mode == .bluetoothAudio {
            if active { inspectAudio() }
            else if pending?.connected == true {
                state.signal.cancelStart(resetConnection: true)
                changed()
            }
        }
        if active { advance(at: Date()) }
    }

    func record(_ event: VehicleSignalEvent, name: String, at date: Date = Date()) -> UUID? {
        guard mode == event.mode, state.matches(name: name) else { return nil }
        if event == .drivingFocusOn {
            if pending?.connected == false { advance(at: date) }
            let previous = state.signal
            state.signal.cancelDisconnect(at: date)
            if state.signal != previous { changed() }
            return nil
        }
        return receive(connected: event.isConnected, at: date)?.id
    }

    func processPending() { advance(at: Date()) }

    func recheck(token: UUID) {
        guard enabled, mode != .bluetoothAudio else { return }
        advance(at: Date(), token: token)
    }

    func suppressPendingStart() {
        guard pending?.connected == true else { return }
        state.signal.cancelStart()
        changed()
    }

    private func receive(connected: Bool, at date: Date) -> VehicleTransition? {
        // A reconnect after the disconnect deadline completes the previous stop first.
        if connected, pending?.connected == false { advance(at: date) }
        let previous = state.signal
        if connected { state.signal.deferElapsedStop(at: date) }
        let transition = state.signal.receive(connected: connected, at: date)
        if state.signal != previous { changed() }
        return transition
    }

    private func advance(at date: Date, token: UUID? = nil) {
        guard enabled else { return }
        let previous = state.signal
        guard token == nil || token == pending?.id || token == state.signal.deferredStop?.id else { return }

        let ready = archiveIsReady?() ?? true
        if ready, let stop = state.signal.takeDeferredStop() { onConfirmed?(stop) }
        if let pending, date >= pending.deadline {
            if !ready {
                if pending.connected, date >= pending.startExpiration {
                    _ = state.signal.takeReady(at: date, token: token)
                } else if pending.connected {
                    scheduleDeadline(at: pending.startExpiration)
                }
            } else if let transition = state.signal.takeReady(at: date, token: token) {
                if transition.connected, mode == .bluetoothAudio,
                   (!foreground || !currentAudioNames().contains(where: state.matches)) {
                    state.signal = VehicleSignal()
                } else {
                    onConfirmed?(transition)
                }
            }
        }
        if state.signal != previous { changed() }
    }

    private func changed() {
        if !fixture, let data = try? JSONEncoder().encode(state) { defaults.set(data, forKey: Self.stateKey) }
        scheduleDeadline()
        onChange?()
    }

    private func scheduleDeadline(at retry: Date? = nil) {
        deadlineTask?.cancel()
        deadlineTask = nil
        guard watching, let pending else { return }
        deadlineTask = Task { [weak self] in
            let delay = max(0, (retry ?? pending.deadline).timeIntervalSinceNow)
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard !Task.isCancelled else { return }
            self?.advance(at: Date(), token: pending.id)
        }
    }

    private func observeAudioIfNeeded() {
        guard watching, !fixture else { return }
        if mode == .bluetoothAudio {
            if audioObserver == nil {
                audioObserver = NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification,
                                                                        object: nil, queue: .main) { [weak self] notification in
                    MainActor.assumeIsolated { self?.inspectAudio(notification) }
                }
            }
            inspectAudio()
        } else {
            if let audioObserver { NotificationCenter.default.removeObserver(audioObserver) }
            audioObserver = nil
            audioNames = []
        }
    }

    private func inspectAudio(_ notification: Notification? = nil) {
        guard mode == .bluetoothAudio, !fixture else { return }
        let names = currentAudioNames()
        if audioNames != names { audioNames = names }
        guard enabled else { return }
        if names.contains(where: state.matches) {
            if foreground || pending?.connected == false { receive(connected: true, at: Date()) }
            return
        }
        let reason = (notification?.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt)
            .flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
        let previous = notification?.userInfo?[AVAudioSessionRouteChangePreviousRouteKey] as? AVAudioSessionRouteDescription
        if reason == .oldDeviceUnavailable, let previous, Self.audioNames(in: previous).contains(where: state.matches) {
            receive(connected: false, at: Date())
        } else if pending?.connected == true {
            // A category or route choice change may hide the car without disconnecting Bluetooth.
            state.signal.cancelStart(resetConnection: true)
            changed()
        }
    }

    private func currentAudioNames() -> [String] { Self.audioNames(in: AVAudioSession.sharedInstance().currentRoute) }

    private static func audioNames(in route: AVAudioSessionRouteDescription) -> [String] {
        let names = (route.inputs + route.outputs).compactMap { port -> String? in
            switch port.portType {
            case .bluetoothA2DP, .bluetoothHFP, .bluetoothLE: port.portName
            default: nil
            }
        }
        return Set(names).sorted()
    }
}

