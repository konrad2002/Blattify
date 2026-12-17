import CoreData
import Foundation
import SwiftData
import Testing
@testable import Blattify

/// The old store with one parent plant (entry with photo) and a cutting (infestation).
@MainActor
struct LegacyFixture {
    let store: LegacyStore
    let context: NSManagedObjectContext

    init() throws {
        store = try LegacyStore(.inMemory)
        context = store.makeContext()
    }

    @discardableResult
    func insert(_ entity: String, _ values: [String: Any]) -> NSManagedObject {
        let object = NSEntityDescription.insertNewObject(forEntityName: entity, into: context)
        object.setValuesForKeys(values)
        return object
    }

    func insertPlant(code: String, name: String, _ values: [String: Any] = [:]) -> (id: UUID, object: NSManagedObject) {
        let id = UUID()
        let object = insert("Plant", ["id": id, "code": code, "name": name, "createdAt": Date.now])
        object.setValuesForKeys(values)
        return (id, object)
    }

    /// Two plants (parent and cutting) with an event, a photo and an infestation, plus a retired code.
    @discardableResult
    func fill() throws -> (parent: UUID, cutting: UUID, parentObject: NSManagedObject) {
        let parent = insertPlant(code: "AB-23", name: "Monty",
                                 ["species": "Monstera", "wateringIntervalDays": 7, "profilePhoto": Data([1, 2, 3])])
        let cutting = insertPlant(code: "CD-45", name: "Monty Jr.", ["parent": parent.object])
        let event = insert("PlantEvent", ["id": UUID(), "date": Date.now, "kindRaw": "watering",
                                          "wateringKindRaw": "soaked", "plant": parent.object])
        insert("EventPhoto", ["id": UUID(), "createdAt": Date.now, "imageData": Data([4, 5, 6]), "event": event])
        insert("PestInfestation", ["id": UUID(), "startDate": Date.now, "pestTypeRaw": "thrips", "plant": cutting.object])
        insert("RetiredPlantCode", ["code": "ZZ-99", "retiredAt": Date.now])
        try context.save()
        return (parent.id, cutting.id, parent.object)
    }
}

@MainActor
struct LegacyMigrationTests {
    private let legacy: LegacyFixture
    private let current: ModelContainer
    private var legacyContext: NSManagedObjectContext { legacy.store.makeContext() }
    private var context: ModelContext { current.mainContext }

    init() throws {
        legacy = try LegacyFixture()
        current = try Persistence.makeContainer(inMemory: true)
    }

    @Test func everythingArrivesInPersonalHome() throws {
        let (parent, cutting, _) = try legacy.fill()
        var migrated = Set<UUID>()
        let summary = try LegacyMigrator.merge(from: legacyContext, into: context, migratedIDs: &migrated)

        #expect(summary.plantsAdded == 2)
        #expect(summary.eventsAdded == 1)
        #expect(summary.infestationsAdded == 1)
        #expect(summary.photosAdded == 1)

        let home = try #require(try context.personalHome())
        let plants = try context.fetch(FetchDescriptor<Plant>())
        #expect(plants.count == 2)
        #expect(plants.allSatisfy { $0.home == home })

        let newParent = try #require(plants.first { $0.id == parent })
        let newCutting = try #require(plants.first { $0.id == cutting })
        #expect(newParent.species == "Monstera")
        #expect(newParent.wateringIntervalDays == 7)
        #expect(newParent.profilePhoto == Data([1, 2, 3]))
        #expect(newCutting.parent == newParent)
        #expect(newParent.events?.first?.wateringKind == .soaked)
        #expect(newParent.events?.first?.photos?.first?.imageData == Data([4, 5, 6]))
        #expect(newCutting.infestations?.first?.pestType == .thrips)

        let retired = try context.fetch(FetchDescriptor<RetiredPlantCode>())
        #expect(retired.map(\.code) == ["ZZ-99"])
        #expect(retired.first?.home == home)
    }

    @Test func secondRunAddsNothing() throws {
        try legacy.fill()
        var migrated = Set<UUID>()
        try LegacyMigrator.merge(from: legacyContext, into: context, migratedIDs: &migrated)
        let second = try LegacyMigrator.merge(from: legacyContext, into: context, migratedIDs: &migrated)

        #expect(second.isEmpty)
        #expect(try context.fetchCount(FetchDescriptor<Plant>()) == 2)
        #expect(try context.fetchCount(FetchDescriptor<PlantEvent>()) == 1)
        #expect(try context.fetchCount(FetchDescriptor<EventPhoto>()) == 1)
        #expect(try context.fetchCount(FetchDescriptor<RetiredPlantCode>()) == 1)
    }

