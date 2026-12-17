import CoreLocation
import UIKit

/// Keeps the app running in the background while a tracked game is on, so its
/// Live Activity can be kept current.
///
/// Silent audio, which is what recordings use, isn't enough for this: iOS
/// throws away Live Activity updates from an app that is awake only because it
/// is playing something. They fail without an error, and the card just stops.
/// An app using location in the background is allowed to make them.
///
/// The location itself is never looked at, kept or sent anywhere. Only runs in
/// the background, and only while `GameActivityManager` has a game that needs
/// it. Refused, the app falls back to audio and the card's own refresh button.
@MainActor
final class LiveScoreKeepAlive: NSObject, CLLocationManagerDelegate {
    static let shared = LiveScoreKeepAlive()

    private let manager = CLLocationManager()
    private var session: CLBackgroundActivitySession?

    private override init() {
        super.init()
        manager.delegate = self
        // The roughest fix that still holds the app open: rougher settings, or
        // a distance filter, let iOS suspend it between fixes.
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        manager.distanceFilter = kCLDistanceFilterNone
        manager.pausesLocationUpdatesAutomatically = false
        NotificationCenter.default.addObserver(
            self, selector: #selector(leaving),
            name: UIApplication.willResignActiveNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(returned),
            name: UIApplication.didBecomeActiveNotification, object: nil)
    }

    var isAllowed: Bool {
        switch manager.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways: return true
        default: return false
        }
    }

    /// Asks once, when there is a game to keep up with. Does nothing after the
    /// person has answered.
    func askIfNeeded() {
        guard manager.authorizationStatus == .notDetermined,
              UIApplication.shared.applicationState == .active else { return }
        manager.requestWhenInUseAuthorization()
    }

    /// On the way out, not once out: it has to be started while the app is
    /// still in front.
    @objc private func leaving() {
        // First, so the games on it count.
        AllGamesActivity.shared.appLeaving()
        start()
    }

    @objc private func returned() {
        stop()
        if !GameActivityManager.shared.currentGameIDs.isEmpty { askIfNeeded() }
    }

    private func start() {
        guard session == nil, isAllowed, !GameActivityManager.shared.currentGameIDs.isEmpty else { return }
        session = CLBackgroundActivitySession()
        manager.allowsBackgroundLocationUpdates = true
        manager.showsBackgroundLocationIndicator = true
        manager.startUpdatingLocation()
    }

    private func stop() {
        guard session != nil else { return }
        manager.stopUpdatingLocation()
        manager.allowsBackgroundLocationUpdates = false
        session?.invalidate()
        session = nil
    }

    /// The last tracked game finished or was taken off the Lock Screen.
    func stopIfIdle() {
        if GameActivityManager.shared.currentGameIDs.isEmpty { stop() }
    }

    // The fixes are the price of staying awake, not something to use.
    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {}
    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {}
    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {}
}
