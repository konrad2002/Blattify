import Foundation

/// Rules for working with several homes.
enum HomeRules {
    /// A plant can only be moved out of a home the user owns, into another home they can edit.
    static func canMove(from source: Home?, to destination: Home, now: Date = .now) -> Bool {
        guard let source else { return destination.canEdit(now: now) }
        return source != destination && source.isOwnedByMe && destination.canEdit(now: now)
    }

    /// Homes a plant from `source` can be moved into (including `source` itself, for pickers).
    static func moveTargets(for source: Home?, among homes: [Home], now: Date = .now) -> [Home] {
        homes.filter { $0 == source || canMove(from: source, to: $0, now: now) }
    }

    /// Moving into this home makes the plant visible to other people.
    static func isVisibleToOthers(_ home: Home) -> Bool {
        home.isShared || !home.isOwnedByMe
    }

    /// Number of active plants in `home` whose watering is due.
    static func dueCount(in home: Home, on date: Date = .now, calendar: Calendar = .current) -> Int {
        home.activePlants.filter { $0.isWateringDue(on: date, calendar: calendar) }.count
    }

    /// The home to show: the selected one if it still exists, otherwise the personal home.
    /// - Parameter current: The home shown so far. Sync can replace a home's `id` (a joined home has a
    ///   temporary one until its record arrives); the same home then stays selected.
    static func resolveSelection(_ selectedID: UUID?, in homes: [Home], current: Home? = nil) -> Home? {
        if let selectedID {
            if let home = homes.first(where: { $0.id == selectedID }) {
                return home
            }
            if let current, homes.contains(current) {
                return current
            }
        }
        return homes.first { $0.isPersonal && $0.isOwnedByMe } ?? homes.first
    }

    /// Home for a new plant: the requested home, or the personal home if none was requested.
    /// - Returns: `nil` if the user can't add plants to the requested home. They have to choose another
    ///   one; the plant must not silently end up somewhere else.
    static func homeForNewPlant(requested: Home?, homes: [Home], now: Date = .now) -> Home? {
        if let requested {
            return requested.canEdit(now: now) ? requested : nil
        }
        return homes.first { $0.isPersonal && $0.isOwnedByMe }
    }

    /// Homes the user can add plants to, sorted for pickers: own homes first, the personal one on top.
    static func homesForNewPlants(_ homes: [Home], now: Date = .now) -> [Home] {
        sortedForPicker(homes).filter { $0.canEdit(now: now) }
    }

    static func sortedForPicker(_ homes: [Home]) -> [Home] {
        homes.sorted { lhs, rhs in
            if lhs.isOwnedByMe != rhs.isOwnedByMe { return lhs.isOwnedByMe }
            if lhs.isPersonal != rhs.isPersonal { return lhs.isPersonal }
            return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
        }
    }

    /// Text for a watering reminder; the home name is added when reminders come from several homes.
    static func reminderName(plantName: String, homeName: String?, includeHome: Bool) -> String {
        guard includeHome, let homeName, !homeName.isEmpty else { return plantName }
        return "\(plantName) (\(homeName))"
    }
}
