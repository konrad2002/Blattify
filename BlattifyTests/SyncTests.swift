import CloudKit
import Foundation
import SwiftData
import Testing
@testable import Blattify

// MARK: - Record mapping

@MainActor
struct RecordMapperTests {
    private let source: ModelContainer
    private let target: ModelContainer

    init() throws {
        source = try Persistence.makeContainer(inMemory: true)
        target = try Persistence.makeContainer(inMemory: true)
    }

    private func roundTrip(_ recordIDs: [CKRecord.ID]) -> [CKRecord] {
        let store = SyncStore(context: source.mainContext)
        return recordIDs.compactMap { store.makeRecord(for: $0)?.record }
    }

    @Test func everyTypeSurvivesARoundTrip() throws {
        let context = source.mainContext
        let home = try context.ensurePersonalHome()
        home.name = "Flat"
        // Renamed after the target's own personal home was created.
        home.modifiedAt = .now.addingTimeInterval(60)
        let parent = Plant(code: "AB-23", name: "Monty", species: "Monstera", wateringIntervalDays: 7, home: home)
        parent.profilePhoto = Data([1, 2, 3])
        parent.notes = "Window"
        let cutting = Plant(code: "CD-45", name: "Jr.", parent: parent, home: home)
        context.insert(parent)
        context.insert(cutting)
        let event = PlantEvent(kind: .fertilizing, note: "Half dose")
        event.fertilizerName = "Compo"
        event.potDiameterCm = 12.5
        event.resultingPlantID = cutting.id
        context.insert(event)
        event.plant = parent
        let photo = EventPhoto(imageData: Data([9, 8, 7]))
        context.insert(photo)
        photo.event = event
        let pest = PestInfestation(pestType: .other, customPestName: "Snails", resolvedDate: .now)
        context.insert(pest)
        pest.plant = cutting
        let retired = RetiredPlantCode(code: "ZZ-99", home: home)
        context.insert(retired)
        let access = HomeAccess(participantKey: "email:sam@example.com", displayName: "Sam", expiresAt: .now)
        context.insert(access)
        access.home = home
        try context.save()

        let zone = home.zoneRef
        let ids = [
            zone.recordID(SyncRecordType.homeRecordName),
            zone.recordID(SyncRecordType.homeAccess.recordName(for: access.id)),
            // Child before parent: linking must still work.
            zone.recordID(SyncRecordType.photo.recordName(for: photo.id)),
            zone.recordID(SyncRecordType.event.recordName(for: event.id)),
            zone.recordID(SyncRecordType.plant.recordName(for: cutting.id)),
            zone.recordID(SyncRecordType.plant.recordName(for: parent.id)),
            zone.recordID(SyncRecordType.infestation.recordName(for: pest.id)),
            zone.recordID(SyncRecordType.retiredCode.recordName(for: retired.id)),
        ]
        let records = roundTrip(ids)
        #expect(records.count == ids.count)

        let targetContext = target.mainContext
        SyncStore(context: targetContext).apply(records: records, deletions: [])
        try targetContext.save()

        let homes = try targetContext.fetch(FetchDescriptor<Home>())
        #expect(homes.count == 1)
        let targetHome = try #require(homes.first)
        #expect(targetHome.id == home.id)
        #expect(targetHome.name == "Flat")
        #expect(targetHome.accesses?.first?.displayName == "Sam")

        let plants = try targetContext.fetch(FetchDescriptor<Plant>())
        let newParent = try #require(plants.first { $0.id == parent.id })
        let newCutting = try #require(plants.first { $0.id == cutting.id })
        #expect(newParent.species == "Monstera")
        #expect(newParent.wateringIntervalDays == 7)
        #expect(newParent.notes == "Window")
        #expect(newParent.profilePhoto == Data([1, 2, 3]))
        #expect(newParent.home == targetHome)
        #expect(newCutting.parent == newParent)

        let newEvent = try #require(newParent.events?.first)
        #expect(newEvent.kind == .fertilizing)
        #expect(newEvent.fertilizerName == "Compo")
        #expect(newEvent.potDiameterCm == 12.5)
        #expect(newEvent.resultingPlantID == cutting.id)
        #expect(newEvent.note == "Half dose")
        #expect(newEvent.photos?.first?.imageData == Data([9, 8, 7]))

        let newPest = try #require(newCutting.infestations?.first)
        #expect(newPest.pestType == .other)
        #expect(newPest.customPestName == "Snails")
        #expect(newPest.resolvedDate != nil)
        #expect(try targetContext.fetch(FetchDescriptor<RetiredPlantCode>()).map(\.code) == ["ZZ-99"])

        // Every record now has sync metadata and no pending parent.
        let metas = try targetContext.fetch(FetchDescriptor<SyncRecordMeta>())
        #expect(metas.count == ids.count)
        #expect(metas.allSatisfy { $0.pendingParentID == nil })
    }

