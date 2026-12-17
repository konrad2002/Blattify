import CloudKit
import Foundation

/// Names people chose for themselves, shown to the other members of shared homes.
///
/// CloudKit often knows no name for a participant (depending on their privacy settings and the iOS
/// version), so everyone can enter one. It is synced as one `MemberName` record per person and
/// shared home, named after the person's user record. People who may only view a home can't write
/// to it; for them the name known to CloudKit or the invited address is shown.
@Observable
final class MemberNames {
    struct Entry: Codable, Equatable {
        var name: String
        var modifiedAt: Date
    }

    nonisolated static let recordType = "MemberName"
    nonisolated private static let recordNamePrefix = "Member_"

    /// The user's own name, `nil` if never entered.
    private(set) var mine: Entry?
    private var others: [String: Entry]
    @ObservationIgnored private let defaults: UserDefaults

    private enum Keys {
        static let mine = "memberNames.mine"
        static let others = "memberNames.others"
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        func load<T: Decodable>(_ type: T.Type, _ key: String) -> T? {
            defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(type, from: $0) }
        }
        mine = load(Entry.self, Keys.mine)
        others = load([String: Entry].self, Keys.others) ?? [:]
    }

    var myName: String { mine?.name ?? "" }

    /// - Returns: `false` if nothing changed.
    @discardableResult
    func setMyName(_ name: String, now: Date = .now) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != myName else { return false }
        mine = Entry(name: trimmed, modifiedAt: now)
        save()
        return true
    }

    /// The name this person chose, `nil` if there is none.
    func name(for userRecordName: String) -> String? {
        others[userRecordName].flatMap { $0.name.isEmpty ? nil : $0.name }
    }

    func name(for key: ParticipantKey) -> String? {
        key.keys.sorted().lazy.compactMap { self.name(for: $0) }.first
    }

    /// Applies a synced name; the newest one wins. The user's own name arrives from their other devices.
    func apply(_ entry: Entry, from userRecordName: String, isMe: Bool) {
        let current = isMe ? mine : others[userRecordName]
        if let current, current.modifiedAt >= entry.modifiedAt { return }
        if isMe {
            mine = entry
        } else {
            others[userRecordName] = entry
        }
        save()
    }

    /// The iCloud account changed; the other account has other homes.
    func forgetOthers() {
        others = [:]
        save()
    }

    private func save() {
        defaults.set(try? JSONEncoder().encode(mine), forKey: Keys.mine)
        defaults.set(try? JSONEncoder().encode(others), forKey: Keys.others)
    }

    // MARK: - Records

    nonisolated static func recordName(for userRecordName: String) -> String {
        recordNamePrefix + userRecordName
    }

    /// The person a record belongs to, `nil` for other records.
    nonisolated static func userRecordName(in recordName: String) -> String? {
        guard recordName.hasPrefix(recordNamePrefix) else { return nil }
        return String(recordName.dropFirst(recordNamePrefix.count))
    }

    /// Everyone who can edit a home could write any record, so a name only counts if the person it
    /// belongs to saved it. CloudKit reports the user's own changes as `CKCurrentUserDefaultName`.
    nonisolated static func isTrusted(owner: String, lastModifiedBy: String?, me: String?) -> Bool {
        guard let lastModifiedBy else { return false }
        return lastModifiedBy == owner || (lastModifiedBy == CKCurrentUserDefaultName && (me == nil || me == owner))
    }

    func apply(_ record: CKRecord, me: String?) {
        guard let owner = Self.userRecordName(in: record.recordID.recordName),
              let name = record.encryptedValues[RecordMapper.Field.name] as? String,
              let modifiedAt = RecordMapper.modifiedAt(of: record) else { return }
        let author = record.lastModifiedUserRecordID?.recordName
        guard Self.isTrusted(owner: owner, lastModifiedBy: author, me: me) else { return }
        apply(Entry(name: name, modifiedAt: modifiedAt), from: owner,
              isMe: owner == me || author == CKCurrentUserDefaultName)
    }
}
