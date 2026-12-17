# Blattify – Homes & Sharing Specification

> Target audience: an AI coding agent implementing the feature inside Xcode.
> This document extends `BLATTIFY_SPEC.md`. All rules from its section 2 ("Technical Baseline" and "Agent working rules") still apply: SwiftUI only, Swift 6, no Combine, no third-party dependencies, everything localized (EN + DE), `#Preview`s for new views, Swift Testing for logic.
> Work phase by phase (Phases 10–16). Each phase must **build without errors and warnings**, keep all existing tests green, meet its acceptance criteria and end with a commit on `main` before the next phase starts. Never push without asking.
> **Do not ship any intermediate phase to the App Store.** The release happens only after Phase 16, because iCloud sync is switched off from Phase 10 until the new sync engine arrives in Phase 13.

---

## 1. Goal

People live with roommates, partners or have friends who water the plants while they are on vacation. Blattify should let a user share their plants with other people – **permanently** (roommate) or **temporarily** (plant sitter) – without losing what makes the app nice today:

- no account, no login, no server to sign up for
- no extra tabs, the main screen stays the plant list
- everything works offline, every action is instant and local
- sharing is completely optional – a user who never shares sees (almost) no difference

### Solution in one paragraph

Plants are grouped into **Homes** (DE: *Zuhause*). Every user automatically has one home ("My Plants" / "Meine Pflanzen"); creating more is optional. A home can be shared with other iPhone users through the standard iOS share sheet (Messages, Mail, AirDrop, …), exactly like the Apple Home or Notes apps do it. Identity comes from the Apple Account (iCloud), so there is no login. Under the hood every home is one **CloudKit record zone**, shared with a **zone-wide `CKShare`**. The local SwiftData store stays the single source of truth for the UI; a custom sync layer built on **`CKSyncEngine`** pushes and pulls changes in the background. Guests keep a full local copy, so they can see and log care offline, and the UI shows how old the data is.

---

## 2. Decisions & Rationale

| Topic | Decision | Why |
|---|---|---|
| Backend | **CloudKit only** (private + shared database of the existing container `iCloud.com.konradweiss.Blattify`) | No login, no server costs, no GDPR processor, Apple Account = identity. Own REST + Keycloak was rejected: it needs a login UI, an account lifecycle, a server and an offline-sync protocol of its own. |
| Who can join | Only people with an iPhone and an Apple Account | Accepted limitation (CloudKit sharing requires iCloud). |
| Sharing unit | A whole **Home** (record zone) | Simple mental model ("my flat"), one share per home, everything inside is shared automatically. No per-plant sharing. |
| Local store | SwiftData, **no automatic CloudKit mirroring** (`cloudKitDatabase: .none`) | SwiftData's built-in CloudKit sync only supports the private database (`ModelConfiguration.CloudKitDatabase` offers `.automatic`, `.private`, `.none`) – it cannot share. |
| Sync engine | `CKSyncEngine` – one instance for the private database, one for the shared database | Apple's supported way to sync custom zones incl. shared zones. It schedules syncs itself, handles push notifications, batching, retries and account changes. |
| Change tracking | **SwiftData persistent history** (tombstones with `.preserveValueOnDeletion`) | No need to touch every view or save site. A single observer turns local transactions into pending CloudKit changes. |
| Conflicts | Record-level **last-writer-wins** using a `modifiedAt` timestamp | Events are append-only in practice; real conflicts (two people editing the same plant name at the same time) are rare and LWW is understandable. |
| Temporary access | Owner picks an end date when inviting; the **owner's device** removes the participant (background refresh or next launch). If removal would happen more than 24 h late, the owner is asked to confirm. | CloudKit has no built-in expiry. |
| Reminders | Each person enables watering reminders **per home on their own device** (local setting, not synced). Default: on for homes I own, off for homes I joined. | A plant sitter turns them on while plant-sitting, roommates decide individually. |
| Existing users | Careful **one-time migration** from the old SwiftData/CloudKit zone, including a transition period for devices that are not updated yet | The app is live; no data may be lost. |

---

## 3. User Experience

### 3.1 Principles
- A user with one unshared home sees exactly the app they know. The only visible additions are a **"Share…"** item in the existing toolbar menu and a **"Homes"** row in Settings.
- The plant list title becomes a **title menu** (`toolbarTitleMenu`) as soon as a second home exists. It lists all homes (with a small "3 due" count) plus "Manage homes…". Exactly **one home is selected** at a time (persisted with `@AppStorage`). There is no "all homes" view in v1.
- QR scan, code entry, deep links and notification taps work **across all homes**. They open the plant and switch the selected home automatically.
- New plants are created in the selected home.
- Guests use the same screens. Read-only guests don't see the quick actions or the edit and delete buttons; they see a small "View only" badge instead.

### 3.2 Screens & flows