    @Test func childArrivingInEarlierBatchIsLinkedLater() throws {
        let context = source.mainContext
        let home = try context.ensurePersonalHome()
        let plant = Plant(code: "AB-23", name: "Monty", home: home)
        context.insert(plant)
        let event = PlantEvent(kind: .watering, wateringKind: .soaked)
        context.insert(event)
        event.plant = plant
        try context.save()
        let zone = home.zoneRef
        let records = roundTrip([
            zone.recordID(SyncRecordType.event.recordName(for: event.id)),
            zone.recordID(SyncRecordType.plant.recordName(for: plant.id)),
        ])

        let store = SyncStore(context: target.mainContext)
        store.apply(records: [records[0]], deletions: [])
        let orphan = try #require(store.event(event.id))
        #expect(orphan.plant == nil)
        #expect(store.meta(SyncRecordType.event.recordName(for: event.id))?.pendingParentID != nil)

        store.apply(records: [records[1]], deletions: [])
        #expect(orphan.plant?.id == plant.id)
        #expect(store.meta(SyncRecordType.event.recordName(for: event.id))?.pendingParentID == nil)
    }

    @Test func unknownEnumValuesArePreserved() throws {
        let context = source.mainContext
        let home = try context.ensurePersonalHome()
        let plant = Plant(code: "AB-23", name: "Monty", home: home)
        context.insert(plant)
        let event = PlantEvent(kind: .watering)
        event.kindRaw = "misting"
        context.insert(event)
        event.plant = plant
        try context.save()
        let zone = home.zoneRef
        let records = roundTrip([
            zone.recordID(SyncRecordType.plant.recordName(for: plant.id)),
            zone.recordID(SyncRecordType.event.recordName(for: event.id)),
        ])
        let store = SyncStore(context: target.mainContext)
        store.apply(records: records, deletions: [])
        #expect(store.event(event.id)?.kindRaw == "misting")
        #expect(store.event(event.id)?.kind == nil)
    }

    @Test func olderIncomingRecordDoesNotOverwriteNewerLocalChange() throws {
        let context = source.mainContext
        let home = try context.ensurePersonalHome()
        let plant = Plant(code: "AB-23", name: "Old name", home: home)
        plant.modifiedAt = Date(timeIntervalSince1970: 1_000)
        context.insert(plant)
        try context.save()
        let record = try #require(roundTrip([home.zoneRef.recordID(SyncRecordType.plant.recordName(for: plant.id))]).first)

        let store = SyncStore(context: target.mainContext)
        let local = Plant(id: plant.id, code: "AB-23", name: "New name")
        local.modifiedAt = Date(timeIntervalSince1970: 2_000)
        target.mainContext.insert(local)
        store.apply(records: [record], deletions: [])
        #expect(local.name == "New name")

        store.apply(record, force: true)
        #expect(local.name == "Old name")
    }

    @Test func personalHomeAdoptsIdentityFromServer() throws {
        let remoteID = UUID()
        let record = CKRecord(recordType: SyncRecordType.home.rawValue,
                              recordID: ZoneRef(zoneName: Home.personalZoneName, ownerName: CKCurrentUserDefaultName)
                                  .recordID(SyncRecordType.homeRecordName))
        record.encryptedValues[RecordMapper.Field.id] = remoteID.uuidString
        record.encryptedValues[RecordMapper.Field.kind] = HomeKind.personal.rawValue
        record.encryptedValues[RecordMapper.Field.name] = "Our flat"
        record.encryptedValues[RecordMapper.Field.modifiedAt] = Date.now.addingTimeInterval(60)

        let context = target.mainContext
        let local = try context.ensurePersonalHome()
        let plant = Plant(code: "AB-23", name: "Monty", home: local)
        context.insert(plant)
        SyncStore(context: context).apply(records: [record], deletions: [])
        try context.save()

        let homes = try context.fetch(FetchDescriptor<Home>())
        #expect(homes.count == 1)
        #expect(homes.first?.id == remoteID)
        #expect(homes.first?.name == "Our flat")
        #expect(plant.home?.id == remoteID)
    }

