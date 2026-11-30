---
title: SwiftData
parent: Developer Guide
nav_order: 5
---

# SwiftData

The app uses SwiftData exclusively for persistence. Do not introduce SQLite, Realm, Core Data, or any other persistence library.

## ModelContainer Setup

`PersistenceController.shared` (in `Meshtastic/Persistence/PersistenceController.swift`) creates and owns the `ModelContainer`. It is initialised once at app launch in `MeshtasticApp.swift` and injected via `.modelContainer(PersistenceController.shared.container)`.

Autosave is **disabled** in production (`container.mainContext.autosaveEnabled = false`). All persistence is driven by explicit `modelContext.save()` calls so the app controls exactly when SQLite writes occur.

## Save Strategy

The app uses two save patterns depending on packet frequency:

### Immediate Saves

Config changes, messages, waypoints, and other low-frequency mutations call `savePendingChanges()` directly after updating the model graph. This helper is a thin wrapper around `modelContext.save()` with error logging.

### Debounced Saves

High-frequency packets — positions and telemetry — use `scheduleDebouncedSave()` to coalesce writes. The debouncer waits **2 seconds** of inactivity before flushing, with a hard ceiling of **5 seconds** from the first dirty change. This prevents dozens of SQLite writes per second when the mesh is busy.

```
Position packet 1 → dirty flag set, 2s timer starts
Position packet 2 (200ms later) → timer resets to 2s
Position packet 3 (200ms later) → timer resets to 2s
...
No packets for 2s → save() fires
— OR —
5s since first dirty change → save() fires regardless
```

Debounced saves are flushed explicitly on disconnect so no data is lost.

## Indexes

Frequently queried fields use `@Attribute(.unique)` to create a UNIQUE INDEX in the underlying SQLite store. This eliminates full table scans on the hottest lookup paths:

| Field | Entity | Why |
|-------|--------|-----|
| `num` | `NodeInfoEntity` | Looked up on every incoming packet |
| `num` | `UserEntity` | Looked up on every message |
| `messageId` | `MessageEntity` | ACK lookups, deduplication |
| `hwModel` | `DeviceHardwareEntity` | Hardware image lookups |

> **Note** — `@Attribute(.indexed)` requires iOS 18+. The app targets iOS 17.5, so `@Attribute(.unique)` is used instead (it creates a UNIQUE INDEX which also serves as a regular index).

## Using the ModelContext in Views

```swift
struct MyView: View {
    @Environment(\.modelContext) private var context
    @Query private var nodes: [NodeInfoEntity]

    var body: some View { ... }
}
```

Use `@Query` for data that drives the view. Use `context.insert(_:)` / `context.delete(_:)` for mutations. Mutations on the main context are safe on the main actor.

### Snapshot liveness

Views that intentionally keep a throttled `@State` snapshot instead of a live `@Query` must treat the snapshot as invalid after a node-database reset or a context teardown. Before reading persisted properties from a `NodeInfoEntity` held in such a snapshot, require both `modelContext != nil` and `!isDeleted`. `NodeInfoEntity.adminPickerOrder(_:)` applies this rule for the Settings node picker, so deleted or detached nodes cannot be selected or rendered from a stale snapshot.

## Background Writes

For writes triggered by incoming radio packets (off the main thread), use the `MeshPackets` `@ModelActor`:

```swift
let actor = MeshPackets(modelContainer: PersistenceController.shared.container)
await actor.savePacket(packet)
```

Never write to the main `ModelContext` from a background thread.

## Model Types

All model types live in `Meshtastic/Model/`. Each type is decorated with `@Model`:

```swift
@Model
final class NodeInfoEntity {
    var num: Int64
    var longName: String?
    // ...
}
```

Key model types:

| Type | Description |
|------|-------------|
| `NodeInfoEntity` | A node heard on the mesh |
| `MessageEntity` | A channel or direct message |
| `PositionEntity` | A GPS position update |
| `TelemetryEntity` | Device, environment, power, air-quality (PM), and local-stats sensor data, discriminated by `metricsType` |
| `TraceRouteEntity` | A recorded trace route |
| `WaypointEntity` | A shared map waypoint |
| `EventFirmwareEntity` | Cached off-device event-firmware branding/lifecycle metadata |
| `NodeObservationEntity` | One local radio's view of one node (signal, hops, last heard, admin session), unique on `"radio:node"` |
| `PacketReceptionEntity` | One local radio's reception of one packet, unique on `"radio:sender:packet"`; kept for 30 days or 50,000 rows |

