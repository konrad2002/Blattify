import SwiftUI
import SwiftData

/// Settings of one home: name, reminders on this iPhone, members and deletion.
struct HomeDetailView: View {
    let home: Home

    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @Environment(AppRouter.self) private var router
    @State private var name = ""
    @State private var isConfirmingDelete = false
    @State private var errorMessage: String?

    var body: some View {
        Form {
            Section {
                if home.isOwnedByMe {
                    TextField(String(localized: "My Plants"), text: $name)
                        .onSubmit(saveName)
                } else {
                    LabeledContent("Name", value: home.displayName)
                }
                LabeledContent("Plants", value: home.activePlants.count.formatted())
                if !home.isOwnedByMe {
                    LabeledContent("Access") {
                        Text(home.canEdit() ? "Can edit" : "View only")
                    }
                    if let until = home.accessUntil {
                        LabeledContent("Access until", value: until.formatted(date: .long, time: .omitted))
                    }
                }
            } header: {
                Text("Home")
            }

            Section {
                Toggle("Watering reminders on this iPhone", isOn: remindersBinding)
            } footer: {
                Text("Each person decides on their own iPhone whether they get reminders for the plants in this home.")
            }

            Section {
                Button("Show plants", systemImage: "leaf") {
                    router.selectHome(home)
                    router.path = []
                }
            }

            if home.isOwnedByMe && !home.isPersonal {
                Section {
                    Button("Delete home", systemImage: "trash", role: .destructive) {
                        isConfirmingDelete = true
                    }
                }
            }
        }
        .navigationTitle(home.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { name = home.name }
        .onDisappear(perform: saveName)
        .confirmationDialog(
            Text("Delete \(home.displayName)?"),
            isPresented: $isConfirmingDelete,
            titleVisibility: .visible
        ) {
            Button("Delete home", role: .destructive, action: deleteHome)
        } message: {
            Text("^[\((home.plants ?? []).count) plant](inflect: true) with all entries and photos will be deleted. Their codes will not be used again.")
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

    private var remindersBinding: Binding<Bool> {
        Binding {
            home.remindersEnabled
        } set: { isEnabled in
            home.remindersEnabled = isEnabled
            save()
            if isEnabled {
                Task { await ReminderScheduler.requestAuthorizationIfNeeded() }
            }
        }
    }

    private func saveName() {
        guard home.isOwnedByMe, !home.isDeleted else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != home.name else { return }
        home.name = trimmed
        save()
    }

    private func deleteHome() {
        // Leave this screen first; a view must not render a deleted model.
        router.path.removeAll { $0 == .home(home) }
        if router.selectedHomeID == home.id {
            router.selectedHomeID = nil
        }
        Task {
            try? await Task.sleep(for: .milliseconds(600))
            do {
                try modelContext.deleteHome(home)
            } catch {
                router.errorMessage = error.localizedDescription
            }
        }
    }

    private func save() {
        do {
            try modelContext.save()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

#Preview {
    let container = SampleData.makePreviewContainer()
    let homes = (try? container.mainContext.fetch(FetchDescriptor<Home>())) ?? []
    NavigationStack {
        if let home = homes.first(where: { $0.name == "Office" }) {
            HomeDetailView(home: home)
        }
    }
    .environment(AppRouter(defaults: UserDefaults(suiteName: "preview") ?? .standard))
    .modelContainer(container)
}
