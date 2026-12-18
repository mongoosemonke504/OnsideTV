

import SwiftUI

import SwiftUI
import Combine
import BackgroundTasks
import UIKit
import UserNotifications

// MARK: - Orientation manager
// Allows the video player to unlock landscape while keeping everything else portrait.
final class PlayerOrientationManager {
    static let shared = PlayerOrientationManager()
    private init() {}

    /// Screens that currently want landscape available. Ownership instead
    /// of one shared bool: opening Multi-View from the video player had the
    /// player's dismissal land AFTER Multi-View's appearance, yanking
    /// landscape straight back off.
    private var owners = Set<String>()

    var allowsLandscape: Bool { !owners.isEmpty }

    func enableLandscape(_ owner: String) {
        owners.insert(owner)
        invalidate()
    }

    func disableLandscape(_ owner: String) {
        owners.remove(owner)
        invalidate()
    }

    private func invalidate() {
        // UIKit ignores orientation invalidation that lands mid-transition
        // (e.g. while a fullScreenCover is still presenting), so re-assert
        // once more after the presentation has settled.
        notifyWindows()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            self.notifyWindows()
        }
    }

    private func notifyWindows() {
        DispatchQueue.main.async {
            UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .flatMap { $0.windows }
                .forEach { window in
                    // The system asks the TOPMOST presented controller for its
                    // supported orientations — invalidating only the root does
                    // nothing while a cover (recording player) or sheet
                    // (settings → recordings) is up. Walk the whole chain.
                    var vc = window.rootViewController
                    vc?.setNeedsUpdateOfSupportedInterfaceOrientations()
                    while let presented = vc?.presentedViewController {
                        presented.setNeedsUpdateOfSupportedInterfaceOrientations()
                        vc = presented
                    }
                }
        }
    }
}

// MARK: - App delegate
class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        // Up from the first moment, background launches included: a recording
        // that is due starts now, not when some screen first asks for it.
        _ = RecordingManager.shared
        _ = LiveScoreKeepAlive.shared
        return true
    }

    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        PlayerOrientationManager.shared.allowsLandscape
            ? [.portrait, .landscapeLeft, .landscapeRight]
            : .portrait
    }

    // Game reminders should still banner when the app is open — without this,
    // foreground notifications are silently dropped.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound, .list])
    }

    /// A tapped game alert opens that game, the way a tap on its Lock Screen
    /// card does.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let info = response.notification.request.content.userInfo
        if let id = info["gameID"] as? String {
            ScoreViewModel.shared.openGameFromOutside(id: id)
        } else if let channel = info["channelID"] as? Int {
            // A show reminder: play the channel it's on.
            ChannelViewModel.shared.openChannelFromOutside(id: channel)
        }
        completionHandler()
    }
}

@main
struct OnsideTVApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    @StateObject private var channelViewModel = ChannelViewModel.shared
    @StateObject private var scoreViewModel = ScoreViewModel.shared
    @Environment(\.scenePhase) var scenePhase


    init() {
        // README recordings: `-demoMode` seeds a legal demo playlist and guide.
        // Runs first, before anything reads the saved accounts. Debug only.
        DemoMode.prepareIfNeeded()
        AppDefaults.register()
        // NOTE: `UIScrollView.appearance().delaysContentTouches = false` used to
        // be set here, to restore the instant press feedback the old UIKit shelf
        // wrapper had. It was costing far more than it bought: with the delay
        // off, a list's own pan recogniser claims a touch immediately, and the
        // screen-edge pop gesture then has to wait for that pan to fail before
        // it can begin — which is why swiping back out of a Settings sub-page
        // sat still for about a second before it started following the finger.
        // Cards taking the system's standard highlight delay is the better
        // trade.
        BackgroundManager.shared.register()
        // Re-arm at every launch too, not just on backgrounding — a reboot,
        // app update, or force-quit wipes pending BGTask submissions, and
        // an app that's opened then killed would otherwise never refresh.
        // Next turn of the run loop: it asks about recordings, and picking one up
        // needs the application object, which doesn't exist yet in here.
        DispatchQueue.main.async { BackgroundManager.shared.scheduleAppRefresh() }
    }
    
    var body: some Scene {
        WindowGroup {
            ContentView(viewModel: channelViewModel, scoreViewModel: scoreViewModel)
                .environmentObject(channelViewModel)
                .environmentObject(scoreViewModel)
                .onAppear {
                    UIApplication.shared.beginReceivingRemoteControlEvents()
                    // Lets a background wake bring Live Activities up to date,
                    // and end those whose games have finished.
                    BackgroundManager.shared.refreshLiveActivities = { [scoreViewModel] in
                        await scoreViewModel.refreshLiveActivitiesNow()
                    }
                    SeriesRecorder.shared.startWatching()
                    SiriSupport.refreshPhrases()
                    AppLog.startSession()
                }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active {
                        Task {
                            await channelViewModel.handleAppActivation()
                            SeriesRecorder.shared.update()
                        }
                        // Scores stood still while the app was away. Every
                        // return, whatever screen it is on: the first thing
                        // seen shouldn't be the score from last time.
                        Task { await scoreViewModel.refreshOnReturn() }
                    } else if phase == .background {
                        BackgroundManager.shared.scheduleAppRefresh()
                    }
                }
        }
    }
}

