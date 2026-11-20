import Foundation
import SwiftData
import Testing
@testable import Blattify

@MainActor
struct SchemaV2Tests {
    @Test func personalHomeIsCreatedOnce() throws {
        let container = try Persistence.makeContainer(inMemory: true)
        let context = container.mainContext
        try context.ensurePersonalHome()
        try context.ensurePersonalHome()

        let homes = try context.fetch(FetchDescriptor<Home>())
        #expect(homes.count == 1)
        #expect(homes.first?.isPersonal == true)
        #expect(homes.first?.zoneName == Home.personalZoneName)
        #expect(homes.first?.role == .owner)
    }

    @Test func plantsWithoutHomeMoveIntoPersonalHome() throws {
        let container = try Persistence.makeContainer(inMemory: true)
        let context = container.mainContext
        let plant = Plant(code: "AB-23", name: "Monty")
        context.insert(plant)
        context.insert(RetiredPlantCode(code: "ZZ-99"))
        try context.save()

        let home = try context.ensurePersonalHome()
        #expect(plant.home == home)
        #expect(home.retiredCodes?.count == 1)
    }

    @Test func customHomeUsesOwnZone() {
        let home = Home(name: "Office")
        #expect(home.zoneName == "home-\(home.id.uuidString)")
        #expect(!home.isPersonal)
    }

    @Test func editPermissionFollowsRoleAndAccessEnd() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let home = Home(name: "Flat")
        #expect(home.canEdit(now: now))

        home.role = .viewer
        #expect(!home.canEdit(now: now))

        home.role = .editor
        home.accessUntil = now.addingTimeInterval(60)
        #expect(home.canEdit(now: now))
        home.accessUntil = now.addingTimeInterval(-60)
        #expect(!home.canEdit(now: now))
    }

    @Test func personalHomeDisplayName() {
        let home = Home(kind: .personal)
        #expect(home.displayName == String(localized: "My Plants"))
        home.name = "  Kitchen "
        #expect(home.displayName == "Kitchen")
    }

    /// Spike: the frozen legacy schema and the new schema share entity names; both containers
    /// must work side by side in one process.
    @Test func legacyAndNewContainersCoexist() throws {
        let legacy = try Persistence.makeLegacyContainer(inMemory: true)
        let current = try Persistence.makeContainer(inMemory: true)

        let oldPlant = BlattifySchemaV1.Plant(code: "AB-23", name: "Old")
        legacy.mainContext.insert(oldPlant)
        let oldEvent = BlattifySchemaV1.PlantEvent(kindRaw: "watering")
        legacy.mainContext.insert(oldEvent)
        oldEvent.plant = oldPlant
        try legacy.mainContext.save()

        current.mainContext.insert(Plant(code: "CD-45", name: "New"))
        try current.mainContext.save()

        let legacyPlants = try legacy.mainContext.fetch(FetchDescriptor<BlattifySchemaV1.Plant>())
        let currentPlants = try current.mainContext.fetch(FetchDescriptor<Plant>())
        #expect(legacyPlants.map(\.name) == ["Old"])
        #expect(legacyPlants.first?.events?.count == 1)
        #expect(currentPlants.map(\.name) == ["New"])
    }

    /// Spike: history tombstones keep the `id` of deleted models, and transactions carry their author.
    @Test func historyKeepsDeletedIDsAndAuthors() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "HistorySpike-\(UUID().uuidString).store")
        defer { try? FileManager.default.removeItem(at: url) }
        let container = try Persistence.makeContainer(url: url)
        let context = container.mainContext

        let plant = Plant(code: "AB-23", name: "Monty")
        context.insert(plant)
        try context.save()
        let plantID = plant.id

        let syncContext = ModelContext(container)
        syncContext.author = Persistence.syncAuthor
        let synced = Plant(code: "CD-45", name: "From sync")
        syncContext.insert(synced)
        try syncContext.save()

        context.delete(plant)
        try context.save()

        let transactions = try context.fetchHistory(HistoryDescriptor<DefaultHistoryTransaction>())
        let appTransactions = transactions.filter { $0.author == Persistence.appAuthor }
        let syncTransactions = transactions.filter { $0.author == Persistence.syncAuthor }
        #expect(!appTransactions.isEmpty)
        #expect(syncTransactions.count == 1)

        let deletedIDs = appTransactions.flatMap(\.changes).compactMap { change -> UUID? in
            guard case .delete(let deletion) = change,
                  let delete = deletion as? DefaultHistoryDelete<Plant> else { return nil }
            return delete.tombstone[\.id] as? UUID
        }
        #expect(deletedIDs == [plantID])
    }
}
