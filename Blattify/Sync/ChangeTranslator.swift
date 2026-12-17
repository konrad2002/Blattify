import Foundation

/// A local change to one synced model, prepared from SwiftData history.
nonisolated struct LocalChange: Hashable, Sendable {
    enum Kind: Hashable, Sendable {
        case upsert
        case delete
    }

    let type: SyncRecordType
    let id: UUID
    let kind: Kind
    /// Zone the model belongs to now (`nil` for deletions or orphans).
    var currentZone: ZoneRef?
    /// Zones that hold an uploaded version, from `SyncRecordMeta` (empty if never uploaded).
    var previousZones: [ZoneRef] = []
}

/// An operation for one of the sync engines.
nonisolated enum SyncOperation: Hashable, Sendable {
    case saveZone(ZoneRef)
    case deleteZone(ZoneRef)
    case saveRecord(ZoneRef, recordName: String)
    case deleteRecord(ZoneRef, recordName: String)

    var zone: ZoneRef {
        switch self {
        case .saveZone(let zone), .deleteZone(let zone), .saveRecord(let zone, _), .deleteRecord(let zone, _): zone
        }
    }
}

/// Turns local changes into CloudKit operations. Pure, so the rules are testable.
nonisolated enum ChangeTranslator {
    /// - Parameter canWrite: Whether the user may change data in a zone (view-only guests may not).
    static func operations(for changes: [LocalChange], canWrite: (ZoneRef) -> Bool) -> [SyncOperation] {
        // Records in deleted zones disappear with the zone.
        let deletedZones = Set(changes.filter { $0.type == .home && $0.kind == .delete }
            .flatMap(\.previousZones).filter(\.isOwn))

        var operations: [SyncOperation] = []
        var seen = Set<SyncOperation>()
        func add(_ operation: SyncOperation) {
            if seen.insert(operation).inserted {
                operations.append(operation)
            }
        }

        for change in changes {
            let recordName = change.type.recordName(for: change.id)
            switch (change.type, change.kind) {
            case (.home, .upsert):
                // Only the owner changes the home itself; the zone is created with it.
                guard let zone = change.currentZone, zone.isOwn else { continue }
                add(.saveZone(zone))
                add(.saveRecord(zone, recordName: recordName))

            case (.home, .delete):
                for zone in change.previousZones where zone.isOwn {
                    add(.deleteZone(zone))
                }

            case (_, .upsert):
                guard let zone = change.currentZone, canWrite(zone), !deletedZones.contains(zone) else { continue }
                for previous in change.previousZones
                where previous != zone && canWrite(previous) && !deletedZones.contains(previous) {
                    // Moved to another home: remove it from the old zone.
                    add(.deleteRecord(previous, recordName: recordName))
                }
                add(.saveRecord(zone, recordName: recordName))

            case (_, .delete):
                for zone in change.previousZones where canWrite(zone) && !deletedZones.contains(zone) {
                    add(.deleteRecord(zone, recordName: recordName))
                }
            }
        }
        return operations
    }
}

/// Last-writer-wins for a record that was changed on the server and locally.
nonisolated enum ConflictResolver {
    enum Resolution: Equatable, Sendable {
        /// The server version is newer: apply it locally.
        case applyServer
        /// The local version is newer (or equal): send it again on top of the server version.
        case keepLocal
    }

    static func resolve(localModifiedAt: Date?, serverModifiedAt: Date?) -> Resolution {
        guard let server = serverModifiedAt else { return .keepLocal }
        guard let local = localModifiedAt else { return .applyServer }
        return server > local ? .applyServer : .keepLocal
    }

    /// Whether a fetched record should overwrite the local model.
    static func shouldApply(incoming: Date?, local: Date?) -> Bool {
        guard let local else { return true }
        guard let incoming else { return false }
        return incoming >= local
    }
}
