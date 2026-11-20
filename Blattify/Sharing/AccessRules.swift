import CloudKit
import Foundation

/// Identifies a share participant across invitation and acceptance: before accepting, only the
/// email address or phone number is known; afterwards also the user record name.
nonisolated struct ParticipantKey: Hashable, Sendable {
    let keys: Set<String>

    init(keys: Set<String>) {
        self.keys = keys.filter { !$0.isEmpty }
    }

    init(userRecordName: String?, email: String?, phone: String?) {
        var keys = Set<String>()
        if let userRecordName { keys.insert(userRecordName) }
        if let email { keys.insert("email:\(email.lowercased())") }
        if let phone { keys.insert("phone:\(phone.filter { $0.isNumber || $0 == "+" })") }
        self.init(keys: keys)
    }

    init(participant: CKShare.Participant) {
        let identity = participant.userIdentity
        self.init(userRecordName: identity.userRecordID?.recordName,
                  email: identity.lookupInfo?.emailAddress,
                  phone: identity.lookupInfo?.phoneNumber)
    }

    /// Stored form in `HomeAccess.participantKey`: newline-separated, sorted.
    init(stored: String) {
        self.init(keys: Set(stored.split(separator: "\n").map(String.init)))
    }

    var stored: String { keys.sorted().joined(separator: "\n") }

    func matches(_ other: ParticipantKey) -> Bool {
        !keys.isDisjoint(with: other.keys)
    }

    func merged(with other: ParticipantKey) -> ParticipantKey {
        ParticipantKey(keys: keys.union(other.keys))
    }
}

/// Decides what to do with time-limited access on the owner's device. Pure, so it is testable.
nonisolated enum AccessExpiryPlanner {
    struct Access: Equatable, Sendable {
        let id: UUID
        let expiresAt: Date?
    }

    enum Action: Equatable, Sendable {
        /// Ended recently: remove silently and tell the owner.
        case remove(UUID)
        /// Ended long ago (the owner's iPhone was off or the app didn't run): ask first.
        case askOwner(UUID)
    }

    /// Removal later than this after the end date needs the owner's confirmation.
    static let lateThreshold: TimeInterval = 24 * 60 * 60

    static func actions(for accesses: [Access], now: Date) -> [Action] {
        accesses.compactMap { access in
            guard let end = access.expiresAt, end <= now else { return nil }
            return now.timeIntervalSince(end) <= lateThreshold ? .remove(access.id) : .askOwner(access.id)
        }
    }
}

/// Role of the current user in a shared zone.
nonisolated enum ShareRoles {
    static func role(isOwner: Bool, permission: CKShare.ParticipantPermission?) -> HomeRole {
        if isOwner { return .owner }
        return permission == .readWrite ? .editor : .viewer
    }

    /// Participants that were added since `known` (the owner is never included).
    static func newParticipants(_ participants: [ParticipantKey], known: [ParticipantKey]) -> [ParticipantKey] {
        participants.filter { participant in
            !known.contains { $0.matches(participant) }
        }
    }
}
