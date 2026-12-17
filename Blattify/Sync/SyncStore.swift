import CloudKit
import Foundation
import SwiftData
import os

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
    private static let logger = Logger(subsystem: "com.konradweiss.Blattify", category: "Sync")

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

    /// Sync state of one record. Always looked up with its zone: a moved plant has the same record
    /// name in its old and new home, and the home record has the same name in every zone.
    func meta(_ recordID: CKRecord.ID) -> SyncRecordMeta? {
        let recordName = recordID.recordName
        let zoneName = recordID.zoneID.zoneName
        let ownerName = recordID.zoneID.ownerName
        return first(FetchDescriptor<SyncRecordMeta>(predicate: #Predicate {
            $0.recordName == recordName && $0.zoneName == zoneName && $0.ownerName == ownerName
        }))
    }

    /// All zones known to hold a copy of this record (more than one while a move is in progress).
    func knownZones(of recordName: String) -> [ZoneRef] {
        let descriptor = FetchDescriptor<SyncRecordMeta>(
            predicate: #Predicate { $0.recordName == recordName },
            sortBy: [SortDescriptor(\.zoneName), SortDescriptor(\.ownerName)]
        )
        return ((try? context.fetch(descriptor)) ?? []).map { ZoneRef(zoneName: $0.zoneName, ownerName: $0.ownerName) }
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

    /// `true` if the model was deleted or lives in another zone, so a record in this zone is a
    /// leftover (e.g. the plant was moved again while its upload was running).
    func isMisplaced(_ recordID: CKRecord.ID) -> Bool {
        guard let (type, id) = SyncRecordType.parse(recordID.recordName), let id else { return false }
        let recordZone = ZoneRef(recordID.zoneID)
        guard modifiedAt(of: type, id: id, zone: recordZone) != nil else { return true }
        // Without a zone the model still waits for its parent.
        return zone(of: type, id: id).map { $0 != recordZone } ?? false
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
        let meta = meta(recordID)
        let record = RecordMapper.makeRecord(type: type.rawValue, recordID: recordID, systemFields: meta?.systemFields)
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
            RecordMapper.populate(record, from: plant, unseenParentID: unseenParentID(of: plant),
                                  includePhoto: needsPhoto(fingerprint))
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

    /// Builds the record with the user's own name for a shared home.
    func makeNameRecord(for recordID: CKRecord.ID, entry: MemberNames.Entry) -> OutgoingRecord {
        let meta = meta(recordID)
        let record = RecordMapper.makeRecord(type: MemberNames.recordType, recordID: recordID, systemFields: meta?.systemFields)
        record.encryptedValues[RecordMapper.Field.name] = entry.name
        record.encryptedValues[RecordMapper.Field.modifiedAt] = entry.modifiedAt
        let isUnchanged = meta?.systemFields != nil && meta?.contentHash == RecordMapper.contentHash(of: record)
        return OutgoingRecord(record: record, fingerprint: nil, isUnchanged: isUnchanged)
    }

    /// The parent the server has for a plant, if it is not visible on this device.
    private func unseenParentID(of plant: Plant) -> UUID? {
        guard plant.parent == nil else { return nil }
        let name = SyncRecordType.plant.recordName(for: plant.id)
        let descriptor = FetchDescriptor<SyncRecordMeta>(predicate: #Predicate {
            $0.recordName == name && $0.pendingParentID != nil
        })
        // No fetch limit: after a move there are two entries, and a limited fetch can return only the
        // one that was just deleted, which is then dropped from the result.
        return (try? context.fetch(descriptor))?.first?.pendingParentID.flatMap { SyncRecordType.parse($0)?.id }
    }

    /// Stores the sync state after a successful upload.
    func didSave(_ record: CKRecord, fingerprint: String?) {
        // Read before: after a move the parent is only remembered in the old zone.
        let parsed = SyncRecordType.parse(record.recordID.recordName)
        let savedPlant = parsed?.type == .plant ? parsed?.id.flatMap(plant) : nil
        let unseenParent = savedPlant.flatMap(unseenParentID)
        storeMeta(for: record, fingerprint: fingerprint)
        if savedPlant != nil {
            meta(record.recordID)?.pendingParentID = unseenParent.map(SyncRecordType.plant.recordName)
        }
    }

    /// Stores the server's system fields (and a hash of its values) after a successful save or fetch.
    func storeMeta(for record: CKRecord, fingerprint: String? = nil) {
        let name = record.recordID.recordName
        let zone = ZoneRef(record.recordID.zoneID)
        let meta = meta(record.recordID) ?? {
            let meta = SyncRecordMeta(recordName: name, zoneName: zone.zoneName, ownerName: zone.ownerName)
            context.insert(meta)
            return meta
        }()
        meta.systemFields = RecordMapper.systemFields(of: record)
        meta.contentHash = RecordMapper.contentHash(of: record)
        if let fingerprint {
            meta.assetFingerprint = fingerprint
        }
    }

    func deleteMeta(_ recordID: CKRecord.ID) {
        if let meta = meta(recordID) {
            context.delete(meta)
        }
    }

    // MARK: - Incoming

    /// Applies fetched records (parents first) and deletions. Newer local versions are kept.
    /// - Returns: Records that must be uploaded because local content followed a move (see `delete`).
    @discardableResult
    func apply(records: [CKRecord], deletions: [CKRecord.ID]) -> [CKRecord.ID] {
        let sorted = records.sorted { lhs, rhs in
            let lhsOrder = SyncRecordType(rawValue: lhs.recordType)?.applyOrder ?? .max
            let rhsOrder = SyncRecordType(rawValue: rhs.recordType)?.applyOrder ?? .max
            return lhsOrder < rhsOrder
        }
        for record in sorted {
            apply(record)
        }
        let uploads = deletions.flatMap { delete($0) }
        resolvePendingLinks()
        return uploads
    }

    /// Records the app could never have written: without an `id` (missing or unreadable fields), or
    /// a plant with neither code nor name. Applying them would create blank entries.
    private func isBlank(_ record: CKRecord, type: SyncRecordType) -> Bool {
        let values = record.encryptedValues
        guard RecordMapper.uuid(record, RecordMapper.Field.id) != nil else { return true }
        guard type == .plant else { return false }
        return (values[RecordMapper.Field.code] as? String ?? "").isEmpty
            && (values[RecordMapper.Field.name] as? String ?? "").isEmpty
    }

    /// Applies one record; `force` skips the last-writer-wins check (server won a conflict).
    func apply(_ record: CKRecord, force: Bool = false) {
        guard let type = SyncRecordType(rawValue: record.recordType),
              let parsed = SyncRecordType.parse(record.recordID.recordName), parsed.type == type else { return }
        guard !isBlank(record, type: type) else {
            Self.logger.error("Ignored blank record \(record.recordID.recordName, privacy: .public) in zone \(record.recordID.zoneID.zoneName, privacy: .public), created \(record.creationDate?.description ?? "?", privacy: .public), changed \(record.modificationDate?.description ?? "?", privacy: .public)")
            return
        }
        let zone = ZoneRef(record.recordID.zoneID)
        let incoming = RecordMapper.modifiedAt(of: record)
        func shouldApply(_ local: Date?) -> Bool {
            force || ConflictResolver.shouldApply(incoming: incoming, local: local)
        }

        switch type {
        case .home:
            let existing = home(for: zone)
            let home = existing ?? makeHome(for: zone)
            // The empty personal home every new device starts with is newer, but never a user's choice.
            let isUntouched = home.name.isEmpty && meta(record.recordID) == nil
            if existing == nil || isUntouched || shouldApply(home.modifiedAt) {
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
            // E.g. just migrated from the old store, while another device already uploaded it.
            let wasNeverSynced = existing != nil && knownZones(of: record.recordID.recordName).isEmpty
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
            } else if wasNeverSynced {
                // Local edits stay, but the server knows which home the plant lives in.
                plant.home = home(for: zone) ?? makeHome(for: zone)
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
    /// - Returns: Access records to upload, because guests' identities became known.
    @discardableResult
    func applyShare(_ share: CKShare, currentUserRecordName: String?) -> [CKRecord.ID] {
        let zone = ZoneRef(share.recordID.zoneID)
        let home = home(for: zone) ?? makeHome(for: zone)
        if zone.isOwn {
            home.isShared = true
            // Only completes known guests: new ones are added by the device that invited them, with
            // the chosen end date.
            return updateAccesses(of: home, from: share.guests).map {
                zone.recordID(SyncRecordType.homeAccess.recordName(for: $0.id))
            }
        } else {
            home.role = ShareRoles.role(isOwner: false, permission: share.currentUserParticipant?.permission)
            if let name = ShareManager.knownName(of: share.owner) {
                home.ownerDisplayName = name
            }
            updateAccessEnd(of: home, currentUserRecordName: currentUserRecordName)
            return []
        }
    }

    /// A guest as reported by CloudKit.
    struct Guest {
        let key: ParticipantKey
        /// `nil` if CloudKit doesn't tell.
        let name: String?
    }

    /// Settings for guests that have no access entry yet.
    struct NewGuests {
        let accessEnd: Date?
    }

    /// Completes the identity and name of known guests, e.g. once they accepted the invitation.
    /// - Parameter addNew: Creates entries for unknown guests; `nil` ignores them.
    /// - Returns: The entries that changed.
    @discardableResult
    func updateAccesses(of home: Home, from guests: [Guest], addNew: NewGuests? = nil) -> [HomeAccess] {
        var changed: [HomeAccess] = []
        for guest in guests {
            if let access = (home.accesses ?? []).first(where: { ParticipantKey(stored: $0.participantKey).matches(guest.key) }) {
                let key = ParticipantKey(stored: access.participantKey).merged(with: guest.key).stored
                let name = guest.name ?? access.displayName
                guard key != access.participantKey || name != access.displayName else { continue }
                access.participantKey = key
                access.displayName = name
                access.modifiedAt = .now
                changed.append(access)
            } else if let addNew, !guest.key.keys.isEmpty {
                // Without any key the guest could never be recognised again.
                let access = insert(HomeAccess(participantKey: guest.key.stored, displayName: guest.name ?? "",
                                               expiresAt: addNew.accessEnd))
                access.home = home
                changed.append(access)
            }
        }
        return changed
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
            // Not the parent this device knew before.
            clear()
            setPendingParent(parentType.recordName(for: parentID), for: record)
        }
    }

    private func setPendingParent(_ parentName: String?, for record: CKRecord) {
        storeMeta(for: record)
        meta(record.recordID)?.pendingParentID = parentName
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
                if let child = plant(id), child.parent != nil {
                    // The user chose another parent meanwhile.
                    linked = true
                } else if let child = plant(id), let parent = plant(parentID), !parent.isSelfOrDescendant(of: child) {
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

    /// Handles a record that was deleted on the server. A move is a save in the new zone and a
    /// deletion in the old one, so the model is only deleted if this was its last known copy.
    /// - Returns: Records to upload if a plant with newer local changes followed the move.
    @discardableResult
    func delete(_ recordID: CKRecord.ID) -> [CKRecord.ID] {
        defer { deleteMeta(recordID) }
        guard let (type, id) = SyncRecordType.parse(recordID.recordName), let id else { return [] }
        let deletedZone = ZoneRef(recordID.zoneID)
        if let current = zone(of: type, id: id), current != deletedZone {
            return []
        }
        switch type {
        case .plant, .event, .infestation, .photo:
            if let remaining = knownZones(of: recordID.recordName).first(where: { $0 != deletedZone }) {
                // Entries and photos belong to the zone of their plant and follow it.
                return type == .plant ? followMove(plantID: id, to: remaining) : []
            }
        case .home, .homeAccess, .retiredCode:
            break
        }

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
        return []
    }

    /// Puts a plant whose record is gone from its current zone into the zone that still has a copy.
    /// - Returns: The plant's records in that zone, so newer local content is uploaded there.
    func followMove(plantID: UUID, to zone: ZoneRef) -> [CKRecord.ID] {
        guard let plant = plant(plantID) else { return [] }
        let home = home(for: zone) ?? makeHome(for: zone)
        plant.home = home
        guard home.canEdit() else { return [] }
        var names = [SyncRecordType.plant.recordName(for: plant.id)]
        for event in plant.events ?? [] {
            names.append(SyncRecordType.event.recordName(for: event.id))
            names += (event.photos ?? []).map { SyncRecordType.photo.recordName(for: $0.id) }
        }
        for infestation in plant.infestations ?? [] {
            names.append(SyncRecordType.infestation.recordName(for: infestation.id))
            names += (infestation.photos ?? []).map { SyncRecordType.photo.recordName(for: $0.id) }
        }
        return names.map(zone.recordID)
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
