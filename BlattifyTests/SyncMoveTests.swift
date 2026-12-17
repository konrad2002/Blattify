import CloudKit
import Foundation
import SwiftData
import Testing
@testable import Blattify

/// Moves and deletions between homes, seen from two devices of the same user. Records are passed
/// from one store to the other by hand, so every order of arrival can be tested.
@MainActor
struct SyncMoveTests {
    private let deviceA: ModelContainer
    private let deviceB: ModelContainer
    private var a: SyncStore { SyncStore(context: deviceA.mainContext) }
    private var b: SyncStore { SyncStore(context: deviceB.mainContext) }

    init() throws {
        deviceA = try Persistence.makeContainer(inMemory: true)
        deviceB = try Persistence.makeContainer(inMemory: true)
    }

    private func plantID(_ plant: Plant, in home: Home) -> CKRecord.ID {
        home.zoneRef.recordID(SyncRecordType.plant.recordName(for: plant.id))
    }

    private func eventID(_ event: PlantEvent, in home: Home) -> CKRecord.ID {
        home.zoneRef.recordID(SyncRecordType.event.recordName(for: event.id))
    }

    /// Builds the record on `store` and marks it as saved on the server.
    private func upload(_ recordID: CKRecord.ID, from store: SyncStore) throws -> CKRecord {
        let outgoing = try #require(store.makeRecord(for: recordID))
        store.storeMeta(for: outgoing.record, fingerprint: outgoing.fingerprint)
        return outgoing.record
    }

    /// A plant with a photo and an entry that both devices have in the personal home, and a second
    /// home both know.
    private func makeSyncedPlant() throws -> (plant: Plant, event: PlantEvent, personal: Home, office: Home) {
        let context = deviceA.mainContext
        let personal = try context.ensurePersonalHome()
        let office = try context.createHome(named: "Office")
        let plant = Plant(code: "AB-23", name: "Monty", home: personal, createdAt: Date(timeIntervalSince1970: 1_000))
        plant.profilePhoto = Data([1, 2, 3])
        context.insert(plant)
        let event = PlantEvent(kind: .watering)
        context.insert(event)
        event.plant = plant
        try context.save()

        let records = try [
            personal.zoneRef.recordID(SyncRecordType.homeRecordName),
            office.zoneRef.recordID(SyncRecordType.homeRecordName),
            plantID(plant, in: personal),
            eventID(event, in: personal),
        ].map { try upload($0, from: a) }
        b.apply(records: records, deletions: [])
        try deviceB.mainContext.save()
        return (plant, event, personal, office)
    }

    private func move(_ plant: Plant, to home: Home) throws {
        plant.home = home
        plant.modifiedAt = Date(timeIntervalSince1970: 2_000)
        try deviceA.mainContext.save()
    }

    // MARK: - Sending

    @Test func movedPlantIsUploadedCompletelyToTheNewHome() throws {
        let (plant, event, _, office) = try makeSyncedPlant()
        try move(plant, to: office)

        let outgoing = try #require(a.makeRecord(for: plantID(plant, in: office)))
        #expect(!outgoing.isUnchanged)
        #expect(outgoing.record[RecordMapper.Field.profilePhoto] != nil)
        #expect(a.makeRecord(for: eventID(event, in: office))?.isUnchanged == false)
    }

    @Test func confirmedDeletionInTheOldHomeKeepsTheStateOfTheNewOne() throws {
        let (plant, _, personal, office) = try makeSyncedPlant()
        try move(plant, to: office)
        _ = try upload(plantID(plant, in: office), from: a)
        a.deleteMeta(plantID(plant, in: personal))

        #expect(a.meta(plantID(plant, in: personal)) == nil)
        #expect(a.meta(plantID(plant, in: office))?.systemFields != nil)
        #expect(a.makeRecord(for: plantID(plant, in: office))?.isUnchanged == true)
    }

    @Test func everyHomeKeepsItsOwnState() throws {
        let (_, _, personal, office) = try makeSyncedPlant()
        for home in [personal, office] {
            #expect(a.makeRecord(for: home.zoneRef.recordID(SyncRecordType.homeRecordName))?.isUnchanged == true)
        }
    }

    @Test func deletingAPlantWithCopiesInTwoHomesRemovesBoth() {
        let personal = ZoneRef(zoneName: "personal", ownerName: CKCurrentUserDefaultName)
        let office = ZoneRef(zoneName: "home-office", ownerName: CKCurrentUserDefaultName)
        let id = UUID()
        let name = SyncRecordType.plant.recordName(for: id)
        let operations = ChangeTranslator.operations(
            for: [LocalChange(type: .plant, id: id, kind: .delete, previousZones: [personal, office])],
            canWrite: { _ in true }
        )
        #expect(operations == [.deleteRecord(personal, recordName: name), .deleteRecord(office, recordName: name)])
    }

