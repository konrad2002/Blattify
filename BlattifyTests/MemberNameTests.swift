import CloudKit
import Foundation
import SwiftData
import Testing
@testable import Blattify

@MainActor
struct MemberNameTests {
    private let defaults: UserDefaults
    private let container: ModelContainer
    private var context: ModelContext { container.mainContext }
    private var store: SyncStore { SyncStore(context: context) }

    init() throws {
        defaults = try #require(UserDefaults(suiteName: "MemberNameTests-\(UUID().uuidString)"))
        container = try Persistence.makeContainer(inMemory: true)
    }

    // MARK: - Chosen names

    @Test func newestNameWinsAndIsStored() {
        let names = MemberNames(defaults: defaults)
        let early = Date(timeIntervalSince1970: 1_000), late = Date(timeIntervalSince1970: 2_000)
        names.apply(.init(name: "Anna", modifiedAt: late), from: "_anna", isMe: false)
        names.apply(.init(name: "Old", modifiedAt: early), from: "_anna", isMe: false)
        #expect(names.name(for: "_anna") == "Anna")
        #expect(names.name(for: ParticipantKey(userRecordName: "_anna", email: "a@example.com", phone: nil)) == "Anna")
        #expect(names.name(for: "_sam") == nil)

        #expect(names.setMyName("  Konrad ", now: early))
        #expect(!names.setMyName("Konrad"))
        names.apply(.init(name: "Konni", modifiedAt: late), from: "_me", isMe: true)

        let reloaded = MemberNames(defaults: defaults)
        #expect(reloaded.myName == "Konni")
        #expect(reloaded.name(for: "_anna") == "Anna")
        reloaded.forgetOthers()
        #expect(reloaded.name(for: "_anna") == nil)
        #expect(reloaded.myName == "Konni")
    }

    @Test func onlyThePersonThemselvesCanSetTheirName() {
        #expect(MemberNames.isTrusted(owner: "_anna", lastModifiedBy: "_anna", me: "_me"))
        #expect(MemberNames.isTrusted(owner: "_me", lastModifiedBy: CKCurrentUserDefaultName, me: "_me"))
        #expect(!MemberNames.isTrusted(owner: "_anna", lastModifiedBy: "_sam", me: "_me"))
        #expect(!MemberNames.isTrusted(owner: "_anna", lastModifiedBy: CKCurrentUserDefaultName, me: "_me"))
        #expect(!MemberNames.isTrusted(owner: "_anna", lastModifiedBy: nil, me: "_me"))
    }

    @Test func nameRecordIsOnlySentWhenItChanged() throws {
        let zone = ZoneRef(zoneName: "home-anna", ownerName: "_anna")
        let recordID = zone.recordID(MemberNames.recordName(for: "_me"))
        #expect(MemberNames.userRecordName(in: recordID.recordName) == "_me")
        #expect(SyncRecordType.parse(recordID.recordName) == nil)

        let first = store.makeNameRecord(for: recordID, entry: .init(name: "Konrad", modifiedAt: .now))
        #expect(!first.isUnchanged)
        #expect(first.record.recordType == MemberNames.recordType)
        store.didSave(first.record, fingerprint: nil)
        #expect(store.makeNameRecord(for: recordID, entry: .init(name: "Konrad", modifiedAt: .now)).isUnchanged)
        #expect(!store.makeNameRecord(for: recordID, entry: .init(name: "Konni", modifiedAt: .now)).isUnchanged)
    }

    // MARK: - Names from CloudKit

    private func guest(_ user: String?, _ email: String?, _ name: String?) -> SyncStore.Guest {
        .init(key: ParticipantKey(userRecordName: user, email: email, phone: nil), name: name)
    }

    /// Before accepting, only the address is known. The fetched share completes the entry, so the
    /// guest's log entries get a name without anyone opening the member list.
    @Test func acceptedGuestIsRecognised() throws {
        let home = try context.createHome(named: "Flat")
        home.isShared = true
        let end = Date(timeIntervalSince1970: 1_900_000_000)
        store.updateAccesses(of: home, from: [guest(nil, "sam@example.com", "sam@example.com")], addNew: .init(accessEnd: end))
        #expect(home.memberName(forUserRecordName: "_sam") == nil)

        let changed = store.updateAccesses(of: home, from: [guest("_sam", "sam@example.com", "Sam")])
        #expect(changed.count == 1)
        #expect(home.memberName(forUserRecordName: "_sam") == "Sam")
        #expect(home.accesses?.count == 1)
        #expect(home.accesses?.first?.expiresAt == end)

        // Nothing new: nothing to upload. A missing name doesn't erase the known one.
        #expect(store.updateAccesses(of: home, from: [guest("_sam", "sam@example.com", nil)]).isEmpty)
        #expect(home.memberName(forUserRecordName: "_sam") == "Sam")
    }

    @Test func fetchedShareDoesNotAddGuests() throws {
        let home = try context.createHome(named: "Flat")
        #expect(store.updateAccesses(of: home, from: [guest("_sam", nil, "Sam")]).isEmpty)
        #expect(home.accesses?.isEmpty == true)
    }

    @Test func guestsWithoutIdentityAreNotAddedAgainAndAgain() throws {
        let home = try context.createHome(named: "Flat")
        for _ in 1...2 {
            store.updateAccesses(of: home, from: [guest(nil, nil, nil)], addNew: .init(accessEnd: nil))
        }
        #expect(home.accesses?.isEmpty == true)
    }

    @Test func emptyNamesAreNotShown() throws {
        let home = try context.createHome(named: "Flat")
        store.updateAccesses(of: home, from: [guest("_sam", nil, nil)], addNew: .init(accessEnd: nil))
        #expect(home.memberName(forUserRecordName: "_sam") == nil)
    }
}