### Multi-radio data (feature 022)

Every connected radio writes to the same store. Rows say which radio they came through:

- `MessageEntity.messageKey` (`"sender:packetId"`) is the unique key, since a packet id is only unique per sender. `messageId` is no longer unique; replies and tapbacks still refer to it. `fromNum`, `toNum`, `localNodeNum` (the radio that received or sent it) and `channelKey` (`ChannelIdentity`) are flat columns so queries don't join.
- Resetting or removing one of several radios (D-18) goes through `MeshPackets.removeRadioData` (`MeshPackets+RadioRemoval.swift`), not `clearDatabase`, which stays the single-radio and Clear App Data path. "The user's radios" there is `storedRadios()`: radios connected with this version (`lastConnected`) or with observations, and the store's own radio while it has a row (the recorded `BackfillOwner`, `BackfillOwner.recordedNodeNum`: the radio the rows from before feature 022 belong to; not the preferred radio `BackfillOwner.current()` falls back to, which can be a radio whose first connect failed before it got any data), so stray `MyInfoEntity` rows in old stores don't count. The owner is recorded at launch, in the launch task under the handshake gate once `StoreUpgrade` has finished and before anything reads it, and only while rows wait for it (`BackfillOwner.recordAtLaunch`, `MeshPackets.hasRowsForBackfillOwner`: messages without their radio columns, or remote nodes in a store where no radio has observations yet): a preferred radio whose first connect failed after storing its own node, reading or position isn't recorded, so it doesn't become one of the user's radios. The store's own radio counts before its first connect since the update, when it has neither: a store upgraded from `main` that a new radio connects to holds two radios, so the new radio's data shows alone (D-21) and `main`'s reconcile doesn't move the store's conversations to the new radio's slots. A stray row is never the store's own radio, and an owner left over after Clear App Data has no row. `BackfillOwner` is forgotten once nothing is left to backfill, except while its radio counts only as the owner (a row, no connect with this version, no observations, `UserRadios.countsOnlyAsOwner`) and messages are credited to it (`localNodeNum`, `UserRadios.holdsMessages`): a store from `main` whose backfill found no remote nodes. It's forgotten at a later join once that radio has connected. An owner without messages is forgotten (`MeshPackets.keepsBackfillOwner`, checked only at joins); a store from `main` without messages or remote nodes then shows its radio's own readings and positions with the new radio's. The functions take `owner:` for tests; nil reads `BackfillOwner`. The rule is `UserRadios` (`MeshPackets+RadioRemoval.swift`), decided by predicates and counts so a long-lived context's older copy of a row doesn't decide it, and usable from any context: the channel list's and conversation's multi-radio decision (`ChannelMessageQuery.isMultiRadio`, `ChannelMessageList`), the Archived list's radios (`ChannelArchive.keysOnRadios`, `radioSlots`), the delete warning, the node list's and map's limit to the shown radio's nodes (`NodeFilterParameters.listedRadio`, counting the shown radio), the Heard By picker (`NodeHeardByFilterPicker`, which also lists the radios connected now) and a notification's receiving radio (`MeshPackets.receivingRadioName`) use it too. So does the radio whose data is shown (D-21): `MeshPackets.radioToShow` counts the user's radios (with the store's own radio) plus the present and preferred radios with a row (they count before their first connect since the update finishes), and the connect's join backfill (`backfillBeforeAnotherRadioJoins`, Step 3c) works the radio shown out again after it gives the store's radio its observations, `showRadio` leaves a store with one of the user's radios alone, except back from a radio's view (`MeshPackets.nodeRowsShowRadio`, in memory: the radio whose view it last wrote onto the node rows), when the rows get their observations back even with one of the user's radios left (a radio whose first connect failed was shown until the store's radio connected, or the shown radio was removed), and `tagRowsBeforeShowing` gives the rows from before `receivedBy` to the recorded owner or else to the only other one of the user's radios. With a stray row a single-radio user sees `main`'s data: nothing is shown per radio, and the old rows aren't tagged with the stray radio, which would hide them. With one `MyInfoEntity` row or none it's one count, so the lists' check costs one count with one radio. The reconcile (`ChannelConversations.reconcile`, from `AccessoryManager.reconcileChannelConversations(radioNum:)`) also counts the radio it runs for, which the rule doesn't count yet during its first connect since the update. Whether two radios are on one mesh is `MeshNetwork` (region, modulation, computed frequency).
- Observations, telemetry (`TelemetryEntity.nodeNum`) and neighbor links (`NeighborLinkEntity`) refer to nodes by number, so nothing cascades: evicting, deleting or purging a node deletes them explicitly, and so do resetting or removing a radio (`MeshPackets.removeRadioData`, for the nodes it removes and the removed radio's own node) and the unheard notice's **Delete** when the node goes (`MeshPackets.removeUnheardNode`), both in `MeshPackets+RadioRemoval.swift`.
- `ChannelEntity.channelKey` is recomputed whenever a radio's channels or LoRa settings arrive (`MeshPackets.refreshChannelKeys`). With several radios, a channel with no key yet shows only its own radio's messages in its slot.
- A channel key (`ChannelIdentity.key`, format `c3:<key digest>:<name>`) is `main`'s `ChannelIdentity` (#2942) written as a string: the channel's effective name and effective key, except that a secondary without a key uses the primary's, as the firmware does. As on `main`, the region and the other LoRa settings aren't part of it, so radios on different meshes share a named channel (D-14). Earlier builds stored keys as `c1:<key digest>:<name>` and `c2:<mesh>:<key digest>:<name>`; `ChannelIdentity.currentKey(fromLegacy:)` rewrites them, at launch (`MeshPackets.upgradeChannelData`) and in every backfill chunk. String-prefix predicates don't translate to SQL (the fetch aborts with an Objective-C exception), so `MultiRadioBackfill.rekeyLegacyMessages` filters `channelKey != nil`, sorts by key and checks the prefix in Swift.
- A conversation follows its channel, not its slot, as on `main`. With one radio, `main`'s reconcile moves and archives messages by slot (`AccessoryManager.reconcileChannelConversations`, `ChannelConversationEntity`); it stands down once the store knows more than one radio, since its records and moves are one radio's slots. With several radios a conversation is every message with the channel's key (`ChannelMessageQuery`), except those `main`'s reconcile archived (a negative slot), plus the radio's own rows in the slot the backfill hasn't keyed. A key that changes is stored by `updateChannelKeys`, and the message lists reload. Earlier builds kept a slot's conversation across a change of channel with change rows (`MessageEntity.systemEvent == .channelChanged`, T377); queries leave them out, and `MultiRadioBackfill.removeChangeRows` deletes them. The delete confirmation warns when another radio has the channel.
- With several radios the Archived list is worked out, not stored (`ChannelArchive`, T461, D-23): a channel key on messages that none of the user's radios has (every one of `UserRadios`, connected or not; each channel's key as saved and as computed) is an archived channel. `ChannelArchive.entries` finds them with one single-row fetch per key (SwiftData has no distinct fetch), excluding known keys with an array of optionals (`??` inside the predicate has no SQL form and aborts the app). The list shows an unsaved `ChannelEntity` stand-in per key, with a negative index far below `main`'s archive keys and the key in `channelKey`; its query is the key's messages with no radio or shown-radio scope, as is `main`'s archive's. Nothing moves, so a channel that comes back to any radio is back in its conversation. Deleting removes the key's messages unless a radio has the channel again by then (`MeshPackets.deleteArchivedChannel`). `main`'s archives from before the second radio go back to their channel once a radio has it (`MeshPackets.restoreArchivedConversations`, matched on `main`'s token, each message to its own radio's slot if it has the channel, else the preferred radio's), from the multi-radio branch of `reconcileChannelConversations`, which also posts `meshMessagesDidChange` so the lists work the archive out again, and at launch after a backup merge (`AccessoryManager.restoreArchivedConversationsIfSeveralRadios`); an archive is matched on `main`'s token or, for one made going back to one radio, on its channel key. A radio only a merged backup knows may have no LoRa settings (see the backups bullet below): then its enabled channels count with their saved keys, and `main`'s token is rebuilt from the effective name in the saved key (the preset's for a blank name) and the channel's own key; `RadioSlot.token` is nil only when the key doesn't carry a name. The channel list works the Archived list out off the main thread, in a context of its own (`Task.detached`), only with several radios, and a result that finishes after a newer reload started is dropped (`archiveGeneration`). Search in a conversation uses its list's predicate (`MessageSearch.channelMatches(in:conversation:query:)`), and a reply from a notification goes to the slot the radio has the message's key in now (`ChannelConversations.replyChannel(forMessageId:viaRadio:in:)`), nil when it doesn't have it.
- Back to one radio (T462). While the store has several radios `main`'s reconcile stands still, so its live records (key >= 0) still describe one radio's slots from before the second radio, and messages are in whatever slot they were received in. Compared with the slots once one radio is left, they would archive or move whole slots wrongly. So the multi-radio branch of `reconcileChannelConversations` sets a mark (`UserDefaults.channelConversationsKeptByKey`, not in `Keys`, so Reset App Settings leaves it; a full backup restore clears it), and so does a one-time launch check (`MeshPackets.upgradeChannelData`, guarded by `channelConversationsKeyCheckDone`, cleared only by a full backup restore, which replaces the store and checks it again; skipped on the empty stand-in store before the first unlock, and run on the real store when it's reopened then, in the same main-actor turn, before the ingest actor moves onto it (`PersistenceController.observeFirstUnlockToReopenStore`, `MeshPackets.checkStoreForChannelKeysOnce`), unless the store still waits for `StoreUpgrade`, which runs at the next launch first) when the store has any message with a channel key: only builds of this branch write keys, so that's a store an earlier build kept by key before the mark existed, while a store from `main` has none at launch, before anything connects, and keeps `main`'s behaviour; a branch store that always had one radio settles to next to nothing. The one-radio branch (`ChannelConversations.reconcileOneRadio`) first settles the store when the mark is set (`MeshPackets.prepareChannelConversations`): each broadcast message and reaction with a key goes to the lowest slot with its key; one whose key no slot has is archived as `main` does (a new key counting down below the lowest), under a `ChannelConversationEntity` whose `token` is the channel key (it starts with `c3:`; `main`'s token needs the PSK, which isn't known any more) and whose name is the key's; an archive whose channel the radio has comes back; then the live records are the radio's slots, and once that's saved the mark is cleared; a settle that fails or can't run yet leaves it. Messages without a key and direct messages stay where they are. If settling fails, `main`'s reconcile doesn't run either. Without the mark (a user who never had several radios) the reconcile is `main`'s, except that an archive whose token is a key one of the slots has first gets that slot's `main` token (merged into `main`'s archive of the channel if there is one), so `main`'s plan brings it back. Remove This Radio runs the reconcile for the radio left (`AccessoryManager.reconcileChannelConversationsOfRadioLeft`), connected or not. Settling needs only each slot's channel key, so when `main`'s slots can't be read from the main context yet (no LoRa settings saved, which a radio only a merged backup knows may lack, or not in that context yet), the settle alone runs (`ChannelConversations.settleOneRadio`) from the radio's channels as saved, in a fresh context (`ChannelArchive.settleSlots`): computed from its saved LoRa settings, else from its saved keys, with `main`'s token rebuilt from the effective name in each key and the channel's own key, so the records are what `main` computes once the settings arrive. It waits when the radio has no primary channel or an enabled slot has no saved key with a name, and `main`'s reconcile waits for the LoRa settings, as on `main`. A reset of one of several radios keeps its `MyInfoEntity`, so the store still has several.
- Channel keys are read as saved. Long-lived contexts (the main context, and the packet actor's between recycles) don't take in what other contexts save, so their channel and LoRa objects can still describe the channel before a preset change, rename or QR import. Conversations, previews, "Via", sending, received messages, deep links, Siri and TAK read keys with `MultiRadioBackfill.storedChannelKeys` / `computedChannelKeys`. Keys are only stored by `updateSavedChannelKeys`, which computes from what's saved in a throwaway `ModelContext`: the staged channel refresh and the Channels editor call it after their save, and the packet actor's `refreshChannelKeys` saves its ingest first, then calls it. Resetting or removing a radio decides which channels and meshes are shared from saved keys and networks (`savedNetworks`). The backfill drain only reads keys, as saved unless its context holds unsaved work (a backup merge's staging context). Local Mesh Discovery snapshots the home LoRa settings and primary channel as saved, and settings forms (`MetadataConfigForm`) load their values as saved, so neither sends old settings back. The channel list builds one query per row for its preview and unread count, and with one radio reads no stored keys.
- `NodeInfoEntity` keeps its signal, hops and last-heard fields. With one radio observing a node they are written directly, as before. With several, `NodeObservationEntity.applyAggregate` writes the best path (RF over MQTT, fewest hops, most recent) among the observations heard within an hour of the newest, and the latest last-heard. `channel` is a slot number on one radio, so it only comes from the focused radio's observation; requests to a node use `AccessoryManager.channelSlot(toReach:)`.
- Heard on current LoRa (`main` #2575) is per radio: `NodeObservationEntity.heardOnCurrentLora` is the observing radio's answer, from its node database (`recordNodeDBObservation`), set to true when it hears the node over LoRa (`updateAnyPacketFrom`), and cleared for nodes its download leaves out (`markAbsentFromRadio(presentNums:radioNum:)`). `NodeInfoEntity.heardOnCurrentLora` is still written as on `main`, but nothing shows it: with several radios it would mix their answers. Each `RadioSession` tracks its own node database downloads; `AccessoryManager.nodeDatabaseSavedAt` and `radiosAwaitingNodeDatabaseAfterLoRaChange` publish them by radio, and a LoRa change asks the radio that changed. Views read the window's radio's answers through `RadioLoraAnswers`, from a fresh context: the node list, map and contacts through `NodeFilterParameters.unheardOnCurrentLoraNodeNums` (`UnheardOnCurrentLoraRefresh`, on the radio's download and on `heardOnCurrentLoraDidChange`, posted after a save that changed an answer), node detail and the unheard notice directly. The notice's candidates (`UnheardNodesRemoval`) leave out the user's radios and, once another radio has observations, nodes the window's radio hasn't observed. **Delete** follows D-18, on the packet actor once the radio has been asked to drop the node (`MeshPackets.removeUnheardNode`, which saves pending writes first and reads the observations as they are now): a node another radio has observed stays, and only the window's radio's observation goes, with its answer (`NodeObservationEntity.reaggregate` rewrites the node from what's left, as `removeRadioData` does). It stops once the window's radio disconnects.
- A broadcast another local radio already delivered records a reception and skips the packet handlers, so it is stored once.
- A copy a radio couldn't decrypt (it doesn't have that channel) records nothing, so the decoded copy from another radio is still handled.
- Rows from older builds get the new columns from `MultiRadioBackfill`, a resumable job. It runs to the end at launch when messages still wait for it and the store already holds several radios (holding the handshake gate, before the first radio connects), when a radio other than the store's own reports its node number, added alongside or switched to (`backfillBeforeAnotherRadioJoins`, connect Step 3c; the store's radio is `BackfillOwner`, recorded at launch before a switch can move `PreferredRadio`), and after a backup restore, attributed to the restored radio (`drainMultiRadioBackfill`, which yields the actor between chunks). A single-radio store doesn't wait for it at launch; the background maintenance pass picks up anything left (`runMultiRadioMaintenance`). That pass skips the backfill until the once-ever launch key check has run (`channelConversationsKeyCheckDone`, T462): the backfill writes channel keys on messages, and a pass while a long first-launch `StoreUpgrade` holds the launch work back would otherwise key a store from `main` and get it marked for settling. The launch work runs in the launch task once `StoreUpgrade` has finished, holding the handshake gate, taken before it waits, so no connect writes meanwhile (`MeshtasticApp.mergeBackupsAndBackfill`: the channel data upgrade and key check, then the backup merge or the backfill, then `restoreArchivedConversationsIfSeveralRadios`). Readers must cope with nil in those columns until it has run. Its node observations are copied from the node's own fields, so it only makes them while no other radio has observations.
- Backups and recovered stores (T462). A full restore (Backups, `BackupManagement`) takes the handshake gate before the store is cleared (`backupCurrentAndRestoreDatabase(holdingHandshakeGate: true)`, `Connect.swift`) and holds it through the restore, the channel key check and the backfill, so no radio's handshake writes into the store or recycles the ingest actor meanwhile. The check runs again on the restored store (`NodeBackupManager.recheckChannelKeys(using:defaults:)` clears `channelConversationsKeptByKey` and `channelConversationsKeyCheckDone` and runs `upgradeChannelData` on the instance in use), before the backfill writes keys: a store restored from `main` has none and keeps `main`'s behaviour. A restore import that fails is rolled back before anything else can touch the context, with autosave off during it (`NodeBackupManager.importWithoutAutosave`), so none of a backup the user was told wasn't restored is saved; the store is left cleared. Merging a backup brings in a radio the store doesn't know with its channels and, when the store's node for it has none, its LoRa settings (`BackupMerge.mergeRadios`). Recovering the store the app group move left behind (`LegacyStoreRecovery.merge`) keeps each radio's record, channels and LoRa settings when that store holds several of the user's radios (`importRadios`; an earlier build of this branch wrote it), and otherwise takes `main`'s path (`importMyInfo`, `importChannels`; the radio sends its settings again when it connects). So a radio only a backup or a recovered store knows may or may not have LoRa settings: its channel keys are computed from them when they're there and read as saved otherwise. Recovery skips a message the store already has, or one it copied before, by sender and packet id (`StoreMergeIndex.messageKeys`, `MessageEntity.listID`: the `messageKey`, or the key the backfill will give the row), not by packet id alone, so another sender's message with the same id is kept; the backup merge matches on `messageKey`.
- A stand-in for the store (T463): before the first unlock, or when the store couldn't be opened, the session runs on an empty in-memory container and `StoreUpgrade` skips it, as on `main`. So does the launch work on the store, and the store and its backups wait, untouched, for a launch that opens it. What records something about the store for good refuses a stand-in too, checked by container (`PersistenceController.isStandIn`), as the ingest actor stays on one after the first unlock until its next recycle: `mergePendingBackups` (no backup marked merged into memory), `checkStoreForChannelKeysOnce`, the marks in the channel reconcile (`main`'s reconcile alone there) and the join backfill, which would forget `BackfillOwner`. The telemetry node number backfill skips a volatile store, as it skips the one before the first unlock.