    @Test func uploadThatFinishedAfterAnotherMoveIsMisplaced() throws {
        let (plant, _, personal, office) = try makeSyncedPlant()
        #expect(!a.isMisplaced(plantID(plant, in: personal)))
        #expect(a.isMisplaced(plantID(plant, in: office)))

        let personalID = plantID(plant, in: personal)
        deviceA.mainContext.delete(plant)
        try deviceA.mainContext.save()
        #expect(a.isMisplaced(personalID))
        #expect(!a.isMisplaced(office.zoneRef.recordID(SyncRecordType.homeRecordName)))
    }

    // MARK: - Receiving

    @Test(arguments: [true, false]) func moveArrivesInAnyOrder(saveFirst: Bool) throws {
        let (plant, event, personal, office) = try makeSyncedPlant()
        try move(plant, to: office)
        let records = try [plantID(plant, in: office), eventID(event, in: office)].map { try upload($0, from: a) }
        let deletions = [eventID(event, in: personal), plantID(plant, in: personal)]

        if saveFirst {
            b.apply(records: records, deletions: [])
            b.apply(records: [], deletions: deletions)
        } else {
            b.apply(records: [], deletions: deletions)
            b.apply(records: records, deletions: [])
        }
        try deviceB.mainContext.save()

        let moved = try #require(b.plant(plant.id))
        #expect(moved.home?.name == "Office")
        #expect(moved.profilePhoto == Data([1, 2, 3]))
        #expect(moved.events?.map(\.id) == [event.id])
        #expect(try deviceB.mainContext.fetchCount(FetchDescriptor<Plant>()) == 1)
    }

    /// B edited the plant after A moved it: the edit stays, and the plant follows the move.
    @Test func newerLocalEditFollowsTheMove() throws {
        let (plant, event, personal, office) = try makeSyncedPlant()
        try move(plant, to: office)
        let records = try [plantID(plant, in: office), eventID(event, in: office)].map { try upload($0, from: a) }

        let local = try #require(b.plant(plant.id))
        local.name = "Edited"
        local.modifiedAt = Date(timeIntervalSince1970: 3_000)
        b.apply(records: records, deletions: [])
        let uploads = b.apply(records: [], deletions: [plantID(plant, in: personal)])
        try deviceB.mainContext.save()

        let kept = try #require(b.plant(plant.id))
        #expect(kept.name == "Edited")
        #expect(kept.home?.name == "Office")
        #expect(kept.events?.map(\.id) == [event.id])
        #expect(uploads.contains(plantID(plant, in: office)))
        #expect(b.makeRecord(for: plantID(plant, in: office))?.isUnchanged == false)
    }

    @Test func deletionInTheCurrentHomeStillDeletes() throws {
        let (plant, event, personal, _) = try makeSyncedPlant()
        let plantUUID = plant.id, eventUUID = event.id
        b.apply(records: [], deletions: [plantID(plant, in: personal)])
        try deviceB.mainContext.save()
        #expect(b.plant(plantUUID) == nil)
        #expect(b.event(eventUUID) == nil)
    }

    // MARK: - Blank records

    @Test func recordsWithoutContentAreRejected() throws {
        let zone = try deviceB.mainContext.ensurePersonalHome().zoneRef
        for type in SyncRecordType.allCases where type != .home {
            let record = CKRecord(recordType: type.rawValue, recordID: zone.recordID(type.recordName(for: UUID())))
            b.apply(records: [record], deletions: [])
        }
        // Readable, but neither a code nor a name: no version of the app can create such a plant.
        let id = UUID()
        let blank = CKRecord(recordType: SyncRecordType.plant.rawValue,
                             recordID: zone.recordID(SyncRecordType.plant.recordName(for: id)))
        blank.encryptedValues[RecordMapper.Field.id] = id.uuidString
        b.apply(records: [blank], deletions: [])
        try deviceB.mainContext.save()

        #expect(try deviceB.mainContext.fetchCount(FetchDescriptor<Plant>()) == 0)
        #expect(try deviceB.mainContext.fetchCount(FetchDescriptor<PlantEvent>()) == 0)
        #expect(try deviceB.mainContext.fetchCount(FetchDescriptor<SyncRecordMeta>()) == 0)
    }

    @Test func blankLegacyPlantsAreNotMigrated() {
        func dto(code: String, name: String) -> PlantDTO {
            PlantDTO(id: UUID(), code: code, name: name, species: "", notes: "", status: "active",
                     createdAt: .now, events: [], infestations: [])
        }
        let snapshot = BackupSnapshot(
            backup: BackupDTO(formatVersion: 1, exportedAt: .now, appVersion: "legacy",
                              plants: [dto(code: "", name: ""), dto(code: "AB-23", name: "")]),
            files: [:]
        )
        let filtered = LegacyMigrator.filter(snapshot, alreadyMigrated: [], existingPlantIDs: [])
        #expect(filtered.backup.plants.map(\.code) == ["AB-23"])
    }

