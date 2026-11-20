import CloudKit
import Foundation
import SwiftData

/// A record ready for upload.
struct OutgoingRecord {
    let record: CKRecord
    /// Fingerprint of the record's photo, stored once the save succeeded.
    let fingerprint: String?
    /// The server already has exactly this content; nothing needs to be sent.
    let isUnchanged: Bool
}

/// Model lookups, outgoing record building and incoming record application for the sync engine.
/// Works on one `ModelContext`; applied changes use the `sync` author so they are not sent back.
struct SyncStore {
    let context: ModelContext
    /// The user's own record name, to tell their entries apart from other members' entries.
    var currentUserRecordName: String? = nil

    // MARK: - Lookups

    func home(for zone: ZoneRef) -> Home? {
        let zoneName = zone.zoneName
        let ownerName = zone.ownerName
        var descriptor = FetchDescriptor<Home>(predicate: #Predicate { $0.zoneName == zoneName && $0.ownerName == ownerName })
        descriptor.fetchLimit = 1
        return try? context.fetch(descriptor).first
    }

    func homeAccess(_ id: UUID) -> HomeAccess? { first(FetchDescriptor<HomeAccess>(predicate: #Predicate { $0.id == id })) }
    func plant(_ id: UUID) -> Plant? { first(FetchDescriptor<Plant>(predicate: #Predicate { $0.id == id })) }
    func event(_ id: UUID) -> PlantEvent? { first(FetchDescriptor<PlantEvent>(predicate: #Predicate { $0.id == id })) }
    func infestation(_ id: UUID) -> PestInfestation? { first(FetchDescriptor<PestInfestation>(predicate: #Predicate { $0.id == id })) }
    func photo(_ id: UUID) -> EventPhoto? { first(FetchDescriptor<EventPhoto>(predicate: #Predicate { $0.id == id })) }
    func retiredCode(_ id: UUID) -> RetiredPlantCode? { first(FetchDescriptor<RetiredPlantCode>(predicate: #Predicate { $0.id == id })) }

    func meta(_ recordName: String) -> SyncRecordMeta? {
        first(FetchDescriptor<SyncRecordMeta>(predicate: #Predicate { $0.recordName == recordName }))
    }

    private func first<T>(_ descriptor: FetchDescriptor<T>) -> T? {
        var descriptor = descriptor
        descriptor.fetchLimit = 1
        return try? context.fetch(descriptor).first
    }

    /// Zone a model currently belongs to (through its plant and home).
    func zone(of type: SyncRecordType, id: UUID) -> ZoneRef? {
        switch type {
        case .home: first(FetchDescriptor<Home>(predicate: #Predicate { $0.id == id }))?.zoneRef
        case .homeAccess: homeAccess(id)?.home?.zoneRef
        case .plant: plant(id)?.home?.zoneRef
        case .event: event(id)?.plant?.home?.zoneRef
        case .infestation: infestation(id)?.plant?.home?.zoneRef
        case .photo:
            photo(id).flatMap { ($0.event?.plant ?? $0.infestation?.plant)?.home?.zoneRef }
        case .retiredCode: retiredCode(id)?.home?.zoneRef
        }
    }

    /// The model's `modifiedAt`, used for conflict resolution.
    func modifiedAt(of type: SyncRecordType, id: UUID?, zone: ZoneRef) -> Date? {
        switch type {
        case .home: home(for: zone)?.modifiedAt
        case .homeAccess: id.flatMap(homeAccess)?.modifiedAt
        case .plant: id.flatMap(plant)?.modifiedAt
        case .event: id.flatMap(event)?.modifiedAt
        case .infestation: id.flatMap(infestation)?.modifiedAt
        case .photo: id.flatMap(photo)?.modifiedAt
        case .retiredCode: id.flatMap(retiredCode)?.modifiedAt
        }
    }

    // MARK: - Outgoing

    /// Builds the record to upload, or `nil` if the model is gone or no longer in this zone.
    /// - Returns: The record and, for records with a photo, the photo's fingerprint.
    func makeRecord(for recordID: CKRecord.ID) -> OutgoingRecord? {
        guard let (type, id) = SyncRecordType.parse(recordID.recordName) else { return nil }
        let zone = ZoneRef(recordID.zoneID)
        let meta = meta(recordID.recordName)
        let record = RecordMapper.makeRecord(type: type, recordID: recordID, systemFields: meta?.systemFields)
        var includesPhoto = false

        /// The server already has this photo if the record exists there with the same fingerprint.
        func needsPhoto(_ fingerprint: String) -> Bool {
            let needed = meta?.systemFields == nil || meta?.assetFingerprint != fingerprint
            includesPhoto = includesPhoto || needed
            return needed
        }

        func outgoing(_ fingerprint: String?) -> OutgoingRecord {
            let hash = RecordMapper.contentHash(of: record)
            let isUnchanged = meta?.systemFields != nil && meta?.contentHash == hash && !includesPhoto
            return OutgoingRecord(record: record, fingerprint: fingerprint, isUnchanged: isUnchanged)
        }

        switch type {
        case .home:
            guard let home = home(for: zone) else { return nil }
            RecordMapper.populate(record, from: home)
        case .homeAccess:
            guard let access = id.flatMap(homeAccess), access.home?.zoneRef == zone else { return nil }
            RecordMapper.populate(record, from: access)
        case .plant:
            guard let plant = id.flatMap(plant), plant.home?.zoneRef == zone else { return nil }
            let fingerprint = RecordMapper.fingerprint(of: plant.profilePhoto)
            RecordMapper.populate(record, from: plant, includePhoto: needsPhoto(fingerprint))
            return outgoing(fingerprint)
        case .event:
            guard let event = id.flatMap(event), event.plant?.home?.zoneRef == zone else { return nil }
            RecordMapper.populate(record, from: event)
        case .infestation:
            guard let infestation = id.flatMap(infestation), infestation.plant?.home?.zoneRef == zone else { return nil }
            RecordMapper.populate(record, from: infestation)
        case .photo:
            guard let photo = id.flatMap(photo),
                  (photo.event?.plant ?? photo.infestation?.plant)?.home?.zoneRef == zone else { return nil }
            let fingerprint = RecordMapper.fingerprint(of: photo.imageData)
            RecordMapper.populate(record, from: photo, includePhoto: needsPhoto(fingerprint))
            return outgoing(fingerprint)
        case .retiredCode:
            guard let code = id.flatMap(retiredCode), code.home?.zoneRef == zone else { return nil }
            RecordMapper.populate(record, from: code)
        }
        return outgoing(nil)
    }

    /// Stores the server's system fields (and a hash of its values) after a successful save or fetch.
    func storeMeta(for record: CKRecord, fingerprint: String? = nil) {
        let name = record.recordID.recordName
        let zone = ZoneRef(record.recordID.zoneID)
        let meta = meta(name) ?? {
            let meta = SyncRecordMeta(recordName: name, zoneName: zone.zoneName, ownerName: zone.ownerName)
            context.insert(meta)
            return meta
        }()
        meta.zoneName = zone.zoneName
        meta.ownerName = zone.ownerName
        meta.systemFields = RecordMapper.systemFields(of: record)
        meta.contentHash = RecordMapper.contentHash(of: record)
        if let fingerprint {
            meta.assetFingerprint = fingerprint
        }
    }

    func deleteMeta(_ recordName: String) {
        if let meta = meta(recordName) {
            context.delete(meta)
        }
    }

    // MARK: - Incoming

    /// Applies fetched records (parents first) and deletions. Newer local versions are kept.
    func apply(records: [CKRecord], deletions: [CKRecord.ID]) {
        let sorted = records.sorted { lhs, rhs in
            let lhsOrder = SyncRecordType(rawValue: lhs.recordType)?.applyOrder ?? .max
            let rhsOrder = SyncRecordType(rawValue: rhs.recordType)?.applyOrder ?? .max
            return lhsOrder < rhsOrder
        }
        for record in sorted {
            apply(record)
        }
        for recordID in deletions {
            delete(recordID)
        }
        resolvePendingLinks()
    }

    /// Applies one record; `force` skips the last-writer-wins check (server won a conflict).
    func apply(_ record: CKRecord, force: Bool = false) {
        guard let type = SyncRecordType(rawValue: record.recordType),
              let parsed = SyncRecordType.parse(record.recordID.recordName), parsed.type == type else { return }
        let zone = ZoneRef(record.recordID.zoneID)
        let incoming = RecordMapper.modifiedAt(of: record)
        func shouldApply(_ local: Date?) -> Bool {
            force || ConflictResolver.shouldApply(incoming: incoming, local: local)
        }

        switch type {
        case .home:
            let existing = home(for: zone)
            let home = existing ?? makeHome(for: zone)
            if existing == nil || shouldApply(home.modifiedAt) {
                RecordMapper.apply(record, to: home)
            }
            // The server's identity always wins (e.g. the personal home created on another device first),
            // even if the local name is newer.
            if let id = RecordMapper.uuid(record, RecordMapper.Field.id), id != home.id {
                home.id = id
            }

        case .homeAccess:
            guard let id = parsed.id else { return }
            // Only the owner manages access; ignore versions written by guests.
            if zone.isOwn, let author = record.lastModifiedUserRecordID?.recordName,
               author != CKCurrentUserDefaultName {
                return
            }
            let existing = homeAccess(id)
            let access = existing ?? insert(HomeAccess(id: id, participantKey: "", displayName: "", expiresAt: nil))
            if existing == nil || shouldApply(access.modifiedAt) {
                RecordMapper.apply(record, to: access)
            }
            access.home = home(for: zone) ?? makeHome(for: zone)

        case .plant:
            guard let id = parsed.id else { return }
            let existing = plant(id)
            let plant = existing ?? insert(Plant(id: id, code: "", name: ""))
            if existing == nil || shouldApply(plant.modifiedAt) {
                RecordMapper.apply(record, to: plant)
                plant.home = home(for: zone) ?? makeHome(for: zone)
                link(record, parentKey: RecordMapper.Field.parentID, parentType: .plant) { parentID in
                    guard let parent = self.plant(parentID), !parent.isSelfOrDescendant(of: plant) else { return false }
                    plant.parent = parent
                    return true
                } clear: {
                    plant.parent = nil
                }
            }

        case .event:
            guard let id = parsed.id else { return }
            let existing = event(id)
            let event = existing ?? insert(PlantEvent(id: id, kind: .watering))
            // Who logged it (shown in shared homes); `nil` for the user's own entries.
            let creator = record.creatorUserRecordID?.recordName
            event.createdByUserRecordName = creator == CKCurrentUserDefaultName || creator == currentUserRecordName ? nil : creator
            if existing == nil || shouldApply(event.modifiedAt) {
                RecordMapper.apply(record, to: event)
                link(record, parentKey: RecordMapper.Field.plantID, parentType: .plant) { plantID in
                    guard let plant = self.plant(plantID) else { return false }
                    event.plant = plant
                    return true
                }
            }

        case .infestation:
            guard let id = parsed.id else { return }
            let existing = infestation(id)
            let infestation = existing ?? insert(PestInfestation(id: id, pestType: .other))
            if existing == nil || shouldApply(infestation.modifiedAt) {
                RecordMapper.apply(record, to: infestation)
                link(record, parentKey: RecordMapper.Field.plantID, parentType: .plant) { plantID in
                    guard let plant = self.plant(plantID) else { return false }
                    infestation.plant = plant
                    return true
                }
            }

        case .photo:
            guard let id = parsed.id else { return }
            let existing = photo(id)
            let photo = existing ?? insert(EventPhoto(id: id, imageData: nil))
            if existing == nil || shouldApply(photo.modifiedAt) {
                RecordMapper.apply(record, to: photo)
                if record.encryptedValues[RecordMapper.Field.eventID] != nil {
                    link(record, parentKey: RecordMapper.Field.eventID, parentType: .event) { eventID in
                        guard let event = self.event(eventID) else { return false }
                        photo.event = event
                        return true
                    }
                } else {
                    link(record, parentKey: RecordMapper.Field.infestationID, parentType: .infestation) { infestationID in
                        guard let infestation = self.infestation(infestationID) else { return false }
                        photo.infestation = infestation
                        return true
                    }
                }
            }

        case .retiredCode:
            guard let id = parsed.id else { return }
            let existing = retiredCode(id)
            let code = existing ?? insert(RetiredPlantCode(code: ""))
            if existing == nil {
                code.id = id
            }
            if existing == nil || shouldApply(code.modifiedAt) {
                RecordMapper.apply(record, to: code)
            }
            code.home = home(for: zone) ?? makeHome(for: zone)
        }

        storeMeta(for: record, fingerprint: photoFingerprint(of: record))
    }

    /// Fingerprint of the photo in a fetched record, so it is not uploaded again unchanged.
    private func photoFingerprint(of record: CKRecord) -> String? {
        switch SyncRecordType(rawValue: record.recordType) {
        case .plant: RecordMapper.fingerprint(of: RecordMapper.data(of: record[RecordMapper.Field.profilePhoto]))
        case .photo: RecordMapper.fingerprint(of: RecordMapper.data(of: record[RecordMapper.Field.image]))
        default: nil
        }
    }

    private func insert<T: PersistentModel>(_ model: T) -> T {
        context.insert(model)
        return model
    }

    /// Applies a zone's share: sharing state for the owner, role and access end for guests.
    /// - Parameter currentUserRecordName: The user's own record name, to find their access end date.
    func applyShare(_ share: CKShare, currentUserRecordName: String?) {
        let zone = ZoneRef(share.recordID.zoneID)
        let home = home(for: zone) ?? makeHome(for: zone)
        if zone.isOwn {
            home.isShared = true
        } else {
            home.role = ShareRoles.role(isOwner: false, permission: share.currentUserParticipant?.permission)
            home.ownerDisplayName = ShareManager.displayName(of: share.owner)
            updateAccessEnd(of: home, currentUserRecordName: currentUserRecordName)
        }
    }

    /// Guest side: copies the end date the owner set for this user.
    func updateAccessEnd(of home: Home, currentUserRecordName: String?) {
        guard !home.isOwnedByMe, let currentUserRecordName else { return }
        let me = ParticipantKey(keys: [currentUserRecordName])
        home.accessUntil = (home.accesses ?? [])
            .first { ParticipantKey(stored: $0.participantKey).matches(me) }?
            .expiresAt
    }

    /// The share of a zone was deleted (the owner stopped sharing).
    func removeShare(in zone: ZoneRef) {
        guard let home = home(for: zone) else { return }
        if zone.isOwn {
            home.isShared = false
        }
    }

    /// A placeholder for a home whose home record has not arrived yet.
    private func makeHome(for zone: ZoneRef) -> Home {
        let kind: HomeKind = zone.zoneName == Home.personalZoneName ? .personal : .custom
        let home = Home(kind: kind, createdAt: .distantPast)
        home.zoneName = zone.zoneName
        home.ownerName = zone.ownerName
        home.role = zone.isOwn ? .owner : .viewer
        home.remindersEnabled = zone.isOwn
        context.insert(home)
        return home
    }

    /// Links a record to its parent, or remembers the parent until it arrives.
    private func link(_ record: CKRecord, parentKey: String, parentType: SyncRecordType,
                      connect: (UUID) -> Bool, clear: () -> Void = {}) {
        guard let parentID = RecordMapper.uuid(record, parentKey) else {
            clear()
            setPendingParent(nil, for: record)
            return
        }
        if connect(parentID) {
            setPendingParent(nil, for: record)
        } else {
            setPendingParent(parentType.recordName(for: parentID), for: record)
        }
    }

    private func setPendingParent(_ parentName: String?, for record: CKRecord) {
        storeMeta(for: record)
        meta(record.recordID.recordName)?.pendingParentID = parentName
    }

    /// Links children whose parent arrived in a later batch.
    func resolvePendingLinks() {
        let pending = (try? context.fetch(FetchDescriptor<SyncRecordMeta>(predicate: #Predicate { $0.pendingParentID != nil }))) ?? []
        for meta in pending {
            guard let (type, id) = SyncRecordType.parse(meta.recordName), let id,
                  let parentName = meta.pendingParentID,
                  let (_, parentID) = SyncRecordType.parse(parentName), let parentID else { continue }
            var linked = false
            switch type {
            case .plant:
                if let child = plant(id), let parent = plant(parentID), !parent.isSelfOrDescendant(of: child) {
                    child.parent = parent
                    linked = true
                }
            case .event:
                if let event = event(id), let plant = plant(parentID) {
                    event.plant = plant
                    linked = true
                }
            case .infestation:
                if let infestation = infestation(id), let plant = plant(parentID) {
                    infestation.plant = plant
                    linked = true
                }
            case .photo:
                if let photo = photo(id) {
                    if let event = event(parentID) {
                        photo.event = event
                        linked = true
                    } else if let infestation = infestation(parentID) {
                        photo.infestation = infestation
                        linked = true
                    }
                }
            default:
                break
            }
            if linked {
                meta.pendingParentID = nil
            }
        }
    }

    /// Deletes the local model of a record deleted on the server.
    func delete(_ recordID: CKRecord.ID) {
        defer { deleteMeta(recordID.recordName) }
        guard let (type, id) = SyncRecordType.parse(recordID.recordName), let id else { return }
        switch type {
        case .home:
            break
        case .homeAccess:
            homeAccess(id).map(context.delete)
        case .plant:
            if let plant = plant(id) {
                for child in plant.children ?? [] {
                    child.parent = nil
                }
                context.delete(plant)
            }
        case .event:
            event(id).map(context.delete)
        case .infestation:
            infestation(id).map(context.delete)
        case .photo:
            photo(id).map(context.delete)
        case .retiredCode:
            retiredCode(id).map(context.delete)
        }
    }

    /// Removes a home and everything in it (the zone was deleted or access ended).
    func deleteHome(in zone: ZoneRef) {
        guard let home = home(for: zone) else { return }
        let prefix = zone.zoneName
        let owner = zone.ownerName
        let metas = (try? context.fetch(FetchDescriptor<SyncRecordMeta>(
            predicate: #Predicate { $0.zoneName == prefix && $0.ownerName == owner }
        ))) ?? []
        metas.forEach(context.delete)
        for plant in home.plants ?? [] {
            for child in plant.children ?? [] where child.home != home {
                child.parent = nil
            }
        }
        context.delete(home)
    }
}
