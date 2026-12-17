import CloudKit
import CoreData
import Foundation
import SwiftData
import os

/// Moves the data of app versions up to 1.x (SwiftData store mirrored by SwiftData's CloudKit sync)
/// into the personal home of the new store.
///
/// During a transition period the old store stays open with its CloudKit mirroring, so changes
/// from devices that are not updated yet (and the old data on fresh installs) keep arriving.
/// Every merge uses the duplicate-free backup import rules, so it can run any number of times.
/// The app never writes to the old store.
@Observable
final class LegacyMigrator {
    enum State: String {
        /// Not checked yet (e.g. no network on the first launch).
        case unknown
        /// Old data exists; the old store is open and merged.
        case active
        /// There never was old data.
        case none
        /// The user deleted the old copy.
        case cleanedUp
    }

    /// Name of the zone SwiftData/Core Data uses for CloudKit mirroring.
    nonisolated static let legacyZoneName = "com.apple.coredata.cloudkit.zone"
    /// After this long without changes from old devices, Settings suggests the cleanup.
    static let quietPeriod: TimeInterval = 30 * 24 * 60 * 60

    private(set) var state: State
    /// First merge that brought data over (existing user).
    private(set) var firstMergeAt: Date?
    /// Last merge that actually added something.
    private(set) var lastChangeAt: Date?
    private(set) var isCleaningUp = false
    /// Shown once after the first merge that brought data over.
    var showsMigrationNotice = false
    /// Set by the sync layer; cleanup is only offered when nothing is waiting to be uploaded.
    @ObservationIgnored var hasPendingUploads: () -> Bool = { false }

    nonisolated private static let logger = Logger(subsystem: "com.konradweiss.Blattify", category: "Migration")
    private let container: ModelContainer
    private let defaults: UserDefaults
    @ObservationIgnored private var legacyStore: LegacyStore?
    @ObservationIgnored private var pendingMerge: Task<Void, Never>?
    @ObservationIgnored private var observer: Task<Void, Never>?

    private enum Keys {
        static let state = "legacyMigration.state"
        static let firstMergeAt = "legacyMigration.firstMergeAt"
        static let lastChangeAt = "legacyMigration.lastChangeAt"
        static let filesPendingDeletion = "legacyMigration.filesPendingDeletion"
    }

    init(container: ModelContainer, defaults: UserDefaults = .standard) {
        self.container = container
        self.defaults = defaults
        state = defaults.string(forKey: Keys.state).flatMap(State.init(rawValue:)) ?? .unknown
        firstMergeAt = defaults.object(forKey: Keys.firstMergeAt) as? Date
        lastChangeAt = defaults.object(forKey: Keys.lastChangeAt) as? Date
    }

    /// The cleanup can be offered once the data was merged and the new sync has uploaded everything.
    var canCleanUp: Bool {
        state == .active && firstMergeAt != nil && !hasPendingUploads()
    }

    /// `true` once no old device has sent changes for a while.
    func suggestsCleanup(now: Date = .now) -> Bool {
        guard canCleanUp, let reference = lastChangeAt ?? firstMergeAt else { return false }
        return now.timeIntervalSince(reference) > Self.quietPeriod
    }

    // MARK: - Lifecycle

    func start() async {
        if defaults.bool(forKey: Keys.filesPendingDeletion) {
            deleteLegacyFiles()
        }
        switch state {
        case .none, .cleanedUp:
            return
        case .active:
            openAndMerge()
        case .unknown:
            if FileManager.default.fileExists(atPath: Persistence.legacyStoreURL.path(percentEncoded: false)) {
                setState(.active)
                openAndMerge()
            } else if let hasLegacyZone = await Self.checkLegacyZone() {
                setState(hasLegacyZone ? .active : .none)
                if hasLegacyZone {
                    openAndMerge()
                }
            }
        }
    }

    /// `true`/`false` if the old zone exists in the user's private database, `nil` if unknown
    /// (no account, no network). Without an account there is no old iCloud data to fetch.
    private static func checkLegacyZone() async -> Bool? {
        let container = CKContainer(identifier: Persistence.cloudKitContainerIdentifier)
        do {
            guard try await container.accountStatus() == .available else { return nil }
            _ = try await container.privateCloudDatabase.recordZone(for: CKRecordZone.ID(zoneName: legacyZoneName))
            return true
        } catch let error as CKError where error.code == .zoneNotFound || error.code == .userDeletedZone {
            return false
        } catch {
            return nil
        }
    }

