import Foundation
import SwiftData

/// Converts the content of the old (1.x) store into a `BackupSnapshot`, so the regular,
/// duplicate-free import merge can move it into the new store.
enum LegacySnapshotBuilder {
    /// - Parameters:
    ///   - knownPhotoIDs: Photos that already exist in the new store; their image data is not loaded.
    ///   - plantIDsWithProfilePhoto: Plants that already have a profile photo in the new store.
    static func makeSnapshot(
        from context: ModelContext,
        knownPhotoIDs: Set<UUID> = [],
        plantIDsWithProfilePhoto: Set<UUID> = [],
        now: Date = .now
    ) throws -> BackupSnapshot {
        var files: [String: Data] = [:]

        func photoDTOs(_ photos: [BlattifySchemaV1.EventPhoto]?) -> [PhotoDTO] {
            (photos ?? []).sorted { $0.createdAt < $1.createdAt }.map { photo in
                let path = BackupCoding.photoPath(for: photo.id)
                // External storage is loaded lazily, so skipping known photos avoids reading them.
                if !knownPhotoIDs.contains(photo.id), let data = photo.imageData {
                    files[path] = data
                }
                return PhotoDTO(id: photo.id, file: path, createdAt: photo.createdAt)
            }
        }

        let plants = try context.fetch(FetchDescriptor<BlattifySchemaV1.Plant>(sortBy: [SortDescriptor(\.createdAt)]))
        let plantDTOs = plants.map { plant -> PlantDTO in
            var profilePath: String?
            if !plantIDsWithProfilePhoto.contains(plant.id), let data = plant.profilePhoto {
                let path = BackupCoding.profilePhotoPath(for: plant.id)
                files[path] = data
                profilePath = path
            }
            let events = (plant.events ?? []).sorted { $0.date < $1.date }.map { event in
                EventDTO(
                    id: event.id,
                    date: event.date,
                    kind: event.kindRaw,
                    wateringKind: event.wateringKindRaw,
                    fertilizerName: event.fertilizerName,
                    fertilizerAmount: event.fertilizerAmount,
                    potDiameterCm: event.potDiameterCm,
                    substrate: event.substrate,
                    resultingPlantID: event.resultingPlantID,
                    note: event.note,
                    photos: photoDTOs(event.photos)
                )
            }
            let infestations = (plant.infestations ?? []).sorted { $0.startDate < $1.startDate }.map { infestation in
                InfestationDTO(
                    id: infestation.id,
                    pestType: infestation.pestTypeRaw,
                    customPestName: infestation.customPestName,
                    startDate: infestation.startDate,
                    resolvedDate: infestation.resolvedDate,
                    notes: infestation.notes,
                    photos: photoDTOs(infestation.photos)
                )
            }
            return PlantDTO(
                id: plant.id,
                code: plant.code,
                name: plant.name,
                species: plant.species,
                acquiredDate: plant.acquiredDate,
                notes: plant.notes,
                status: plant.statusRaw,
                statusDate: plant.statusDate,
                wateringIntervalDays: plant.wateringIntervalDays,
                parentID: plant.parent?.id,
                profilePhotoFile: profilePath,
                createdAt: plant.createdAt,
                events: events,
                infestations: infestations
            )
        }

        let retiredCodes = try context.fetch(FetchDescriptor<BlattifySchemaV1.RetiredPlantCode>()).map(\.code).sorted()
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
