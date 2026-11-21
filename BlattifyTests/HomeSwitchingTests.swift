import Foundation
import SwiftData
import Testing
@testable import Blattify

@MainActor
struct HomeSwitchingTests {
    private let container: ModelContainer
    private var context: ModelContext { container.mainContext }

    init() throws {
        container = try Persistence.makeContainer(inMemory: true)
    }

    /// A router with its own, empty defaults so tests don't share state.
    private func makeRouter() -> AppRouter {
        let suite = "HomeSwitchingTests-\(UUID().uuidString)"
        return AppRouter(defaults: UserDefaults(suiteName: suite) ?? .standard)
    }

    @Test func recentHomesKeepTheLastThreeNewestFirst() {
        let ids = (0..<4).map { _ in UUID() }
        var recents: [UUID] = []
        for id in ids {
            recents = AppRouter.updatedRecents(recents, selecting: id)
        }
        #expect(recents == [ids[3], ids[2], ids[1]])

        recents = AppRouter.updatedRecents(recents, selecting: ids[1])
        #expect(recents == [ids[1], ids[3], ids[2]])
    }

    @Test func selectingHomesIsRemembered() throws {
        let router = makeRouter()
        let personal = try context.ensurePersonalHome()
        let office = try context.createHome(named: "Office")
        router.selectHome(personal)
        router.selectHome(office)
        #expect(router.recentHomeIDs == [office.id, personal.id])
    }

    @Test func openingAPlantInAnotherHomeSwitchesAndAnnouncesIt() throws {
        let router = makeRouter()
        let personal = try context.ensurePersonalHome()
        let office = try context.createHome(named: "Office")
        let ficus = Plant(code: "FC-2B", name: "Ficus", home: office)
        context.insert(ficus)
        router.selectHome(personal)

        router.showPlant(ficus)
        #expect(router.selectedHomeID == office.id)
        #expect(router.homeSwitchNotice == "Office")
    }

    @Test func plantInTheSelectedHomeDoesNotAnnounceAnything() throws {
        let router = makeRouter()
        let personal = try context.ensurePersonalHome()
        let monty = Plant(code: "AB-23", name: "Monty", home: personal)
        context.insert(monty)
        router.selectHome(personal)

        router.followHome(of: monty)
        #expect(router.homeSwitchNotice == nil)
    }

    @Test func firstSelectionIsNotAnnounced() throws {
        let router = makeRouter()
        let office = try context.createHome(named: "Office")
        let ficus = Plant(code: "FC-2B", name: "Ficus", home: office)
        context.insert(ficus)

        router.followHome(of: ficus)
        #expect(router.selectedHomeID == office.id)
        #expect(router.homeSwitchNotice == nil)
    }
}
