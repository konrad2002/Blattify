import CloudKit
import Foundation

/// CloudKit record types used by the sync layer.
nonisolated enum SyncRecordType: String, CaseIterable, Sendable {
    case home = "Home"
    case homeAccess = "HomeAccess"
    case plant = "Plant"
    case event = "PlantEvent"
    case infestation = "PestInfestation"
    case photo = "EventPhoto"
    case retiredCode = "RetiredPlantCode"

    /// Every zone contains exactly one home record with this name.
    static let homeRecordName = "home"

    private var prefix: String {
        switch self {
        case .home: "Home_"
        case .homeAccess: "Access_"
        case .plant: "Plant_"
        case .event: "Event_"
        case .infestation: "Infestation_"
        case .photo: "Photo_"
        case .retiredCode: "Retired_"
        }
    }

    func recordName(for id: UUID) -> String {
        self == .home ? Self.homeRecordName : prefix + id.uuidString
    }

    /// Parses a record name; the home record has no UUID in its name.
    static func parse(_ recordName: String) -> (type: SyncRecordType, id: UUID?)? {
        if recordName == homeRecordName {
            return (.home, nil)
        }
        for type in allCases where type != .home && recordName.hasPrefix(type.prefix) {
            return UUID(uuidString: String(recordName.dropFirst(type.prefix.count))).map { (type, $0) }
        }
        return nil
    }

    /// Parents before children, so relationships can be linked right away.
    var applyOrder: Int {
        switch self {
        case .home: 0
        case .homeAccess: 1
        case .plant: 2
        case .event, .infestation: 3
        case .photo: 4
        case .retiredCode: 5
        }
    }
}

/// A home's CloudKit zone: own homes in the private database, joined homes in the shared database.
nonisolated struct ZoneRef: Hashable, Sendable {
    let zoneName: String
    let ownerName: String

    init(zoneName: String, ownerName: String) {
        self.zoneName = zoneName
        self.ownerName = ownerName
    }

    init(_ zoneID: CKRecordZone.ID) {
        zoneName = zoneID.zoneName
        ownerName = zoneID.ownerName
    }

    var isOwn: Bool { ownerName == CKCurrentUserDefaultName }
    var zoneID: CKRecordZone.ID { CKRecordZone.ID(zoneName: zoneName, ownerName: ownerName) }
    var scope: CKDatabase.Scope { isOwn ? .private : .shared }

    func recordID(_ recordName: String) -> CKRecord.ID {
        CKRecord.ID(recordName: recordName, zoneID: zoneID)
    }
}

extension Home {
    var zoneRef: ZoneRef { ZoneRef(zoneName: zoneName, ownerName: ownerName) }
}