    @Test func newEntryFromOldDeviceIsAdded() throws {
        let (parent, _, parentObject) = try legacy.fill()
        var migrated = Set<UUID>()
        try LegacyMigrator.merge(from: legacyContext, into: context, migratedIDs: &migrated)

        legacy.insert("PlantEvent", ["id": UUID(), "date": Date.now, "kindRaw": "fertilizing", "plant": parentObject])
        try legacy.context.save()

        let summary = try LegacyMigrator.merge(from: legacyContext, into: context, migratedIDs: &migrated)
        #expect(summary.eventsAdded == 1)
        let newParent = try #require(try context.fetch(FetchDescriptor<Plant>()).first { $0.id == parent })
        #expect(newParent.events?.count == 2)
    }

    @Test func localEditsWinAndClearedFieldsStayEmpty() throws {
        let (parent, _, _) = try legacy.fill()
        var migrated = Set<UUID>()
        try LegacyMigrator.merge(from: legacyContext, into: context, migratedIDs: &migrated)

        let newParent = try #require(try context.fetch(FetchDescriptor<Plant>()).first { $0.id == parent })
        newParent.name = "Renamed"
        newParent.species = ""
        newParent.wateringIntervalDays = nil
        try context.save()

        try LegacyMigrator.merge(from: legacyContext, into: context, migratedIDs: &migrated)
        #expect(newParent.name == "Renamed")
        #expect(newParent.species.isEmpty)
        #expect(newParent.wateringIntervalDays == nil)
    }

    @Test func deletionsInNewAppAreNotUndone() throws {
        let (parent, cutting, _) = try legacy.fill()
        var migrated = Set<UUID>()
        try LegacyMigrator.merge(from: legacyContext, into: context, migratedIDs: &migrated)

        let plants = try context.fetch(FetchDescriptor<Plant>())
        let newCutting = try #require(plants.first { $0.id == cutting })
        try context.deletePermanently(newCutting)
        let newParent = try #require(plants.first { $0.id == parent })
        for event in newParent.events ?? [] {
            context.delete(event)
        }
        try context.save()

        let summary = try LegacyMigrator.merge(from: legacyContext, into: context, migratedIDs: &migrated)
        #expect(summary.isEmpty)
        #expect(try context.fetchCount(FetchDescriptor<Plant>()) == 1)
        #expect(try context.fetchCount(FetchDescriptor<PlantEvent>()) == 0)
    }

    @Test func codeConflictGetsNewCode() throws {
        try legacy.fill()
        // A plant created in the new app before the old data arrived, using the same code.
        let local = Plant(code: "AB-23", name: "Other plant")
        context.insert(local)
        local.species = "Ficus"
        try context.save()

        var migrated = Set<UUID>()
        let summary = try LegacyMigrator.merge(from: legacyContext, into: context, migratedIDs: &migrated)
        // Matched by code like a backup import: local values win, missing entries are added.
        #expect(local.name == "Other plant")
        #expect(summary.plantsAdded == 1)
        #expect(try context.fetchCount(FetchDescriptor<Plant>()) == 2)
    }

    @Test func filterKeepsExistingPlantsForNewEntries() {
        let plantID = UUID()
        let eventID = UUID()
        let newEventID = UUID()
        let dto = PlantDTO(id: plantID, code: "AB-23", name: "Monty", species: "Monstera", notes: "",
                           status: "active", createdAt: .now,
                           events: [
                               EventDTO(id: eventID, date: .now, kind: "watering", note: "", photos: []),
                               EventDTO(id: newEventID, date: .now, kind: "watering", note: "", photos: []),
                           ],
                           infestations: [])
        let snapshot = BackupSnapshot(
            backup: BackupDTO(formatVersion: 1, exportedAt: .now, appVersion: "legacy", plants: [dto]),
            files: [:]
        )

        let kept = LegacyMigrator.filter(snapshot, alreadyMigrated: [plantID, eventID], existingPlantIDs: [plantID])
        #expect(kept.backup.plants.first?.events.map(\.id) == [newEventID])
        #expect(kept.backup.plants.first?.species.isEmpty == true)

        let deleted = LegacyMigrator.filter(snapshot, alreadyMigrated: [plantID, eventID], existingPlantIDs: [])
        #expect(deleted.backup.plants.isEmpty)
    }

