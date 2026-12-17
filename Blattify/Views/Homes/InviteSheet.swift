import CloudKit
import SwiftUI

/// Invite people to a home: choose what they may do and for how long, then pick people in the
/// system share sheet (Messages, Mail, …). No account or login is needed besides iCloud.
struct InviteSheet: View {
    let home: Home

    @Environment(ShareManager.self) private var shareManager
    @Environment(SyncCoordinator.self) private var sync
    @Environment(\.dismiss) private var dismiss
    @State private var canEdit = true
    @State private var isTemporary = false
    @State private var endDate = Calendar.current.date(byAdding: .day, value: 14, to: .now) ?? .now
    @State private var isPreparing = false
    @State private var errorMessage: String?

    private var tomorrow: Date {
        Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: .now)) ?? .now
    }

    private var iCloudAvailable: Bool {
        sync.accountStatus == .available && sync.isEnabled
    }

    var body: some View {
        NavigationStack {
            Form {
                if !iCloudAvailable {
                    Section {
                        Label("Sharing needs iCloud. Sign in to iCloud and turn on iCloud Sync in Settings.",
                              systemImage: "exclamationmark.icloud")
                    }
                }

                YourNameSection()

                Section {
                    Picker("Permission", selection: $canEdit) {
                        Text("Can edit").tag(true)
                        Text("View only").tag(false)
                    }
                    .pickerStyle(.segmented)
                } footer: {
                    Text(canEdit
                         ? "Invited people can log care, add plants and edit them."
                         : "Invited people can see all plants and entries but can't change anything.")
                }

                Section {
                    Picker("Access", selection: $isTemporary.animation()) {
                        Text("Permanent").tag(false)
                        Text("Until a date").tag(true)
                    }
                    if isTemporary {
                        DatePicker("Until", selection: $endDate, in: tomorrow..., displayedComponents: .date)
                    }
                } footer: {
                    if isTemporary {
                        Text("Your iPhone removes their access after this day. Good for plant sitters while you're away.")
                    }
                }

                Section {
                    Button(action: invite) {
                        HStack {
                            Label("Choose people…", systemImage: "person.crop.circle.badge.plus")
                            Spacer()
                            if isPreparing {
                                ProgressView()
                            }
                        }
                    }
                    .disabled(isPreparing || !iCloudAvailable)
                } footer: {
                    Text("Everyone needs an iPhone and an Apple Account. Shared plants use your iCloud storage.")
                }
            }
            .navigationTitle("Invite people")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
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
    }

    /// Creates the share (first time) and opens the system screen to pick people. The chosen
    /// permission and end date are applied to the people added there.
    private func invite() {
        let expiry = isTemporary ? Calendar.current.date(bySettingHour: 23, minute: 59, second: 0, of: endDate) : nil
        let options = ShareManager.InviteOptions(permission: canEdit ? .readWrite : .readOnly, expiresAt: expiry)
        isPreparing = true
        Task {
            defer { isPreparing = false }
            do {
                try await shareManager.showInviteUI(for: home, options: options)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
