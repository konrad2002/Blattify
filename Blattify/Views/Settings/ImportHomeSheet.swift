import SwiftData
import SwiftUI

/// Asks where to put a backup's plants that have no home, when the selected home can't be edited.
/// Closing the sheet without choosing imports nothing.
struct ImportHomeSheet: View {
    let unavailableHome: Home
    let onChoose: (Home) -> Void

    @Environment(\.dismiss) private var dismiss
    @Query private var homes: [Home]
    @State private var home: Home?

    private var choices: [Home] {
        HomeRules.homesForNewPlants(homes)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Home", selection: $home) {
                        ForEach(choices) { choice in
                            Text(choice.displayName).tag(Optional(choice))
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                } header: {
                    Text("You can't add plants to “\(unavailableHome.displayName)”. Choose another home.")
                        .textCase(nil)
                } footer: {
                    Text("Plants without a home in the backup are added to this home.")
                }
            }
            .navigationTitle("Import backup")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Import") {
                        if let home { onChoose(home) }
                    }
                    .disabled(home.map { !choices.contains($0) } ?? true)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
