import Foundation
import SwiftData

/// Access of one share participant to a home, managed by the owner.
/// Synced so that guests can see when their access ends.
@Model
final class HomeAccess {
    @Attribute(.preserveValueOnDeletion) var id: UUID = UUID()
    /// User record name if known, otherwise `email:<address>` or `phone:<number>`.
    /// Several keys are separated by newlines (see `ParticipantKey`).
    var participantKey: String = ""
    var displayName: String = ""
    /// `nil` means permanent access.
    var expiresAt: Date?
    var modifiedAt: Date = Date.now

    var home: Home?

    init(id: UUID = UUID(), participantKey: String, displayName: String, expiresAt: Date?) {
        self.id = id
        self.participantKey = participantKey
        self.displayName = displayName
        self.expiresAt = expiresAt
    }
}