### `EventFirmwareEntity` — off-device event branding cache

`EventFirmwareEntity` is a **runtime cache**, not user data. A device only reports *which*
event edition it runs via the `MyNodeInfo.firmwareEdition` proto enum (mapped to the
`FirmwareEditions` Swift enum); the display data for each edition — name, welcome message,
dates, IANA time zone, accent color, links, theme, and the event's own firmware build — lives
off-device at `https://api.meshtastic.org/resource/eventFirmware` (version 2). `MeshtasticAPI`
seeds the cache from the bundled `event_firmware.json` at launch (offline-first) and then
refreshes it from the live endpoint in the background. The `edition` proto-enum name (e.g.
`"DEFCON"`) is the unique join key against the connected device's reported edition. Because it
is a rebuildable cache, a failed/empty refresh is a **no-op** that leaves existing rows intact
(it never wipes the cache). Device-switch clears preserve these global rows, while a full
app-data reset removes them so the bundled seed can rebuild the cache.

Theme colors are stored individually as `themePrimaryColor`, `themeSecondaryColor`, and
`themeAccentColor`, with the authored palette in `themePalette`. Executable firmware URLs are
not stored in this display cache; event OTA uses a separate signed artifact contract. The model
previously had an experimental `firmwareZipUrl` field before V1 shipped; it was removed while
the schema was still unreleased. The model remains in the unreleased **V1** schema, so these
changes required no new `VersionedSchema`/`MigrationStage` (see below).

