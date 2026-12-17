import CloudKit
import CryptoKit
import Foundation

/// Converts models to CloudKit records and back. All user content is stored in `encryptedValues`;
/// photos are `CKAsset`s (encrypted by CloudKit). Relationships are plain UUID strings, because
/// records of a home may arrive in any order and a cutting's parent can live in another home.
enum RecordMapper {
    enum Field {
        static let id = "id"
        static let name = "name"
        static let kind = "kind"
        static let createdAt = "createdAt"
        static let modifiedAt = "modifiedAt"
        static let participantKey = "participantKey"
        static let displayName = "displayName"
        static let expiresAt = "expiresAt"
        static let code = "code"
        static let species = "species"
        static let acquiredDate = "acquiredDate"
        static let notes = "notes"
        static let status = "status"
        static let statusDate = "statusDate"
        static let wateringIntervalDays = "wateringIntervalDays"
        static let parentID = "parentID"
        static let profilePhoto = "profilePhoto"
        static let plantID = "plantID"
        static let date = "date"
        static let wateringKind = "wateringKind"
        static let fertilizerName = "fertilizerName"
        static let fertilizerAmount = "fertilizerAmount"
        static let potDiameterCm = "potDiameterCm"
        static let substrate = "substrate"
        static let resultingPlantID = "resultingPlantID"
        static let note = "note"
        static let pestType = "pestType"
        static let customPestName = "customPestName"
        static let startDate = "startDate"
        static let resolvedDate = "resolvedDate"
        static let eventID = "eventID"
        static let infestationID = "infestationID"
        static let image = "image"
        static let retiredAt = "retiredAt"
    }

    /// A record with the last known system fields (change tag), or a new one.
    static func makeRecord(type: String, recordID: CKRecord.ID, systemFields: Data?) -> CKRecord {
        if let systemFields,
           let unarchiver = try? NSKeyedUnarchiver(forReadingFrom: systemFields) {
            unarchiver.requiresSecureCoding = true
            let record = CKRecord(coder: unarchiver)
            unarchiver.finishDecoding()
            if let record, record.recordID == recordID {
                return record
            }
        }
        return CKRecord(recordType: type, recordID: recordID)
    }

    static func systemFields(of record: CKRecord) -> Data {
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        record.encodeSystemFields(with: archiver)
        archiver.finishEncoding()
        return archiver.encodedData
    }

    static func modifiedAt(of record: CKRecord) -> Date? {
        record.encryptedValues[Field.modifiedAt] as? Date
    }

    static func uuid(_ record: CKRecord, _ key: String) -> UUID? {
        (record.encryptedValues[key] as? String).flatMap(UUID.init(uuidString:))
    }

    // MARK: - Assets

    /// Folder for asset files waiting to be uploaded.
    nonisolated static var assetDirectory: URL {
        URL.cachesDirectory.appending(path: "SyncAssets", directoryHint: .isDirectory)
    }