    private func openAndMerge() {
        guard legacyStore == nil else { return }
        let store: LegacyStore
        do {
            store = try LegacyStore(.appDefault)
        } catch {
            Self.logger.error("Opening the old store failed: \(error.localizedDescription, privacy: .public)")
            return
        }
        legacyStore = store
        mergeNow()
        // Only changes of the old store; the new store posts the same notification on every save.
        let coordinator = store.container.persistentStoreCoordinator
        observer = Task { [weak self] in
            for await _ in NotificationCenter.default
                .notifications(named: .NSPersistentStoreRemoteChange, object: coordinator).map({ _ in () }) {
                self?.scheduleMerge()
            }
        }
    }

    private func scheduleMerge() {
        pendingMerge?.cancel()
        pendingMerge = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.mergeNow()
        }
    }

    private func mergeNow() {
        guard let legacyStore else { return }
        let now = Date.now
        do {
            var migratedIDs = loadMigratedIDs()
            let context = ModelContext(container)
            context.author = Persistence.legacyAuthor
            let summary = try Self.merge(from: legacyStore.makeContext(), into: context,
                                         migratedIDs: &migratedIDs)
            saveMigratedIDs(migratedIDs)
            if !summary.isEmpty {
                if firstMergeAt == nil {
                    firstMergeAt = now
                    defaults.set(now, forKey: Keys.firstMergeAt)
                    showsMigrationNotice = true
                }
                lastChangeAt = now
                defaults.set(now, forKey: Keys.lastChangeAt)
            }
        } catch {
            // Retried on the next remote change or launch.
            Self.logger.error("Merging the old store failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Merges everything from the old store into the personal home of the new store.
    ///
    /// - Parameter migratedIDs: IDs of everything merged before. Items with these IDs that no
    ///   longer exist in the new store were deleted by the user and are not brought back.
    @discardableResult
    static func merge(from legacyContext: NSManagedObjectContext, into context: ModelContext,
                      migratedIDs: inout Set<UUID>) throws -> ImportSummary {
        let photos = try context.fetch(FetchDescriptor<EventPhoto>())
        let plantsWithPhoto = try context.fetch(FetchDescriptor<Plant>(predicate: #Predicate { $0.profilePhoto != nil }))
        let snapshot = try LegacySnapshotBuilder.makeSnapshot(
            from: legacyContext,
            knownPhotoIDs: Set(photos.map(\.id)).union(migratedIDs),
            plantIDsWithProfilePhoto: Set(plantsWithPhoto.map(\.id))
        )
        let existingPlantIDs = Set(try context.fetch(FetchDescriptor<Plant>()).map(\.id))
        let retiredCodes = Set(try context.fetch(FetchDescriptor<RetiredPlantCode>()).map(\.code))
        let filtered = filter(snapshot, alreadyMigrated: migratedIDs, existingPlantIDs: existingPlantIDs,
                              retiredCodes: retiredCodes)
        let summary = try BackupImporter.merge(filtered, into: context, home: context.ensurePersonalHome())
        migratedIDs.formUnion(allIDs(in: snapshot))
        return summary
    }

    /// Removes everything that was migrated before, except plants that still exist locally
    /// (kept so that new entries from old devices can be attached to them).
    nonisolated static func filter(_ snapshot: BackupSnapshot, alreadyMigrated: Set<UUID>,
                                   existingPlantIDs: Set<UUID>, retiredCodes: Set<String> = []) -> BackupSnapshot {
        var result = snapshot
        result.backup.plants = snapshot.backup.plants.compactMap { plant in
            // Neither code nor name: an incomplete record of the old sync, not a real plant.
            if plant.code.isEmpty && plant.name.isEmpty && plant.events.isEmpty && plant.infestations.isEmpty {
                logger.error("Ignored blank plant \(plant.id.uuidString, privacy: .public) from the old store")
                return nil
            }
            if !existingPlantIDs.contains(plant.id)
                && (alreadyMigrated.contains(plant.id) || retiredCodes.contains(plant.code)) {
                // Deleted in the new app, here or (its code is retired) on another device.
                return nil
            }
            var plant = plant
            if alreadyMigrated.contains(plant.id) {
                // Fields the user cleared in the new app must not be filled again.
                plant.name = ""
                plant.species = ""
                plant.notes = ""
                plant.acquiredDate = nil
                plant.wateringIntervalDays = nil
                plant.parentID = nil
                plant.profilePhotoFile = nil
            }
            plant.events = plant.events.compactMap { event in
                guard !alreadyMigrated.contains(event.id) else { return nil }
                var event = event
                event.photos = event.photos.filter { !alreadyMigrated.contains($0.id) }
                return event
            }
            plant.infestations = plant.infestations.compactMap { infestation in
                guard !alreadyMigrated.contains(infestation.id) else { return nil }
                var infestation = infestation
                infestation.photos = infestation.photos.filter { !alreadyMigrated.contains($0.id) }
                return infestation
            }
            return plant
        }
        return result
    }

    /// Removes migrated plants that turned out to be deleted on another device.
    ///
    /// Migrated plants are shown before the first iCloud fetch. If that fetch brings the retired code
    /// of a plant but not the plant itself, it was deleted elsewhere. Only untouched copies that were
    /// never uploaded are removed, so nothing the user did on this device is lost.
    static func removePlantsDeletedElsewhere(in context: ModelContext, migratedIDs: Set<UUID>) throws {
        let retiredCodes = Set(try context.fetch(FetchDescriptor<RetiredPlantCode>()).map(\.code))
        let store = SyncStore(context: context)
        for plant in try context.fetch(FetchDescriptor<Plant>())
        where migratedIDs.contains(plant.id) && retiredCodes.contains(plant.code)
            && store.knownZones(of: SyncRecordType.plant.recordName(for: plant.id)).isEmpty
            && (plant.events ?? []).allSatisfy({ migratedIDs.contains($0.id) })
            && (plant.infestations ?? []).allSatisfy({ migratedIDs.contains($0.id) }) {
            for child in plant.children ?? [] {
                child.parent = nil
            }
            context.delete(plant)
        }
        if context.hasChanges {
            try context.save()
        }
    }

    /// Called after the first complete iCloud fetch, before anything is uploaded.
    func reconcileWithFirstFetch() {
        guard state == .active else { return }
        let context = ModelContext(container)
        context.author = Persistence.syncAuthor
        do {
            try Self.removePlantsDeletedElsewhere(in: context, migratedIDs: loadMigratedIDs())
        } catch {
            Self.logger.error("Comparing migrated plants with iCloud failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    nonisolated static func allIDs(in snapshot: BackupSnapshot) -> Set<UUID> {
        var ids = Set<UUID>()
        for plant in snapshot.backup.plants {
            ids.insert(plant.id)
            for event in plant.events {
                ids.insert(event.id)
                ids.formUnion(event.photos.map(\.id))
            }
            for infestation in plant.infestations {
                ids.insert(infestation.id)
                ids.formUnion(infestation.photos.map(\.id))
            }
        }
        return ids
    }

    // MARK: - Cleanup

    /// Deletes the old copy from iCloud and, on the next launch, the old store files.
    /// Old app versions on other devices keep their local data but stop syncing.
    func cleanUp() async throws {
        isCleaningUp = true
        defer { isCleaningUp = false }
        let database = CKContainer(identifier: Persistence.cloudKitContainerIdentifier).privateCloudDatabase
        do {
            try await database.deleteRecordZone(withID: CKRecordZone.ID(zoneName: Self.legacyZoneName))
        } catch let error as CKError where error.code == .zoneNotFound {
            // Already gone.
        }
        observer?.cancel()
        observer = nil
        pendingMerge?.cancel()
        legacyStore = nil
        // The files may still be in use by Core Data until the process ends.
        defaults.set(true, forKey: Keys.filesPendingDeletion)
        setState(.cleanedUp)
    }

    private func deleteLegacyFiles() {
        let fileManager = FileManager.default
        let base = Persistence.legacyStoreURL
        let directory = base.deletingLastPathComponent()
        let name = base.lastPathComponent
        // The SQLite files plus Core Data's folders for external storage and CloudKit metadata.
        let candidates = [name, "\(name)-shm", "\(name)-wal", ".\(name.replacingOccurrences(of: ".store", with: ""))_SUPPORT", "\(name)_ckAssets"]
        for candidate in candidates {
            try? fileManager.removeItem(at: directory.appending(path: candidate))
        }
        defaults.set(false, forKey: Keys.filesPendingDeletion)
    }

    // MARK: - Migrated IDs

    private var migratedIDsURL: URL {
        URL.applicationSupportDirectory.appending(path: "LegacyMigratedIDs.json")
    }

    private func loadMigratedIDs() -> Set<UUID> {
        guard let data = try? Data(contentsOf: migratedIDsURL),
              let ids = try? JSONDecoder().decode(Set<UUID>.self, from: data) else { return [] }
        return ids
    }

    private func saveMigratedIDs(_ ids: Set<UUID>) {
        try? JSONEncoder().encode(ids).write(to: migratedIDsURL, options: .atomic)
    }

    private func setState(_ newState: State) {
        state = newState
        defaults.set(newState.rawValue, forKey: Keys.state)
    }
}
