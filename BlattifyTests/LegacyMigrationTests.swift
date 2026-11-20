import Foundation
import SwiftData
import Testing
@testable import Blattify

@MainActor
struct LegacyMigrationTests {
    private let legacy: ModelContainer
    private let current: ModelContainer
    private var legacyContext: ModelContext { legacy.mainContext }
    private var context: ModelContext { current.mainContext }

    init() throws {
        legacy = try Persistence.makeLegacyContainer(inMemory: true)
        current = try Persistence.makeContainer(inMemory: true)
    }

    /// Two plants (parent and cutting) with an event, a photo and an infestation, plus a retired code.
    @discardableResult
    private func fillLegacyStore() throws -> (parent: BlattifySchemaV1.Plant, cutting: BlattifySchemaV1.Plant) {
        let parent = BlattifySchemaV1.Plant(code: "AB-23", name: "Monty")
        parent.species = "Monstera"
        parent.wateringIntervalDays = 7
        parent.profilePhoto = Data([1, 2, 3])
        let cutting = BlattifySchemaV1.Plant(code: "CD-45", name: "Monty Jr.")
        legacyContext.insert(parent)
        legacyContext.insert(cutting)
        cutting.parent = parent

        let event = BlattifySchemaV1.PlantEvent(kindRaw: "watering")
        event.wateringKindRaw = "soaked"
        legacyContext.insert(event)
        event.plant = parent
        let photo = BlattifySchemaV1.EventPhoto(imageData: Data([4, 5, 6]))
        legacyContext.insert(photo)
        photo.event = event

        let infestation = BlattifySchemaV1.PestInfestation(pestTypeRaw: "thrips")
        legacyContext.insert(infestation)
        infestation.plant = cutting

        legacyContext.insert(BlattifySchemaV1.RetiredPlantCode(code: "ZZ-99"))
        try legacyContext.save()
        return (parent, cutting)
    }

    @Test func everythingArrivesInPersonalHome() throws {
        let (parent, cutting) = try fillLegacyStore()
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

        let newParent = try #require(plants.first { $0.id == parent.id })
        let newCutting = try #require(plants.first { $0.id == cutting.id })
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
        try fillLegacyStore()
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
        let (parent, _) = try fillLegacyStore()
        var migrated = Set<UUID>()
        try LegacyMigrator.merge(from: legacyContext, into: context, migratedIDs: &migrated)

        let lateEvent = BlattifySchemaV1.PlantEvent(kindRaw: "fertilizing")
        legacyContext.insert(lateEvent)
        lateEvent.plant = parent
        try legacyContext.save()

        let summary = try LegacyMigrator.merge(from: legacyContext, into: context, migratedIDs: &migrated)
        #expect(summary.eventsAdded == 1)
        let newParent = try #require(try context.fetch(FetchDescriptor<Plant>()).first { $0.id == parent.id })
        #expect(newParent.events?.count == 2)
    }

    @Test func localEditsWinAndClearedFieldsStayEmpty() throws {
        let (parent, _) = try fillLegacyStore()
        var migrated = Set<UUID>()
        try LegacyMigrator.merge(from: legacyContext, into: context, migratedIDs: &migrated)

        let newParent = try #require(try context.fetch(FetchDescriptor<Plant>()).first { $0.id == parent.id })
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
        let (parent, cutting) = try fillLegacyStore()
        var migrated = Set<UUID>()
        try LegacyMigrator.merge(from: legacyContext, into: context, migratedIDs: &migrated)

        let plants = try context.fetch(FetchDescriptor<Plant>())
        let newCutting = try #require(plants.first { $0.id == cutting.id })
        try context.deletePermanently(newCutting)
        let newParent = try #require(plants.first { $0.id == parent.id })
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
        try fillLegacyStore()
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
}
