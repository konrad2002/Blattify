import CloudKit
import Foundation
import SwiftData
import os

/// Syncs the local store with CloudKit: own homes in the private database, joined homes in the
/// shared database (one `CKSyncEngine` each). The local store stays the source of truth for the UI;
/// local changes are read from SwiftData history and sent in the background.
@Observable
final class SyncCoordinator {
    /// User setting; sync never runs without an iCloud account.
    private(set) var isEnabled: Bool
    private(set) var accountStatus: CKAccountStatus?
    private(set) var isFetching = false
    private(set) var isSending = false
    private(set) var lastFetchDate: Date?
    private(set) var lastErrorMessage: String?
    private(set) var pendingUploadCount = 0
    /// `true` once everything that existed before sync was turned on has been uploaded.
    private(set) var hasCompletedInitialUpload: Bool
    /// Increased after remote changes were applied (e.g. to reschedule reminders).
    private(set) var appliedChangesCount = 0
    /// Names of joined homes the user lost access to; shown once, then cleared by the UI.
    var removedHomeNames: [String] = []
    /// The user's own CloudKit user record name (to recognize their access in shared homes).
    @ObservationIgnored private(set) var currentUserRecordName: String?

    var isRunning: Bool { privateEngine != nil }

    /// Names people chose for themselves in shared homes.
    let memberNames: MemberNames

    let container: ModelContainer
    @ObservationIgnored private let ckContainer: CKContainer
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var privateEngine: CKSyncEngine?
    @ObservationIgnored private var sharedEngine: CKSyncEngine?
    @ObservationIgnored private var observers: [Task<Void, Never>] = []
    @ObservationIgnored private var pendingCollect: Task<Void, Never>?
    /// Photo fingerprints of records being sent, stored in the metadata once the save succeeded.
    @ObservationIgnored private var sentFingerprints: [CKRecord.ID: String] = [:]
    @ObservationIgnored private let logger = Logger(subsystem: "com.konradweiss.Blattify", category: "Sync")

    /// Nothing is uploaded before both databases were fetched completely once. Otherwise a device that
    /// just migrated its old data would upload plants another device has already moved or deleted.
    @ObservationIgnored private var hasCompletedFirstFetch: Bool
    @ObservationIgnored private var isCompletingFirstFetch = false
    @ObservationIgnored private var firstFetchHadErrors = false
    @ObservationIgnored private var lastFirstFetchAttempt: Date?
    /// Runs once after the first complete fetch, before the first upload.
    @ObservationIgnored var beforeFirstUpload: () -> Void = {}

    private enum Keys {
        static let enabled = "sync.enabled"
        static let historyToken = "sync.historyToken"
        static let initialUploadDone = "sync.initialUploadDone"
        static let lastFetchDate = "sync.lastFetchDate"
        static let firstFetchDone = "sync.firstFetchDone"
        static let movedRecordsRepaired = "sync.movedRecordsRepaired"
    }

    init(container: ModelContainer, defaults: UserDefaults = .standard) {
        self.container = container
        self.defaults = defaults
        memberNames = MemberNames(defaults: defaults)
        ckContainer = CKContainer(identifier: Persistence.cloudKitContainerIdentifier)
        isEnabled = defaults.object(forKey: Keys.enabled) as? Bool ?? true
        hasCompletedInitialUpload = defaults.bool(forKey: Keys.initialUploadDone)
        hasCompletedFirstFetch = defaults.bool(forKey: Keys.firstFetchDone)
        lastFetchDate = defaults.object(forKey: Keys.lastFetchDate) as? Date
    }

    // MARK: - Lifecycle

    func start() {
        guard observers.isEmpty else { return }
        observers = [
            Task { [weak self] in
                for await _ in NotificationCenter.default.notifications(named: ModelContext.didSave).map({ _ in () }) {
                    self?.scheduleCollect()
                }
            },
            Task { [weak self] in
                for await _ in NotificationCenter.default.notifications(named: .CKAccountChanged).map({ _ in () }) {
                    await self?.refreshAccountAndEngines()
                }
            },
        ]
        Task { await refreshAccountAndEngines() }
    }