    /// `LegacyStoreV1.store` was written by the real 1.x app (commit 41633d3).
    @Test func storeWrittenByTheOldAppIsMigrated() throws {
        let fixture = try #require(Bundle(for: BundleToken.self).url(forResource: "LegacyStoreV1", withExtension: "store"))
        let url = FileManager.default.temporaryDirectory.appending(path: "Legacy-\(UUID().uuidString).store")
        try FileManager.default.copyItem(at: fixture, to: url)
        let old = try LegacyStore(.file(url, cloudKitContainerIdentifier: nil))
        // Opens as it is: a changed model would trigger a Core Data migration of the user's old data.
        let metadata = try NSPersistentStoreCoordinator.metadataForPersistentStore(type: .sqlite, at: fixture)
        #expect(old.container.managedObjectModel.isConfiguration(withName: nil, compatibleWithStoreMetadata: metadata))

        var migrated = Set<UUID>()
        try LegacyMigrator.merge(from: old.makeContext(), into: context, migratedIDs: &migrated)
        let plants = try context.fetch(FetchDescriptor<Plant>())
        let parent = try #require(plants.first { $0.code == "AB-23" })
        let cutting = try #require(plants.first { $0.code == "CD-45" })
        #expect(parent.id.uuidString.hasSuffix("0001"))
        #expect(parent.name == "Monty")
        #expect(parent.species == "Monstera")
        #expect(parent.wateringIntervalDays == 7)
        #expect(parent.createdAt == Date(timeIntervalSince1970: 1_750_000_000))
        #expect(parent.profilePhoto == Data([1, 2, 3]))
        #expect(parent.events?.first?.wateringKind == .soaked)
        #expect(parent.events?.first?.photos?.first?.imageData == Data([4, 5, 6]))
        #expect(cutting.parent == parent)
        #expect(cutting.infestations?.first?.pestType == .thrips)
        #expect(try context.fetch(FetchDescriptor<RetiredPlantCode>()).map(\.code) == ["ZZ-99"])
    }

    // MARK: - Another device migrated first

    /// Device A migrated and moved the plant to "Office". This device shows its own migrated copy
    /// until the first fetch; then there must be one plant, in the office, and nothing to upload
    /// into the personal home.
    @Test(arguments: [false, true]) func plantMovedOnAnotherDeviceKeepsItsHome(editedHere: Bool) throws {
        let (parent, _, _) = try legacy.fill()
        let other = try Persistence.makeContainer(inMemory: true)
        var otherIDs = Set<UUID>()
        try LegacyMigrator.merge(from: legacyContext, into: other.mainContext, migratedIDs: &otherIDs)
        let office = try other.mainContext.createHome(named: "Office")
        let otherStore = SyncStore(context: other.mainContext)
        let moved = try #require(otherStore.plant(parent))
        moved.home = office
        moved.modifiedAt = .now.addingTimeInterval(10)
        try other.mainContext.save()
        let name = SyncRecordType.plant.recordName(for: parent)
        let records = try [SyncRecordType.homeRecordName, name].map {
            try #require(otherStore.makeRecord(for: office.zoneRef.recordID($0))).record
        }

        var migrated = Set<UUID>()
        try LegacyMigrator.merge(from: legacyContext, into: context, migratedIDs: &migrated)
        let store = SyncStore(context: context)
        let local = try #require(store.plant(parent))
        let personal = try #require(local.home?.zoneRef)
        if editedHere {
            local.name = "Edited"
            local.modifiedAt = .now.addingTimeInterval(20)
        }
        store.apply(records: records, deletions: [])
        try context.save()

        #expect(local.home?.name == "Office")
        #expect(local.name == (editedHere ? "Edited" : "Monty"))
        #expect(store.makeRecord(for: personal.recordID(name)) == nil)
        #expect(try context.fetchCount(FetchDescriptor<Plant>()) == 2)

        // Later merges leave it there.
        try LegacyMigrator.merge(from: legacyContext, into: context, migratedIDs: &migrated)
        #expect(store.plant(parent)?.home?.name == "Office")
    }

    @Test func plantDeletedOnAnotherDeviceDoesNotComeBack() throws {
        let (parent, cutting, _) = try legacy.fill()
        // Fetched before the merge: the plant is skipped.
        context.insert(RetiredPlantCode(code: "CD-45", home: try context.ensurePersonalHome()))
        try context.save()
        var migrated = Set<UUID>()
        try LegacyMigrator.merge(from: legacyContext, into: context, migratedIDs: &migrated)
        let store = SyncStore(context: context)
        #expect(store.plant(cutting) == nil)
        #expect(store.plant(parent) != nil)

        // Fetched after the merge: the untouched copy is removed again.
        context.insert(RetiredPlantCode(code: "AB-23", home: try context.ensurePersonalHome()))
        try context.save()
        try LegacyMigrator.removePlantsDeletedElsewhere(in: context, migratedIDs: migrated)
        #expect(store.plant(parent) == nil)
    }

    @Test func plantUsedOnThisDeviceIsNotRemoved() throws {
        let (parent, _, _) = try legacy.fill()
        var migrated = Set<UUID>()
        try LegacyMigrator.merge(from: legacyContext, into: context, migratedIDs: &migrated)
        let store = SyncStore(context: context)
        let event = PlantEvent(kind: .watering)
        context.insert(event)
        event.plant = store.plant(parent)
        // A plant of the new app that happens to have a retired code is never touched.
        let own = Plant(code: "EF-67", name: "New", home: try context.ensurePersonalHome())
        context.insert(own)
        for code in ["AB-23", "EF-67"] {
            context.insert(RetiredPlantCode(code: code, home: try context.ensurePersonalHome()))
        }
        try context.save()
        try LegacyMigrator.removePlantsDeletedElsewhere(in: context, migratedIDs: migrated)
        #expect(store.plant(parent) != nil)
        #expect(store.plant(own.id) != nil)
    }
}

private final class BundleToken {}
