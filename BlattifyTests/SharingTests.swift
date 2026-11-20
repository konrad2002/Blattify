import CloudKit
import Foundation
import SwiftData
import Testing
@testable import Blattify

struct AccessExpiryPlannerTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let hour: TimeInterval = 3_600

    @Test func endedRecentlyIsRemoved() {
        let id = UUID()
        let actions = AccessExpiryPlanner.actions(for: [.init(id: id, expiresAt: now.addingTimeInterval(-2 * hour))], now: now)
        #expect(actions == [.remove(id)])
    }

    @Test func endedLongAgoAsksTheOwner() {
        let id = UUID()
        let actions = AccessExpiryPlanner.actions(for: [.init(id: id, expiresAt: now.addingTimeInterval(-25 * hour))], now: now)
        #expect(actions == [.askOwner(id)])
    }

    @Test func exactlyOneDayLateIsStillOnTime() {
        let id = UUID()
        let actions = AccessExpiryPlanner.actions(for: [.init(id: id, expiresAt: now.addingTimeInterval(-24 * hour))], now: now)
        #expect(actions == [.remove(id)])
    }

    @Test func permanentAndFutureAccessStay() {
        let actions = AccessExpiryPlanner.actions(for: [
            .init(id: UUID(), expiresAt: nil),
            .init(id: UUID(), expiresAt: now.addingTimeInterval(hour)),
        ], now: now)
        #expect(actions.isEmpty)
    }

    @Test func severalParticipantsAreHandledIndependently() {
        let recent = UUID()
        let late = UUID()
        let actions = AccessExpiryPlanner.actions(for: [
            .init(id: recent, expiresAt: now.addingTimeInterval(-hour)),
            .init(id: UUID(), expiresAt: nil),
            .init(id: late, expiresAt: now.addingTimeInterval(-72 * hour)),
        ], now: now)
        #expect(actions == [.remove(recent), .askOwner(late)])
    }
}

struct ParticipantKeyTests {
    @Test func matchesOnAnyKey() {
        let invited = ParticipantKey(userRecordName: nil, email: "Sam@Example.com", phone: nil)
        let accepted = ParticipantKey(userRecordName: "_abc", email: "sam@example.com", phone: nil)
        #expect(invited.matches(accepted))
        #expect(!invited.matches(ParticipantKey(userRecordName: "_xyz", email: nil, phone: nil)))
    }

    @Test func phoneNumbersAreNormalized() {
        let first = ParticipantKey(userRecordName: nil, email: nil, phone: "+49 170 123-456")
        let second = ParticipantKey(userRecordName: nil, email: nil, phone: "+49170123456")
        #expect(first.matches(second))
    }

    @Test func storedFormRoundTrips() {
        let key = ParticipantKey(userRecordName: "_abc", email: "sam@example.com", phone: nil)
        #expect(ParticipantKey(stored: key.stored) == key)
    }

    @Test func mergingAddsTheUserRecordName() {
        let invited = ParticipantKey(userRecordName: nil, email: "sam@example.com", phone: nil)
        let merged = invited.merged(with: ParticipantKey(userRecordName: "_abc", email: nil, phone: nil))
        #expect(merged.matches(ParticipantKey(keys: ["_abc"])))
    }

    @Test func newParticipantsAreDetected() {
        let known = [ParticipantKey(userRecordName: nil, email: "sam@example.com", phone: nil)]
        let sam = ParticipantKey(userRecordName: "_sam", email: "sam@example.com", phone: nil)
        let alex = ParticipantKey(userRecordName: nil, email: "alex@example.com", phone: nil)
        #expect(ShareRoles.newParticipants([sam, alex], known: known) == [alex])
    }

    @Test func roles() {
        #expect(ShareRoles.role(isOwner: true, permission: .readOnly) == .owner)
        #expect(ShareRoles.role(isOwner: false, permission: .readWrite) == .editor)
        #expect(ShareRoles.role(isOwner: false, permission: .readOnly) == .viewer)
        #expect(ShareRoles.role(isOwner: false, permission: nil) == .viewer)
    }
}

@MainActor
struct ShareSyncTests {
    private let container: ModelContainer
    private var context: ModelContext { container.mainContext }

    init() throws {
        container = try Persistence.makeContainer(inMemory: true)
    }

    @Test func ownShareMarksHomeAsShared() throws {
        let office = try context.createHome(named: "Office")
        let store = SyncStore(context: context)
        store.applyShare(CKShare(recordZoneID: office.zoneRef.zoneID), currentUserRecordName: "_me")
        #expect(office.isShared)
        store.removeShare(in: office.zoneRef)
        #expect(!office.isShared)
    }

    @Test func joinedShareCreatesGuestHome() {
        let zone = ZoneRef(zoneName: "home-anna", ownerName: "_anna")
        let store = SyncStore(context: context)
        // A locally created share reports the current user as a read-write participant.
        store.applyShare(CKShare(recordZoneID: zone.zoneID), currentUserRecordName: "_me")
        let home = store.home(for: zone)
        #expect(home != nil)
        #expect(home?.role == .editor)
        #expect(home?.isOwnedByMe == false)
        // Guests turn reminders on themselves.
        #expect(home?.remindersEnabled == false)
    }

    @Test func guestSeesOwnAccessEnd() {
        let home = Home(name: "Anna's Flat")
        home.ownerName = "_anna"
        home.role = .editor
        context.insert(home)
        let end = Date(timeIntervalSince1970: 1_800_000_000)
        let mine = HomeAccess(participantKey: ParticipantKey(userRecordName: "_me", email: "me@example.com", phone: nil).stored,
                              displayName: "Me", expiresAt: end)
        let other = HomeAccess(participantKey: "_someone", displayName: "Someone", expiresAt: nil)
        context.insert(mine)
        context.insert(other)
        mine.home = home
        other.home = home

        SyncStore(context: context).updateAccessEnd(of: home, currentUserRecordName: "_me")
        #expect(home.accessUntil == end)
        #expect(!home.canEdit(now: end.addingTimeInterval(1)))
        #expect(home.canEdit(now: end.addingTimeInterval(-1)))
    }

    @Test func removedGuestLosesTheLocalCopy() throws {
        let zone = ZoneRef(zoneName: "home-anna", ownerName: "_anna")
        let store = SyncStore(context: context)
        store.applyShare(CKShare(recordZoneID: zone.zoneID), currentUserRecordName: "_me")
        let home = try #require(store.home(for: zone))
        context.insert(Plant(code: "AB-23", name: "Fern", home: home))
        try context.save()

        store.deleteHome(in: zone)
        try context.save()
        #expect(store.home(for: zone) == nil)
        #expect(try context.fetchCount(FetchDescriptor<Plant>()) == 0)
    }
}