## Schema Migrations

When you add, rename, or remove properties on a `@Model` type, you must provide a migration. Schema files live in `Meshtastic/Model/Schema/`.

> **Note — V1 is unreleased.** While `MeshtasticSchemaV1` remains the initial, unshipped version, additive `@Model` changes go **directly into V1** rather than a new versioned schema + stage (see the comment in `MeshtasticMigrationPlan.swift`). For example, the air-quality particulate-matter fields on `TelemetryEntity` (`pm10/25/100Standard`, `pm10/25/100Environmental`) were added in place, as were `SecurityConfigEntity.packetSignaturePolicy` and `DeviceMetadataEntity.hasXeddsa` for the packet authenticity policy. Start adding `VersionedSchema` versions and migration stages only once V1 has shipped.

Give an added property a default that matches what an absent value means on the wire, so a row
written before the property existed and a device that never reported it agree. `packetSignaturePolicy`
defaults to `0` because `PACKET_SIGNATURE_POLICY_COMPATIBLE` is the protobuf zero value, so an
unconfigured row is not silently treated as running a stricter receive policy than the radio is.

### Adding a New Schema Version

1. Create `Meshtastic/Model/Schema/MeshtasticSchemaV2.swift` with the updated models:

```swift
enum MeshtasticSchemaV2: VersionedSchema {
    static var versionIdentifier = Schema.Version(2, 0, 0)
    static var models: [any PersistentModel.Type] { ... }
}
```

