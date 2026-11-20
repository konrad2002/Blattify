import Foundation

/// How fresh the local copy of a home is, shown under the plant list title. Pure, so the rules are testable.
nonisolated enum SyncFreshness: Equatable, Sendable {
    /// Sync is off or there is no iCloud account.
    case localOnly
    case updating
    case upToDate
    case updated(Date)
    case offline(lastFetch: Date?)
    case offlinePending(count: Int)
    case problem(lastFetch: Date?)

    /// Below this age the data counts as up to date.
    static let upToDateInterval: TimeInterval = 2 * 60
    /// Unshared homes only show their age when it is older than this.
    static let staleInterval: TimeInterval = 24 * 60 * 60

    static func evaluate(
        syncEnabled: Bool,
        accountAvailable: Bool,
        isOnline: Bool,
        isFetching: Bool,
        lastFetch: Date?,
        pendingUploads: Int,
        hasError: Bool,
        now: Date = .now
    ) -> SyncFreshness {
        guard syncEnabled, accountAvailable else { return .localOnly }
        if !isOnline {
            return pendingUploads > 0 ? .offlinePending(count: pendingUploads) : .offline(lastFetch: lastFetch)
        }
        if isFetching {
            return .updating
        }
        if hasError {
            return .problem(lastFetch: lastFetch)
        }
        guard let lastFetch else { return .updating }
        return now.timeIntervalSince(lastFetch) < upToDateInterval ? .upToDate : .updated(lastFetch)
    }

    /// Shared homes always show their freshness; unshared homes only when something is wrong.
    func isVisible(homeIsShared: Bool, now: Date = .now) -> Bool {
        if homeIsShared {
            return true
        }
        switch self {
        case .localOnly, .updating, .upToDate:
            return false
        case .offlinePending, .problem:
            return true
        case .updated(let date):
            return now.timeIntervalSince(date) > Self.staleInterval
        case .offline(let date):
            return date.map { now.timeIntervalSince($0) > Self.staleInterval } ?? false
        }
    }

    func text(now: Date = .now) -> String {
        func age(_ date: Date) -> String {
            date.formatted(.relative(presentation: .named, unitsStyle: .wide))
        }
        switch self {
        case .localOnly:
            return String(localized: "Only on this iPhone")
        case .updating:
            return String(localized: "Updating…")
        case .upToDate:
            return String(localized: "Up to date")
        case .updated(let date):
            return String(localized: "Updated \(age(date))")
        case .offline(let date):
            if let date {
                return String(localized: "Offline · updated \(age(date))")
            }
            return String(localized: "Offline")
        case .offlinePending(let count):
            return String(localized: "Offline · \(count) changes not uploaded yet")
        case .problem(let date):
            if let date {
                return String(localized: "Sync problem · updated \(age(date))")
            }
            return String(localized: "Sync problem")
        }
    }
}
