import CoreData
import Foundation
import SwiftData

/// The store of app versions up to 1.x, read through Core Data instead of SwiftData.
///
/// Its entities have the same names as today's models. Two SwiftData containers with equally named
/// `@Model` classes in one process get mixed up (values of one schema are written to entities of
/// the other, which crashes), so the old objects are plain `NSManagedObject`s here.
/// SwiftData's CloudKit sync is `NSPersistentCloudKitContainer` underneath, so changes from
/// devices that are not updated yet keep arriving. The app itself never writes to this store.
final class LegacyStore {
    enum Location {
        case inMemory
        case file(URL, cloudKitContainerIdentifier: String?)

        /// The old store at SwiftData's default location, with its CloudKit sync.
        static var appDefault: Location {
            .file(Persistence.legacyStoreURL, cloudKitContainerIdentifier: Persistence.cloudKitContainerIdentifier)
        }
    }

    enum StoreError: Error {
        case modelUnavailable
    }

    let container: NSPersistentCloudKitContainer

    /// Built once from the frozen schema; the class names don't affect store compatibility.
    private static let model: NSManagedObjectModel? = {
        // The generated model is immutable, its copy is not.
        let model = NSManagedObjectModel.makeManagedObjectModel(for: BlattifySchemaV1.models)?.copy() as? NSManagedObjectModel
        for entity in model?.entities ?? [] {
            entity.managedObjectClassName = NSStringFromClass(NSManagedObject.self)
        }
        return model
    }()

    init(_ location: Location) throws {
        guard let model = Self.model else { throw StoreError.modelUnavailable }
        container = NSPersistentCloudKitContainer(name: "Legacy", managedObjectModel: model)
        let description: NSPersistentStoreDescription
        switch location {
        case .inMemory:
            description = NSPersistentStoreDescription()
            description.type = NSInMemoryStoreType
        case .file(let url, let identifier):
            description = NSPersistentStoreDescription(url: url)
            description.setOption(true as NSNumber, forKey: NSPersistentHistoryTrackingKey)
            description.setOption(true as NSNumber, forKey: NSPersistentStoreRemoteChangeNotificationPostOptionKey)
            description.cloudKitContainerOptions = identifier.map(NSPersistentCloudKitContainerOptions.init(containerIdentifier:))
        }
        description.shouldAddStoreAsynchronously = false
        container.persistentStoreDescriptions = [description]
        var loadError: Error?
        container.loadPersistentStores { _, error in loadError = error }
        if let loadError { throw loadError }
    }

    /// A fresh context, so every read sees the latest imported changes.
    func makeContext() -> NSManagedObjectContext {
        let context = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
        context.persistentStoreCoordinator = container.persistentStoreCoordinator
        return context
    }
}
