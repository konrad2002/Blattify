import CloudKit
import Foundation
import SwiftData
import SwiftUI
import os

extension CKShare {
    /// Everyone except the owner, with what CloudKit knows about them.
    var guests: [SyncStore.Guest] {
        participants.filter { $0.role != .owner && $0.acceptanceStatus != .removed }.map {
            SyncStore.Guest(key: ParticipantKey(participant: $0), name: ShareManager.knownName(of: $0))
        }
    }
}

/// Sharing a home with other iCloud users through a zone-wide `CKShare`: inviting, managing
/// members, ending time-limited access, leaving and accepting invitations.
@Observable
final class ShareManager {
    /// A person with access to a home, combining the CloudKit participant and the owner's access settings.
    struct Member: Identifiable {
        let id: String
        let name: String
        let isOwner: Bool
        let isPending: Bool
        let permission: CKShare.ParticipantPermission
        let key: ParticipantKey
        let access: HomeAccess?
    }

    /// Invite settings chosen before the system share sheet opens.
    struct InviteOptions {
        var permission: CKShare.ParticipantPermission
        var expiresAt: Date?
    }

    /// An access that ended long ago and needs the owner's decision.
    struct LateExpiry: Identifiable, Equatable {
        let id: UUID
        let guestName: String
        let homeName: String
        let endedAt: Date
    }

    enum LateDecision {
        case remove
        case extendOneWeek
        case keepPermanently
    }

    /// Ended accesses waiting for the owner's decision (shown as an alert).
    var lateExpirations: [LateExpiry] = []
    /// Name of a home that was just joined (shown as a toast).
    var joinedHomeName: String?
    var isAccepting = false
    /// After joining: ask for a name, so the other members know who logged an entry.
    var asksForName = false
    var errorMessage: String?

    let ckContainer: CKContainer
    private let container: ModelContainer
    private let sync: SyncCoordinator
    @ObservationIgnored private var pendingInvites: [String: InviteOptions] = [:]
    @ObservationIgnored private var observer: CKSystemSharingUIObserver?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let logger = Logger(subsystem: "com.konradweiss.Blattify", category: "Sharing")
    private static let notifiedLateKey = "sharing.notifiedLateExpirations"

    private var context: ModelContext { container.mainContext }

    init(container: ModelContainer, sync: SyncCoordinator, defaults: UserDefaults = .standard) {
        self.container = container
        self.sync = sync
        self.defaults = defaults
        ckContainer = CKContainer(identifier: Persistence.cloudKitContainerIdentifier)
    }

    /// Observes changes made in the system sharing UI (people added, sharing stopped).
    func start() {
        guard observer == nil else { return }
        let observer = CKSystemSharingUIObserver(container: ckContainer)
        observer.systemSharingUIDidSaveShareBlock = { [weak self] _, result in
            guard case .success(let share) = result else { return }
            Task { @MainActor in self?.didSaveShare(share) }
        }
        observer.systemSharingUIDidStopSharingBlock = { [weak self] recordID, result in
            guard case .success = result else { return }
            Task { @MainActor in self?.didStopSharing(in: ZoneRef(recordID.zoneID)) }
        }
        self.observer = observer
    }

    // MARK: - Shares

    private func database(for home: Home) -> CKDatabase {
        home.isOwnedByMe ? ckContainer.privateCloudDatabase : ckContainer.sharedCloudDatabase
    }

