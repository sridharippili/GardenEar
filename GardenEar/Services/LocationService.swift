import Foundation
import CoreLocation
import Combine

@MainActor
class LocationService: NSObject, ObservableObject, CLLocationManagerDelegate {
    static let shared = LocationService()

    @Published var lastLocation: CLLocation?
    @Published var authorizationStatus: CLAuthorizationStatus = .notDetermined

    private let manager = CLLocationManager()
    /// Everyone waiting for the next fix (map and identification can ask at once).
    private var locationWaiters: [CheckedContinuation<CLLocation?, Never>] = []
    /// Everyone waiting for the user to answer the permission prompt.
    private var authWaiters: [CheckedContinuation<Void, Never>] = []

    override private init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        authorizationStatus = manager.authorizationStatus
    }

    var isAuthorized: Bool {
        authorizationStatus == .authorizedWhenInUse || authorizationStatus == .authorizedAlways
    }

    var isDenied: Bool {
        authorizationStatus == .denied || authorizationStatus == .restricted
    }

    /// Shows the system prompt if the user hasn't been asked yet and waits for
    /// their answer. Returns whether location is now allowed.
    @discardableResult
    func requestPermissionIfNeeded() async -> Bool {
        if manager.authorizationStatus == .notDetermined {
            await withCheckedContinuation { continuation in
                authWaiters.append(continuation)
                if authWaiters.count == 1 { manager.requestWhenInUseAuthorization() }
            }
        }
        authorizationStatus = manager.authorizationStatus
        return isAuthorized
    }

    // MARK: - One-shot async location

    func requestOneTimeLocation() async -> CLLocation? {
        guard await requestPermissionIfNeeded() else { return nil }
        return await withCheckedContinuation { continuation in
            locationWaiters.append(continuation)
            if locationWaiters.count == 1 { manager.requestLocation() }
        }
    }

    private func finishLocationRequests(with location: CLLocation?) {
        let waiters = locationWaiters
        locationWaiters = []
        waiters.forEach { $0.resume(returning: location) }
    }

    // MARK: - CLLocationManagerDelegate

    nonisolated func locationManager(
        _ manager: CLLocationManager,
        didUpdateLocations locations: [CLLocation]
    ) {
        Task { @MainActor in
            if let latest = locations.last { self.lastLocation = latest }
            self.finishLocationRequests(with: locations.last)
        }
    }

    nonisolated func locationManager(
        _ manager: CLLocationManager,
        didFailWithError error: Error
    ) {
        print("[Location] Failed: \(error.localizedDescription)")
        Task { @MainActor in
            self.finishLocationRequests(with: nil)
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor in
            self.authorizationStatus = status
            guard status != .notDetermined else { return }
            let waiters = self.authWaiters
            self.authWaiters = []
            waiters.forEach { $0.resume() }
        }
    }
}
