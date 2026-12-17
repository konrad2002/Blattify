import SwiftUI
import SwiftData

enum HomeLayout: String, CaseIterable {
    case list
    case grid
}

enum PlantSort: String, CaseIterable {
    case name
    /// Longest without water first.
    case lastWatered
    /// Plants that are due first, then by next due date.
    case wateringDue

    var title: LocalizedStringKey {
        switch self {
        case .name: "Name"
        case .lastWatered: "Last watered"
        case .wateringDue: "Watering due"
        }
    }
}

/// Home screen: searchable list or grid of the active plants of the selected home.
/// With more than one home, the title becomes a menu to switch homes.
struct PlantListView: View {
    @Environment(AppRouter.self) private var router
    @Environment(SyncCoordinator.self) private var sync
    @Environment(NetworkMonitor.self) private var network
    @Query private var allPlants: [Plant]
    @Query private var homes: [Home]
    /// Refreshed every minute so relative times like "updated 5 min ago" stay current.
    @State private var now = Date.now
    @State private var sharingHome: Home?

    @AppStorage("homeLayout") private var layout: HomeLayout = .list
    @AppStorage("homeSort") private var sort: PlantSort = .name
    @State private var searchText = ""
    @State private var isEnteringCode = false

    init() {
        let active = PlantStatus.active.rawValue
        _allPlants = Query(filter: #Predicate<Plant> { $0.statusRaw == active })
    }

    private var sortedHomes: [Home] {
        homes.sorted { lhs, rhs in
            let lhsFirst = lhs.isPersonal && lhs.isOwnedByMe
            let rhsFirst = rhs.isPersonal && rhs.isOwnedByMe
            if lhsFirst != rhsFirst { return lhsFirst }
            if lhs.isOwnedByMe != rhs.isOwnedByMe { return lhs.isOwnedByMe }
            return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
        }
    }

    /// Up to three homes for the quick switcher: the most recently used ones first, filled up
    /// with the remaining homes, always including the current one.
    private var quickSwitchHomes: [Home] {
        let byID = Dictionary(homes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var result = router.recentHomeIDs.compactMap { byID[$0] }
        if let selectedHome, !result.contains(selectedHome) {
            result.insert(selectedHome, at: 0)
        }
        for home in sortedHomes where !result.contains(home) {
            result.append(home)
        }
        return Array(result.prefix(AppRouter.recentHomesLimit))
    }

    private func homeSymbol(_ home: Home) -> String {
        home.isOwnedByMe ? (home.isShared ? "house.and.flag" : "house") : "person.2"
    }

    private var selectedHome: Home? {
        HomeRules.resolveSelection(router.selectedHomeID, in: sortedHomes, current: router.selectedHome)
    }

    /// Active plants of the selected home.
    private var plants: [Plant] {
        guard let selectedHome else { return allPlants }
        return allPlants.filter { $0.home == selectedHome }
    }

    private var canEdit: Bool { selectedHome?.canEdit() ?? true }

    /// "Updated 5 min ago" etc.; always for shared homes, otherwise only when something is wrong.
    private var freshnessText: String {
        guard let home = selectedHome else { return "" }
        let freshness = sync.freshness(for: home, isOnline: network.isOnline, now: now)
        let isShared = home.isShared || !home.isOwnedByMe
        return freshness.isVisible(homeIsShared: isShared, now: now) ? freshness.text(now: now) : ""
    }

    var body: some View {
        content
            .navigationTitle(selectedHome?.displayName ?? String(localized: "Plants"))
            .navigationSubtitle(freshnessText)
            .refreshable {
                await sync.syncNow()
            }
            .task {
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(60))
                    now = .now
                }
            }
            .toolbarTitleMenu {
                if homes.count > 1 {
                    homeMenu
                }
            }
            .searchable(text: $searchText, prompt: Text("Name, species or code"))
            .toolbar { toolbarContent }
            .sheet(isPresented: $isEnteringCode) {
                CodeEntrySheet { plant in
                    router.showPlant(plant)
                }
            }
            .onChange(of: selectedHome, initial: true) { _, home in
                router.selectedHome = home
            }
            .onChange(of: selectedHome?.id) { _, id in
                // Sync replaced the id of the selected home: keep it selected, also after a restart.
                if let id, let selected = router.selectedHomeID, selected != id {
                    router.selectedHomeID = id
                }
            }
            .sheet(item: $sharingHome) { home in
                InviteSheet(home: home)
            }
            .safeAreaInset(edge: .bottom) {
                if let home = selectedHome, !home.isOwnedByMe, let end = home.accessUntil, end <= now {
                    Label("Your access ended. The owner hasn't removed it yet, so you can only view the plants.",
                          systemImage: "clock.badge.xmark")
                        .font(.footnote)
                        .padding(12)
                        .glassEffect(in: .rect(cornerRadius: 16))
                        .padding(.horizontal)
                }
            }
    }

    @ViewBuilder
    private var homeMenu: some View {
        ForEach(sortedHomes) { home in
            Button {
                router.selectHome(home)
            } label: {
                let due = HomeRules.dueCount(in: home)
                if home == selectedHome {
                    Label(home.displayName, systemImage: "checkmark")
                } else {
                    Text(home.displayName)
                }
                if due > 0 {
                    Text("^[\(due) plant](inflect: true) to water")
                }
            }
        }
        Divider()
        Button("Manage homes…", systemImage: "house") {
            router.path.append(.homes)
        }
    }

