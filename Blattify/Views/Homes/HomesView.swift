import SwiftUI
import SwiftData

/// All homes: the ones I own and the ones shared with me.
struct HomesView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(AppRouter.self) private var router
    @Query(sort: \Home.createdAt) private var homes: [Home]
    @State private var isCreating = false
    @State private var newName = ""
    @State private var errorMessage: String?

    private var ownHomes: [Home] {
        homes.filter(\.isOwnedByMe).sorted { lhs, rhs in
            if lhs.isPersonal != rhs.isPersonal { return lhs.isPersonal }
            return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
        }
    }

    private var joinedHomes: [Home] {
        homes.filter { !$0.isOwnedByMe }
            .sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
    }

    var body: some View {
        List {
            Section {
                ForEach(ownHomes) { home in
                    NavigationLink(value: Route.home(home)) {
                        HomeRow(home: home)
                    }
                }
                Button("New home", systemImage: "plus") {
                    newName = ""
                    isCreating = true
                }
            } header: {
                Text("My homes")
            } footer: {
                Text("Group plants into homes, for example by flat or office, and share a home with other people.")
            }

            if !joinedHomes.isEmpty {
                Section("Shared with me") {
                    ForEach(joinedHomes) { home in
                        NavigationLink(value: Route.home(home)) {
                            HomeRow(home: home)
                        }
                    }
                }
            }
        }
        .navigationTitle("Homes")
        .alert("New home", isPresented: $isCreating) {
            TextField("Name", text: $newName)
            Button("Create", action: create)
                .disabled(newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("For example \"Office\" or \"Mum's flat\".")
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

    private func create() {
        do {
            let home = try modelContext.createHome(named: newName)
            router.selectHome(home)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

/// Name, plant count and sharing state of a home.
struct HomeRow: View {
    let home: Home
    @Environment(SyncCoordinator.self) private var sync
    @Environment(NetworkMonitor.self) private var network

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: home.isOwnedByMe ? (home.isShared ? "house.and.flag" : "house") : "person.2")
                .font(.title3)
                .foregroundStyle(.tint)
                .frame(width: 32)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(home.displayName)
                    .font(.headline)
                HStack(spacing: 6) {
                    Text("^[\(home.activePlants.count) plant](inflect: true)")
                    if home.isShared && home.isOwnedByMe {
                        Text(verbatim: "·")
                        Text("Shared")
                    }
                    if !home.canEdit() {
                        Text(verbatim: "·")
                        Text("View only")
                    }
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
                if let until = home.accessUntil, !home.isOwnedByMe {
                    Text("Access until \(until.formatted(date: .abbreviated, time: .omitted))")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                Text(verbatim: sync.freshness(for: home, isOnline: network.isOnline).text())
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

#Preview {
    let container = SampleData.makePreviewContainer()
    NavigationStack {
        HomesView()
    }
    .environment(AppRouter(defaults: UserDefaults(suiteName: "preview") ?? .standard))
    .environment(SyncCoordinator(container: container))
    .environment(NetworkMonitor())
    .modelContainer(container)
}