2. Append `MeshtasticSchemaV2.self` to `MeshtasticMigrationPlan.schemas` (newest last).
3. Add a migration stage to `MeshtasticMigrationPlan.stages`:

```swift
// Lightweight — SwiftData infers additive changes automatically (new optional properties)
static let migrateV1toV2 = MigrationStage.lightweight(
    fromVersion: MeshtasticSchemaV1.self,
    toVersion: MeshtasticSchemaV2.self
)

// Custom — when you need to transform or backfill data
static let migrateV1toV2 = MigrationStage.custom(
    fromVersion: MeshtasticSchemaV1.self,
    toVersion: MeshtasticSchemaV2.self,
    willMigrate: { context in },
    didMigrate: { context in
        // Transform data, populate new fields, etc.
        try context.save()
    }
)
```

4. Update `MeshtasticSchema.current` to point to the new version.

> **Warning — Never delete a `VersionedSchema`.** Migration history must be preserved or the migration plan will fail on devices that skipped intermediate versions.

### Deprecated Properties

When a proto field is deprecated upstream and the app stops using it, **do not remove the corresponding `@Model` property** — deleting a stored property is a schema change that would require a migration, and while V1 is unreleased there is nowhere to migrate from. Instead, retain the property as-is so:

- the SwiftData schema is unchanged, and
- any values already persisted on-device remain readable.

