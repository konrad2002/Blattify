import Foundation
import SwiftData

/// Frozen copy of the models of app versions up to 1.x, whose store was synced by SwiftData's
/// built-in CloudKit mirroring. Only used to read that old store during the migration into homes.
///
/// Do not change anything here: entity names, property names, relationships and attributes must
/// match the old store exactly, so it opens without a migration.
nonisolated enum BlattifySchemaV1: VersionedSchema {
    static var versionIdentifier: Schema.Version { Schema.Version(1, 0, 0) }

    static var models: [any PersistentModel.Type] {
        [Plant.self, PlantEvent.self, PestInfestation.self, EventPhoto.self, RetiredPlantCode.self]
    }

    @Model
    final class Plant {
        var id: UUID = UUID()
        var code: String = ""
        var name: String = ""
        var species: String = ""
        var acquiredDate: Date?
        var notes: String = ""
        var statusRaw: String = "active"
        var statusDate: Date?
        var wateringIntervalDays: Int?
        @Attribute(.externalStorage) var profilePhoto: Data?
        var createdAt: Date = Date.now

        var parent: Plant?
        @Relationship(deleteRule: .nullify, inverse: \Plant.parent)
        var children: [Plant]? = []

        @Relationship(deleteRule: .cascade, inverse: \PlantEvent.plant)
        var events: [PlantEvent]? = []

        @Relationship(deleteRule: .cascade, inverse: \PestInfestation.plant)
        var infestations: [PestInfestation]? = []

        init(id: UUID = UUID(), code: String, name: String, createdAt: Date = .now) {
            self.id = id
            self.code = code
            self.name = name
            self.createdAt = createdAt
        }
    }

    @Model
    final class PlantEvent {
        var id: UUID = UUID()
        var date: Date = Date.now
        var kindRaw: String = "watering"
        var wateringKindRaw: String?
        var fertilizerName: String?
        var fertilizerAmount: String?
        var potDiameterCm: Double?
        var substrate: String?
        var resultingPlantID: UUID?
        var note: String = ""

        @Relationship(deleteRule: .cascade, inverse: \EventPhoto.event)
        var photos: [EventPhoto]? = []

        var plant: Plant?

        init(id: UUID = UUID(), kindRaw: String, date: Date = .now) {
            self.id = id
            self.kindRaw = kindRaw
            self.date = date
        }
    }

    @Model
    final class PestInfestation {
        var id: UUID = UUID()
        var pestTypeRaw: String = "other"
        var customPestName: String?
        var startDate: Date = Date.now
        var resolvedDate: Date?
        var notes: String = ""

        @Relationship(deleteRule: .cascade, inverse: \EventPhoto.infestation)
        var photos: [EventPhoto]? = []

        var plant: Plant?

        init(id: UUID = UUID(), pestTypeRaw: String, startDate: Date = .now) {
            self.id = id
            self.pestTypeRaw = pestTypeRaw
            self.startDate = startDate
        }
    }

    @Model
    final class EventPhoto {
        var id: UUID = UUID()
        @Attribute(.externalStorage) var imageData: Data?
        var createdAt: Date = Date.now

        var event: PlantEvent?
        var infestation: PestInfestation?

        init(id: UUID = UUID(), imageData: Data?, createdAt: Date = .now) {
            self.id = id
            self.imageData = imageData
            self.createdAt = createdAt
        }
    }

    @Model
    final class RetiredPlantCode {
        var code: String = ""
        var retiredAt: Date = Date.now

        init(code: String, retiredAt: Date = .now) {
            self.code = code
            self.retiredAt = retiredAt
        }
    }
}

nonisolated enum LegacyMigrationPlan: SchemaMigrationPlan {
    static var schemas: [any VersionedSchema.Type] { [BlattifySchemaV1.self] }
    static var stages: [MigrationStage] { [] }
}