    @Test func remoteDeletionRemovesModelAndMeta() throws {
        let context = source.mainContext
        let home = try context.ensurePersonalHome()
        let plant = Plant(code: "AB-23", name: "Monty", home: home)
        context.insert(plant)
        try context.save()
        let recordID = home.zoneRef.recordID(SyncRecordType.plant.recordName(for: plant.id))
        let records = roundTrip([recordID])

        let store = SyncStore(context: target.mainContext)
        store.apply(records: records, deletions: [])
        #expect(store.plant(plant.id) != nil)
        store.apply(records: [], deletions: [recordID])
        #expect(store.plant(plant.id) == nil)
        #expect(store.meta(recordID.recordName) == nil)
    }

    @Test func unchangedPhotoIsNotUploadedAgain() throws {
        let context = source.mainContext
        let home = try context.ensurePersonalHome()
        let plant = Plant(code: "AB-23", name: "Monty", home: home)
        plant.profilePhoto = Data([1, 2, 3])
        context.insert(plant)
        try context.save()
        let store = SyncStore(context: context)
        let recordID = home.zoneRef.recordID(SyncRecordType.plant.recordName(for: plant.id))

        let first = try #require(store.makeRecord(for: recordID))
        #expect(first.record[RecordMapper.Field.profilePhoto] != nil)
        // The server confirmed the save.
        store.storeMeta(for: first.record, fingerprint: first.fingerprint)

        let second = try #require(store.makeRecord(for: recordID))
        #expect(second.record[RecordMapper.Field.profilePhoto] == nil)

        plant.profilePhoto = Data([4, 5, 6])
        let third = try #require(store.makeRecord(for: recordID))
        #expect(third.record[RecordMapper.Field.profilePhoto] != nil)
    }

    @Test func recordNamesParse() {
        let id = UUID()
        for type in SyncRecordType.allCases where type != .home {
            let parsed = SyncRecordType.parse(type.recordName(for: id))
            #expect(parsed?.type == type)
            #expect(parsed?.id == id)
        }
        #expect(SyncRecordType.parse("home")?.type == .home)
        #expect(SyncRecordType.parse("CD_Plant") == nil)
    }
}

// MARK: - Change translation

struct ChangeTranslatorTests {
    private let own = ZoneRef(zoneName: "personal", ownerName: CKCurrentUserDefaultName)
    private let office = ZoneRef(zoneName: "home-office", ownerName: CKCurrentUserDefaultName)
    private let annasFlat = ZoneRef(zoneName: "home-anna", ownerName: "_anna")

    private func allowAll(_ zone: ZoneRef) -> Bool { true }

    @Test func insertAndUpdateSaveRecord() {
        let id = UUID()
        let operations = ChangeTranslator.operations(
            for: [LocalChange(type: .plant, id: id, kind: .upsert, currentZone: own)],
            canWrite: allowAll
        )
        #expect(operations == [.saveRecord(own, recordName: SyncRecordType.plant.recordName(for: id))])
    }

    @Test func newHomeCreatesZoneAndHomeRecord() {
        let operations = ChangeTranslator.operations(
            for: [LocalChange(type: .home, id: UUID(), kind: .upsert, currentZone: office)],
            canWrite: allowAll
        )
        #expect(operations == [.saveZone(office), .saveRecord(office, recordName: "home")])
    }

    @Test func guestsDoNotChangeTheHomeRecord() {
        let operations = ChangeTranslator.operations(
            for: [LocalChange(type: .home, id: UUID(), kind: .upsert, currentZone: annasFlat)],
            canWrite: allowAll
        )
        #expect(operations.isEmpty)
    }

    @Test func deleteUsesZoneOfLastUpload() {
        let id = UUID()
        let operations = ChangeTranslator.operations(
            for: [LocalChange(type: .event, id: id, kind: .delete, previousZone: office)],
            canWrite: allowAll
        )
        #expect(operations == [.deleteRecord(office, recordName: SyncRecordType.event.recordName(for: id))])
    }