    // MARK: - Parents in other homes, home name

    @Test func guestEditKeepsAParentTheyCannotSee() throws {
        let (parent, _, _, office) = try makeSyncedPlant()
        let cutting = Plant(code: "CD-45", name: "Jr.", parent: parent, home: office)
        deviceA.mainContext.insert(cutting)
        try deviceA.mainContext.save()
        let record = try upload(plantID(cutting, in: office), from: a)

        let guestContainer = try Persistence.makeContainer(inMemory: true)
        let guest = SyncStore(context: guestContainer.mainContext)
        guest.apply(records: [record], deletions: [])
        try #require(guest.plant(cutting.id)).notes = "Edited"
        let outgoing = try #require(guest.makeRecord(for: record.recordID))
        #expect(RecordMapper.uuid(outgoing.record, RecordMapper.Field.parentID) == parent.id)

        // Still known after the upload, also when the guest edits again.
        guest.didSave(outgoing.record, fingerprint: outgoing.fingerprint)
        #expect(guest.makeRecord(for: record.recordID)?.isUnchanged == true)

        // The parent becomes visible later.
        guest.apply(records: [try upload(plantID(parent, in: try deviceA.mainContext.ensurePersonalHome()), from: a)], deletions: [])
        #expect(guest.plant(cutting.id)?.parent?.id == parent.id)
    }

    @Test func parentChosenByTheGuestWins() throws {
        let (parent, _, _, office) = try makeSyncedPlant()
        let cutting = Plant(code: "CD-45", name: "Jr.", parent: parent, home: office)
        deviceA.mainContext.insert(cutting)
        try deviceA.mainContext.save()
        let record = try upload(plantID(cutting, in: office), from: a)
        let parentRecord = try upload(plantID(parent, in: try deviceA.mainContext.ensurePersonalHome()), from: a)

        let guestContainer = try Persistence.makeContainer(inMemory: true)
        let guest = SyncStore(context: guestContainer.mainContext)
        guest.apply(records: [record], deletions: [])
        let local = try #require(guest.plant(cutting.id))
        let other = Plant(code: "EF-67", name: "Other", home: local.home)
        guestContainer.mainContext.insert(other)
        local.parent = other
        local.modifiedAt = .now.addingTimeInterval(60)
        let outgoing = try #require(guest.makeRecord(for: record.recordID))
        #expect(RecordMapper.uuid(outgoing.record, RecordMapper.Field.parentID) == other.id)

        guest.apply(records: [parentRecord], deletions: [])
        #expect(local.parent == other)

        // Removing the own choice later doesn't bring the old parent back.
        guest.didSave(outgoing.record, fingerprint: outgoing.fingerprint)
        local.parent = nil
        let removed = try #require(guest.makeRecord(for: record.recordID))
        #expect(RecordMapper.uuid(removed.record, RecordMapper.Field.parentID) == nil)
    }

    @Test func unseenParentSurvivesAMove() throws {
        let (plant, _, _, office) = try makeSyncedPlant()
        let unseen = UUID()
        a.meta(plantID(plant, in: try deviceA.mainContext.ensurePersonalHome()))?.pendingParentID =
            SyncRecordType.plant.recordName(for: unseen)
        try move(plant, to: office)
        let outgoing = try #require(a.makeRecord(for: plantID(plant, in: office)))
        #expect(RecordMapper.uuid(outgoing.record, RecordMapper.Field.parentID) == unseen)
        a.didSave(outgoing.record, fingerprint: outgoing.fingerprint)
        a.deleteMeta(plantID(plant, in: try deviceA.mainContext.ensurePersonalHome()))
        let next = try #require(a.makeRecord(for: plantID(plant, in: office)))
        #expect(RecordMapper.uuid(next.record, RecordMapper.Field.parentID) == unseen)
    }

    @Test func newDeviceTakesOverTheNameOfThePersonalHome() throws {
        let home = try deviceA.mainContext.ensurePersonalHome()
        home.name = "Flat"
        home.modifiedAt = Date(timeIntervalSince1970: 1_000)
        let record = try upload(home.zoneRef.recordID(SyncRecordType.homeRecordName), from: a)
        b.apply(records: [record], deletions: [])
        let local = try deviceB.mainContext.ensurePersonalHome()
        #expect(local.name == "Flat")

        // Once synced, removing the name on purpose is a normal change and stays.
        local.name = ""
        local.modifiedAt = .now
        b.apply(records: [record], deletions: [])
        #expect(local.name.isEmpty)
    }
}
