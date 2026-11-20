import CloudKit
import SwiftUI
import SwiftData

/// App settings: reminders, backup, iCloud status, language and version.
struct SettingsView: View {
    @Environment(ReminderCoordinator.self) private var reminders
    @Environment(AppRouter.self) private var router
    @Environment(LegacyMigrator.self) private var legacyMigrator
    @Environment(SyncCoordinator.self) private var sync
    @Query private var homes: [Home]
    @State private var isConfirmingLegacyCleanup = false
    @State private var isConfirmingSyncOff = false
    @Environment(\.modelContext) private var modelContext
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(ReminderSettings.minutesKey) private var reminderMinutes = ReminderSettings.defaultMinutes
    @State private var notificationsDenied = false
    @State private var iCloudStatus: CKAccountStatus?
    @State private var isExporting = false
    @State private var exportedFile: URL?
    @State private var isChoosingImportFile = false
    @State private var errorMessage: String?

    var body: some View {
        Form {
            reminderSection
            dataSection
            iCloudSection
            if legacyMigrator.state == .active {
                legacySection
            }
            Section {
                Button("Change app language", systemImage: "globe", action: openSystemSettings)
            } footer: {
                Text("Blattify uses your iPhone's language. You can choose a different language for Blattify in the Settings app.")
            }
            Section("About") {
                LabeledContent("Version", value: appVersion)
            }
        }
        .navigationTitle("Settings")
        .onChange(of: reminderMinutes) {
            reminders.setNeedsUpdate()
        }
        .task(id: scenePhase) {
            notificationsDenied = await ReminderScheduler.isDenied()
            iCloudStatus = try? await CKContainer(identifier: Persistence.cloudKitContainerIdentifier).accountStatus()
            await sync.refreshAccountAndEngines()
        }
        .fileImporter(isPresented: $isChoosingImportFile, allowedContentTypes: [.blattifyBackup]) { result in
            switch result {
            case .success(let url):
                Task { await router.importBackup(from: url, into: modelContext) }
            case .failure(let error):
                errorMessage = error.localizedDescription
            }
        }
        .alert(
            "Something went wrong",
            isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(verbatim: errorMessage ?? "")
        }
    }

    // MARK: - Sections

    private var reminderSection: some View {
        Section {
            DatePicker("Reminder time", selection: reminderTime, displayedComponents: .hourAndMinute)
            if notificationsDenied {
                Label("Notifications are turned off for Blattify.", systemImage: "bell.slash")
                    .foregroundStyle(.secondary)
                Button("Open Settings", action: openSystemSettings)
            }
        } header: {
            Text("Watering reminders")
        } footer: {
            Text("Reminders are sent at this time on the day a plant needs water. Set the interval for each plant in its edit screen.")
        }
    }