    @Test func neverUploadedDeletionIsDropped() {
        let operations = ChangeTranslator.operations(
            for: [LocalChange(type: .event, id: UUID(), kind: .delete)],
            canWrite: allowAll
        )
        #expect(operations.isEmpty)
    }

    @Test func moveDeletesInOldZoneAndSavesInNewZone() {
        let id = UUID()
        let name = SyncRecordType.plant.recordName(for: id)
        let operations = ChangeTranslator.operations(
            for: [LocalChange(type: .plant, id: id, kind: .upsert, currentZone: office, previousZone: own)],
            canWrite: allowAll
        )
        #expect(operations == [.deleteRecord(own, recordName: name), .saveRecord(office, recordName: name)])
    }

    @Test func deletedHomeDeletesOnlyTheZone() {
        let operations = ChangeTranslator.operations(
            for: [
                LocalChange(type: .plant, id: UUID(), kind: .delete, previousZone: office),
                LocalChange(type: .home, id: UUID(), kind: .delete, previousZone: office),
            ],
            canWrite: allowAll
        )
        #expect(operations == [.deleteZone(office)])
    }

    @Test func viewOnlyHomesSendNothing() {
        let operations = ChangeTranslator.operations(
            for: [
                LocalChange(type: .event, id: UUID(), kind: .upsert, currentZone: annasFlat),
                LocalChange(type: .event, id: UUID(), kind: .delete, previousZone: annasFlat),
            ],
            canWrite: { $0.isOwn }
        )
        #expect(operations.isEmpty)
    }

    @Test func duplicatesAreRemoved() {
        let id = UUID()
        let change = LocalChange(type: .plant, id: id, kind: .upsert, currentZone: own)
        #expect(ChangeTranslator.operations(for: [change, change], canWrite: allowAll).count == 1)
    }

    @Test func conflictResolution() {
        let early = Date(timeIntervalSince1970: 1_000)
        let late = Date(timeIntervalSince1970: 2_000)
        #expect(ConflictResolver.resolve(localModifiedAt: early, serverModifiedAt: late) == .applyServer)
        #expect(ConflictResolver.resolve(localModifiedAt: late, serverModifiedAt: early) == .keepLocal)
        #expect(ConflictResolver.resolve(localModifiedAt: late, serverModifiedAt: late) == .keepLocal)
        #expect(ConflictResolver.resolve(localModifiedAt: late, serverModifiedAt: nil) == .keepLocal)
        #expect(ConflictResolver.shouldApply(incoming: late, local: early))
        #expect(!ConflictResolver.shouldApply(incoming: early, local: late))
        #expect(ConflictResolver.shouldApply(incoming: early, local: nil))
    }
}

// MARK: - Collecting local changes from history

@MainActor
struct LocalChangeCollectorTests {
    private let url: URL
    private let container: ModelContainer
    private var context: ModelContext { container.mainContext }

    init() throws {
        url = FileManager.default.temporaryDirectory.appending(path: "Collector-\(UUID().uuidString).store")
        container = try Persistence.makeContainer(url: url)
    }

    private func collect(since token: DefaultHistoryToken? = nil) throws -> (changes: [LocalChange], latest: DefaultHistoryToken?) {
        let syncContext = ModelContext(container)
        syncContext.author = Persistence.syncAuthor
        let result = try LocalChangeCollector(context: syncContext).collect(since: token)
        if syncContext.hasChanges {
            try syncContext.save()
        }
        return result
    }

    @Test func insertsUpdatesAndDeletesAreCollected() throws {
        let start = try collect().latest
        let home = try #require(try context.personalHome())
        let plant = Plant(code: "AB-23", name: "Monty", home: home)
        context.insert(plant)
        try context.save()

        var result = try collect(since: start)
        #expect(result.changes.map(\.type) == [.plant])
        #expect(result.changes.first?.kind == .upsert)
        #expect(result.changes.first?.currentZone == home.zoneRef)

        plant.name = "Renamed"
        try context.save()
        result = try collect(since: result.latest)
        #expect(result.changes.map(\.kind) == [.upsert])

        // Pretend the plant was uploaded so its deletion has a zone.
        let meta = SyncRecordMeta(recordName: SyncRecordType.plant.recordName(for: plant.id),
                                  zoneName: home.zoneName, ownerName: home.ownerName)
        let syncContext = ModelContext(container)
        syncContext.author = Persistence.syncAuthor
        syncContext.insert(meta)
        try syncContext.save()

        let plantID = plant.id
        context.delete(plant)
        try context.save()
        result = try collect(since: result.latest)
        #expect(result.changes == [LocalChange(type: .plant, id: plantID, kind: .delete, previousZone: home.zoneRef)])
    }

