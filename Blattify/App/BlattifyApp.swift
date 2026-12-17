import SwiftUI
import SwiftData
import UserNotifications

@main
struct BlattifyApp: App {
    /// Needed to receive accepted CloudKit share invitations.
    @UIApplicationDelegateAdaptor private var appDelegate: AppDelegate

    /// `nil` if the persistent store could not be opened; the error is shown instead of crashing.
    private let modelContainer: ModelContainer?
    private let storeError: Error?
    private let reminderCoordinator: ReminderCoordinator?
    private let legacyMigrator: LegacyMigrator?
    private let syncCoordinator: SyncCoordinator?
    private let shareManager: ShareManager?
    private let networkMonitor = NetworkMonitor()
    /// Must be the notification center's delegate before launch finishes to receive cold-start taps.
    @State private var notificationHandler: NotificationHandler

    @Environment(\.scenePhase) private var scenePhase

    init() {
        let handler = NotificationHandler()
        UNUserNotificationCenter.current().delegate = handler
        _notificationHandler = State(initialValue: handler)

        do {
            let container = try Persistence.makeContainer()
            let sync = SyncCoordinator(container: container)
            let migrator = LegacyMigrator(container: container)
            migrator.hasPendingUploads = { sync.hasPendingUploads }
            sync.beforeFirstUpload = { migrator.reconcileWithFirstFetch() }
            modelContainer = container
            reminderCoordinator = ReminderCoordinator(container: container)
            legacyMigrator = migrator
            syncCoordinator = sync
            shareManager = ShareManager(container: container, sync: sync)
            storeError = nil
        } catch {
            modelContainer = nil
            reminderCoordinator = nil
            legacyMigrator = nil
            syncCoordinator = nil
            shareManager = nil
            storeError = error
        }
    }

    var body: some Scene {
        WindowGroup {
            if let modelContainer, let reminderCoordinator, let legacyMigrator, let syncCoordinator, let shareManager {
                ContentView()
                    .modelContainer(modelContainer)
                    .environment(reminderCoordinator)
                    .environment(notificationHandler)
                    .environment(legacyMigrator)
                    .environment(syncCoordinator)
                    .environment(shareManager)
                    .environment(networkMonitor)
                    .task {
                        UIApplication.shared.registerForRemoteNotifications()
                        networkMonitor.start()
                        reminderCoordinator.start()
                        syncCoordinator.start()
                        shareManager.start()
                        await legacyMigrator.start()
                    }
                    .onChange(of: scenePhase) { _, phase in
                        switch phase {
                        case .active:
                            // Overdue reminders move to the next reminder time when the app comes back.
                            reminderCoordinator.setNeedsUpdate()
                            Task {
                                await syncCoordinator.fetchIfStale()
                                await shareManager.enforceExpirations(interactive: true)
                            }
                        case .background:
                            BackgroundRefresh.schedule()
                        default:
                            break
                        }
                    }
                    // Access records may have changed (or the engine just started).
                    .onChange(of: syncCoordinator.appliedChangesCount) {
                        Task { await shareManager.enforceExpirations(interactive: scenePhase == .active) }
                    }
            } else {
                ContentUnavailableView(
                    "Data could not be loaded",
                    systemImage: "exclamationmark.triangle",
                    description: Text(verbatim: storeError?.localizedDescription ?? "")
                )
            }
        }
        .backgroundTask(.appRefresh(BackgroundRefresh.identifier)) {
            await refreshInBackground()
        }
    }

    /// Runs when iOS grants background time.
    private func refreshInBackground() async {
        await MainActor.run { BackgroundRefresh.schedule() }
        guard let syncCoordinator, let reminderCoordinator, let shareManager else { return }
        await syncCoordinator.syncNow()
        await shareManager.enforceExpirations(interactive: false)
        await reminderCoordinator.rescheduleNow()
    }
}
