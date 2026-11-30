---
title: Architecture Overview
parent: Developer Guide
nav_order: 1
---

# Architecture Overview

The Meshtastic Apple app targets iOS, iPadOS, and macOS (via Mac Catalyst). It communicates with Meshtastic radios over BLE, TCP/IP, and (on macOS) serial.

## App Entry Point

`Meshtastic/MeshtasticApp.swift` is the `@main` `App` struct. On launch it:

1. Creates `PersistenceController.shared` (SwiftData `ModelContainer`)
2. Instantiates `AppState` (wraps `Router`)
3. Instantiates `AccessoryManager` (BLE/TCP/serial connectivity)
4. Instantiates `AccessoryManager.shared` as an `@EnvironmentObject` for the view hierarchy

`MeshtasticAppDelegate.swift` handles `UIApplicationDelegate` hooks for SiriKit CarPlay messaging intents.

## Router & Navigation

`Router` (`Meshtastic/Router/Router.swift`) is a `@MainActor` `ObservableObject` that owns a `NavigationState` struct. It drives tab selection and deep-link routing.

```
Router
└── NavigationState
    ├── MessagesNavigationState   (tab 0)
    ├── MapNavigationState        (tab 1)
    ├── NodesNavigationState      (tab 2)
    └── SettingsNavigationState   (tab 3)
```

Deep links use the `meshtastic:///` URL scheme. `Router.route(url:)` parses the path and sets the appropriate navigation state. See [Deep Links](deep-links) for the full URL reference.

## AppState and Windows

`AppState` holds what every window shares: the unread badge, the database-reset gate and `windows`, the open windows' routers. It is injected as an `@EnvironmentObject` at the root of each window.

Each window owns its own `Router` and `NodeFilterParameters`, so tabs, detail views and node filters in one window don't move another. Views read them with `@EnvironmentObject var router: Router` and `@EnvironmentObject var filters: NodeFilterParameters`.

| Window | Root view | Owns |
|--------|-----------|------|
| Main window (iPhone, iPad; the Connect window on the Mac) | `MainScene` | Router and filters, held above the database-reset gate so the window keeps its tab across a node switch |
| A radio's window (Mac) | `RadioWindowRoot` | Router and filters for that radio |
| Mesh Map window | `MapWindow` | Router and filters for the map |

`AppState.windows` (`WindowRouters`) is the registry:

- `ContentView` registers its router together with the window's radio. A deep link, a notification tap (`MeshtasticAppDelegate`) and a Control Center control (`MeshScreenOpener.handler`, set in `MeshtasticApp`) go through `windows.route(url:manager:)` to the window of the radio they are about, and on the Mac open that radio's window when it's closed. A link about no radio, or about a radio with no window open on iPhone and iPad, goes to the window the user was last in, then the first. A link that arrives with no window open (a notification tap that launches the app) waits for the first window to open. On the Mac, a connect link with no radio window open goes to the Connect window (`registerConnectWindow`), which asks; one that arrived before it opened is handed to it when it does.
- The window the user was last in is kept by its router, not its radio (`activated(_:)`, from `ContentView` when its scene becomes active; a router registering for the first time counts too; a window's view coming back with the same router after a store reset doesn't). Several iPad windows can show the same radio, all `.firstRadio` with one radio, so of the windows showing a link's radio the one the user was last in takes it, rather than the first to open. A channel message still goes to the first window, in the order they opened, whose radio has the channel (W-05). `router(forRadio:manager:)` picks a window the same way for a notice about one radio, such as a failed telemetry request, which shows in that one window only, with several radios or on the Mac.
- The Mesh Map window registers with `registerPopOnly(_:)`: links don't go there, but it is popped with the rest. The visionOS cinema registers its section routers the same way, and the page stack of its screen panel with `register(stack:)`, removed with `unregisterPopOnly(_:)`: popped with the rest, never routed to.
- Before a node switch or renumber touches the store, `windows.popAllStacks()` drops every window's detail views and leaves each window on its tab.

`AppState.pendingRoute` (`PendingRoute`) is only for the buttons on the visionOS spatial map volume and immersive spaces, which have no window of their own: the active main window claims it (`MainScene`) and comes to the front. Notification taps and Control Center controls no longer use it; they go through `windows.route`.

## AccessoryManager