    @Test func syncAuthoredChangesAreIgnored() throws {
        let start = try collect().latest
        let syncContext = ModelContext(container)
        syncContext.author = Persistence.syncAuthor
        syncContext.insert(Plant(code: "AB-23", name: "From iCloud"))
        try syncContext.save()
        #expect(try collect(since: start).changes.isEmpty)
    }

    @Test func modifiedAtIsStampedWithChangeTime() throws {
        let start = try collect().latest
        let home = try #require(try context.personalHome())
        let plant = Plant(code: "AB-23", name: "Monty", home: home, createdAt: Date(timeIntervalSince1970: 0))
        context.insert(plant)
        try context.save()
        _ = try collect(since: start)

        let fresh = ModelContext(container)
        let plantID = plant.id
        let stored = try #require(try fresh.fetch(FetchDescriptor<Plant>(predicate: #Predicate { $0.id == plantID })).first)
        #expect(stored.modifiedAt > Date(timeIntervalSince1970: 0))
    }

    @Test func loggingAnEventDoesNotResendThePlant() throws {
        let home = try #require(try context.personalHome())
        let plant = Plant(code: "AB-23", name: "Monty", home: home)
        plant.profilePhoto = Data([1, 2, 3])
        context.insert(plant)
        try context.save()
        let afterInsert = try collect().latest

        // The plant was uploaded.
        let store = SyncStore(context: context)
        let recordID = home.zoneRef.recordID(SyncRecordType.plant.recordName(for: plant.id))
        let uploaded = try #require(store.makeRecord(for: recordID))
        store.storeMeta(for: uploaded.record, fingerprint: uploaded.fingerprint)

        let event = PlantEvent(kind: .watering)
        context.insert(event)
        event.plant = plant
        try context.save()

        let types = try collect(since: afterInsert).changes.map(\.type)
        #expect(types.contains(.event))
        // Even if history reports the plant as touched, its record is unchanged and not sent.
        #expect(store.makeRecord(for: recordID)?.isUnchanged == true)

        plant.name = "Renamed"
        #expect(store.makeRecord(for: recordID)?.isUnchanged == false)
    }

    @Test func movedPlantTakesEntriesAlong() throws {
        let home = try #require(try context.personalHome())
        let office = try context.createHome(named: "Office")
        let plant = Plant(code: "AB-23", name: "Monty", home: home)
        context.insert(plant)
        let event = PlantEvent(kind: .watering)
        context.insert(event)
        event.plant = plant
        try context.save()

        // Both were uploaded into the personal zone.
        let syncContext = ModelContext(container)
        syncContext.author = Persistence.syncAuthor
        for name in [SyncRecordType.plant.recordName(for: plant.id), SyncRecordType.event.recordName(for: event.id)] {
            syncContext.insert(SyncRecordMeta(recordName: name, zoneName: home.zoneName, ownerName: home.ownerName))
        }
        try syncContext.save()
        let before = try collect().latest

        plant.home = office
        try context.save()

        let changes = try collect(since: before).changes
        let operations = ChangeTranslator.operations(for: changes) { _ in true }
        #expect(operations.contains(.deleteRecord(home.zoneRef, recordName: SyncRecordType.event.recordName(for: event.id))))
        #expect(operations.contains(.saveRecord(office.zoneRef, recordName: SyncRecordType.event.recordName(for: event.id))))
        #expect(operations.contains(.saveRecord(office.zoneRef, recordName: SyncRecordType.plant.recordName(for: plant.id))))
    }

    @Test func localOnlyHomeSettingsAreNotSent() throws {
        let home = try #require(try context.personalHome())
        let store = SyncStore(context: context)
        let recordID = home.zoneRef.recordID(SyncRecordType.homeRecordName)
        let uploaded = try #require(store.makeRecord(for: recordID))
        store.storeMeta(for: uploaded.record)

        home.remindersEnabled = false
        home.lastFetchedAt = .now
        home.isShared = true
        try context.save()
        #expect(store.makeRecord(for: recordID)?.isUnchanged == true)

        home.name = "Kitchen"
        #expect(store.makeRecord(for: recordID)?.isUnchanged == false)
    }
}
