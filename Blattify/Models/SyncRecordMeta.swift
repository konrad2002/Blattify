import Foundation
import SwiftData

/// Local-only sync bookkeeping for one CloudKit record. Kept apart from the domain models
/// so they stay free of CloudKit details.
@Model
final class SyncRecordMeta {
    /// e.g. `Plant_<uuid>`.
    var recordName: String = ""
    var zoneName: String = ""
    var ownerName: String = ""
    /// Encoded system fields of the last known server record (change tag etc.).
    var systemFields: Data?
    /// Record name of a parent that had not arrived yet when this record was applied.
    var pendingParentID: String?

    init(recordName: String, zoneName: String, ownerName: String) {
        self.recordName = recordName
        self.zoneName = zoneName
        self.ownerName = ownerName
    }
}
