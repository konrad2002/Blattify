import BackgroundTasks
import Foundation

/// Periodic background refresh: fetch and send changes, enforce ended guest access and
/// reschedule reminders while the app is not open. iOS decides when it actually runs.
enum BackgroundRefresh {
    /// Must be listed in `BGTaskSchedulerPermittedIdentifiers` in Info.plist.
    nonisolated static let identifier = "com.konradweiss.Blattify.refresh"
    static let interval: TimeInterval = 4 * 60 * 60

    static func schedule() {
        let request = BGAppRefreshTaskRequest(identifier: identifier)
        request.earliestBeginDate = Date.now.addingTimeInterval(interval)
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            // Not available in the simulator or when Background App Refresh is off; sync still
            // happens through push notifications and when the app is opened.
        }
    }
}
