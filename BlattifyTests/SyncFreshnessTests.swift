import Foundation
import Testing
@testable import Blattify

struct SyncFreshnessTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func evaluate(
        syncEnabled: Bool = true,
        accountAvailable: Bool = true,
        isOnline: Bool = true,
        isFetching: Bool = false,
        lastFetch: Date? = nil,
        pendingUploads: Int = 0,
        hasError: Bool = false
    ) -> SyncFreshness {
        SyncFreshness.evaluate(syncEnabled: syncEnabled, accountAvailable: accountAvailable, isOnline: isOnline,
                               isFetching: isFetching, lastFetch: lastFetch, pendingUploads: pendingUploads,
                               hasError: hasError, now: now)
    }

    @Test func syncOffOrNoAccountIsLocalOnly() {
        #expect(evaluate(syncEnabled: false) == .localOnly)
        #expect(evaluate(accountAvailable: false) == .localOnly)
    }

    @Test func fetchingShowsUpdating() {
        #expect(evaluate(isFetching: true, lastFetch: now) == .updating)
        #expect(evaluate(lastFetch: nil) == .updating)
    }

    @Test func recentFetchIsUpToDate() {
        #expect(evaluate(lastFetch: now.addingTimeInterval(-60)) == .upToDate)
        #expect(evaluate(lastFetch: now.addingTimeInterval(-119)) == .upToDate)
        let older = now.addingTimeInterval(-25 * 60)
        #expect(evaluate(lastFetch: older) == .updated(older))
    }

    @Test func offlineWinsOverEverythingElse() {
        let last = now.addingTimeInterval(-3_600)
        #expect(evaluate(isOnline: false, isFetching: true, lastFetch: last) == .offline(lastFetch: last))
        #expect(evaluate(isOnline: false, lastFetch: last, pendingUploads: 3) == .offlinePending(count: 3))
    }

    @Test func errorIsAProblem() {
        let last = now.addingTimeInterval(-7_200)
        #expect(evaluate(lastFetch: last, hasError: true) == .problem(lastFetch: last))
    }

    @Test func sharedHomesAlwaysShowFreshness() {
        #expect(SyncFreshness.upToDate.isVisible(homeIsShared: true, now: now))
        #expect(SyncFreshness.localOnly.isVisible(homeIsShared: true, now: now))
    }

    @Test func unsharedHomesShowOnlyProblems() {
        #expect(!SyncFreshness.upToDate.isVisible(homeIsShared: false, now: now))
        #expect(!SyncFreshness.localOnly.isVisible(homeIsShared: false, now: now))
        #expect(!SyncFreshness.updating.isVisible(homeIsShared: false, now: now))
        #expect(!SyncFreshness.updated(now.addingTimeInterval(-3_600)).isVisible(homeIsShared: false, now: now))
        #expect(SyncFreshness.updated(now.addingTimeInterval(-25 * 3_600)).isVisible(homeIsShared: false, now: now))
        #expect(SyncFreshness.offlinePending(count: 2).isVisible(homeIsShared: false, now: now))
        #expect(SyncFreshness.problem(lastFetch: nil).isVisible(homeIsShared: false, now: now))
        #expect(!SyncFreshness.offline(lastFetch: now.addingTimeInterval(-60)).isVisible(homeIsShared: false, now: now))
        #expect(SyncFreshness.offline(lastFetch: now.addingTimeInterval(-25 * 3_600)).isVisible(homeIsShared: false, now: now))
    }

    @Test func textsAreNotEmpty() {
        let cases: [SyncFreshness] = [
            .localOnly, .updating, .upToDate, .updated(now), .offline(lastFetch: now), .offline(lastFetch: nil),
            .offlinePending(count: 3), .problem(lastFetch: now), .problem(lastFetch: nil),
        ]
        for freshness in cases {
            #expect(!freshness.text(now: now).isEmpty)
        }
    }
}
