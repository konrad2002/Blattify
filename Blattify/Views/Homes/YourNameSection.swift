import SwiftUI

/// Form section to enter the name other members of shared homes see.
struct YourNameSection: View {
    @Environment(SyncCoordinator.self) private var sync
    @State private var name = ""
    @FocusState private var isFocused: Bool

    var body: some View {
        Section {
            TextField("Your name", text: $name)
                .textContentType(.name)
                .textInputAutocapitalization(.words)
                .focused($isFocused)
                .onSubmit(save)
                .onChange(of: isFocused) { _, isFocused in
                    if !isFocused { save() }
                }
                .onAppear { name = sync.memberNames.myName }
                .onDisappear(perform: save)
        } header: {
            Text("Your name")
        } footer: {
            Text("Members of shared homes see this name next to your entries.")
        }
    }

    private func save() {
        sync.setMyName(name)
    }
}
