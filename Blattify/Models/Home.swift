import Foundation
import SwiftData

/// A group of plants that can be shared with other people (one CloudKit record zone per home).
/// Every user has exactly one personal home; more homes are optional.
@Model
final class Home {
    @Attribute(.preserveValueOnDeletion) var id: UUID = UUID()
    /// Empty for the personal home until the user renames it (shown as "My Plants").
    var name: String = ""
    var kindRaw: String = HomeKind.custom.rawValue
    var createdAt: Date = Date.now
    /// Last-writer-wins timestamp for sync conflicts.
    var modifiedAt: Date = Date.now

    // MARK: Local-only (never synced)

    /// CloudKit zone name: `personal` for the personal home, otherwise `home-<uuid>`.
    @Attribute(.preserveValueOnDeletion) var zoneName: String = ""
    /// Owner of the zone; `CKCurrentUserDefaultName` (`__defaultOwner__`) for own homes.
    @Attribute(.preserveValueOnDeletion) var ownerName: String = Home.currentUserOwnerName
    var roleRaw: String = HomeRole.owner.rawValue
    /// Guest side: the end of my own access, if the owner limited it.
    var accessUntil: Date?
    /// Watering reminders for this home on this device.
    var remindersEnabled: Bool = true
    /// Last successful fetch of this home's zone.
    var lastFetchedAt: Date?
    /// Owner side: the zone has a share.
    var isShared: Bool = false
    /// Guest side: the owner's name, from the share.
    var ownerDisplayName: String?

    @Relationship(deleteRule: .cascade, inverse: \Plant.home)
    var plants: [Plant]? = []

    @Relationship(deleteRule: .cascade, inverse: \RetiredPlantCode.home)
    var retiredCodes: [RetiredPlantCode]? = []

    @Relationship(deleteRule: .cascade, inverse: \HomeAccess.home)
    var accesses: [HomeAccess]? = []

    init(id: UUID = UUID(), name: String = "", kind: HomeKind = .custom, createdAt: Date = .now) {
        self.id = id
        self.name = name
        self.kindRaw = kind.rawValue
        self.createdAt = createdAt
        self.modifiedAt = createdAt
        self.zoneName = kind == .personal ? Home.personalZoneName : "home-\(id.uuidString)"
    }
}

extension Home {
    /// Same value as CloudKit's `CKCurrentUserDefaultName`.
    nonisolated static let currentUserOwnerName = "__defaultOwner__"
    nonisolated static let personalZoneName = "personal"

    var kind: HomeKind { HomeKind(rawValue: kindRaw) ?? .custom }

    var role: HomeRole {
        get { HomeRole(rawValue: roleRaw) ?? .viewer }
        set { roleRaw = newValue.rawValue }
    }

    var isPersonal: Bool { kind == .personal }
    var isOwnedByMe: Bool { role == .owner }

    /// `true` if the current user may change data in this home. A guest whose access ended
    /// is read-only until the owner removes them.
    func canEdit(now: Date = .now) -> Bool {
        switch role {
        case .owner: true
        case .editor: accessUntil.map { now < $0 } ?? true
        case .viewer: false
        }
    }

    /// Name shown in the UI; the personal home is called "My Plants" until renamed.
    var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return isPersonal ? String(localized: "My Plants") : String(localized: "Unnamed home")
        }
        return trimmed
    }

    /// Other people can see or change this home.
    var isSharedWithOthers: Bool { isShared || !isOwnedByMe }

    /// Name of the member with this user record name, `nil` for the current user or unknown people.
    func memberName(forUserRecordName recordName: String?) -> String? {
        guard let recordName, recordName != Home.currentUserOwnerName else { return nil }
        if recordName == ownerName {
            return ownerDisplayName.flatMap { $0.isEmpty ? nil : $0 }
        }
        let name = (accesses ?? []).first { access in
            access.participantKey.split(separator: "\n").contains { $0 == recordName }
        }?.displayName
        return name.flatMap { $0.isEmpty ? nil : $0 }
    }

    var activePlants: [Plant] {
        (plants ?? []).filter { !$0.isArchived }
    }
}

nonisolated enum HomeKind: String, Codable, Sendable {
    case personal
    case custom
}

nonisolated enum HomeRole: String, Codable, Sendable {
    case owner
    case editor
    case viewer
}