    private static func asset(for data: Data?, name: String) -> CKAsset? {
        guard let data else { return nil }
        let directory = assetDirectory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: "\(name)-\(UUID().uuidString).jpg")
        do {
            try data.write(to: url)
            return CKAsset(fileURL: url)
        } catch {
            return nil
        }
    }

    static func data(of asset: CKRecordValue?) -> Data? {
        guard let url = (asset as? CKAsset)?.fileURL else { return nil }
        return try? Data(contentsOf: url)
    }

    // MARK: - Model → record

    static func populate(_ record: CKRecord, from home: Home) {
        let values = record.encryptedValues
        values[Field.id] = home.id.uuidString
        values[Field.name] = home.name
        values[Field.kind] = home.kindRaw
        values[Field.createdAt] = home.createdAt
        values[Field.modifiedAt] = home.modifiedAt
    }

    static func populate(_ record: CKRecord, from access: HomeAccess) {
        let values = record.encryptedValues
        values[Field.id] = access.id.uuidString
        values[Field.participantKey] = access.participantKey
        values[Field.displayName] = access.displayName
        values[Field.expiresAt] = access.expiresAt
        values[Field.modifiedAt] = access.modifiedAt
    }

    /// Hash of all encrypted field values (excluding `modifiedAt`), to skip uploads of records
    /// whose content did not change (e.g. a plant touched only because an entry was added).
    static func contentHash(of record: CKRecord) -> String {
        let values = record.encryptedValues
        let parts = values.allKeys().filter { $0 != Field.modifiedAt }.sorted().map { key -> String in
            let value: String = switch values[key] {
            case let date as Date: "d\(date.timeIntervalSinceReferenceDate)"
            case let string as String: "s\(string)"
            case let number as NSNumber: "n\(number.stringValue)"
            case let data as Data: "b\(data.base64EncodedString())"
            case nil: "nil"
            case let other?: "o\(String(describing: other))"
            }
            return "\(key)=\(value)"
        }
        let joined = parts.joined(separator: "\u{1F}")
        return SHA256.hash(data: Data(joined.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Short fingerprint of photo data, to upload a photo only when it changed.
    static func fingerprint(of data: Data?) -> String {
        guard let data else { return "none" }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// - Parameters:
    ///   - unseenParentID: The plant's parent according to the server, if this device can't see it
    ///     (it is in a home that is not shared with the user). Kept, so editing doesn't erase it.
    ///   - includePhoto: `false` if the server already has this photo (only changed keys are sent).
    static func populate(_ record: CKRecord, from plant: Plant, unseenParentID: UUID? = nil, includePhoto: Bool = true) {
        let values = record.encryptedValues
        values[Field.id] = plant.id.uuidString
        values[Field.code] = plant.code
        values[Field.name] = plant.name
        values[Field.species] = plant.species
        values[Field.acquiredDate] = plant.acquiredDate
        values[Field.notes] = plant.notes
        values[Field.status] = plant.statusRaw
        values[Field.statusDate] = plant.statusDate
        values[Field.wateringIntervalDays] = plant.wateringIntervalDays
        values[Field.createdAt] = plant.createdAt
        values[Field.modifiedAt] = plant.modifiedAt
        values[Field.parentID] = (plant.parent?.id ?? unseenParentID)?.uuidString
        if includePhoto {
            record[Field.profilePhoto] = asset(for: plant.profilePhoto, name: record.recordID.recordName)
        }
    }

    static func populate(_ record: CKRecord, from event: PlantEvent) {
        let values = record.encryptedValues
        values[Field.id] = event.id.uuidString
        values[Field.plantID] = event.plant?.id.uuidString
        values[Field.date] = event.date
        values[Field.kind] = event.kindRaw
        values[Field.wateringKind] = event.wateringKindRaw
        values[Field.fertilizerName] = event.fertilizerName
        values[Field.fertilizerAmount] = event.fertilizerAmount
        values[Field.potDiameterCm] = event.potDiameterCm
        values[Field.substrate] = event.substrate
        values[Field.resultingPlantID] = event.resultingPlantID?.uuidString
        values[Field.note] = event.note
        values[Field.modifiedAt] = event.modifiedAt
    }

    static func populate(_ record: CKRecord, from infestation: PestInfestation) {
        let values = record.encryptedValues
        values[Field.id] = infestation.id.uuidString
        values[Field.plantID] = infestation.plant?.id.uuidString
        values[Field.pestType] = infestation.pestTypeRaw
        values[Field.customPestName] = infestation.customPestName
        values[Field.startDate] = infestation.startDate
        values[Field.resolvedDate] = infestation.resolvedDate
        values[Field.notes] = infestation.notes
        values[Field.modifiedAt] = infestation.modifiedAt
    }

    static func populate(_ record: CKRecord, from photo: EventPhoto, includePhoto: Bool = true) {
        let values = record.encryptedValues
        values[Field.id] = photo.id.uuidString
        values[Field.eventID] = photo.event?.id.uuidString
        values[Field.infestationID] = photo.infestation?.id.uuidString
        values[Field.createdAt] = photo.createdAt
        values[Field.modifiedAt] = photo.modifiedAt
        if includePhoto {
            record[Field.image] = asset(for: photo.imageData, name: record.recordID.recordName)
        }
    }

    static func populate(_ record: CKRecord, from code: RetiredPlantCode) {
        let values = record.encryptedValues
        values[Field.id] = code.id.uuidString
        values[Field.code] = code.code
        values[Field.retiredAt] = code.retiredAt
        values[Field.modifiedAt] = code.modifiedAt
    }

    // MARK: - Record → model (scalar fields only; relationships are linked by `SyncStore`)

    static func apply(_ record: CKRecord, to home: Home) {
        let values = record.encryptedValues
        home.name = values[Field.name] as? String ?? ""
        home.kindRaw = values[Field.kind] as? String ?? HomeKind.custom.rawValue
        home.createdAt = values[Field.createdAt] as? Date ?? home.createdAt
        home.modifiedAt = values[Field.modifiedAt] as? Date ?? home.modifiedAt
    }

    static func apply(_ record: CKRecord, to access: HomeAccess) {
        let values = record.encryptedValues
        access.participantKey = values[Field.participantKey] as? String ?? ""
        access.displayName = values[Field.displayName] as? String ?? ""
        access.expiresAt = values[Field.expiresAt] as? Date
        access.modifiedAt = values[Field.modifiedAt] as? Date ?? access.modifiedAt
    }

    static func apply(_ record: CKRecord, to plant: Plant) {
        let values = record.encryptedValues
        plant.code = values[Field.code] as? String ?? ""
        plant.name = values[Field.name] as? String ?? ""
        plant.species = values[Field.species] as? String ?? ""
        plant.acquiredDate = values[Field.acquiredDate] as? Date
        plant.notes = values[Field.notes] as? String ?? ""
        plant.statusRaw = values[Field.status] as? String ?? PlantStatus.active.rawValue
        plant.statusDate = values[Field.statusDate] as? Date
        plant.wateringIntervalDays = values[Field.wateringIntervalDays] as? Int
        plant.createdAt = values[Field.createdAt] as? Date ?? plant.createdAt
        plant.modifiedAt = values[Field.modifiedAt] as? Date ?? plant.modifiedAt
        plant.profilePhoto = data(of: record[Field.profilePhoto])
    }

    static func apply(_ record: CKRecord, to event: PlantEvent) {
        let values = record.encryptedValues
        event.date = values[Field.date] as? Date ?? event.date
        event.kindRaw = values[Field.kind] as? String ?? event.kindRaw
        event.wateringKindRaw = values[Field.wateringKind] as? String
        event.fertilizerName = values[Field.fertilizerName] as? String
        event.fertilizerAmount = values[Field.fertilizerAmount] as? String
        event.potDiameterCm = values[Field.potDiameterCm] as? Double
        event.substrate = values[Field.substrate] as? String
        event.resultingPlantID = uuid(record, Field.resultingPlantID)
        event.note = values[Field.note] as? String ?? ""
        event.modifiedAt = values[Field.modifiedAt] as? Date ?? event.modifiedAt
    }

    static func apply(_ record: CKRecord, to infestation: PestInfestation) {
        let values = record.encryptedValues
        infestation.pestTypeRaw = values[Field.pestType] as? String ?? PestType.other.rawValue
        infestation.customPestName = values[Field.customPestName] as? String
        infestation.startDate = values[Field.startDate] as? Date ?? infestation.startDate
        infestation.resolvedDate = values[Field.resolvedDate] as? Date
        infestation.notes = values[Field.notes] as? String ?? ""
        infestation.modifiedAt = values[Field.modifiedAt] as? Date ?? infestation.modifiedAt
    }

    static func apply(_ record: CKRecord, to photo: EventPhoto) {
        let values = record.encryptedValues
        photo.createdAt = values[Field.createdAt] as? Date ?? photo.createdAt
        photo.modifiedAt = values[Field.modifiedAt] as? Date ?? photo.modifiedAt
        photo.imageData = data(of: record[Field.image])
    }

    static func apply(_ record: CKRecord, to code: RetiredPlantCode) {
        let values = record.encryptedValues
        code.code = values[Field.code] as? String ?? ""
        code.retiredAt = values[Field.retiredAt] as? Date ?? code.retiredAt
        code.modifiedAt = values[Field.modifiedAt] as? Date ?? code.modifiedAt
    }
}
