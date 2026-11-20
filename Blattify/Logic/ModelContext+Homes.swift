import Foundation
import SwiftData

extension ModelContext {
    /// The personal home, or `nil` if it does not exist yet.
    func personalHome() throws -> Home? {
        let personal = HomeKind.personal.rawValue
        let owner = Home.currentUserOwnerName
        var descriptor = FetchDescriptor<Home>(
            predicate: #Predicate { $0.kindRaw == personal && $0.ownerName == owner },
            sortBy: [SortDescriptor(\.createdAt)]
        )
        descriptor.fetchLimit = 1
        return try fetch(descriptor).first
    }

    /// Creates the personal home if needed and moves plants and retired codes without a home into it.
    @discardableResult
    func ensurePersonalHome() throws -> Home {
        let home: Home
        if let existing = try personalHome() {
            home = existing
        } else {
            home = Home(kind: .personal)
            insert(home)
        }

        let orphans = try fetch(FetchDescriptor<Plant>(predicate: #Predicate { $0.home == nil }))
        for plant in orphans {
            plant.home = home
        }
        let orphanCodes = try fetch(FetchDescriptor<RetiredPlantCode>(predicate: #Predicate { $0.home == nil }))
        for code in orphanCodes {
            code.home = home
        }
        if hasChanges {
            try save()
        }
        return home
    }

    /// Creates a new home owned by the user.
    @discardableResult
    func createHome(named name: String) throws -> Home {
        let home = Home(name: name.trimmingCharacters(in: .whitespacesAndNewlines))
        insert(home)
        try save()
        return home
    }

    /// Deletes a home with all its plants. Their codes stay blocked (retired in the personal home),
    /// because printed labels may still exist.
    func deleteHome(_ home: Home) throws {
        guard !home.isPersonal || !home.isOwnedByMe else { return }
        let personal = try ensurePersonalHome()
        let codes = (home.plants ?? []).map(\.code) + (home.retiredCodes ?? []).map(\.code)
        let known = Set((personal.retiredCodes ?? []).map(\.code))
        for code in Set(codes) where !code.isEmpty && !known.contains(code) {
            let retired = RetiredPlantCode(code: code)
            insert(retired)
            retired.home = personal
        }
        // Cuttings in other homes keep existing without their parent.
        for plant in home.plants ?? [] {
            for child in plant.children ?? [] where child.home != home {
                child.parent = nil
            }
        }
        delete(home)
        try save()
    }

    /// All homes, personal home first, then by name.
    func allHomes() throws -> [Home] {
        try fetch(FetchDescriptor<Home>()).sorted { lhs, rhs in
            if lhs.isPersonal != rhs.isPersonal { return lhs.isPersonal && lhs.isOwnedByMe }
            return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
        }
    }
}