class BackgroundManager {
    static let shared = BackgroundManager()
    /// Long-form PROCESSING task: minutes of runtime for the full guide
    /// download + parse, but iOS mostly grants it overnight on charge.
    let backgroundTaskID = "com.nebulo.epgUpdate"
    /// Short APP-REFRESH task: ~30s budget, but the system runs these far
    /// more often (whenever it predicts the app might be used). Acts as the
    /// day-time trigger so a stale guide doesn't wait for the charger.
    let quickRefreshTaskID = "com.nebulo.epgQuickRefresh"
    /// Fetches fresh scores, which ends the Live Activity of any game that
    /// has finished. Set by the app as it opens.
    var refreshLiveActivities: (() async -> Void)?

    func register() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: backgroundTaskID, using: nil) { task in
            self.handleEPGRefresh(task: task)
        }
        BGTaskScheduler.shared.register(forTaskWithIdentifier: quickRefreshTaskID, using: nil) { task in
            self.handleEPGRefresh(task: task)
        }
    }

    /// Arms BOTH background triggers, earliest run = 12 hours after the
    /// last successful update. Whichever the system grants first refreshes
    /// the guide; the other becomes a no-op (the fetch checks staleness).
    func scheduleAppRefresh() {
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: backgroundTaskID)
        let request = BGProcessingTaskRequest(identifier: backgroundTaskID)
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = false
        request.earliestBeginDate = nextRunDate()

        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            print("Could not schedule EPG background refresh: \(error)")
        }

        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: quickRefreshTaskID)
        let quick = BGAppRefreshTaskRequest(identifier: quickRefreshTaskID)
        // Around the next recording's start, if that comes first: iOS decides,
        // but it may hand a closed app the time to begin it.
        var earliest = RecordingManager.shared.nextScheduledStart
            .map { min($0, nextRunDate()) } ?? nextRunDate()
        // A game on the Lock Screen: ask to look again soon, so one that has
        // finished doesn't stay there until the app is next opened.
        if !GameActivityManager.shared.trackedGameIDs.isEmpty || AllGamesActivity.shared.isRunning || !GameAlerts.shared.currentGameIDs.isEmpty {
            earliest = min(earliest, Date().addingTimeInterval(15 * 60))
        }
        quick.earliestBeginDate = earliest
        do {
            try BGTaskScheduler.shared.submit(quick)
        } catch {
            print("Could not schedule EPG quick refresh: \(error)")
        }
    }

    func handleEPGRefresh(task: BGTask) {
        scheduleAppRefresh()

        let work = Task {
            // Any time in the background is a chance to start one that is due.
            RecordingManager.shared.checkSchedules()
            if !GameActivityManager.shared.trackedGameIDs.isEmpty || AllGamesActivity.shared.isRunning || !GameAlerts.shared.currentGameIDs.isEmpty {
                await self.refreshLiveActivities?()
            }
            let result = await ChannelViewModel.shared.backgroundFetch()
            SeriesRecorder.shared.update()
            task.setTaskCompleted(success: result != .noData)
        }
        task.expirationHandler = {
            work.cancel()
            task.setTaskCompleted(success: false)
        }
    }

    private func nextRunDate() -> Date {
        let next = ChannelViewModel.shared.nextEPGUpdateDate
        // Never sooner than 15 minutes out — the system ignores immediate
        // dates anyway, and the update would be redundant right after use.
        return max(next, Date().addingTimeInterval(15 * 60))
    }
}
