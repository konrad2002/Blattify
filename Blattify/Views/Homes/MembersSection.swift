import CloudKit
import SwiftUI

/// People with access to a home. The owner can change permissions and end dates and remove people.
struct MembersSection: View {
    let home: Home
    let onInvite: () -> Void

    @Environment(ShareManager.self) private var shareManager
    @State private var members: [ShareManager.Member] = []
    @State private var isLoading = false
    @State private var editingMember: ShareManager.Member?
    @State private var errorMessage: String?

    var body: some View {
        Section {
            if isLoading && members.isEmpty {
                ProgressView()
            }
            ForEach(members) { member in
                Button {
                    if home.isOwnedByMe && !member.isOwner {
                        editingMember = member
                    }
                } label: {
                    MemberRow(member: member)
                }
                .buttonStyle(.plain)
                .swipeActions {
                    if home.isOwnedByMe && !member.isOwner {
                        Button("Remove", systemImage: "person.crop.circle.badge.minus", role: .destructive) {
                            Task { await remove(member) }
                        }
                    }
                }
            }
            if home.isOwnedByMe {
                Button("Invite people", systemImage: "person.crop.circle.badge.plus", action: onInvite)
            }
        } header: {
            Text("Members")
        } footer: {
            if home.isOwnedByMe && members.count <= 1 {
                Text("Share this home with roommates or a plant sitter. They see all plants and can log care.")
            }
        }
        .task(id: home.isShared) {
            await load()
        }
        .sheet(item: $editingMember) { member in
            MemberEditSheet(home: home, member: member) {
                Task { await load() }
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

    private func load() async {
        isLoading = true
        defer { isLoading = false }
        do {
            members = try await shareManager.members(of: home)
        } catch {
            // Offline: keep what is shown.
        }
    }

    private func remove(_ member: ShareManager.Member) async {
        do {
            try await shareManager.remove(member.key, from: home)
            await load()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

private struct MemberRow: View {
    let member: ShareManager.Member

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: member.isOwner ? "person.crop.circle.fill" : "person.crop.circle")
                .font(.title2)
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(member.name)
                    .font(.headline)
                HStack(spacing: 6) {
                    if member.isOwner {
                        Text("Owner")
                    } else {
                        Text(member.permission == .readWrite ? "Can edit" : "View only")
                        if member.isPending {
                            Text(verbatim: "·")
                            Text("Invited")
                        }
                    }
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
                if let end = member.access?.expiresAt {
                    Text("Access until \(end.formatted(date: .abbreviated, time: .omitted))")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// Change a member's permission and access end.
private struct MemberEditSheet: View {
    let home: Home
    let member: ShareManager.Member
    let onChange: () -> Void

    @Environment(ShareManager.self) private var shareManager
    @Environment(\.dismiss) private var dismiss
    @State private var canEdit = true
    @State private var isTemporary = false
    @State private var endDate = Date.now
    @State private var isSaving = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Permission", selection: $canEdit) {
                        Text("Can edit").tag(true)
                        Text("View only").tag(false)
                    }
                    .pickerStyle(.segmented)
                }
                Section {
                    Picker("Access", selection: $isTemporary.animation()) {
                        Text("Permanent").tag(false)
                        Text("Until a date").tag(true)
                    }
                    if isTemporary {
                        DatePicker("Until", selection: $endDate, displayedComponents: .date)
                    }
                }
                Section {
                    Button("Remove access", systemImage: "person.crop.circle.badge.minus", role: .destructive) {
                        Task {
                            try? await shareManager.remove(member.key, from: home)
                            onChange()
                            dismiss()
                        }
                    }
                }
            }
            .navigationTitle(member.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { Task { await save() } }
                        .disabled(isSaving)
                }
            }
            .onAppear {
                canEdit = member.permission == .readWrite
                isTemporary = member.access?.expiresAt != nil
                endDate = member.access?.expiresAt ?? Calendar.current.date(byAdding: .day, value: 14, to: .now) ?? .now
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

    private func save() async {
        isSaving = true
        defer { isSaving = false }
        do {
            let permission: CKShare.ParticipantPermission = canEdit ? .readWrite : .readOnly
            if permission != member.permission {
                try await shareManager.setPermission(permission, for: member.key, in: home)
            }
            let end = isTemporary ? Calendar.current.date(bySettingHour: 23, minute: 59, second: 0, of: endDate) : nil
            shareManager.setAccessEnd(end, for: member, in: home)
            onChange()
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
