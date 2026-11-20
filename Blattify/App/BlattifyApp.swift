import SwiftUI
import SwiftData
import UserNotifications

@main
struct BlattifyApp: App {
    /// `nil` if the persistent store could not be opened; the error is shown instead of crashing.
    private let modelContainer: ModelContainer?
    private let storeError: Error?
    private let reminderCoordinator: ReminderCoordinator?
    private let legacyMigrator: LegacyMigrator?
    private let syncCoordinator: SyncCoordinator?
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
            modelContainer = container
            reminderCoordinator = ReminderCoordinator(container: container)
            legacyMigrator = migrator
            syncCoordinator = sync
            storeError = nil
        } catch {
            modelContainer = nil
            reminderCoordinator = nil
            legacyMigrator = nil
            syncCoordinator = nil
            storeError = error
        }
    }

    var body: some Scene {
        WindowGroup {
            if let modelContainer, let reminderCoordinator, let legacyMigrator, let syncCoordinator {
                ContentView()
                    .modelContainer(modelContainer)
                    .environment(reminderCoordinator)
                    .environment(notificationHandler)
                    .environment(legacyMigrator)
                    .environment(syncCoordinator)
                    .environment(networkMonitor)
                    .task {
                        UIApplication.shared.registerForRemoteNotifications()
                        networkMonitor.start()
                        reminderCoordinator.start()
                        syncCoordinator.start()
                        await legacyMigrator.start()
                    }
                    .onChange(of: scenePhase) { _, phase in
                        switch phase {
                        case .active:
                            // Overdue reminders move to the next reminder time when the app comes back.
                            reminderCoordinator.setNeedsUpdate()
                            Task { await syncCoordinator.fetchIfStale() }
                        case .background:
                            BackgroundRefresh.schedule()
                        default:
                            break
                        }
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
        guard let syncCoordinator, let reminderCoordinator else { return }
        await syncCoordinator.syncNow()
        await reminderCoordinator.rescheduleNow()
    }
}
