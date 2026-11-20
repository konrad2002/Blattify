import Foundation
import SwiftData
import Testing
@testable import Blattify

@MainActor
struct BackupV2Tests {
    private let source: ModelContainer
    private let target: ModelContainer

    init() throws {
        source = try Persistence.makeContainer(inMemory: true)
        target = try Persistence.makeContainer(inMemory: true)
    }

    private func plantDTO(code: String, homeID: UUID? = nil) -> PlantDTO {
        PlantDTO(id: UUID(), code: code, name: code, species: "", notes: "", status: PlantStatus.active.rawValue,
                 createdAt: .now, events: [], infestations: [], homeID: homeID)
    }

    @Test func homesSurviveARoundTrip() throws {
        let context = source.mainContext
        let personal = try context.ensurePersonalHome()
        let office = try context.createHome(named: "Office")
        context.insert(Plant(code: "AB-23", name: "Monty", home: personal))
        context.insert(Plant(code: "CD-45", name: "Ficus", home: office))
        try context.save()

        let snapshot = try BackupExporter.makeSnapshot(from: context)
        #expect(snapshot.backup.formatVersion == 2)
        #expect(snapshot.backup.homes?.count == 2)

        try BackupImporter.merge(snapshot, into: target.mainContext)
        let homes = try target.mainContext.fetch(FetchDescriptor<Home>())
        #expect(homes.count == 2)
        let targetPersonal = try #require(homes.first { $0.isPersonal })
        let targetOffice = try #require(homes.first { $0.name == "Office" })
        #expect(targetPersonal.plants?.map(\.code) == ["AB-23"])
        #expect(targetOffice.plants?.map(\.code) == ["CD-45"])

        // A second import uses the home created by the first one.
        try BackupImporter.merge(snapshot, into: target.mainContext)
        #expect(try target.mainContext.fetchCount(FetchDescriptor<Home>()) == 2)
    }

    @Test func exportOfOneHomeContainsOnlyItsPlants() throws {
        let context = source.mainContext
        let personal = try context.ensurePersonalHome()
        let office = try context.createHome(named: "Office")
        context.insert(Plant(code: "AB-23", name: "Monty", home: personal))
        context.insert(Plant(code: "CD-45", name: "Ficus", home: office))
        context.insert(RetiredPlantCode(code: "ZZ-99", home: personal))
        try context.save()

        let snapshot = try BackupExporter.makeSnapshot(from: context, homes: [office])
        #expect(snapshot.backup.plants.map(\.code) == ["CD-45"])
        #expect(snapshot.backup.homes?.map(\.name) == ["Office"])
        #expect(snapshot.backup.retiredCodes?.isEmpty == true)
    }

    @Test func joinedHomesAreNotExportedByDefault() throws {
        let context = source.mainContext
        let flat = Home(name: "Anna's Flat")
        flat.ownerName = "_anna"
        flat.role = .editor
        context.insert(flat)
        context.insert(Plant(code: "FN-8H", name: "Fern", home: flat))
        try context.save()

        let snapshot = try BackupExporter.makeSnapshot(from: context)
        #expect(snapshot.backup.plants.isEmpty)
    }

    @Test func versionOneBackupGoesIntoTheChosenHome() throws {
        let context = target.mainContext
        let office = try context.createHome(named: "Office")
        let backup = BackupSnapshot(
            backup: BackupDTO(formatVersion: 1, exportedAt: .now, appVersion: "1.0", plants: [plantDTO(code: "AB-23")]),
            files: [:]
        )
        try BackupImporter.merge(backup, into: context, home: office)
        #expect(office.plants?.map(\.code) == ["AB-23"])
    }

    @Test func unknownHomeBecomesANewOwnHome() throws {
        let homeID = UUID()
        let backup = BackupSnapshot(
            backup: BackupDTO(formatVersion: 2, exportedAt: .now, appVersion: "2.0",
                              plants: [plantDTO(code: "AB-23", homeID: homeID)],
                              homes: [HomeDTO(id: homeID, name: "Garden shed", kind: HomeKind.custom.rawValue)]),
            files: [:]
        )
        try BackupImporter.merge(backup, into: target.mainContext)
        let homes = try target.mainContext.fetch(FetchDescriptor<Home>())
        let shed = try #require(homes.first { $0.name == "Garden shed" })
        #expect(shed.isOwnedByMe)
        #expect(shed.plants?.count == 1)
    }

    @Test func viewOnlyHomeIsNotUsedAsTarget() throws {
        let context = target.mainContext
        let flat = Home(name: "Anna's Flat")
        flat.ownerName = "_anna"
        flat.role = .viewer
        context.insert(flat)
        try context.save()

        let backup = BackupSnapshot(
            backup: BackupDTO(formatVersion: 2, exportedAt: .now, appVersion: "2.0",
                              plants: [plantDTO(code: "AB-23", homeID: flat.id)],
                              homes: [HomeDTO(id: flat.id, name: "Anna's Flat", kind: HomeKind.custom.rawValue)]),
            files: [:]
        )
        try BackupImporter.merge(backup, into: context)
        #expect(flat.plants?.isEmpty ?? true)
        let copies = try context.fetch(FetchDescriptor<Home>()).filter { $0.name == "Anna's Flat" && $0.isOwnedByMe }
        #expect(copies.first?.plants?.count == 1)
    }
}
