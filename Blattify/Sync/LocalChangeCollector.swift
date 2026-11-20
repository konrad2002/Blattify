import Foundation
import SwiftData

/// A model that is synced as its own CloudKit record.
protocol SyncedModel: PersistentModel {
    var id: UUID { get }
    var modifiedAt: Date { get set }
}

extension Home: SyncedModel {}
extension HomeAccess: SyncedModel {}
extension Plant: SyncedModel {}
extension PlantEvent: SyncedModel {}
extension PestInfestation: SyncedModel {}
extension EventPhoto: SyncedModel {}
extension RetiredPlantCode: SyncedModel {}

/// Reads SwiftData history since the last processed token and turns the user's changes into
/// `LocalChange`s. Changes made by the sync engine itself are ignored. While reading, it stamps
/// `modifiedAt` with the time of the change (used for last-writer-wins).
struct LocalChangeCollector {
    /// Fresh context with the `sync` author, so stamping is not collected again.
    let context: ModelContext

    private var store: SyncStore { SyncStore(context: context) }

    /// - Returns: The changes in order and the token of the newest transaction read.
    func collect(since token: DefaultHistoryToken?) throws -> (changes: [LocalChange], latest: DefaultHistoryToken?) {
        var descriptor = HistoryDescriptor<DefaultHistoryTransaction>()
        if let token {
            descriptor.predicate = #Predicate { $0.token > token }
        }
        let transactions = try context.fetchHistory(descriptor)

        var order: [String] = []
        var byKey: [String: LocalChange] = [:]
        func record(_ change: LocalChange) {
            let key = change.type.rawValue + change.id.uuidString
            if byKey[key] == nil {
                order.append(key)
            }
            byKey[key] = change
        }

        for transaction in transactions where transaction.author != Persistence.syncAuthor {
            // Data copied from the old store keeps its original timestamps.
            let stamp: Date? = transaction.author == Persistence.legacyAuthor ? nil : transaction.timestamp
            for change in transaction.changes {
                if let local = localChange(for: change, stamp: stamp) {
                    record(local)
                }
            }
        }

        var changes = order.compactMap { byKey[$0] }
        changes = changes.flatMap(withMovedChildren)
        return (changes, transactions.last?.token)
    }

    // MARK: - Single change

    private func localChange(for change: HistoryChange, stamp: Date?) -> LocalChange? {
        switch change {
        case .insert(let insert):
            return upsert(insert.changedPersistentIdentifier, stamp: stamp)
        case .update(let update):
            guard !Self.isLocalOnlyUpdate(update) else { return nil }
            return upsert(update.changedPersistentIdentifier, stamp: stamp)
        case .delete(let delete):
            return deletion(delete)
        @unknown default:
            return nil
        }
    }

    private func upsert(_ identifier: PersistentIdentifier, stamp: Date?) -> LocalChange? {
        guard let type = SyncRecordType(rawValue: identifier.entityName) else { return nil }
        let id: UUID? = switch type {
        case .home: touch(Home.self, identifier, stamp: stamp)
        case .homeAccess: touch(HomeAccess.self, identifier, stamp: stamp)
        case .plant: touch(Plant.self, identifier, stamp: stamp)
        case .event: touch(PlantEvent.self, identifier, stamp: stamp)
        case .infestation: touch(PestInfestation.self, identifier, stamp: stamp)
        case .photo: touch(EventPhoto.self, identifier, stamp: stamp)
        case .retiredCode: touch(RetiredPlantCode.self, identifier, stamp: stamp)
        }
        // Deleted later on; the deletion is handled by its own history entry.
        guard let id else { return nil }
        return LocalChange(type: type, id: id, kind: .upsert,
                           currentZone: store.zone(of: type, id: id),
                           previousZone: previousZone(type, id))
    }

