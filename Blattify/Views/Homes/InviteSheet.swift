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
    @State private var existingShare: CKShare?
    @State private var isLoading = true

    private var tomorrow: Date {
        Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: .now)) ?? .now
    }

    private var options: CKAllowedSharingOptions {
        CKAllowedSharingOptions(
            allowedParticipantPermissionOptions: canEdit ? .readWrite : .readOnly,
            allowedParticipantAccessOptions: .specifiedRecipientsOnly
        )
    }

    var body: some View {
        NavigationStack {
            Form {
                if sync.accountStatus != .available || !sync.isEnabled {
                    Section {
                        Label("Sharing needs iCloud. Sign in to iCloud and turn on iCloud Sync in Settings.",
                              systemImage: "exclamationmark.icloud")
                    }
                }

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
                    ShareLink(
                        item: HomeShareItem(homeID: home.id, manager: shareManager, existingShare: existingShare, options: options),
                        preview: SharePreview(home.displayName, image: Image(systemName: "leaf"))
                    ) {
                        Label("Choose people…", systemImage: "person.crop.circle.badge.plus")
                    }
                    .disabled(isLoading || sync.accountStatus != .available || !sync.isEnabled)
                    .simultaneousGesture(TapGesture().onEnded(registerInvite))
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
            .task {
                existingShare = try? await shareManager.existingShare(for: home)
                isLoading = false
            }
        }
    }

    /// The share sheet reports new participants later; remember what was chosen for them.
    private func registerInvite() {
        let expiry = isTemporary ? Calendar.current.date(bySettingHour: 23, minute: 59, second: 0, of: endDate) : nil
        shareManager.beginInvite(for: home, options: .init(permission: canEdit ? .readWrite : .readOnly, expiresAt: expiry))
    }
}