The field simply stops being surfaced in the UI, read, or actively written by app code. Mark it with a doc comment noting the deprecation and the tracking issue. Current examples:

| Model | Property | Notes |
|-------|----------|-------|
| `CannedMessageConfigEntity` | `enabled` | #2021 — no successor; retained for schema/value compatibility, no longer read or written |

## Query Helpers

`QuerySwiftData.swift` contains helper functions for common fetches:

```swift
let node = getNodeInfo(id: nodeNum, context: context)
```

`UpdateSwiftData.swift` contains helpers for upsert patterns:

```swift
upsertNode(packet: packet, context: context)
```

Prefer these helpers over direct queries to keep logic consistent.

## Data Caps

To prevent unbounded database growth, the app enforces per-node caps when inserting new records. Older rows beyond the cap are deleted in the same transaction:

| Relationship | Cap | Behavior |
|-------------|-----|-----------|
| `NodeInfoEntity.positions` | 5 000 | Oldest positions deleted when exceeded |
| `TelemetryEntity` (per `nodeNum`) | 5 000 per metrics type | Oldest telemetry of that type deleted |
| `MessageEntity` (per channel) | 50 000 | Oldest messages in the channel deleted |

These caps are enforced in `UpdateSwiftData.swift` during the upsert path, so they run on every incoming packet without requiring a separate maintenance task.

