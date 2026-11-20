import Foundation
import SwiftData

/// Remembers the code of a permanently deleted plant so it is never handed out again
/// (printed labels for deleted plants must not point to a new plant).
@Model
final class RetiredPlantCode {
    @Attribute(.preserveValueOnDeletion) var id: UUID = UUID()
    var code: String = ""
    var retiredAt: Date = Date.now
    /// Last-writer-wins timestamp for sync conflicts.
    var modifiedAt: Date = Date.now

    /// The home the deleted plant belonged to.
    var home: Home?

    init(code: String, retiredAt: Date = .now, home: Home? = nil) {
        self.code = code
        self.retiredAt = retiredAt
        self.home = home
    }
}
