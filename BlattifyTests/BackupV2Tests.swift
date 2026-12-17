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

    // MARK: - Backups without homes while a view-only home is selected

    private func makeViewOnlyHome(in context: ModelContext) throws -> Home {
        let flat = Home(name: "Anna's Flat")
        flat.ownerName = "_anna"
        flat.role = .viewer
        context.insert(flat)
        try context.save()
        return flat
    }

    private func oldBackup(_ plants: [PlantDTO]) -> BackupSnapshot {
        BackupSnapshot(backup: BackupDTO(formatVersion: 1, exportedAt: .now, appVersion: "1.0", plants: plants), files: [:])
    }

    private func makeRouter(selecting home: Home) throws -> AppRouter {
        let router = AppRouter(defaults: try #require(UserDefaults(suiteName: "BackupV2Tests")))
        router.selectedHome = home
        return router
    }

    /// Writes the backup to a file and imports it like the user does.
    private func importFile(_ backup: BackupSnapshot, with router: AppRouter) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "BackupV2Tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = try await BackupExporter.writeArchive(backup, to: directory)
        await router.importBackup(from: file, into: target.mainContext)
    }

    @Test func oldBackupAsksForAHomeIfTheSelectedOneIsViewOnly() async throws {
        let context = target.mainContext
        let personal = try context.ensurePersonalHome()
        let office = try context.createHome(named: "Office")
        let flat = try makeViewOnlyHome(in: context)
        let router = try makeRouter(selecting: flat)

        try await importFile(oldBackup([plantDTO(code: "AB-23")]), with: router)
        #expect(router.errorMessage == nil)
        #expect(router.importHomeRequest?.unavailableHome == flat)
        #expect(router.importSummary == nil)
        #expect(try context.fetchCount(FetchDescriptor<Plant>()) == 0)

        // A home that can't be edited is refused and the question stays open.
        router.importWaitingBackup(into: flat, in: context)
        #expect(router.importHomeRequest != nil)
        #expect(try context.fetchCount(FetchDescriptor<Plant>()) == 0)

        router.importWaitingBackup(into: office, in: context)
        #expect(router.importHomeRequest == nil)
        router.importHomeSheetDismissed()
        #expect(router.importSummary?.plantsAdded == 1)
        #expect(office.plants?.map(\.code) == ["AB-23"])
        #expect(personal.plants?.isEmpty ?? true)
    }

    @Test func closingTheHomeQuestionImportsNothing() async throws {
        let context = target.mainContext
        let router = try makeRouter(selecting: try makeViewOnlyHome(in: context))
        try await importFile(oldBackup([plantDTO(code: "AB-23")]), with: router)
        router.importHomeRequest = nil
        router.importHomeSheetDismissed()
        #expect(router.importSummary == nil)
        #expect(try context.fetchCount(FetchDescriptor<Plant>()) == 0)
    }

    @Test func oldBackupGoesIntoTheSelectedHomeWithoutAQuestion() async throws {
        let office = try target.mainContext.createHome(named: "Office")
        let router = try makeRouter(selecting: office)
        try await importFile(oldBackup([plantDTO(code: "AB-23")]), with: router)
        #expect(router.importHomeRequest == nil)
        #expect(router.importSummary?.plantsAdded == 1)
        #expect(office.plants?.map(\.code) == ["AB-23"])
    }

    @Test func onlyNewPlantsWithoutAHomeNeedOne() throws {
        let context = target.mainContext
        let personal = try context.ensurePersonalHome()
        let known = Plant(code: "AB-23", name: "Monty", home: personal)
        context.insert(known)
        let flat = try makeViewOnlyHome(in: context)

        // Already here, matched by code.
        #expect(try !BackupImporter.needsHome(oldBackup([plantDTO(code: "AB-23")]), in: context))
        // Only one imported plant can match it.
        #expect(try BackupImporter.needsHome(oldBackup([plantDTO(code: "AB-23"), plantDTO(code: "AB-23")]), in: context))
        // The plant's home is here and editable, or only known by its id and view-only.
        #expect(try !BackupImporter.needsHome(oldBackup([plantDTO(code: "CD-45", homeID: personal.id)]), in: context))
        #expect(try BackupImporter.needsHome(oldBackup([plantDTO(code: "CD-45", homeID: flat.id)]), in: context))
        // The backup describes the home, so it can be created.
        var described = oldBackup([plantDTO(code: "CD-45", homeID: flat.id)])
        described.backup.homes = [HomeDTO(id: flat.id, name: flat.name, kind: HomeKind.custom.rawValue)]
        #expect(try !BackupImporter.needsHome(described, in: context))
    }

    // MARK: - Plants in view-only homes

    @Test func plantInAViewOnlyHomeIsSkippedAndListed() throws {
        let context = target.mainContext
        let flat = try makeViewOnlyHome(in: context)
        let fern = Plant(code: "FN-8H", name: "Fern", home: flat)
        let parent = Plant(code: "CD-45", name: "Ficus", home: try context.ensurePersonalHome())
        context.insert(fern)
        context.insert(parent)
        try context.save()

        let photo = PhotoDTO(id: UUID(), file: "images/a.jpg", createdAt: .now)
        var dto = plantDTO(code: "FN-8H")
        dto.id = fern.id
        dto.species = "Nephrolepis"
        dto.notes = "Likes shade"
        dto.parentID = parent.id
        dto.events = [EventDTO(id: UUID(), date: .now, kind: EventKind.watering.rawValue, note: "", photos: [photo])]
        dto.infestations = [InfestationDTO(id: UUID(), pestType: PestType.other.rawValue, startDate: .now, notes: "", photos: [])]
        var backup = oldBackup([dto])
        backup.files = [photo.file: Data([1])]

        let summary = try BackupImporter.merge(backup, into: context)
        #expect(summary.skippedPlants == [.init(id: fern.id, plantName: "Fern", homeName: "Anna's Flat")])
        #expect(summary.isEmpty)
        #expect(fern.species.isEmpty)
        #expect(fern.notes.isEmpty)
        #expect(fern.parent == nil)
        #expect(fern.home == flat)
        #expect(try context.fetchCount(FetchDescriptor<PlantEvent>()) == 0)
        #expect(try context.fetchCount(FetchDescriptor<PestInfestation>()) == 0)
        #expect(try context.fetchCount(FetchDescriptor<EventPhoto>()) == 0)
    }

    @Test func plantInAnEditableJoinedHomeIsStillUpdated() throws {
        let context = target.mainContext
        let flat = try makeViewOnlyHome(in: context)
        flat.role = .editor
        let fern = Plant(code: "FN-8H", name: "Fern", home: flat)
        context.insert(fern)
        try context.save()
        var dto = plantDTO(code: "FN-8H")
        dto.id = fern.id
        dto.species = "Nephrolepis"

        let summary = try BackupImporter.merge(oldBackup([dto]), into: context)
        #expect(summary.skippedPlants.isEmpty)
        #expect(summary.plantsUpdated == 1)
        #expect(fern.species == "Nephrolepis")
    }

    /// The user's own plant must not get lost because somebody else's plant has the same code.
    @Test func sameCodeInAViewOnlyHomeDoesNotSwallowAnOwnPlant() throws {
        let context = target.mainContext
        let personal = try context.ensurePersonalHome()
        let flat = try makeViewOnlyHome(in: context)
        context.insert(Plant(code: "FN-8H", name: "Fern", home: flat))
        try context.save()

        let backup = oldBackup([plantDTO(code: "FN-8H")])
        #expect(try BackupImporter.needsHome(backup, in: context))
        let summary = try BackupImporter.merge(backup, into: context)
        #expect(summary.plantsAdded == 1)
        #expect(summary.skippedPlants.isEmpty)
        #expect(summary.codeChanges.map(\.oldCode) == ["FN-8H"])
        #expect(personal.plants?.count == 1)
        #expect(flat.plants?.count == 1)
    }
}