## Performance Testing — Large Database Seed Harness

`Meshtastic/Persistence/PerformanceSeedData.swift` provides a DEBUG-only harness for seeding thousands of synthetic nodes, telemetry rows, positions, and messages into the simulator store. It is entirely gated by launch-time flags; production builds and unlaunched DEBUG builds are unaffected.

### Triggering the harness

The harness activates when **either** of the following is present at launch:

- The `--meshtastic-perf-seed` launch argument, **or**
- The `MESHTASTIC_PERF_SEED_NODES` environment variable (any non-zero integer value)

When neither is set, `PerformanceSeedData.configuration` returns `nil` and no seed code runs.

### Environment variables

Pass variables to the simulator using the `SIMCTL_CHILD_` prefix (the prefix is stripped before the app sees them):

| Variable | Default | Description |
|----------|---------|-------------|
| `MESHTASTIC_PERF_SEED_NODES` | — | **Required to activate.** Number of nodes to seed (e.g. `5000`). |
| `MESHTASTIC_PERF_TELEMETRY_HISTORY` | `3` | Device + environment metric samples per node. |
| `MESHTASTIC_PERF_LOCAL_STATS_HISTORY` | `MESHTASTIC_PERF_TELEMETRY_HISTORY` | Local stats samples per node, including synthetic noise floor, packet counters, utilization, and node counts. |
| `MESHTASTIC_PERF_POSITION_HISTORY` | `3` | Position history entries per node. |
| `MESHTASTIC_PERF_DIRECT_MESSAGES` | `0` | Direct messages to seed between node 0 and node 1. |
| `MESHTASTIC_PERF_CHANNEL_MESSAGES` | `0` | Channel messages to seed on channel 0. |
| `MESHTASTIC_PERF_RESET_STORE` | `0` | Set to `1`/`true` to clear the store before seeding. |
| `MESHTASTIC_PERF_COMPACT_LIST` | `0` | Set to `1`/`true` to switch the node list to compact density. |
| `MESHTASTIC_PERF_ENABLE_DISCOVERY` | `0` | Set to `1`/`true` to leave BLE discovery enabled (disabled by default for perf runs). |

