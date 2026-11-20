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
    static func resolveSelection(_ selectedID: UUID?, in homes: [Home]) -> Home? {
        if let selectedID, let home = homes.first(where: { $0.id == selectedID }) {
            return home
        }
        return homes.first { $0.isPersonal && $0.isOwnedByMe } ?? homes.first
    }

    /// Home for a new plant: the selected home if editable, otherwise the personal home.
    static func homeForNewPlant(selected: Home?, homes: [Home], now: Date = .now) -> Home? {
        if let selected, selected.canEdit(now: now) {
            return selected
        }
        return homes.first { $0.isPersonal && $0.isOwnedByMe }
    }

    /// Text for a watering reminder; the home name is added when reminders come from several homes.
    static func reminderName(plantName: String, homeName: String?, includeHome: Bool) -> String {
        guard includeHome, let homeName, !homeName.isEmpty else { return plantName }
        return "\(plantName) (\(homeName))"
    }
}
