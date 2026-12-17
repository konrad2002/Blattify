import Foundation
import SwiftData
import Testing
@testable import Blattify

@MainActor
struct HomeLogicTests {
    private let container: ModelContainer
    private var context: ModelContext { container.mainContext }
    private let personal: Home

    init() throws {
        container = try Persistence.makeContainer(inMemory: true)
        personal = try container.mainContext.ensurePersonalHome()
    }

    private func makeGuestHome(role: HomeRole) -> Home {
        let home = Home(name: "Anna's Flat")
        home.ownerName = "_anna"
        home.role = role
        context.insert(home)
        return home
    }

    @Test func moveRules() throws {
        let office = try context.createHome(named: "Office")
        let editable = makeGuestHome(role: .editor)
        let viewOnly = makeGuestHome(role: .viewer)

        #expect(HomeRules.canMove(from: personal, to: office))
        #expect(HomeRules.canMove(from: personal, to: editable))
        #expect(!HomeRules.canMove(from: personal, to: viewOnly))
        #expect(!HomeRules.canMove(from: personal, to: personal))
        // Plants in someone else's home can't be taken out.
        #expect(!HomeRules.canMove(from: editable, to: personal))

        let targets = HomeRules.moveTargets(for: personal, among: [personal, office, editable, viewOnly])
        #expect(targets == [personal, office, editable])
    }

    @Test func expiredEditorCannotReceivePlants() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let editable = makeGuestHome(role: .editor)
        editable.accessUntil = now.addingTimeInterval(-1)
        #expect(!HomeRules.canMove(from: personal, to: editable, now: now))
    }

    @Test func movingKeepsHistory() throws {
        let office = try context.createHome(named: "Office")
        let plant = Plant(code: "AB-23", name: "Monty", home: personal)
        context.insert(plant)
        let event = PlantEvent(kind: .watering)
        context.insert(event)
        event.plant = plant
        try context.save()

        plant.home = office
        try context.save()
        #expect(office.plants?.contains(plant) == true)
        #expect(personal.plants?.contains(plant) == false)
        #expect(plant.events?.count == 1)
    }

    @Test func dueCountPerHome() throws {
        let calendar = Calendar(identifier: .gregorian)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let office = try context.createHome(named: "Office")

        let due = Plant(code: "AB-23", name: "Due", wateringIntervalDays: 1, home: personal,
                        createdAt: now.addingTimeInterval(-5 * 86_400))
        let notDue = Plant(code: "CD-45", name: "Fresh", wateringIntervalDays: 30, home: personal,
                           createdAt: now.addingTimeInterval(-86_400))
        let elsewhere = Plant(code: "EF-67", name: "Office plant", wateringIntervalDays: 1, home: office,
                              createdAt: now.addingTimeInterval(-5 * 86_400))
        [due, notDue, elsewhere].forEach(context.insert)
        try context.save()

        #expect(HomeRules.dueCount(in: personal, on: now, calendar: calendar) == 1)
        #expect(HomeRules.dueCount(in: office, on: now, calendar: calendar) == 1)
    }

    @Test func selectionFallsBackToPersonalHome() throws {
        let office = try context.createHome(named: "Office")
        let homes = [office, personal]
        #expect(HomeRules.resolveSelection(office.id, in: homes) == office)
        #expect(HomeRules.resolveSelection(UUID(), in: homes) == personal)
        #expect(HomeRules.resolveSelection(nil, in: homes) == personal)
    }

    @Test func homeStaysSelectedWhenSyncReplacesItsID() throws {
        let joined = makeGuestHome(role: .editor)
        let homes = [personal, joined]
        let temporaryID = joined.id
        joined.id = UUID()
        #expect(HomeRules.resolveSelection(temporaryID, in: homes, current: joined) == joined)
        // Deleted, or deselected on purpose.
        #expect(HomeRules.resolveSelection(temporaryID, in: [personal], current: joined) == personal)
        #expect(HomeRules.resolveSelection(nil, in: homes, current: joined) == personal)
    }

    @Test func newPlantsNeverSilentlyChangeTheirHome() {
        let viewOnly = makeGuestHome(role: .viewer)
        let editable = makeGuestHome(role: .editor)
        let homes = [personal, viewOnly, editable]
        #expect(HomeRules.homeForNewPlant(requested: editable, homes: homes) == editable)
        #expect(HomeRules.homeForNewPlant(requested: viewOnly, homes: homes) == nil)
        #expect(HomeRules.homeForNewPlant(requested: nil, homes: homes) == personal)
        let now = Date.now
        editable.accessUntil = now.addingTimeInterval(-60)
        #expect(HomeRules.homeForNewPlant(requested: editable, homes: homes, now: now) == nil)
    }

    @Test func reminderNameIncludesHomeOnlyWhenNeeded() {
        #expect(HomeRules.reminderName(plantName: "Monty", homeName: "Office", includeHome: false) == "Monty")
        #expect(HomeRules.reminderName(plantName: "Monty", homeName: "Office", includeHome: true) == "Monty (Office)")
    }

    @Test func deletingHomeRetiresCodesAndKeepsCuttingsElsewhere() throws {
        let office = try context.createHome(named: "Office")
        let parent = Plant(code: "AB-23", name: "Office Monty", home: office)
        let cutting = Plant(code: "CD-45", name: "Cutting", parent: parent, home: personal)
        context.insert(parent)
        context.insert(cutting)
        let retired = RetiredPlantCode(code: "ZZ-99", home: office)
        context.insert(retired)
        try context.save()

        try context.deleteHome(office)

        let plants = try context.fetch(FetchDescriptor<Plant>())
        #expect(plants.map(\.code) == ["CD-45"])
        #expect(cutting.parent == nil)
        let codes = try context.usedPlantCodes()
        #expect(codes.contains("AB-23"))
        #expect(codes.contains("ZZ-99"))
        #expect(try context.fetchCount(FetchDescriptor<Home>()) == 1)
    }

    @Test func personalHomeCannotBeDeleted() throws {
        try context.deleteHome(personal)
        #expect(try context.fetchCount(FetchDescriptor<Home>()) == 1)
    }

    @Test func codeGenerationAvoidsCodesOfAllHomes() throws {
        let guest = makeGuestHome(role: .editor)
        context.insert(Plant(code: "AB-23", name: "Anna's", home: guest))
        try context.save()
        #expect(try context.usedPlantCodes().contains("AB-23"))
    }

    @Test func viewersCannotEditOrDelete() {
        let viewOnly = makeGuestHome(role: .viewer)
        let editable = makeGuestHome(role: .editor)
        let plant = Plant(code: "AB-23", name: "Fern", home: viewOnly)
        #expect(!plant.canEdit)
        #expect(!plant.canDelete)
        plant.home = editable
        #expect(plant.canEdit)
        #expect(!plant.canDelete)
        plant.home = personal
        #expect(plant.canDelete)
    }
}