**Plant list (`PlantListView`)**
- Title = name of the selected home. Title menu when there is more than one home.
- Subtitle (`navigationSubtitle`) shows the **sync freshness** (see 3.3).
- Pull to refresh triggers an immediate fetch and send.
- Toolbar menu gains **"Share…"** (opens the invite sheet for the selected home; hidden for homes I don't own) and **"Homes"**.

**Homes (`HomesView`, pushed from the toolbar menu or Settings)**
- Sections "My homes" and "Shared with me".
- Row: name, number of plants, member avatars/count, freshness text, and for joined homes "Access until 24 Dec" if limited.
- "New home" button (name only).
- Tap → `HomeDetailView`:
  - Rename (owner only)
  - **Members**: owner, participants with status (invited/joined), permission (can edit / view only) and end date. Swipe to remove, tap to change the end date or permission. Owner only.
  - **"Invite people"** → invite sheet
  - **"Watering reminders on this iPhone"** toggle (everyone)
  - "Stop sharing" (owner, if shared), "Delete home" (owner, not for the personal home, confirmation that names the number of plants), "Leave home" (guest)
  - iCloud storage hint (footer): "Shared plants use iCloud storage of the owner."

**Invite sheet (`InviteSheet`)**
1. Permission: **Can edit** (default) / **View only**
2. Access: **Permanent** (default) / **Until** a date (`DatePicker`, default today + 14 days, minimum tomorrow)
3. Button "Choose people…" → system share sheet (`ShareLink` with `CKShareTransferRepresentation`). The user picks Messages, Mail etc. and the recipients.
4. After the system saves the share, every participant who is new since the sheet opened gets the chosen permission and end date.

**Accepting an invitation (guest)**
- Tapping the link opens Blattify (`CKSharingSupported`). The app accepts the share and shows a progress state "Loading Anna's plants…". It then switches to the new home and shows a toast: "You joined 'Flat Leipzig'".
- If sync is off or there is no iCloud account, a clear explanation is shown with a button to Settings.

**Moving plants (Plant edit form)**
- A "Home" picker appears when the user has more than one writable home.
- The source home must be **owned by me** and the destination must be **writable**. Moving moves the plant with all its events, infestations and photos. If the destination is shared, a confirmation explains that the members of that home will see the plant.

**Settings**
- The iCloud section becomes:
  - **iCloud Sync** toggle (default on when an account is available)
  - account status
  - "Last synced …"
  - pending uploads ("3 changes waiting to upload")
  - "Sync now"
- When sync is turned off while shared homes exist, a confirmation says that shared homes stay visible but won't update any more.
- **"Old iCloud data"** row: only during the migration transition period (see Phase 11).

### 3.3 Sync freshness ("how old is my data")
A pure `SyncFreshness` value computes the text from: sync enabled, account available, network reachable (`NWPathMonitor`), engine currently fetching, last successful fetch of the zone, pending upload count, and last error.

| State | Subtitle text (EN) |
|---|---|
| Fetching | "Updating…" |
| Fetched < 2 min ago | "Up to date" |
| Fetched earlier, online | "Updated 25 min ago" (relative, via `Date.RelativeFormatStyle`) |
| Offline | "Offline · updated yesterday, 14:02" |
| Pending uploads while offline | "Offline · 3 changes not uploaded yet" |
| Sync off / no account | "Only on this iPhone" |
| Error | "Sync problem · updated 2 h ago" (tap → Settings) |

Visibility:
- For **shared homes** (as owner or guest) the subtitle is always shown.
- For an **unshared home** it is shown only if something is wrong: offline with pending uploads, error, or last fetch older than 24 h while sync is on. Otherwise the screen stays clean.
- `HomesView` and Settings always show the freshness.

### 3.4 Background sync
- `CKSyncEngine` with `automaticallySync = true` syncs on its own (push notifications for remote changes via the existing *Remote notifications* background mode, and sends shortly after local changes).
- On every return to the foreground: fetch if the last fetch is older than 5 minutes.
- **Background App Refresh** (`BGAppRefreshTask`, SwiftUI `.backgroundTask(.appRefresh("de.blattify.refresh"))`, earliest begin ≈ 4 h) does the following:
  1. fetch and send changes
  2. enforce expired guest access (owner)
  3. reschedule watering reminders
  4. schedule the next refresh
- Pull to refresh and "Sync now" call `fetchChanges()` and `sendChanges()` immediately.

---

## 4. Architecture

```
SwiftUI views ── @Query / ModelContext (main) ──┐
                                                 │ saves (author "app")
                                     SwiftData store "Blattify-v2.store" (local only)
                                                 │ persistent history
                          LocalChangeObserver ───┘ → pending changes
                                   │
                        SyncCoordinator (@Observable, MainActor)
                         ├─ CKSyncEngine (private DB)  – my homes
                         ├─ CKSyncEngine (shared DB)   – joined homes
                         ├─ SyncStore (@ModelActor, author "sync") – applies remote records
                         ├─ RecordMapper (pure)        – model ⇄ CKRecord
                         └─ ShareManager               – CKShare, participants, expiry
LegacyMigrator (Phase 11) – reads the old SwiftData/CloudKit store and merges it into the personal home
```

### 4.1 Data model – Schema V2 (new store file)

The new store uses a **new file name** (`Blattify-v2.store` in Application Support), `cloudKitDatabase: .none`. The old store file stays untouched for the legacy migration (Phase 11). Keep the CloudKit-style rules from `BLATTIFY_SPEC.md` section 3: defaults or optionals everywhere, optional relationships, no `.unique`, enums as raw strings. This keeps future options open.

Add `@Attribute(.preserveValueOnDeletion)` to `id` of every synced model, so that history tombstones contain the UUID.

**New: `Home`**
| Property | Type | Synced | Notes |
|---|---|---|---|
| `id` | `UUID` | ✓ | preserveValueOnDeletion |
| `name` | `String` | ✓ | default `""`; the personal home shows the localized "My Plants" while empty |
| `kindRaw` | `String` | ✓ | `personal` / `custom` |
| `createdAt` | `Date` | ✓ | |
| `modifiedAt` | `Date` | ✓ | LWW timestamp |
| `zoneName` | `String` | – | `personal` for the personal home, otherwise `home-<uuid>` |
| `ownerName` | `String` | – | `CKCurrentUserDefaultName` for own homes, otherwise the owner's record name from the zone ID |
| `roleRaw` | `String` | – | `owner` / `editor` / `viewer` (from the share's `currentUserParticipant`) |
| `accessUntil` | `Date?` | – | guest side: my own end date (copied from the access record) |
| `remindersEnabled` | `Bool` | – | per device. Default `true` if owner, `false` if guest |
| `lastFetchedAt` | `Date?` | – | for `SyncFreshness` |
| `isShared` | `Bool` | – | owner side: the zone has a share |
| `plants` | `[Plant]?` | | `.cascade`, inverse `Plant.home` |
| `retiredCodes` | `[RetiredPlantCode]?` | | `.cascade` |

**New: `HomeAccess`** (owner-managed, synced so that guests can see their end date)
| Property | Type | Notes |
|---|---|---|
| `id` | `UUID` | |
| `participantKey` | `String` | user record name if known; otherwise `email:<addr>` / `phone:<number>` from the lookup info. Match on any of them and backfill the user record name once the participant has accepted. |
| `displayName` | `String` | formatted `nameComponents`, fallback email/phone |
| `expiresAt` | `Date?` | `nil` = permanent |
| `modifiedAt` | `Date` | |
| `home` | `Home?` | inverse, `.cascade` from `Home` |

**Changed models**
- `Plant`: + `home: Home?` (nullify), + `modifiedAt: Date`. `parent` stays a relationship locally. In CloudKit it becomes a `parentID` string, because the parent may live in another home (see 4.3).
- `PlantEvent`, `PestInfestation`, `EventPhoto`, `RetiredPlantCode`: + `modifiedAt: Date`. `RetiredPlantCode` gets + `id: UUID` and + `home: Home?`.
- `PlantEvent`: + `createdByName: String?` (local only, filled from the record's creator in shared homes, Phase 16).

**New local-only: `SyncRecordMeta`** (never synced; keeps sync bookkeeping out of the domain models)
| Property | Type | Notes |
|---|---|---|
| `recordName` | `String` | e.g. `Plant_<uuid>` |
| `zoneName`, `ownerName` | `String` | needed to build the `CKRecord.ID` for deletions and moves |
| `systemFields` | `Data?` | `CKRecord.encodeSystemFields(with:)` result, so that saves don't conflict unnecessarily |
| `pendingParentID` | `String?` | a child arrived before its parent (see 4.4) |

**Stamping `modifiedAt`:** observe `ModelContext.willSave` for contexts whose author is not `"sync"`, and set `modifiedAt = .now` on `insertedModelsArray` and `changedModelsArray` that have the property. This is one central hook, with no changes in the views.

### 4.2 CloudKit layout
- Container: unchanged (`Persistence.cloudKitContainerIdentifier`).
- **Owner:** one custom zone per home in the private database (`personal`, `home-<uuid>`).
- **Guest:** the zone appears in the shared database (same zone name, owner name = owner).
- Record names (deterministic, so the same entity on two devices never duplicates):

| Record type | Record name | Fields (all user content in `encryptedValues`) |
|---|---|---|
| `Home` | `home` (fixed, one per zone) | `id`, `name`, `kind`, `createdAt`, `modifiedAt` |
| `HomeAccess` | `Access_<uuid>` | `participantKey`, `displayName`, `expiresAt`, `modifiedAt` |
| `Plant` | `Plant_<uuid>` | all scalar fields, `parentID`, `profilePhoto` (`CKAsset`) |
| `PlantEvent` | `Event_<uuid>` | all scalar fields, `plantID` |
| `PestInfestation` | `Infestation_<uuid>` | all scalar fields, `plantID` |
| `EventPhoto` | `Photo_<uuid>` | `eventID` or `infestationID`, `createdAt`, `image` (`CKAsset`) |
| `RetiredPlantCode` | `Retired_<code>` | `code`, `retiredAt` |

- Use `encryptedValues` for every custom field (strings, numbers, dates). Assets are encrypted by CloudKit anyway. **Decide this before the schema is deployed**: a field's encryption can never be changed later.
- Do not use `CKRecord.parent` (zone-wide sharing doesn't need it). Use plain UUID string fields, not `CKRecord.Reference`.
- Write asset files to a temp folder in Caches and delete them after `sentRecordZoneChanges`.

### 4.3 Relationships across homes
- A cutting can live in another home than its parent (e.g. I took a cutting from my roommate's plant).
- `parentID` is stored as a string. Locally the `parent` relationship is set if that plant exists in the local store. Otherwise the family section shows "Parent plant in another home" without a link.
- `PlantEvent.resultingPlantID` already is a plain UUID. Keep it.

### 4.4 Sync layer details

**Outgoing (local → CloudKit)**
1. `LocalChangeObserver` listens to `ModelContext.didSave`. It reads the history token from the notification (`ModelContext.NotificationKey.historyTokens`) and fetches history transactions since the last processed token (persisted in `UserDefaults`), **ignoring transactions with author `"sync"`**.
2. Translate each change into pending changes with a pure `ChangeTranslator`:
   - insert/update → `.saveRecord(recordID)` in the zone of the owning home (event → plant → home)
   - delete → `.deleteRecord(recordID)` using the tombstone `id` and `SyncRecordMeta` for the zone
   - plant `home` changed (move) → delete in the old zone and save in the new zone for the plant and its whole subtree
   - new home → `.saveZone`; deleted home → `.deleteZone`
3. Add them via `syncEngine.state.add(pendingRecordZoneChanges:)` / `add(pendingDatabaseChanges:)` on the engine matching the home (own → private, joined → shared).
4. `nextRecordZoneChangeBatch` builds `CKRecord`s on demand from the current model state (`RecordMapper`). It starts from saved system fields if present. Skip IDs whose model no longer exists. Use `CKSyncEngine.RecordZoneChangeBatch(pendingChanges:recordProvider:)` so that size limits are handled.
5. `sentRecordZoneChanges`: store the new system fields. On `serverRecordChanged`, resolve with `ConflictResolver`: if the server's `modifiedAt` is newer, apply the server record locally; otherwise copy the local values onto the server record and re-queue. On `zoneNotFound`, create the zone and re-queue. On `unknownItem` for a delete, ignore. On `quotaExceeded`, surface the error in `SyncFreshness`.
6. Read-only guests never queue changes (the UI prevents edits; `ChangeTranslator` also drops them defensively).

**Incoming (CloudKit → local)**
- `SyncStore` is a `@ModelActor` with its own `ModelContext` (`author = "sync"`). It applies `fetchedRecordZoneChanges` in dependency order: `Home`, `HomeAccess`, `Plant`, `PlantEvent`/`PestInfestation`, `EventPhoto`, `RetiredPlantCode`.
- Upsert by UUID and save the system fields.
- Children whose parent isn't there yet are inserted unlinked, with `pendingParentID`. They are resolved after each `didFetchRecordZoneChanges`.
- Deletions remove the model and its `SyncRecordMeta`.
- `fetchedDatabaseChanges` with deleted or purged zones (the owner deleted the home, or the guest was removed) removes the local home with all its content. For guests, a local notification and a toast say "You no longer have access to 'Flat Leipzig'".
- On `didFetchRecordZoneChanges` without error, set `Home.lastFetchedAt`.
- The `ReminderCoordinator` already reschedules after any `ModelContext.didSave`, so sync saves are covered. Replace the old `NSPersistentStoreRemoteChange` observer with a "sync applied" signal from the `SyncCoordinator` (keep `didSave`).

**State & lifecycle**
- Persist `CKSyncEngine.State.Serialization` per engine as a file in Application Support on `stateUpdate`.
- Start the engines only if sync is enabled **and** `accountStatus == .available`.
- Account events:
  - `signIn` → enqueue all local own data (zones + records).
  - `signOut` / `switchAccounts` → delete all joined homes locally, reset sync state and metadata, keep own homes locally. They are uploaded again under the new account; the personal home merges by the rule below.
- **Personal home uniqueness:** there is exactly one personal home per account, in zone `personal`. If a device fetches a remote `personal` home whose `id` differs from the local one, it moves all local plants of the local personal home into the remote one (merge by plant `id`; code conflicts via the existing `ImportMerge` rules) and deletes the local duplicate home. This covers the case "device used offline/without iCloud, signs in later".
- Sync toggle off: stop the engines and keep the data. Toggle on: start, fetch, then send.

### 4.5 Sharing details (`ShareManager`)
- **Create or open the share:** a `HomeShareItem: Transferable` with `CKShareTransferRepresentation`:
  - `.prepareShare(container:allowedSharingOptions:)` for an unshared home: make sure the zone exists and its records are uploaded (`sendChanges()` first), then save `CKShare(recordZoneID:)` with `publicPermission = .none`, title = home name and thumbnail = app icon.
  - `.existing(share, container:allowedSharingOptions:)` for a shared home.
  - The allowed options come from the invite sheet (`.allowReadWrite` / `.allowReadOnly`, private only).
- **Detect new participants:** a `CKSystemSharingUIObserver` (`systemSharingUIDidSaveShareBlock`) diffs the participants against the existing `HomeAccess` records. It creates `HomeAccess` records with the end date chosen in the invite sheet.
- **Accepting:** add a `UIApplicationDelegateAdaptor` and a scene delegate. Implement `windowScene(_:userDidAcceptCloudKitShareWith:)`, and read `connectionOptions.cloudKitShareMetadata` on cold start. Accept via `CKContainer.accept(_:)`, then fetch on the shared engine, then select the home. Add `CKSharingSupported = YES` to Info.plist.
- **Member management (owner):** fetch the share (`database.record(for: CKRecord.ID(recordName: CKRecordNameZoneWideShare, zoneID:))`), then:
  - remove a participant: `removeParticipant` + save
  - change permission: set `participant.permission` + save
  - change end date: edit `HomeAccess`
  - "Stop sharing": delete the share record
- **Leaving (guest):** delete the share in the shared database (CloudKit removes the participant), then delete the home locally.
- **Role detection:** on every fetch of a shared zone, read the share and set `Home.roleRaw` from `currentUserParticipant.permission` / `.role`.

### 4.6 Temporary access enforcement (owner device)
Pure `AccessExpiryPlanner(accesses:now:) -> [Action]`:
- `expiresAt <= now` and `now - expiresAt <= 24 h` → `.remove(participant)`. Remove silently and post a local notification to the owner: "Anna's access to 'Flat Leipzig' has ended."
- `now - expiresAt > 24 h` (the device was off or the app wasn't running) → `.askOwner`. In the foreground, show an alert with **Remove** (default) / **Extend by 7 days** / **Keep permanently**. In the background, post a notification "Anna's access ended 3 days ago – tap to review", which opens that alert.
- Run at launch, on foreground, in background app refresh, and when `HomeAccess` changes.
- After removal, delete the `HomeAccess` record.

Guest side: show "Access until 24 Dec" in `HomesView` and the title menu. After the end date the home becomes **read-only locally**, with a banner "Your access ended – the owner hasn't removed it yet". It disappears for real when the owner's device removes the participant.

### 4.7 Reminders
- `ReminderCoordinator.reschedule()` only includes plants whose `home.remindersEnabled == true`.
- If the user has more than one home with reminders, the notification text includes the home: "Time to water Monstera (Flat Leipzig)".
- The permission prompt is triggered by the first enabled reminder, as today: setting a plant interval in an own home, or enabling the home toggle as a guest.
- A watering logged by another member arrives via sync and moves the next notification. This happens automatically through the `didSave` path.

### 4.8 Plant codes across homes
- `usedPlantCodes()` keeps looking at **all** local plants and retired codes (all homes). Generation therefore avoids every code known on this device.
- A collision across homes of different owners is possible, but unlikely. The existing collision picker shows the home name in each row.

---

## 5. Migration of existing users (Phase 11)

**Situation:** live users have their data in the SwiftData/CloudKit-managed zone `com.apple.coredata.cloudkit.zone` of their private database, and locally in the default store file. Some users have several iPhones that update at different times. Fresh installs of the new version must still find their old data.

**Plan:**
1. **Freeze the old schema.** Copy the current model classes 1:1 into `LegacySchemaV1` as nested types (same entity and property names, same relationships, same `.externalStorage`) so that the old store opens **without** any migration. `BlattifySchemaV1` in the new code refers to those frozen types.
2. **Legacy container.** Open the old store at its existing default URL with `LegacySchemaV1` and `cloudKitDatabase: .private(<container>)`. The system mirroring keeps importing changes from not-yet-updated devices. **The app never writes to this container.**
3. **When to open it.** Open it if the legacy store file exists, **or** if a one-time check of the private database finds the zone `com.apple.coredata.cloudkit.zone` (fresh install of a user with old data). Otherwise mark the legacy state as `none` and never open it.
4. **Merge.** On launch, and debounced after every `NSPersistentStoreRemoteChange` of the legacy store:
   - build a `BackupSnapshot` from the legacy context (a small DTO builder for the legacy types that reuses `BackupDTOs`)
   - merge it into the **personal home** with the existing `BackupImporter` merge rules: match by `id` then `code`, local values win, empty local fields are filled, missing events, infestations and photos are added, no duplicates
   - copy retired codes
   - This is idempotent, so repeated runs are safe and several updated devices produce the same result, because UUIDs are identical across devices.
5. **First run UX.** Show a one-time, non-blocking toast: "Your plants are now organised in homes. Please update Blattify on all your iPhones." No dialog and no choice.
6. **Known transition limits** (documented in Settings → Old iCloud data):
   - Edits made on an old app version after the update are merged only as additions; deletions are not transferred.
   - Old devices don't see data created with the new version.
7. **Cleanup.** In Settings, "Old iCloud data" offers "Delete old copy from iCloud" after the first successful merge **and** once the new sync has no pending uploads. Confirming deletes the zone `com.apple.coredata.cloudkit.zone` and the legacy store files, and sets the legacy state to `cleanedUp`. After 30 days without any legacy changes, show a one-time hint suggesting the cleanup, because photos exist twice in iCloud until then.
8. **Fallback.** If the Phase 10 spike shows that two containers with same-named entities can't coexist in one process, read the legacy zone directly via CloudKit (`CD_`-prefixed record types and fields of `NSPersistentCloudKitContainer`) instead of opening the legacy store. Document the decision in this file.

---

## 6. Build Phases

### Phase 10 – Spike, schema V2 and new local store
- **Spike (verify with `DocumentationSearch` and small experiments, then write a short "Findings" note at the end of this document):**
  - `CKSyncEngine` Swift API: delegate events, `RecordZoneChangeBatch`, state serialization, shared-database usage
  - `CKShare(recordZoneID:)` with `CKShareTransferRepresentation` in SwiftUI
  - share acceptance in a SwiftUI app (scene delegate)
  - SwiftData history: `HistoryDescriptor`, tombstones with `.preserveValueOnDeletion`, `ModelContext.NotificationKey.historyTokens`, transaction `author`
  - two `ModelContainer`s in one process with `LegacySchemaV1` (frozen copies) and V2 types of the same entity names
  - `navigationSubtitle`, `toolbarTitleMenu`, `.backgroundTask(.appRefresh)`
- Freeze `LegacySchemaV1`. Create `BlattifySchemaV2` (= first schema of the new store) with `Home`, `HomeAccess`, the changed models and `SyncRecordMeta`. Add a migration plan for future versions.
- `Persistence.makeContainer()` opens `Blattify-v2.store` with `.none`, and the in-memory variant for tests and previews.
- On first launch, create the personal home (zone `personal`, kind `personal`). Assign plants without a home to it (defensive).
- `modifiedAt` stamping via `willSave`. Set the main context author to `"app"`.
- Update `SampleData` (two homes, one shared as guest with read-only role, one with an expiring access).
- Tests: `SchemaV2Tests` (personal home is created once, `modifiedAt` is stamped on insert and update but not for author `"sync"`).
- ✅ *Acceptance:* the app builds and runs with an empty new store; all existing features work inside the personal home; all tests green. (Old data does not appear yet; that is Phase 11.)

### Phase 11 – Legacy migration
- `LegacyMigrator` as described in section 5, including the legacy-state machine (`unknown → active → cleanedUp` or `none`), the zone existence check, the debounced re-merge, the toast, and the Settings "Old iCloud data" row with cleanup.
- Tests: `LegacyMigrationTests` with an in-memory legacy container:
  - all plants, events, infestations, photos and retired codes arrive in the personal home
  - a second run adds nothing
  - a new event in the legacy store is added on the next run
  - local edits win
  - code conflicts get new codes
- Manual test: install the current App Store version, create data, update to the dev build → all data is present. A fresh install of the dev build on a second simulator with the same account → data appears after the legacy import.
- ✅ *Acceptance:* no data loss in the update scenario and the fresh-install scenario; repeated launches create no duplicates.

### Phase 12 – Homes UI (local only)
- `HomesView`, `HomeDetailView` (rename, delete with confirmation, reminders toggle; the members section shows a placeholder until Phase 14), "New home".
- Title menu in `PlantListView` with due counts, selected home in `@AppStorage`, list filtered by home, new plants in the selected home.
- Cross-home navigation for scan, code entry, deep link and notification tap (switch the selected home). Collision picker shows the home name.
- "Home" picker in `PlantFormView` (move rules from 3.2). The family section handles a parent in another home.
- `ReminderCoordinator` respects `remindersEnabled` and adds the home name to the notification text when needed.
- Read-only mode plumbing: an environment value `canEdit` derived from `Home.roleRaw` hides the quick actions, edit and delete. It can be exercised with the sample data.
- Archive view per home.
- Tests: `HomeLogicTests` (move rules, due counts per home, reminder filtering, code generation across homes).
- ✅ *Acceptance:* a user can create, rename and delete homes, move a plant with its whole history, switch homes via the title menu, and a user with one home sees no title menu.

### Phase 13 – Sync engine (private database)
- `SyncCoordinator`, `SyncStore`, `RecordMapper`, `ChangeTranslator`, `ConflictResolver`, `LocalChangeObserver`, state persistence, asset handling, account change handling, personal-home uniqueness merge, Settings sync toggle, "Sync now", pending count.
- Development schema: run on device/simulator to create the record types in the **Development** environment; check them in the CloudKit Console.
- Tests (pure, no network):
  - `RecordMapperTests` – round trip for every type, including assets, optionals, unknown enum raw values and encrypted fields
  - `ChangeTranslatorTests` – insert, update, delete, move between zones, home delete; ignores author `"sync"`; drops changes in viewer homes
  - `ConflictResolverTests` – newer server wins, newer local wins and is re-queued
  - `ApplyOrderTests` – a child before its parent gets linked after the batch
  - personal-home merge on sign-in
- Manual test: two simulators/devices, same Apple Account. Create, edit, delete, move, photos, offline edits on both sides, then reconnect.
- ✅ *Acceptance:* changes appear on the second device within seconds while both are in the foreground, offline changes sync after reconnecting, and no duplicates appear.

### Phase 14 – Freshness & background sync
- `SyncFreshness` (pure) plus `NWPathMonitor` wrapper. Subtitle in `PlantListView` with the visibility rules from 3.3. Freshness in `HomesView` and Settings.
- Foreground fetch rule (> 5 min), pull to refresh, `BGAppRefreshTask` (Info.plist `BGTaskSchedulerPermittedIdentifiers`, *Background fetch* mode), and rescheduling the next refresh.
- Tests: `SyncFreshnessTests` (every row of the table in 3.3 including boundaries, and the visibility rule for unshared vs shared homes).
- ✅ *Acceptance:* in airplane mode the list shows "Offline · …" with the correct age and pending count; after reconnecting it shows "Up to date"; a background refresh (triggered via the debugger: `e -l objc -- (void)[[BGTaskScheduler sharedScheduler] _simulateLaunchForTaskWithIdentifier:@"de.blattify.refresh"]`) fetches remote changes.

### Phase 15 – Sharing
- Shared-database engine, `ShareManager`, `HomeShareItem`, invite sheet (permission + permanent/until), participant diff → `HomeAccess`, members list (status, permission, end date, remove, change), stop sharing, leave home, role detection, guest read-only UI, joined-home toast, removal handling, iCloud storage footer.
- App/scene delegate for share acceptance (cold and warm start). `CKSharingSupported` in Info.plist.
- Temporary access: `AccessExpiryPlanner`, enforcement triggers (launch, foreground, background refresh, access change), owner notification, late-confirm alert, guest banner and local read-only after the end date.
- Tests:
  - `AccessExpiryPlannerTests` – on time, late beyond 24 h, permanent, extend, multiple participants
  - `ParticipantDiffTests` – new participants get the chosen end date; existing ones unchanged; matching by email, phone or user record name
  - `RoleTests` – role mapping from participant permission
- Manual test with **two different Apple Accounts** (two simulators):
  - invite via Messages → accept → guest sees all plants offline and online
  - the guest logs a watering → the owner sees it and their reminder moves
  - view-only guest cannot edit
  - an end date in a few minutes → the guest is removed and their local copy disappears
  - the owner's device is offline past the end date for more than 24 h → the owner is asked to confirm
  - the guest leaves → the owner's members list updates
- ✅ *Acceptance:* the full share lifecycle works between two Apple Accounts, including temporary access, without any login screen.

### Phase 16 – Backup v2, polish, release
- Backup `formatVersion` 2:
  - DTOs get `homes` (id, name, kind) and `homeID` per plant
  - export offers "This home" / "All my homes"
  - import puts plants into their original home if it exists locally and is writable, otherwise into a new own home with the backup's home name
  - v1 backups import into the selected home; if it can't be edited, the user chooses another home first
  - plants that exist here in a view-only home are skipped and listed in the import summary; they are matched by `id` only, never by `code`
  - Update `BackupRoundTripTests` and `ImportMergeTests`, and add v1 → v2 import tests.
- "Who logged it": in shared homes, history rows and day details show "by Anna", from `PlantEvent.createdByName`. Fill it from `CKRecord.creatorUserRecordID` mapped through the share participants' `nameComponents`; use "you" for own events.
- Localization of all new strings (translation-coordinator skill). Glossary additions:

| English | German |
|---|---|
| Home | Zuhause |
| My Plants (default home) | Meine Pflanzen |
| Homes | Zuhause (Plural: Zuhause) – use "Meine Zuhause" in headers |
| Share… | Teilen … |
| Invite people | Personen einladen |
| Member | Mitglied |
| Can edit / View only | Kann bearbeiten / Nur ansehen |
| Permanent / Until | Dauerhaft / Bis |
| Access until | Zugriff bis |
| Leave home | Zuhause verlassen |
| Stop sharing | Teilen beenden |
| Up to date / Updating… | Aktuell / Wird aktualisiert … |
| Offline · updated … | Offline · aktualisiert … |
| Only on this iPhone | Nur auf diesem iPhone |
| Old iCloud data | Alte iCloud-Daten |

- Accessibility pass for the new screens (VoiceOver labels for avatars and badges, Dynamic Type in the members list).
- Update `README.md` (feature list) and the App Store privacy information if needed. No data is collected by the developer.
- **CloudKit Console: deploy the schema to Production** before submitting. Then test once with a TestFlight build, which uses Production, against two accounts.
- Final run: all tests green, no warnings, and the checklist in section 7 passes.

---

## 7. Final Acceptance Checklist

- [ ] An existing user updates and all plants, events, photos and pest records are still there (personal home), with no duplicates after several launches
- [ ] A fresh install of the new version restores data from the old iCloud zone and from the new zones
- [ ] A user who never shares sees the familiar app: no title menu, no subtitle unless there's a sync problem
- [ ] Homes can be created, renamed, deleted; plants can be moved with their whole history
- [ ] A home can be shared via Messages/Mail without any login; the invitee joins by tapping the link
- [ ] Permissions "can edit" and "view only" are enforced in the UI
- [ ] Temporary access ends automatically on the owner's device; more than 24 h late → the owner confirms
- [ ] Guests see the shared plants offline and can log care offline; changes upload later
- [ ] The list shows how old the data is (shared homes always, own homes on problems)
- [ ] Background refresh and push keep data fresh without opening the app
- [ ] Watering reminders can be enabled per home per device and move when another member waters
- [ ] QR scan, code entry, deep links and notifications open plants in any home
- [ ] Leaving a home or being removed deletes the local copy and informs the user
- [ ] Turning iCloud Sync off keeps all data; turning it on again syncs without duplicates
- [ ] Backups v2 export/import homes; v1 backups still import
- [ ] Old iCloud data can be cleaned up from Settings
- [ ] English and German complete, VoiceOver and Dynamic Type work on new screens
- [ ] All unit tests pass, build without warnings, CloudKit schema deployed to Production

---

## 8. Out of Scope

- Guests without an Apple Account, Android or web access
- Public links ("anyone with the link")
- Sharing single plants instead of homes
- An activity feed or push notifications like "Anna watered Monstera"
- Field-level merge of concurrent edits
- Re-sharing by guests (CloudKit private shares only allow the owner to invite)
- iPad/Mac layouts, widgets (unchanged from `BLATTIFY_SPEC.md`)

---

## 9. Findings (filled in by the agent during Phase 10)

- **Two containers in one process:** not safe. SwiftData mixes up `@Model` classes with the same entity name (`NSUnknownKeyException`, depending on which container was opened last). The old store is therefore read through Core Data (`LegacyStore`, plain `NSManagedObject`s, `NSPersistentCloudKitContainer` with the same CloudKit zone); `BlattifySchemaV1` only describes it. Verified with a store written by the real 1.x app (`BlattifyTests/Fixtures/LegacyStoreV1.store`, commit `41633d3`).
- **History:** verified (`SchemaV2Tests.historyKeepsDeletedIDsAndAuthors`). `fetchHistory(HistoryDescriptor<DefaultHistoryTransaction>())` returns transactions with `author`; `DefaultHistoryDelete<Model>.tombstone[\.id]` contains the UUID thanks to `.preserveValueOnDeletion`. Needs a file-backed store (tests use a temporary file).
- **Deviation – `modifiedAt` stamping:** instead of a `ModelContext.willSave` hook (not `Sendable`-safe, and unclear whether changes made inside it are saved), the sync layer stamps `modifiedAt` with the history transaction's timestamp while translating app-authored transactions (Phase 13). Phase 10 only adds the properties.
- **Legacy merge keeps deletions:** `LegacyMigrator` stores the IDs of everything it ever merged (`Application Support/LegacyMigratedIDs.json`). Later merges skip those IDs (deleted items don't come back) and don't refill fields of already migrated plants (cleared fields stay empty); only new entries from old devices are added. Plants deleted on another updated device are recognised by their retired code. Remaining limit: single entries or photos deleted there can come back on a second device during the transition. The cleanup removes that risk.
- **Real old store verified:** a store written by the previous app version (commit `41633d3`) opens with the frozen `BlattifySchemaV1` and migrates completely, including external-storage photos; the support folder is `.default_SUPPORT`.
- **Deviation – no `@ModelActor`:** models are `MainActor`-isolated (default actor isolation), so the sync layer applies remote records in a fresh main-actor `ModelContext` with author `sync` per batch instead of a `@ModelActor`. Data volumes are small; record building is capped at 50 records per batch.
- **Unchanged records are not re-sent:** SwiftData history marks a plant as updated when an entry is added (inverse relationship), and `updatedAttributes` is not reliable enough to filter that. `SyncRecordMeta.contentHash` (hash of all encrypted values except `modifiedAt`) and `assetFingerprint` (SHA-256 of the photo) let `nextRecordZoneChangeBatch` drop records whose content the server already has, and photos are only uploaded when they changed.
- **Legacy zone excluded:** `nextFetchChangesOptions` excludes `com.apple.coredata.cloudkit.zone`, so the new engine never downloads the old copy.
- **Legacy merges keep timestamps:** the legacy merge saves with author `legacy`; its changes are uploaded but `modifiedAt` is not stamped, so newer edits from updated devices win conflicts.
- **Server identity wins for homes:** a fetched home record always sets the local `Home.id` (homes are matched by zone), which resolves "personal home created on two devices".
- **Live sync not yet verified:** the development simulator has no iCloud account; the two-device test from Phase 13 must be done with a signed-in device or simulator.
- **Background refresh identifier:** `com.konradweiss.Blattify.refresh` (instead of `de.blattify.refresh`), matching the bundle identifier.
- **Who logged it:** stored as `PlantEvent.createdByUserRecordName` (from `CKRecord.creatorUserRecordID`) and resolved to a name at display time via `HomeAccess` and `Home.ownerDisplayName`, so names stay current.
- **Access records:** the owner ignores `HomeAccess` versions last modified by someone else (`lastModifiedUserRecordID`).
- **Store files:** the new store is `Application Support/Blattify-v2.store`; the legacy store is SwiftData's default `Application Support/default.store`.
- **Tests:** run from the `BlattifyTests` scheme (`xcodebuild test -scheme BlattifyTests`); the `Blattify` scheme has no test action.
- **APIs to use (confirmed in documentation):** `CKSyncEngine` (one per database), `CKShare(recordZoneID:)`, `CKRecordNameZoneWideShare`, `CKShareTransferRepresentation` with `.prepareShare(container:allowedSharingOptions:preparationHandler:)` / `.existing(_:container:allowedSharingOptions:)`, `CKSystemSharingUIObserver`, `UIWindowSceneDelegate.windowScene(_:userDidAcceptCloudKitShareWith:)` and `UIScene.ConnectionOptions.cloudKitShareMetadata`, `navigationSubtitle(_:)`, `ModelContext.NotificationKey.historyTokens`.
- **Sync state per zone:** `SyncRecordMeta` is looked up by record name *and* zone. A moved plant has the same record name in both zones, and the home record is called `home` in every zone. A remote deletion only removes the model if it lives in that zone and no other copy is known.
- **No upload before the first fetch:** migrated data is shown at once, but `SyncCoordinator` sends nothing until both databases were fetched completely. A plant that was never synced takes over the home the server has for it, so a second device cannot upload a second copy into the personal home.
- **Member names:** CloudKit often reports no name for participants, so people can enter their own. It is synced as a `MemberName` record (`Member_<user record name>`, one per shared home) and cached in `UserDefaults` (`MemberNames`), not in the SwiftData schema. Only names saved by the person themselves are accepted. View-only guests can't write one.
- **Unseen parents:** the parent of a cutting can be in a home the user has no access to. `SyncRecordMeta.pendingParentID` remembers it and it is sent back when the cutting is edited.
- **Before release:** the new `MemberName` record type must be deployed to Production together with the other record types.