    @ViewBuilder
    private var content: some View {
        let visiblePlants = sortedFilteredPlants
        if plants.isEmpty {
            ContentUnavailableView {
                Label("No plants yet", systemImage: "leaf")
            } description: {
                if canEdit {
                    Text("Add your first plant to start tracking its care.")
                } else {
                    Text("There are no plants in this home yet.")
                }
            } actions: {
                if canEdit {
                    Button("Create first plant") { router.createPlant() }
                        .buttonStyle(.glassProminent)
                }
            }
        } else if visiblePlants.isEmpty {
            ContentUnavailableView.search(text: searchText)
        } else {
            switch layout {
            case .list:
                List(visiblePlants) { plant in
                    NavigationLink(value: Route.plant(plant)) {
                        PlantRow(plant: plant)
                    }
                }
            case .grid:
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 16)], spacing: 16) {
                        ForEach(visiblePlants) { plant in
                            NavigationLink(value: Route.plant(plant)) {
                                PlantCard(plant: plant)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding()
                }
            }
        }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Menu {
                if homes.count > 1 {
                    Section("Switch home") {
                        ForEach(quickSwitchHomes) { home in
                            Button {
                                router.selectHome(home)
                            } label: {
                                Label(home.displayName, systemImage: home == selectedHome ? "checkmark" : homeSymbol(home))
                            }
                        }
                        Button("All homes…", systemImage: "house.lodge") {
                            router.path.append(.homes)
                        }
                    }
                }
                Picker("Layout", selection: $layout) {
                    Label("List", systemImage: "list.bullet").tag(HomeLayout.list)
                    Label("Grid", systemImage: "square.grid.2x2").tag(HomeLayout.grid)
                }
                Picker("Sort by", selection: $sort) {
                    ForEach(PlantSort.allCases, id: \.self) { option in
                        Text(option.title).tag(option)
                    }
                }
                Divider()
                if let selectedHome, selectedHome.isOwnedByMe {
                    Button("Share…", systemImage: "person.crop.circle.badge.plus") {
                        sharingHome = selectedHome
                    }
                }
                Button("Archive", systemImage: "archivebox") {
                    router.path.append(.archive)
                }
                if homes.count <= 1 {
                    Button("Homes", systemImage: "house") {
                        router.path.append(.homes)
                    }
                }
                Button("Settings", systemImage: "gearshape") {
                    router.path.append(.settings)
                }
            } label: {
                // With several homes the menu is mainly the home switcher, so it shows a house.
                if homes.count > 1 {
                    Label("Switch home and view options", systemImage: "house")
                } else {
                    Label("View options", systemImage: "line.3.horizontal.decrease")
                }
            }
        }
        ToolbarItemGroup(placement: .topBarTrailing) {
            Button {
                router.isScanning = true
            } label: {
                Label("Scan QR code", systemImage: "qrcode.viewfinder")
            }
            Button {
                isEnteringCode = true
            } label: {
                Label("Enter code", systemImage: "number")
            }
        }
        if canEdit {
            ToolbarSpacer(.fixed, placement: .topBarTrailing)
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    router.createPlant()
                } label: {
                    Label("New plant", systemImage: "plus")
                }
            }
        }
    }

    private var sortedFilteredPlants: [Plant] {
        let query = searchText.trimmingCharacters(in: .whitespaces)
        let filtered = query.isEmpty ? plants : plants.filter { plant in
            plant.name.localizedStandardContains(query)
                || plant.species.localizedStandardContains(query)
                || plant.code.localizedStandardContains(query)
        }
        switch sort {
        case .name:
            return filtered.sorted(by: Self.isOrderedByName)
        case .lastWatered:
            // Never watered first, then oldest watering first.
            return Self.sorted(filtered) { $0.lastWatering?.date ?? .distantPast }
        case .wateringDue:
            // Plants without a reminder go last.
            return Self.sorted(filtered) { $0.nextWateringDate() ?? .distantFuture }
        }
    }

    private static func isOrderedByName(_ lhs: Plant, _ rhs: Plant) -> Bool {
        lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
    }

    /// Sorts ascending by a date computed once per plant; ties are ordered by name.
    private static func sorted(_ plants: [Plant], by date: (Plant) -> Date) -> [Plant] {
        let keyed: [(plant: Plant, date: Date)] = plants.map { ($0, date($0)) }
        let ordered = keyed.sorted { lhs, rhs in
            if lhs.date != rhs.date {
                return lhs.date < rhs.date
            }
            return isOrderedByName(lhs.plant, rhs.plant)
        }
        return ordered.map(\.plant)
    }
}

#Preview {
    let container = SampleData.makePreviewContainer()
    NavigationStack {
        PlantListView()
    }
    .environment(AppRouter(defaults: UserDefaults(suiteName: "preview") ?? .standard))
    .environment(SyncCoordinator(container: container))
    .environment(ShareManager(container: container, sync: SyncCoordinator(container: container)))
    .environment(NetworkMonitor())
    .modelContainer(container)
}
