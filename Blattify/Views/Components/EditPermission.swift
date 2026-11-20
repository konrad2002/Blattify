import SwiftUI

extension EnvironmentValues {
    /// `false` for plants in a home the user may only view; hides all editing controls.
    @Entry var canEditPlants: Bool = true
}

extension Plant {
    /// The user may log care and edit this plant.
    var canEdit: Bool { home?.canEdit() ?? true }
    /// Only the owner of the home may delete a plant permanently.
    var canDelete: Bool { home?.isOwnedByMe ?? true }
}

/// Small badge shown instead of the editing controls in view-only homes.
struct ViewOnlyBadge: View {
    var body: some View {
        Label("View only", systemImage: "eye")
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(.secondary.opacity(0.15), in: .capsule)
            .foregroundStyle(.secondary)
    }
}
