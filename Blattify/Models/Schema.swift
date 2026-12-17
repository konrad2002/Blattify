import Foundation
import SwiftData

/// First schema of the local-only store `Blattify-v2.store` (homes and custom CloudKit sync).
/// The previous store uses `BlattifySchemaV1` (see `LegacySchemaV1.swift`).
nonisolated enum BlattifySchemaV2: VersionedSchema {
    static var versionIdentifier: Schema.Version { Schema.Version(2, 0, 0) }

    static var models: [any PersistentModel.Type] {
        [
            Home.self, HomeAccess.self, Plant.self, PlantEvent.self, PestInfestation.self,
            EventPhoto.self, RetiredPlantCode.self, SyncRecordMeta.self,
        ]
    }
}

nonisolated enum BlattifyMigrationPlan: SchemaMigrationPlan {
    static var schemas: [any VersionedSchema.Type] { [BlattifySchemaV2.self] }
    static var stages: [MigrationStage] { [] }
}

/// Creates the app's `ModelContainer`s.
enum Persistence {
    static let cloudKitContainerIdentifier = "iCloud.com.konradweiss.Blattify"
    /// Transaction author of all changes made by the user through the UI.
    nonisolated static let appAuthor = "app"
    /// Transaction author of changes applied by the sync engine; ignored when collecting local changes.
    nonisolated static let syncAuthor = "sync"
    /// Transaction author of data copied from the old store; uploaded, but keeps its timestamps.
    nonisolated static let legacyAuthor = "legacy"

    /// Location of the local store. A new file, so the old CloudKit-mirrored store stays untouched.
    nonisolated static var storeURL: URL {
        URL.applicationSupportDirectory.appending(path: "Blattify-v2.store")
    }

    /// - Parameters:
    ///   - inMemory: Use an in-memory store (previews and tests).
    ///   - url: Store location; defaults to `storeURL` (tests use temporary files).
    static func makeContainer(inMemory: Bool = false, url: URL? = nil) throws -> ModelContainer {
        let schema = Schema(versionedSchema: BlattifySchemaV2.self)
        let configuration = if inMemory {
            ModelConfiguration("Blattify", schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        } else {
            ModelConfiguration("Blattify", schema: schema, url: url ?? storeURL, cloudKitDatabase: .none)
        }
        let container = try ModelContainer(
            for: schema,
            migrationPlan: BlattifyMigrationPlan.self,
            configurations: configuration
        )
        container.mainContext.author = appAuthor
        try container.mainContext.ensurePersonalHome()
        return container
    }

    /// The store of app versions up to 1.x, at SwiftData's default location. Only opened through
    /// `LegacyStore`.
    nonisolated static var legacyStoreURL: URL {
        URL.applicationSupportDirectory.appending(path: "default.store")
    }
}
