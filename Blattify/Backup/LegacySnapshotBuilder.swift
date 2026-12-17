import CoreData
import Foundation

/// Converts the content of the old (1.x) store into a `BackupSnapshot`, so the regular,
/// duplicate-free import merge can move it into the new store.
enum LegacySnapshotBuilder {
    /// - Parameters:
    ///   - knownPhotoIDs: Photos that already exist in the new store; their image data is not loaded.
    ///   - plantIDsWithProfilePhoto: Plants that already have a profile photo in the new store.
    static func makeSnapshot(
        from context: NSManagedObjectContext,
        knownPhotoIDs: Set<UUID> = [],
        plantIDsWithProfilePhoto: Set<UUID> = [],
        now: Date = .now
    ) throws -> BackupSnapshot {
        var files: [String: Data] = [:]

        func fetch(_ entity: String) throws -> [NSManagedObject] {
            try context.fetch(NSFetchRequest<NSManagedObject>(entityName: entity))
        }

        func related(_ object: NSManagedObject, _ key: String, sortedBy dateKey: String) -> [NSManagedObject] {
            (object.value(forKey: key) as? Set<NSManagedObject> ?? [])
                .sorted { $0.legacyDate(dateKey) < $1.legacyDate(dateKey) }
        }

        func photoDTOs(of object: NSManagedObject) -> [PhotoDTO] {
            related(object, "photos", sortedBy: "createdAt").compactMap { photo in
                guard let id = photo.legacy("id", as: UUID.self) else { return nil }
                let path = BackupCoding.photoPath(for: id)
                // External storage is loaded lazily, so skipping known photos avoids reading them.
                if !knownPhotoIDs.contains(id), let data = photo.legacy("imageData", as: Data.self) {
                    files[path] = data
                }
                return PhotoDTO(id: id, file: path, createdAt: photo.legacyDate("createdAt"))
            }
        }

        let plants = try fetch("Plant").sorted { $0.legacyDate("createdAt") < $1.legacyDate("createdAt") }
        let plantDTOs = plants.compactMap { plant -> PlantDTO? in
            guard let id = plant.legacy("id", as: UUID.self) else { return nil }
            var profilePath: String?
            if !plantIDsWithProfilePhoto.contains(id), let data = plant.legacy("profilePhoto", as: Data.self) {
                let path = BackupCoding.profilePhotoPath(for: id)
                files[path] = data
                profilePath = path
            }
            let events = related(plant, "events", sortedBy: "date").compactMap { event -> EventDTO? in
                guard let id = event.legacy("id", as: UUID.self) else { return nil }
                return EventDTO(
                    id: id,
                    date: event.legacyDate("date"),
                    kind: event.legacyString("kindRaw"),
                    wateringKind: event.legacy("wateringKindRaw"),
                    fertilizerName: event.legacy("fertilizerName"),
                    fertilizerAmount: event.legacy("fertilizerAmount"),
                    potDiameterCm: event.legacy("potDiameterCm"),
                    substrate: event.legacy("substrate"),
                    resultingPlantID: event.legacy("resultingPlantID"),
                    note: event.legacyString("note"),
                    photos: photoDTOs(of: event)
                )
            }
            let infestations = related(plant, "infestations", sortedBy: "startDate").compactMap { infestation -> InfestationDTO? in
                guard let id = infestation.legacy("id", as: UUID.self) else { return nil }
                return InfestationDTO(
                    id: id,
                    pestType: infestation.legacyString("pestTypeRaw"),
                    customPestName: infestation.legacy("customPestName"),
                    startDate: infestation.legacyDate("startDate"),
                    resolvedDate: infestation.legacy("resolvedDate"),
                    notes: infestation.legacyString("notes"),
                    photos: photoDTOs(of: infestation)
                )
            }
            return PlantDTO(
                id: id,
                code: plant.legacyString("code"),
                name: plant.legacyString("name"),
                species: plant.legacyString("species"),
                acquiredDate: plant.legacy("acquiredDate"),
                notes: plant.legacyString("notes"),
                status: plant.legacyString("statusRaw"),
                statusDate: plant.legacy("statusDate"),
                wateringIntervalDays: plant.legacy("wateringIntervalDays"),
                parentID: plant.legacy("parent", as: NSManagedObject.self)?.legacy("id"),
                profilePhotoFile: profilePath,
                createdAt: plant.legacyDate("createdAt"),
                events: events,
                infestations: infestations
            )
        }

        let retiredCodes = try fetch("RetiredPlantCode").map { $0.legacyString("code") }.sorted()
        let backup = BackupDTO(
            formatVersion: BackupDTO.currentFormatVersion,
            exportedAt: now,
            appVersion: "legacy",
            plants: plantDTOs,
            retiredCodes: retiredCodes
        )
        return BackupSnapshot(backup: backup, files: files)
    }
}

private extension NSManagedObject {
    func legacy<T>(_ key: String, as type: T.Type = T.self) -> T? {
        value(forKey: key) as? T
    }

    func legacyString(_ key: String) -> String {
        legacy(key) ?? ""
    }

    func legacyDate(_ key: String) -> Date {
        legacy(key) ?? .distantPast
    }
}