    private var dataSection: some View {
        Section {
            Menu {
                Button("All my homes", systemImage: "house.lodge") {
                    Task { await export(homes: nil) }
                }
                if let home = router.selectedHome {
                    Button("Only “\(home.displayName)”", systemImage: "house") {
                        Task { await export(homes: [home]) }
                    }
                }
            } label: {
                HStack {
                    Label("Export data", systemImage: "square.and.arrow.up.on.square")
                    Spacer()
                    if isExporting {
                        ProgressView()
                    }
                }
            }
            .disabled(isExporting)

            if let exportedFile {
                ShareLink(item: exportedFile) {
                    Label {
                        VStack(alignment: .leading) {
                            Text("Share or save backup")
                            Text(verbatim: exportedFile.lastPathComponent)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } icon: {
                        Image(systemName: "square.and.arrow.up")
                    }
                }
            }

            Button {
                isChoosingImportFile = true
            } label: {
                Label("Import data", systemImage: "square.and.arrow.down")
            }
            .disabled(router.isImporting)
        } header: {
            Text("Backup")
        } footer: {
            Text("A backup contains the plants, entries and photos of your homes. Importing adds what is missing and never deletes or overwrites your data.")
        }
    }

    private var iCloudSection: some View {
        Section {
            Toggle("iCloud Sync", systemImage: "icloud", isOn: syncEnabledBinding)
            switch iCloudStatus {
            case .available:
                if sync.isEnabled {
                    LabeledContent("Last synced") {
                        if sync.isFetching || sync.isSending {
                            Text("Updating…")
                        } else if let date = sync.lastFetchDate {
                            Text(date, format: .relative(presentation: .named))
                        } else {
                            Text("Never")
                        }
                    }
                    if sync.pendingUploadCount > 0 {
                        LabeledContent("Waiting to upload", value: sync.pendingUploadCount.formatted())
                    }
                    if let error = sync.lastErrorMessage {
                        Label {
                            Text(verbatim: error)
                        } icon: {
                            Image(systemName: "exclamationmark.icloud")
                        }
                        .foregroundStyle(.orange)
                    }
                    Button("Sync now", systemImage: "arrow.triangle.2.circlepath") {
                        Task { await sync.syncNow() }
                    }
                    .disabled(sync.isFetching || sync.isSending)
                }
            case .noAccount:
                Label("Not signed in to iCloud", systemImage: "xmark.icloud")
            case .restricted, .temporarilyUnavailable:
                Label("iCloud is currently unavailable", systemImage: "exclamationmark.icloud")
            case .couldNotDetermine, nil:
                Label("Checking iCloud…", systemImage: "icloud")
            @unknown default:
                Label("iCloud is currently unavailable", systemImage: "exclamationmark.icloud")
            }
        } header: {
            Text("iCloud")
        } footer: {
            if iCloudStatus == .noAccount {
                Text("Your plants are stored on this iPhone only. Sign in to iCloud to sync them with your other devices.")
            } else if !sync.isEnabled {
                Text("Your plants are stored on this iPhone only.")
            } else {
                Text("Your plants are synced with your other devices in the background and stay available offline.")
            }
        }
        .confirmationDialog(
            "Turn off iCloud Sync?",
            isPresented: $isConfirmingSyncOff,
            titleVisibility: .visible
        ) {
            Button("Turn off", role: .destructive) { sync.setEnabled(false) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Your plants stay on this iPhone. Shared homes stay visible but won't update any more.")
        }
    }

    private var syncEnabledBinding: Binding<Bool> {
        Binding {
            sync.isEnabled
        } set: { isEnabled in
            let hasSharedHomes = homes.contains { $0.isShared || !$0.isOwnedByMe }
            if !isEnabled && hasSharedHomes {
                isConfirmingSyncOff = true
            } else {
                sync.setEnabled(isEnabled)
            }
        }
    }

    private var legacySection: some View {
        Section {
            Button(role: .destructive) {
                isConfirmingLegacyCleanup = true
            } label: {
                HStack {
                    Label("Delete old copy from iCloud", systemImage: "trash")
                    Spacer()
                    if legacyMigrator.isCleaningUp {
                        ProgressView()
                    }
                }
            }
            .disabled(!legacyMigrator.canCleanUp || legacyMigrator.isCleaningUp)
            .confirmationDialog(
                "Delete old copy from iCloud?",
                isPresented: $isConfirmingLegacyCleanup,
                titleVisibility: .visible
            ) {
                Button("Delete old copy", role: .destructive) {
                    Task {
                        do {
                            try await legacyMigrator.cleanUp()
                        } catch {
                            errorMessage = error.localizedDescription
                        }
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Your plants stay in Blattify. iPhones that still run an old version of Blattify keep their data but stop syncing.")
            }
        } header: {
            Text("Old iCloud data")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                if legacyMigrator.suggestsCleanup() {
                    Text("No changes from older app versions arrived for a while. You can now delete the old copy to free up iCloud storage.")
                        .fontWeight(.semibold)
                }
                Text("Blattify keeps reading data from older app versions until all your iPhones are updated. New entries made there are added; changes and deletions are not transferred, and older versions don't show data created with this version.")
            }
        }
    }

    // MARK: - Actions

    /// - Parameter homes: `nil` exports all homes the user owns.
    private func export(homes: [Home]?) async {
        isExporting = true
        defer { isExporting = false }
        do {
            let snapshot = try BackupExporter.makeSnapshot(from: modelContext, homes: homes)
            let directory = FileManager.default.temporaryDirectory.appending(path: "Exports", directoryHint: .isDirectory)
            exportedFile = try await BackupExporter.writeArchive(snapshot, to: directory)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Bridges the stored minutes after midnight to a `Date` for the picker.
    private var reminderTime: Binding<Date> {
        Binding {
            Calendar.current.date(bySettingHour: reminderMinutes / 60, minute: reminderMinutes % 60, second: 0, of: .now) ?? .now
        } set: { newValue in
            let components = Calendar.current.dateComponents([.hour, .minute], from: newValue)
            reminderMinutes = (components.hour ?? 9) * 60 + (components.minute ?? 0)
        }
    }

    private var appVersion: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "–"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "–"
        return "\(version) (\(build))"
    }

    private func openSystemSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) {
            openURL(url)
        }
    }
}