`AccessoryManager` is the central connectivity manager split across extension files. Up to four radios can be connected at once. Each has a `RadioSession` (`Meshtastic/Accessory/Radio Session/`) holding everything that belongs to that connection, and every radio runs the same connect steps and packet handling. The first radio connected is `activeConnection`; the others are in `additionalRadios`. There is no focused radio: each window works with its own radio (D-19), and when the first radio drops none of the others takes its place. See [Transport Layer › Several Radios at Once](transport.md) for the details.

| File | Responsibility |
|------|---------------|
| `AccessoryManager+Discovery.swift` | BLE scanning, device discovery |
| `AccessoryManager+Connect.swift` | The connect steps every radio runs, reconnect logic |
| `AccessoryManager+AdditionalRadios.swift` | Radios connected alongside the first one: events, disconnect, reconnect, remembered radios |
| `AccessoryManager+RadioAttention.swift` | A locked or outdated radio that its window isn't showing: the prompt naming it |
| `AccessoryManager+RadioRemoval.swift` | Resetting or removing one of several radios: it leaves while the others stay (D-18) |
| `AccessoryManager+RadioChoice.swift` | Sending, and admin messages, through a chosen radio |
| `AccessoryManager+ServiceRadios.swift` | The radio TAK, CarPlay & Siri and the Watch use |
| `AccessoryManager+ToRadio.swift` | Packets sent to the radio |
| `AccessoryManager+FromRadio.swift` | Packets received from the radio |
| `AccessoryManager+Position.swift` | GPS position sharing, to every connected radio |
| `AccessoryManager+MQTT.swift`, `+RadioMQTT.swift` | Each radio's MQTT client proxy |
| `AccessoryManager+TAK.swift` | TAK/CoT integration |

Transport protocols are in `Meshtastic/Accessory/Transports/`. `PreferredRadio` is the radio reconnected at launch.

## Persistence

SwiftData is the sole persistence layer. `PersistenceController.shared` owns the `ModelContainer`. Views use `@Environment(\.modelContext)` or `@Query`. Background writes use the `MeshPackets` `@ModelActor`.

Model types are defined with `@Model` in `Meshtastic/Model/`. Schema evolution uses `VersionedSchema` and `SchemaMigrationPlan` in `MeshtasticSchema.swift`.

`EventFirmwareEntity` is a global, rebuildable display cache seeded from the app bundle and
refreshed from the event-firmware API. It persists event identity, lifecycle text, links, and
theme values, including primary, secondary, and accent colors. Per-device database clears
preserve it; a full app-data reset removes it. Executable OTA artifact URLs are deliberately
outside this model and require the separate signed event OTA contract.

## Services

Application services that are not tied to radio connectivity live in `Meshtastic/Services/`.

| File | Responsibility |
|------|---------------|
| `DocTranslationService.swift` | On-device documentation translation using the Apple Translation framework (primary) with FoundationModels fallback. Translates bundled English markdown source files, caches translated `.md`, converts to HTML via `MarkdownConverter`, and triggers auto-upload after prefetch. iOS 26+. |
| `TranslationCache.swift` | File-based cache for translated `.md` content stored in Application Support. Tracks content hashes for staleness detection and enforces a 50 MB per-language LRU eviction policy. |
| `MarkdownConverter.swift` | GFM-compatible markdown→HTML converter. Supports headings, paragraphs, lists, code fences, inline code, tables, links, images, HTML passthrough (`<picture>`, `<img>`), blockquote callouts (tip/warning), bold, italic, strikethrough, horizontal rules, and `.md` → `.html` link rewriting. Strips YAML front matter and Jekyll inline attributes. |
| `DocsTranslationUploader.swift` | Automatically commits translated `.md` files to `meshtastic/translations` repo after background prefetch completes. Performs read-only checks against `meshtastic/meshtastic` and `meshtastic/translations` (no auth), then commits via GitHub Contents API using a fine-grained PAT from `Secrets.json`. Per-file tracking enables retry of failed uploads. |
| `CommunityTranslationFetcher.swift` | Downloads existing community translations from the GitHub Pages CDN feed (`index.json`) before falling back to on-device translation. Fetches `nav-labels.json` and `search-index.json` for translated UI strings and search keywords. Builds a pre-rendered translated folder so `DocBundle` can load translated pages directly. |

## Protobufs

The `MeshtasticProtobufs` Swift Package (`MeshtasticProtobufs/Package.swift`) wraps protobuf-generated Swift sources. Regenerate with `./scripts/gen_protos.sh` after updating the `protobufs/` submodule.