### Example: seed 5 000 nodes with a clean store

First, find your simulator UDID:

```bash
xcrun simctl list devices booted
```

Then launch with the seed variables:

```bash
SIMCTL_CHILD_MESHTASTIC_PERF_SEED_NODES=5000 \
SIMCTL_CHILD_MESHTASTIC_PERF_RESET_STORE=true \
SIMCTL_CHILD_MESHTASTIC_PERF_COMPACT_LIST=true \
xcrun simctl launch <UDID> gvh.MeshtasticClient
```

### Example: seed local stats for noise-floor chart work

Use a smaller node count and a larger local stats history when tuning the Local Stats Log UI. This keeps the simulator responsive while giving the chart enough variation to show quiet periods, busy periods, and occasional interference spikes.

```bash
SIMCTL_CHILD_MESHTASTIC_PERF_SEED_NODES=20 \
SIMCTL_CHILD_MESHTASTIC_PERF_LOCAL_STATS_HISTORY=168 \
SIMCTL_CHILD_MESHTASTIC_PERF_TELEMETRY_HISTORY=3 \
SIMCTL_CHILD_MESHTASTIC_PERF_POSITION_HISTORY=3 \
SIMCTL_CHILD_MESHTASTIC_PERF_RESET_STORE=true \
SIMCTL_CHILD_MESHTASTIC_PERF_ENABLE_DISCOVERY=0 \
xcrun simctl launch <UDID> gvh.MeshtasticClient \
  --meshtastic-perf-seed \
  --meshtastic-perf-start-local-stats
```

`--meshtastic-perf-start-local-stats` selects seeded node `0x0A000000` and opens its Local Stats Log directly in DEBUG simulator builds.

Add `--meshtastic-perf-local-stats-same-hour` when checking short-range noise-floor chart layout. It keeps local stats samples in the same hour at 5-minute intervals, which makes `1h` axis label clipping easy to reproduce.

On subsequent launches **without** `MESHTASTIC_PERF_RESET_STORE`, the harness detects the existing node count and skips re-seeding, so the app starts at full speed against the already-seeded store.

### What to expect

5 000 nodes (3 device/environment telemetry samples, 3 local stats samples, 3 positions/node) seed in approximately **12 seconds** on an Apple Silicon Mac. The app navigates automatically to the Nodes tab. Typical idle CPU after seeding is under 2%.

> **Tip — Checking seed progress**
> Seed log lines are emitted at `Info` level under the `🗄️ Data` OSLog category. To stream them:
> ```bash
> log stream --predicate 'process == "Meshtastic" AND eventMessage CONTAINS "[PerfSeed]"' --level info
> ```

### Skip-reseed logic

If the store already contains at least as many nodes as `MESHTASTIC_PERF_SEED_NODES` requests, seeding is skipped unless `MESHTASTIC_PERF_RESET_STORE=true` is set. This means you can kill and relaunch the app against the existing large dataset without waiting for a reseed.