    func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        defaults.set(enabled, forKey: Keys.enabled)
        Task { await refreshAccountAndEngines() }
    }

    /// Starts or stops the engines depending on the setting and the iCloud account.
    func refreshAccountAndEngines() async {
        accountStatus = try? await ckContainer.accountStatus()
        if accountStatus == .available, currentUserRecordName == nil {
            currentUserRecordName = try? await ckContainer.userRecordID().recordName
        }
        if isEnabled && accountStatus == .available {
            startEngines()
        } else {
            stopEngines()
        }
    }

    private func startEngines() {
        guard privateEngine == nil else { return }
        try? FileManager.default.removeItem(at: RecordMapper.assetDirectory)
        let privateState = loadState(for: .private)
        privateEngine = makeEngine(database: ckContainer.privateCloudDatabase, state: privateState)
        sharedEngine = makeEngine(database: ckContainer.sharedCloudDatabase, state: loadState(for: .shared))
        if privateState == nil || !hasCompletedInitialUpload {
            enqueueAllLocalData()
        }
        collectLocalChanges()
        repairMovedRecordsIfNeeded()
        publishMyName()
        updatePendingCount()
        Task { await completeFirstFetch() }
    }

    /// Fetches both databases and then allows uploads. Retried on the next fetch if it fails.
    private func completeFirstFetch() async {
        guard !hasCompletedFirstFetch, !isCompletingFirstFetch, let privateEngine, let sharedEngine else { return }
        isCompletingFirstFetch = true
        defer { isCompletingFirstFetch = false }
        firstFetchHadErrors = false
        lastFirstFetchAttempt = .now
        do {
            try await privateEngine.fetchChanges()
            try await sharedEngine.fetchChanges()
        } catch {
            lastErrorMessage = error.localizedDescription
            return
        }
        // The engines may have been replaced meanwhile (account change, sync turned off).
        guard !firstFetchHadErrors, self.privateEngine === privateEngine else { return }
        beforeFirstUpload()
        hasCompletedFirstFetch = true
        defaults.set(true, forKey: Keys.firstFetchDone)
        do {
            try await privateEngine.sendChanges()
            try await sharedEngine.sendChanges()
        } catch {
            lastErrorMessage = error.localizedDescription
        }
        updatePendingCount()
    }

    /// The engine fetched by itself (e.g. back online) while uploads were still on hold.
    private func retryFirstFetchIfNeeded(now: Date = .now) {
        guard !hasCompletedFirstFetch, !isCompletingFirstFetch else { return }
        if let lastFirstFetchAttempt, now.timeIntervalSince(lastFirstFetchAttempt) < 30 { return }
        // Not from within the event handler: the engine must not be asked to fetch there.
        Task { await completeFirstFetch() }
    }

    /// Earlier versions did not upload plants that were moved to another home. Queues everything
    /// once; records the server already has are skipped when the batch is built.
    private func repairMovedRecordsIfNeeded() {
        guard !defaults.bool(forKey: Keys.movedRecordsRepaired) else { return }
        enqueueAllLocalData()
        defaults.set(true, forKey: Keys.movedRecordsRepaired)
    }

    private func makeEngine(database: CKDatabase, state: CKSyncEngine.State.Serialization?) -> CKSyncEngine {
        var configuration = CKSyncEngine.Configuration(database: database, stateSerialization: state, delegate: self)
        configuration.automaticallySync = true
        return CKSyncEngine(configuration)
    }

    private func stopEngines() {
        privateEngine = nil
        sharedEngine = nil
        isFetching = false
        isSending = false
    }

    private func engine(for scope: CKDatabase.Scope) -> CKSyncEngine? {
        scope == .shared ? sharedEngine : privateEngine
    }

    /// Fetches and sends right away (pull to refresh, "Sync now", background refresh).
    func syncNow() async {
        if !isRunning {
            await refreshAccountAndEngines()
        }
        collectLocalChanges()
        await completeFirstFetch()
        for engine in [privateEngine, sharedEngine].compactMap(\.self) {
            do {
                try await engine.fetchChanges()
                try await engine.sendChanges()
            } catch {
                lastErrorMessage = error.localizedDescription
            }
        }
        updatePendingCount()
    }

    /// When the app comes back: fetch if the last fetch is older than five minutes.
    func fetchIfStale(now: Date = .now) async {
        guard isRunning else { return }
        if hasCompletedFirstFetch, let lastFetchDate, now.timeIntervalSince(lastFetchDate) < 5 * 60 { return }
        await syncNow()
    }

    /// Freshness of one home's local copy.
    func freshness(for home: Home, isOnline: Bool, now: Date = .now) -> SyncFreshness {
        SyncFreshness.evaluate(
            syncEnabled: isEnabled,
            accountAvailable: accountStatus == .available,
            isOnline: isOnline,
            isFetching: isFetching,
            lastFetch: home.lastFetchedAt ?? lastFetchDate,
            pendingUploads: pendingUploadCount,
            hasError: lastErrorMessage != nil,
            now: now
        )
    }

    /// Asks the engines to send pending changes now (e.g. right after sharing).
    func sendNow() async throws {
        collectLocalChanges()
        try await privateEngine?.sendChanges()
        try await sharedEngine?.sendChanges()
    }

    // MARK: - State persistence

    private func stateURL(for scope: CKDatabase.Scope) -> URL {
        URL.applicationSupportDirectory.appending(path: scope == .shared ? "SyncState-shared.data" : "SyncState-private.data")
    }

    private func loadState(for scope: CKDatabase.Scope) -> CKSyncEngine.State.Serialization? {
        guard let data = try? Data(contentsOf: stateURL(for: scope)) else { return nil }
        return try? JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: data)
    }

    private func saveState(_ state: CKSyncEngine.State.Serialization, for scope: CKDatabase.Scope) {
        if let data = try? JSONEncoder().encode(state) {
            try? data.write(to: stateURL(for: scope), options: .atomic)
        }
    }

    private func resetState() {
        for scope in [CKDatabase.Scope.private, .shared] {
            try? FileManager.default.removeItem(at: stateURL(for: scope))
        }
        hasCompletedInitialUpload = false
        defaults.set(false, forKey: Keys.initialUploadDone)
        hasCompletedFirstFetch = false
        lastFirstFetchAttempt = nil
        defaults.set(false, forKey: Keys.firstFetchDone)
    }

    // MARK: - Outgoing changes

    private func scheduleCollect() {
        guard isRunning else { return }
        pendingCollect?.cancel()
        pendingCollect = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            self?.collectLocalChanges()
        }
    }

    private var historyToken: DefaultHistoryToken? {
        get {
            defaults.data(forKey: Keys.historyToken).flatMap { try? JSONDecoder().decode(DefaultHistoryToken.self, from: $0) }
        }
        set {
            defaults.set(newValue.flatMap { try? JSONEncoder().encode($0) }, forKey: Keys.historyToken)
        }
    }

    /// Reads new local changes from history and queues them in the engines.
    func collectLocalChanges() {
        guard isRunning else { return }
        let context = makeSyncContext()
        do {
            let (changes, latest) = try LocalChangeCollector(context: context).collect(since: historyToken)
            if context.hasChanges {
                try context.save()
            }
            if let latest {
                historyToken = latest
            }
            let store = SyncStore(context: context)
            let operations = ChangeTranslator.operations(for: changes) { zone in
                zone.isOwn || (store.home(for: zone)?.canEdit() ?? false)
            }
            enqueue(operations)
        } catch {
            logger.error("Collecting local changes failed: \(error.localizedDescription)")
        }
    }

    private func enqueue(_ operations: [SyncOperation]) {
        guard !operations.isEmpty else { return }
        for operation in operations {
            guard let engine = engine(for: operation.zone.scope) else { continue }
            switch operation {
            case .saveZone(let zone):
                engine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: zone.zoneID))])
            case .deleteZone(let zone):
                engine.state.add(pendingDatabaseChanges: [.deleteZone(zone.zoneID)])
            case .saveRecord(let zone, let recordName):
                // The latest change wins, e.g. a plant moved away and back before anything was sent.
                engine.state.remove(pendingRecordZoneChanges: [.deleteRecord(zone.recordID(recordName))])
                engine.state.add(pendingRecordZoneChanges: [.saveRecord(zone.recordID(recordName))])
            case .deleteRecord(let zone, let recordName):
                engine.state.remove(pendingRecordZoneChanges: [.saveRecord(zone.recordID(recordName))])
                engine.state.add(pendingRecordZoneChanges: [.deleteRecord(zone.recordID(recordName))])
            }
        }
        updatePendingCount()
    }

    /// Changes the user's own name and sends it to all shared homes.
    func setMyName(_ name: String) {
        guard memberNames.setMyName(name) else { return }
        publishMyName()
    }

    /// Queues the user's name for every shared home they can edit. Homes that already have it are
    /// skipped when the batch is built.
    func publishMyName() {
        guard isRunning, memberNames.mine != nil, let currentUserRecordName else { return }
        let homes = (try? makeSyncContext().fetch(FetchDescriptor<Home>())) ?? []
        let recordName = MemberNames.recordName(for: currentUserRecordName)
        enqueue(homes.filter { $0.isSharedWithOthers && $0.canEdit() }.map { .saveRecord($0.zoneRef, recordName: recordName) })
    }

    private func makeNameRecord(for recordID: CKRecord.ID, store: SyncStore) -> OutgoingRecord? {
        guard let currentUserRecordName, let mine = memberNames.mine,
              recordID.recordName == MemberNames.recordName(for: currentUserRecordName),
              store.home(for: ZoneRef(recordID.zoneID))?.canEdit() == true else { return nil }
        return store.makeNameRecord(for: recordID, entry: mine)
    }

    /// Queues every own home with all its content (first sync, sign-in, account switch).
    func enqueueAllLocalData() {
        let context = makeSyncContext()
        let homes = (try? context.fetch(FetchDescriptor<Home>())) ?? []
        var operations: [SyncOperation] = []
        for home in homes where home.isOwnedByMe || home.canEdit() {
            let zone = home.zoneRef
            if home.isOwnedByMe {
                operations.append(.saveZone(zone))
                operations.append(.saveRecord(zone, recordName: SyncRecordType.homeRecordName))
                for access in home.accesses ?? [] {
                    operations.append(.saveRecord(zone, recordName: SyncRecordType.homeAccess.recordName(for: access.id)))
                }
            }
            for code in home.retiredCodes ?? [] {
                operations.append(.saveRecord(zone, recordName: SyncRecordType.retiredCode.recordName(for: code.id)))
            }
            for plant in home.plants ?? [] {
                operations.append(.saveRecord(zone, recordName: SyncRecordType.plant.recordName(for: plant.id)))
                for event in plant.events ?? [] {
                    operations.append(.saveRecord(zone, recordName: SyncRecordType.event.recordName(for: event.id)))
                    for photo in event.photos ?? [] {
                        operations.append(.saveRecord(zone, recordName: SyncRecordType.photo.recordName(for: photo.id)))
                    }
                }
                for infestation in plant.infestations ?? [] {
                    operations.append(.saveRecord(zone, recordName: SyncRecordType.infestation.recordName(for: infestation.id)))
                    for photo in infestation.photos ?? [] {
                        operations.append(.saveRecord(zone, recordName: SyncRecordType.photo.recordName(for: photo.id)))
                    }
                }
            }
        }
        // Everything up to now is covered; history only needs to be read from here on.
        if let latest = try? context.fetchHistory(HistoryDescriptor<DefaultHistoryTransaction>()).last?.token {
            historyToken = latest
        }
        enqueue(operations)
        publishMyName()
    }

    private func makeSyncContext() -> ModelContext {
        let context = ModelContext(container)
        context.author = Persistence.syncAuthor
        return context
    }

    private func updatePendingCount() {
        pendingUploadCount = [privateEngine, sharedEngine].compactMap(\.self).reduce(0) { count, engine in
            count + engine.state.pendingRecordZoneChanges.count + engine.state.pendingDatabaseChanges.count
        }
    }

    /// Used by the legacy cleanup: only offered once everything is safely in the new zones.
    var hasPendingUploads: Bool {
        !isRunning || !hasCompletedInitialUpload || pendingUploadCount > 0
    }

    // MARK: - Event handling

    fileprivate func handle(_ event: CKSyncEngine.Event, scope: CKDatabase.Scope) async {
        switch event {
        case .stateUpdate(let update):
            saveState(update.stateSerialization, for: scope)

        case .accountChange(let change):
            handleAccountChange(change)

        case .fetchedDatabaseChanges(let changes):
            let context = makeSyncContext()
            let store = SyncStore(context: context)
            for deletion in changes.deletions {
                handleZoneDeletion(ZoneRef(deletion.zoneID), reason: deletion.reason, store: store)
            }
            save(context)

        case .fetchedRecordZoneChanges(let changes):
            let context = makeSyncContext()
            let store = SyncStore(context: context, currentUserRecordName: currentUserRecordName)
            let records = changes.modifications.map(\.record)
            let shares = records.compactMap { $0 as? CKShare }
            let uploads = store.apply(
                records: records.filter { !($0 is CKShare) },
                deletions: changes.deletions.filter { $0.recordType != CKRecord.SystemType.share }.map(\.recordID)
            )
            let accessUploads = shares.flatMap { store.applyShare($0, currentUserRecordName: currentUserRecordName) }
            for record in records where record.recordType == MemberNames.recordType {
                memberNames.apply(record, me: currentUserRecordName)
                store.storeMeta(for: record)
            }
            for deletion in changes.deletions where deletion.recordType == CKRecord.SystemType.share {
                store.removeShare(in: ZoneRef(deletion.recordID.zoneID))
            }
            // Access records may have changed the guest's end date.
            let homes = (try? context.fetch(FetchDescriptor<Home>())) ?? []
            for home in homes where !home.isOwnedByMe {
                store.updateAccessEnd(of: home, currentUserRecordName: currentUserRecordName)
            }
            save(context)
            appliedChangesCount += 1
            enqueue((uploads + accessUploads).map { .saveRecord(ZoneRef($0.zoneID), recordName: $0.recordName) })
            if !shares.isEmpty {
                publishMyName()
            }

        case .sentRecordZoneChanges(let sent):
            handleSentRecordChanges(sent, scope: scope)

        case .sentDatabaseChanges(let sent):
            for failure in sent.failedZoneSaves {
                lastErrorMessage = failure.error.localizedDescription
            }

        case .willFetchChanges:
            isFetching = true

        case .didFetchRecordZoneChanges(let fetch):
            if fetch.error == nil {
                let context = makeSyncContext()
                SyncStore(context: context).home(for: ZoneRef(fetch.zoneID))?.lastFetchedAt = .now
                save(context)
            } else if let error = fetch.error {
                firstFetchHadErrors = true
                lastErrorMessage = error.localizedDescription
            }

        case .didFetchChanges:
            isFetching = false
            lastFetchDate = .now
            defaults.set(lastFetchDate, forKey: Keys.lastFetchDate)
            lastErrorMessage = nil
            markAllHomesFetched(scope: scope)
            retryFirstFetchIfNeeded()

        case .willSendChanges:
            isSending = true

        case .didSendChanges:
            isSending = false
            updatePendingCount()
            if scope == .private, privateEngine?.state.pendingRecordZoneChanges.isEmpty == true,
               privateEngine?.state.pendingDatabaseChanges.isEmpty == true {
                hasCompletedInitialUpload = true
                defaults.set(true, forKey: Keys.initialUploadDone)
            }

        default:
            break
        }
    }

    /// After a complete fetch every home of that database is up to date, even zones without changes.
    private func markAllHomesFetched(scope: CKDatabase.Scope) {
        let context = makeSyncContext()
        let homes = (try? context.fetch(FetchDescriptor<Home>())) ?? []
        let now = Date.now
        for home in homes where home.zoneRef.scope == scope {
            home.lastFetchedAt = now
        }
        save(context)
    }

    private func handleZoneDeletion(_ zone: ZoneRef, reason: CKDatabase.DatabaseChange.Deletion.Reason,
                                    store: SyncStore) {
        switch reason {
        case .encryptedDataReset:
            // The user reset their encrypted data: upload this zone again from local data.
            let metas = (try? store.context.fetch(FetchDescriptor<SyncRecordMeta>())) ?? []
            for meta in metas where meta.zoneName == zone.zoneName && meta.ownerName == zone.ownerName {
                meta.systemFields = nil
                meta.assetFingerprint = nil
            }
            save(store.context)
            enqueueAllLocalData()
        default:
            // Deleted on another device, purged by the user, or (shared database) access ended.
            if !zone.isOwn, let home = store.home(for: zone) {
                removedHomeNames.append(home.displayName)
                ReminderScheduler.notifyAccessEnded(homeName: home.displayName)
            }
            store.deleteHome(in: zone)
        }
    }

    private func handleSentRecordChanges(_ sent: CKSyncEngine.Event.SentRecordZoneChanges, scope: CKDatabase.Scope) {
        let context = makeSyncContext()
        let store = SyncStore(context: context)
        var retry: [CKSyncEngine.PendingRecordZoneChange] = []
        var zonesToCreate: [CKRecordZone.ID] = []
        var followUps: [SyncOperation] = []

        for record in sent.savedRecords {
            store.didSave(record, fingerprint: sentFingerprints.removeValue(forKey: record.recordID))
            if store.isMisplaced(record.recordID) {
                // Moved again or deleted while the upload was running.
                followUps.append(.deleteRecord(ZoneRef(record.recordID.zoneID), recordName: record.recordID.recordName))
            }
        }
        for recordID in sent.deletedRecordIDs {
            followUps += confirmDeletion(recordID, store: store)
        }
        for failure in sent.failedRecordSaves {
            let recordID = failure.record.recordID
            sentFingerprints.removeValue(forKey: recordID)
            switch failure.error.code {
            case .serverRecordChanged where failure.record.recordType == MemberNames.recordType:
                guard let serverRecord = failure.error.serverRecord else { continue }
                // The name changed on another device of the user: the newer one is sent again.
                memberNames.apply(serverRecord, me: currentUserRecordName)
                store.storeMeta(for: serverRecord)
                retry.append(.saveRecord(recordID))
            case .serverRecordChanged:
                guard let serverRecord = failure.error.serverRecord,
                      let (type, id) = SyncRecordType.parse(recordID.recordName) else { continue }
                let local = store.modifiedAt(of: type, id: id, zone: ZoneRef(recordID.zoneID))
                switch ConflictResolver.resolve(localModifiedAt: local, serverModifiedAt: RecordMapper.modifiedAt(of: serverRecord)) {
                case .applyServer:
                    store.apply(serverRecord, force: true)
                case .keepLocal:
                    store.storeMeta(for: serverRecord)
                    retry.append(.saveRecord(recordID))
                }
            case .zoneNotFound, .userDeletedZone:
                zonesToCreate.append(recordID.zoneID)
                retry.append(.saveRecord(recordID))
            case .unknownItem:
                // The record was deleted on the server; save it as a new record.
                if let meta = store.meta(recordID) {
                    meta.systemFields = nil
                    meta.assetFingerprint = nil
                }
                retry.append(.saveRecord(recordID))
            case .networkFailure, .networkUnavailable, .zoneBusy, .serviceUnavailable,
                 .requestRateLimited, .notAuthenticated, .operationCancelled:
                // Retried by the sync engine.
                break
            default:
                lastErrorMessage = failure.error.localizedDescription
                logger.error("Saving \(recordID.recordName) failed: \(failure.error.localizedDescription)")
            }
        }
        for (recordID, error) in sent.failedRecordDeletes where error.code == .unknownItem || error.code == .zoneNotFound {
            followUps += confirmDeletion(recordID, store: store)
        }
        save(context)
        appliedChangesCount += 1

        // Asset files are only needed until the upload is done.
        for record in sent.savedRecords + sent.failedRecordSaves.map(\.record) {
            for key in [RecordMapper.Field.profilePhoto, RecordMapper.Field.image] {
                if let url = (record[key] as? CKAsset)?.fileURL {
                    try? FileManager.default.removeItem(at: url)
                }
            }
        }

        guard let engine = engine(for: scope) else { return }
        if !zonesToCreate.isEmpty {
            engine.state.add(pendingDatabaseChanges: zonesToCreate.map { .saveZone(CKRecordZone(zoneID: $0)) })
        }
        if !retry.isEmpty {
            engine.state.add(pendingRecordZoneChanges: retry)
        }
        enqueue(followUps)
        updatePendingCount()
    }

    /// Forgets a record that is gone from the server. If its model is (again) in that zone, because
    /// another device's edit or a move back arrived in between, the content is uploaded again.
    private func confirmDeletion(_ recordID: CKRecord.ID, store: SyncStore) -> [SyncOperation] {
        defer { store.deleteMeta(recordID) }
        guard let (type, id) = SyncRecordType.parse(recordID.recordName), let id,
              let zone = store.zone(of: type, id: id), zone == ZoneRef(recordID.zoneID),
              store.home(for: zone)?.canEdit() == true else { return [] }
        if type == .plant, let remaining = store.knownZones(of: recordID.recordName).first(where: { $0 != zone }) {
            return store.followMove(plantID: id, to: remaining)
                .map { .saveRecord(ZoneRef($0.zoneID), recordName: $0.recordName) }
        }
        return [.saveRecord(zone, recordName: recordID.recordName)]
    }

    private func handleAccountChange(_ change: CKSyncEngine.Event.AccountChange) {
        switch change.changeType {
        case .signIn:
            enqueueAllLocalData()
        case .signOut, .switchAccounts:
            // Joined homes belong to the previous account; own data stays on this iPhone and is
            // uploaded to the new account.
            let context = makeSyncContext()
            let store = SyncStore(context: context)
            let homes = (try? context.fetch(FetchDescriptor<Home>())) ?? []
            for home in homes where !home.isOwnedByMe {
                store.deleteHome(in: home.zoneRef)
            }
            let metas = (try? context.fetch(FetchDescriptor<SyncRecordMeta>())) ?? []
            metas.forEach(context.delete)
            for home in homes where home.isOwnedByMe {
                home.isShared = false
                home.accesses?.forEach(context.delete)
            }
            save(context)
            memberNames.forgetOthers()
            currentUserRecordName = nil
            stopEngines()
            resetState()
            Task { await refreshAccountAndEngines() }
        @unknown default:
            break
        }
    }

    private func save(_ context: ModelContext) {
        guard context.hasChanges else { return }
        do {
            try context.save()
        } catch {
            logger.error("Saving synced changes failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Sending

    fileprivate func nextBatch(_ context: CKSyncEngine.SendChangesContext,
                               scope: CKDatabase.Scope) async -> CKSyncEngine.RecordZoneChangeBatch? {
        // Pending changes stay queued; `completeFirstFetch` sends them.
        guard hasCompletedFirstFetch, let engine = engine(for: scope) else { return nil }
        let pending = engine.state.pendingRecordZoneChanges.filter { context.options.scope.contains($0) }
        guard !pending.isEmpty else { return nil }

        // Build a limited number of records per batch; the rest follows in the next batch.
        let changes = Array(pending.prefix(50))
        let store = SyncStore(context: makeSyncContext())
        var records: [CKRecord.ID: CKRecord] = [:]
        var obsolete: [CKSyncEngine.PendingRecordZoneChange] = []
        var redirected: [SyncOperation] = []
        for change in changes {
            guard case .saveRecord(let recordID) = change else { continue }
            // Gone, moved elsewhere, or the server already has exactly this content.
            guard let outgoing = store.makeRecord(for: recordID) ?? makeNameRecord(for: recordID, store: store), !outgoing.isUnchanged else {
                obsolete.append(change)
                // Moved by another device: the change belongs to the new zone now.
                if let (type, id) = SyncRecordType.parse(recordID.recordName), let id,
                   let current = store.zone(of: type, id: id), current != ZoneRef(recordID.zoneID),
                   store.home(for: current)?.canEdit() == true {
                    redirected.append(.saveRecord(current, recordName: recordID.recordName))
                }
                continue
            }
            records[recordID] = outgoing.record
            if let fingerprint = outgoing.fingerprint {
                sentFingerprints[recordID] = fingerprint
            }
        }
        if !obsolete.isEmpty {
            engine.state.remove(pendingRecordZoneChanges: obsolete)
            enqueue(redirected)
            updatePendingCount()
        }
        let remaining = changes.filter { !obsolete.contains($0) }
        guard !remaining.isEmpty else {
            // Everything in this slice was obsolete; continue with the next one.
            return engine.state.pendingRecordZoneChanges.isEmpty ? nil : await nextBatch(context, scope: scope)
        }
        let batchRecords = records
        return await CKSyncEngine.RecordZoneChangeBatch(pendingChanges: remaining) { recordID in
            batchRecords[recordID]
        }
    }

    fileprivate func fetchOptions(_ context: CKSyncEngine.FetchChangesContext,
                                  scope: CKDatabase.Scope) -> CKSyncEngine.FetchChangesOptions {
        var options = context.options
        if scope == .private {
            // The zone of the old SwiftData sync is read by `LegacyMigrator`, not by the sync engine.
            options.scope = .allExcluding([CKRecordZone.ID(zoneName: LegacyMigrator.legacyZoneName)])
        }
        return options
    }
}

extension SyncCoordinator: CKSyncEngineDelegate {
    nonisolated func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        let scope = syncEngine.database.databaseScope
        await handle(event, scope: scope)
    }

    nonisolated func nextRecordZoneChangeBatch(_ context: CKSyncEngine.SendChangesContext,
                                               syncEngine: CKSyncEngine) async -> CKSyncEngine.RecordZoneChangeBatch? {
        let scope = syncEngine.database.databaseScope
        return await nextBatch(context, scope: scope)
    }

    nonisolated func nextFetchChangesOptions(_ context: CKSyncEngine.FetchChangesContext,
                                             syncEngine: CKSyncEngine) async -> CKSyncEngine.FetchChangesOptions {
        let scope = syncEngine.database.databaseScope
        return await fetchOptions(context, scope: scope)
    }
}
