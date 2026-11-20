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

    /// All homes, personal home first, then by name.
    func allHomes() throws -> [Home] {
        try fetch(FetchDescriptor<Home>()).sorted { lhs, rhs in
            if lhs.isPersonal != rhs.isPersonal { return lhs.isPersonal && lhs.isOwnedByMe }
            return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
        }
    }
}
