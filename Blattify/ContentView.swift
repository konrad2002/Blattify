import SwiftUI
import SwiftData

/// Root view: navigation stack with the home list, app-wide sheets and deep-link handling.
struct ContentView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(NotificationHandler.self) private var notificationHandler
    @Environment(LegacyMigrator.self) private var legacyMigrator
    @Environment(SyncCoordinator.self) private var sync
    @Environment(ShareManager.self) private var shareManager
    @State private var router = AppRouter()
    @State private var invitations = ShareInvitations.shared
    @State private var myName = ""

    var body: some View {
        NavigationStack(path: $router.path) {
            PlantListView()
                .navigationDestination(for: Route.self) { route in
                    switch route {
                    case .plant(let plant):
                        PlantDetailView(plant: plant)
                    case .history(let plant):
                        PlantHistoryView(plant: plant)
                    case .archive:
                        ArchiveView()
                    case .settings:
                        SettingsView()
                    case .homes:
                        HomesView()
                    case .home(let home):
                        HomeDetailView(home: home)
                    }
                }
        }
        .environment(router)
        .sheet(item: $router.newPlantRequest, onDismiss: router.newPlantSheetDismissed) { request in
            PlantFormView(plant: nil, presetCode: request.presetCode, cutting: request.cutting,
                          initialHome: request.home) { plant in
                router.didCreate(plant)
            }
        }
        .sheet(item: $router.labelPlant) { plant in
            QRLabelSheet(plant: plant)
        }
        .fullScreenCover(isPresented: $router.isScanning, onDismiss: {
            router.scannerDismissed(in: modelContext)
        }) {
            QRScannerView { code in
                router.didScan(code)
            }
        }
        .alert(
            "Unknown code",
            isPresented: Binding(get: { router.unknownCode != nil }, set: { if !$0 { router.unknownCode = nil } }),
            presenting: router.unknownCode
        ) { code in
            Button("Create plant") { router.createPlant(presetCode: code) }
            Button("Cancel", role: .cancel) {}
        } message: { code in
            Text("No plant with code \(code.rawValue)")
        }
        .alert(
            "Something went wrong",
            isPresented: Binding(get: { router.errorMessage != nil }, set: { if !$0 { router.errorMessage = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(verbatim: router.errorMessage ?? "")
        }
        .alert(
            "Import backup?",
            isPresented: Binding(get: { router.importCandidate != nil }, set: { if !$0 { router.importCandidate = nil } }),
            presenting: router.importCandidate
        ) { url in
            Button("Import") {
                Task { await router.importBackup(from: url, into: modelContext) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { url in
            Text("Plants, entries and photos from “\(url.lastPathComponent)” are added. Your existing data is kept.")
        }
        .sheet(item: $router.importHomeRequest, onDismiss: router.importHomeSheetDismissed) { request in
            ImportHomeSheet(unavailableHome: request.unavailableHome) { home in
                router.importWaitingBackup(into: home, in: modelContext)
            }
        }
        .sheet(item: $router.importSummary) { summary in
            ImportSummaryView(summary: summary)
        }
        .overlay {
            if router.isImporting {
                ProgressView("Importing…")
                    .padding(24)
                    .glassEffect(in: .rect(cornerRadius: 20))
            }
        }
        .overlay {
            if shareManager.isAccepting {
                ProgressView("Loading shared plants…")
                    .padding(24)
                    .glassEffect(in: .rect(cornerRadius: 20))
            }
        }
        .overlay(alignment: .bottom) {
            if let name = router.homeSwitchNotice {
                InfoToast(title: Text("Switched to “\(name)”"), systemImage: "house", duration: .seconds(3)) {
                    router.homeSwitchNotice = nil
                }
                .id(name)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if let name = shareManager.joinedHomeName {
                InfoToast(title: Text("You joined “\(name)”."), systemImage: "person.2") {
                    shareManager.joinedHomeName = nil
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if let name = sync.removedHomeNames.first {
                InfoToast(title: Text("You no longer have access to “\(name)”."), systemImage: "person.crop.circle.badge.xmark") {
                    sync.removedHomeNames.removeFirst()
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if legacyMigrator.showsMigrationNotice {
                InfoToast(
                    title: Text("Your plants are now organized in homes. Please update Blattify on all your iPhones."),
                    systemImage: "house"
                ) {
                    legacyMigrator.showsMigrationNotice = false
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.default, value: legacyMigrator.showsMigrationNotice)
        .animation(.default, value: shareManager.joinedHomeName)
        .animation(.default, value: router.homeSwitchNotice)
        .animation(.default, value: sync.removedHomeNames)
        .alert(
            "Access ended",
            isPresented: Binding(get: { !shareManager.lateExpirations.isEmpty }, set: { _ in }),
            presenting: shareManager.lateExpirations.first
        ) { late in
            Button("Remove access", role: .destructive) {
                Task { await shareManager.resolve(late, with: .remove) }
            }
            Button("Extend by 7 days") {
                Task { await shareManager.resolve(late, with: .extendOneWeek) }
            }
            Button("Keep permanently") {
                Task { await shareManager.resolve(late, with: .keepPermanently) }
            }
        } message: { late in
            Text("\(late.guestName)'s access to “\(late.homeName)” ended on \(late.endedAt.formatted(date: .long, time: .omitted)). Blattify couldn't remove it on time.")
        }
        .alert(
            "Something went wrong",
            isPresented: Binding(get: { shareManager.errorMessage != nil }, set: { if !$0 { shareManager.errorMessage = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(verbatim: shareManager.errorMessage ?? "")
        }
        .alert("What should others call you?", isPresented: Bindable(shareManager).asksForName) {
            TextField("Your name", text: $myName)
                .textContentType(.name)
            Button("Save") { sync.setMyName(myName) }
            Button("Not now", role: .cancel) {}
        } message: {
            Text("Members of shared homes see this name next to your entries.")
        }
        .onChange(of: invitations.pending, initial: true) { _, metadata in
            guard let metadata else { return }
            invitations.pending = nil
            Task { await shareManager.accept(metadata, router: router) }
        }
        .onOpenURL { url in
            router.handle(url, in: modelContext)
        }
        // `initial: true` also handles a tap that launched the app.
        .onChange(of: notificationHandler.pendingPlantID, initial: true) { _, plantID in
            guard let plantID else { return }
            router.open(plantID: plantID, in: modelContext)
            notificationHandler.pendingPlantID = nil
        }
    }
}

#Preview {
    let container = SampleData.makePreviewContainer()
    let sync = SyncCoordinator(container: container)
    ContentView()
        .modelContainer(container)
        .environment(NotificationHandler())
        .environment(ReminderCoordinator(container: container))
        .environment(LegacyMigrator(container: container))
        .environment(sync)
        .environment(ShareManager(container: container, sync: sync))
        .environment(NetworkMonitor())
}