    /// Returns the model's UUID and stamps `modifiedAt`.
    private func touch<M: SyncedModel>(_ type: M.Type, _ identifier: PersistentIdentifier, stamp: Date?) -> UUID? {
        var descriptor = FetchDescriptor<M>(predicate: #Predicate { $0.persistentModelID == identifier })
        descriptor.fetchLimit = 1
        guard let model = try? context.fetch(descriptor).first else { return nil }
        if let stamp, stamp > model.modifiedAt {
            model.modifiedAt = stamp
        }
        return model.id
    }

    private func deletion(_ delete: any HistoryDelete) -> LocalChange? {
        if let home = delete as? DefaultHistoryDelete<Home> {
            guard let id = home.tombstone[\.id] as? UUID,
                  let zoneName = home.tombstone[\.zoneName] as? String,
                  let ownerName = home.tombstone[\.ownerName] as? String else { return nil }
            return LocalChange(type: .home, id: id, kind: .delete,
                               previousZone: ZoneRef(zoneName: zoneName, ownerName: ownerName))
        }
        let pair: (SyncRecordType, UUID?)? = if let delete = delete as? DefaultHistoryDelete<HomeAccess> {
            (.homeAccess, delete.tombstone[\.id] as? UUID)
        } else if let delete = delete as? DefaultHistoryDelete<Plant> {
            (.plant, delete.tombstone[\.id] as? UUID)
        } else if let delete = delete as? DefaultHistoryDelete<PlantEvent> {
            (.event, delete.tombstone[\.id] as? UUID)
        } else if let delete = delete as? DefaultHistoryDelete<PestInfestation> {
            (.infestation, delete.tombstone[\.id] as? UUID)
        } else if let delete = delete as? DefaultHistoryDelete<EventPhoto> {
            (.photo, delete.tombstone[\.id] as? UUID)
        } else if let delete = delete as? DefaultHistoryDelete<RetiredPlantCode> {
            (.retiredCode, delete.tombstone[\.id] as? UUID)
        } else {
            nil
        }
        guard let (type, id) = pair, let id else { return nil }
        return LocalChange(type: type, id: id, kind: .delete, previousZone: previousZone(type, id))
    }

    private func previousZone(_ type: SyncRecordType, _ id: UUID) -> ZoneRef? {
        store.meta(type.recordName(for: id)).map { ZoneRef(zoneName: $0.zoneName, ownerName: $0.ownerName) }
    }

    /// Updates that only touch relationships or local-only fields don't change the record.
    static func isLocalOnlyUpdate(_ update: any HistoryUpdate) -> Bool {
        if let update = update as? DefaultHistoryUpdate<Plant> {
            let ignored: Set<PartialKeyPath<Plant>> = [\.events, \.infestations, \.children]
            return !update.updatedAttributes.isEmpty && update.updatedAttributes.allSatisfy(ignored.contains)
        }
        if let update = update as? DefaultHistoryUpdate<Home> {
            let ignored: Set<PartialKeyPath<Home>> = [
                \.plants, \.retiredCodes, \.accesses, \.zoneName, \.ownerName, \.roleRaw,
                \.accessUntil, \.remindersEnabled, \.lastFetchedAt, \.isShared, \.ownerDisplayName,
            ]
            return !update.updatedAttributes.isEmpty && update.updatedAttributes.allSatisfy(ignored.contains)
        }
        if let update = update as? DefaultHistoryUpdate<PlantEvent> {
            let ignored: Set<PartialKeyPath<PlantEvent>> = [\.photos, \.createdByUserRecordName]
            return !update.updatedAttributes.isEmpty && update.updatedAttributes.allSatisfy(ignored.contains)
        }
        if let update = update as? DefaultHistoryUpdate<PestInfestation> {
            let ignored: Set<PartialKeyPath<PestInfestation>> = [\.photos]
            return !update.updatedAttributes.isEmpty && update.updatedAttributes.allSatisfy(ignored.contains)
        }
        return false
    }

    /// A plant moved to another home takes its entries and photos along to the new zone.
    private func withMovedChildren(_ change: LocalChange) -> [LocalChange] {
        guard change.type == .plant, change.kind == .upsert,
              let previous = change.previousZone, let current = change.currentZone, previous != current,
              let plant = store.plant(change.id) else { return [change] }

        var result = [change]
        func add(_ type: SyncRecordType, _ id: UUID) {
            result.append(LocalChange(type: type, id: id, kind: .upsert, currentZone: current,
                                      previousZone: previousZone(type, id)))
        }
        for event in plant.events ?? [] {
            add(.event, event.id)
            for photo in event.photos ?? [] { add(.photo, photo.id) }
        }
        for infestation in plant.infestations ?? [] {
            add(.infestation, infestation.id)
            for photo in infestation.photos ?? [] { add(.photo, photo.id) }
        }
        return result
    }
}