    private func shareID(for home: Home) -> CKRecord.ID {
        CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID: home.zoneRef.zoneID)
    }

    /// The home's share, or `nil` if it is not shared.
    func existingShare(for home: Home) async throws -> CKShare? {
        do {
            return try await database(for: home).record(for: shareID(for: home)) as? CKShare
        } catch let error as CKError where error.code == .unknownItem || error.code == .zoneNotFound {
            return nil
        }
    }

    private func home(_ id: UUID) -> Home? {
        var descriptor = FetchDescriptor<Home>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return try? context.fetch(descriptor).first
    }

    /// Creates the share of a home (called by the system share sheet).
    /// The home's zone and records are uploaded first, because a share needs an existing zone.
    func prepareShare(homeID: UUID) async throws -> CKShare {
        guard let home = home(homeID), home.isOwnedByMe else { throw CKError(.permissionFailure) }
        // A zone-wide share needs the zone on the server; create it right away instead of waiting
        // for the sync engine (saving an existing zone again does nothing). The records follow
        // through normal sync and become visible to participants as they arrive.
        _ = try await ckContainer.privateCloudDatabase.modifyRecordZones(
            saving: [CKRecordZone(zoneID: home.zoneRef.zoneID)], deleting: []
        )
        try? await sync.sendNow()
        if let existing = try await existingShare(for: home) {
            return existing
        }
        let share = CKShare(recordZoneID: home.zoneRef.zoneID)
        share[CKShare.SystemFieldKey.title] = home.displayName as CKRecordValue
        share.publicPermission = .none
        let results = try await ckContainer.privateCloudDatabase.modifyRecords(saving: [share], deleting: [])
        guard let saved = try results.saveResults[share.recordID]?.get() as? CKShare else {
            throw CKError(.internalError)
        }
        home.isShared = true
        try? context.save()
        return saved
    }

    /// Remembers the invite settings until the system UI reports the new participants.
    func beginInvite(for home: Home, options: InviteOptions) {
        pendingInvites[home.zoneName] = options
    }

    /// Creates the share if needed and opens the system sharing screen to invite people.
    /// Throws if the share can't be created (no iCloud, offline, …); the caller shows the error.
    func showInviteUI(for home: Home, options: InviteOptions) async throws {
        guard sync.isEnabled, sync.accountStatus == .available else {
            throw ShareError.iCloudUnavailable
        }
        beginInvite(for: home, options: options)
        let share = try await prepareShare(homeID: home.id)
        CloudSharingPresenter.present(
            share: share,
            container: ckContainer,
            title: home.displayName,
            permission: options.permission,
            onSave: { [weak self] share in self?.didSaveShare(share) },
            onStop: { [weak self] in self?.didStopSharing(in: home.zoneRef) },
            onError: { [weak self] error in self?.errorMessage = error.localizedDescription }
        )
    }

    enum ShareError: LocalizedError {
        case iCloudUnavailable

        var errorDescription: String? {
            String(localized: "Sharing needs iCloud. Sign in to iCloud and turn on iCloud Sync in Settings.")
        }
    }

    /// New participants get the chosen end date; known ones get their user record name added.
    func didSaveShare(_ share: CKShare) {
        let zone = ZoneRef(share.recordID.zoneID)
        guard zone.isOwn, let home = SyncStore(context: context).home(for: zone) else { return }
        home.isShared = true
        let options = pendingInvites.removeValue(forKey: zone.zoneName)
        SyncStore(context: context).updateAccesses(of: home, from: share.guests, addNew: .init(accessEnd: options?.expiresAt))
        save()
        sync.publishMyName()
    }

    private func didStopSharing(in zone: ZoneRef) {
        guard let home = SyncStore(context: context).home(for: zone) else { return }
        home.isShared = false
        home.accesses?.forEach(context.delete)
        save()
    }

    /// Name or address CloudKit knows, `nil` if it reveals nothing about the person.
    static func knownName(of participant: CKShare.Participant) -> String? {
        let identity = participant.userIdentity
        if let components = identity.nameComponents {
            let name = components.formatted(.name(style: .medium))
            if !name.isEmpty { return name }
        }
        return identity.lookupInfo?.emailAddress ?? identity.lookupInfo?.phoneNumber
    }

    static var unknownName: String { String(localized: "Unknown person") }

    /// Best name for a person: chosen by themselves, known to CloudKit now, or known earlier.
    private func name(for key: ParticipantKey, known: String?, stored: String?) -> String {
        let stored = stored.flatMap { $0.isEmpty ? nil : $0 }
        return sync.memberNames.name(for: key) ?? known ?? stored ?? Self.unknownName
    }

    private func name(of access: HomeAccess) -> String {
        name(for: ParticipantKey(stored: access.participantKey), known: nil, stored: access.displayName)
    }

    // MARK: - Members

    func members(of home: Home) async throws -> [Member] {
        guard let share = try await existingShare(for: home) else { return [] }
        if home.isOwnedByMe {
            SyncStore(context: context).updateAccesses(of: home, from: share.guests, addNew: .init(accessEnd: nil))
            save()
        }
        let accesses = home.accesses ?? []
        return share.participants
            .filter { $0.acceptanceStatus != .removed }
            .map { participant in
                let key = ParticipantKey(participant: participant)
                let access = accesses.first { ParticipantKey(stored: $0.participantKey).matches(key) }
                let isOwner = participant.role == .owner
                let isMe = participant == share.currentUserParticipant
                let myName = sync.memberNames.myName
                return Member(
                    id: key.stored.isEmpty ? UUID().uuidString : key.stored,
                    name: isMe && !myName.isEmpty ? myName
                        : name(for: key, known: Self.knownName(of: participant),
                               stored: isOwner ? home.ownerDisplayName : access?.displayName),
                    isOwner: isOwner,
                    isPending: participant.acceptanceStatus == .pending,
                    permission: participant.permission,
                    key: key,
                    access: access
                )
            }
            .sorted { lhs, rhs in
                if lhs.isOwner != rhs.isOwner { return lhs.isOwner }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
    }

    /// Removes a person from a home (owner only).
    func remove(_ key: ParticipantKey, from home: Home) async throws {
        if let share = try await existingShare(for: home),
           let participant = share.participants.first(where: { ParticipantKey(participant: $0).matches(key) }) {
            share.removeParticipant(participant)
            _ = try await ckContainer.privateCloudDatabase.modifyRecords(saving: [share], deleting: [])
        }
        for access in home.accesses ?? [] where ParticipantKey(stored: access.participantKey).matches(key) {
            context.delete(access)
        }
        save()
    }

    func setPermission(_ permission: CKShare.ParticipantPermission, for key: ParticipantKey, in home: Home) async throws {
        guard let share = try await existingShare(for: home),
              let participant = share.participants.first(where: { ParticipantKey(participant: $0).matches(key) }) else { return }
        participant.permission = permission
        _ = try await ckContainer.privateCloudDatabase.modifyRecords(saving: [share], deleting: [])
    }

    /// Sets or removes the end of a person's access (owner only).
    func setAccessEnd(_ date: Date?, for member: Member, in home: Home) {
        if let access = member.access {
            access.expiresAt = date
        } else {
            let access = HomeAccess(participantKey: member.key.stored, displayName: member.name, expiresAt: date)
            context.insert(access)
            access.home = home
        }
        save()
    }

    /// Ends sharing: everyone else loses access.
    func stopSharing(_ home: Home) async throws {
        _ = try await ckContainer.privateCloudDatabase.modifyRecords(saving: [], deleting: [shareID(for: home)])
        didStopSharing(in: home.zoneRef)
    }

    /// Guest: leave a home. The local copy is removed.
    func leave(_ home: Home) async throws {
        _ = try await ckContainer.sharedCloudDatabase.modifyRecords(saving: [], deleting: [shareID(for: home)])
        let syncContext = ModelContext(container)
        syncContext.author = Persistence.syncAuthor
        SyncStore(context: syncContext).deleteHome(in: home.zoneRef)
        try syncContext.save()
    }

    // MARK: - Accepting invitations

    /// Accepts an invitation, loads the shared home and selects it.
    func accept(_ metadata: CKShare.Metadata, router: AppRouter) async {
        isAccepting = true
        defer { isAccepting = false }
        do {
            if !sync.isEnabled {
                sync.setEnabled(true)
            }
            _ = try await ckContainer.accept(metadata)
            await sync.refreshAccountAndEngines()
            await sync.syncNow()
            sync.publishMyName()
            let zone = ZoneRef(metadata.share.recordID.zoneID)
            let canEdit = SyncStore(context: context).home(for: zone)?.canEdit() ?? false
            asksForName = canEdit && sync.memberNames.myName.isEmpty
            if let home = SyncStore(context: context).home(for: zone) {
                router.selectHome(home)
                router.path = []
                joinedHomeName = home.displayName
            } else {
                joinedHomeName = metadata.share[CKShare.SystemFieldKey.title] as? String ?? ""
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Time-limited access

    /// Removes ended accesses on the owner's device. Removals more than a day late are not done
    /// silently: in the foreground the owner is asked, in the background they get a notification.
    func enforceExpirations(interactive: Bool, now: Date = .now) async {
        guard sync.isRunning else { return }
        let homes = (try? context.fetch(FetchDescriptor<Home>())) ?? []
        var notified = Set(defaults.stringArray(forKey: Self.notifiedLateKey) ?? [])
        for home in homes where home.isOwnedByMe && home.isShared {
            let accesses = home.accesses ?? []
            let inputs = accesses.map { AccessExpiryPlanner.Access(id: $0.id, expiresAt: $0.expiresAt) }
            for action in AccessExpiryPlanner.actions(for: inputs, now: now) {
                switch action {
                case .remove(let id):
                    guard let access = accesses.first(where: { $0.id == id }) else { continue }
                    let name = name(of: access)
                    do {
                        try await remove(ParticipantKey(stored: access.participantKey), from: home)
                        ReminderScheduler.notifyGuestRemoved(guestName: name, homeName: home.displayName)
                    } catch {
                        logger.error("Removing expired access failed: \(error.localizedDescription)")
                    }
                case .askOwner(let id):
                    guard let access = accesses.first(where: { $0.id == id }), let end = access.expiresAt else { continue }
                    if interactive {
                        if !lateExpirations.contains(where: { $0.id == id }) {
                            lateExpirations.append(LateExpiry(id: id, guestName: name(of: access),
                                                              homeName: home.displayName, endedAt: end))
                        }
                    } else if notified.insert(id.uuidString).inserted {
                        ReminderScheduler.notifyLateExpiry(guestName: name(of: access), homeName: home.displayName,
                                                           accessID: id)
                    }
                }
            }
        }
        defaults.set(Array(notified), forKey: Self.notifiedLateKey)
    }

    func resolve(_ late: LateExpiry, with decision: LateDecision, now: Date = .now) async {
        lateExpirations.removeAll { $0.id == late.id }
        let id = late.id
        var descriptor = FetchDescriptor<HomeAccess>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        guard let access = try? context.fetch(descriptor).first, let home = access.home else { return }
        switch decision {
        case .remove:
            do {
                try await remove(ParticipantKey(stored: access.participantKey), from: home)
            } catch {
                errorMessage = error.localizedDescription
            }
        case .extendOneWeek:
            access.expiresAt = Calendar.current.date(byAdding: .day, value: 7, to: now)
            save()
        case .keepPermanently:
            access.expiresAt = nil
            save()
        }
    }

    private func save() {
        do {
            try context.save()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

