---
title: CarPlay
parent: User Guide
nav_order: 14
---

# CarPlay

The app supports Apple CarPlay for **hands-free mesh messaging** while driving. The CarPlay interface integrates with the iOS messaging system and Siri so that users can send and receive Meshtastic messages without looking at their phone.

## Requirements

- iPhone running iOS 18 or later
- A supported CarPlay head unit or the CarPlay Simulator in Xcode
- A Meshtastic device connected via Bluetooth, TCP, or serial
- Siri enabled — the app requests Siri authorization during onboarding and again on subsequent launches

## Interface

The CarPlay screen presents a **two-tab interface**:

| Tab | Description |
|-----|-------------|
| **Channels** | Lists all active mesh channels |
| **Direct Messages** | Lists recent and favorite contacts |

When no Meshtastic device is connected, both tabs show a **"Not Connected"** status item with a prompt to open the Meshtastic app.

### Channels Tab

Each channel row shows:
- The channel name (or "Primary Channel" for index 0)
- An unread message badge when there are unread messages
- "Primary" or "Ch N" as detail text

Tapping a channel row starts a Siri compose session for that channel.

### Direct Messages Tab

The Direct Messages tab is divided into two sections:

- **Favorites** — Nodes marked as favorites, sorted by last heard
- **Recent** — All other messageable contacts with history, sorted by last heard (capped at 24 entries)

Each contact row shows:
- Contact name and a person icon
- Unread message count when applicable
- Time since last heard (e.g., "Just now", "5m ago", "2h ago", "3d ago")

## Siri Voice Commands

Use these Siri voice commands in CarPlay to interact with Meshtastic:

| Voice Command | Example Phrase | Description |
|---|---|---|
| Send Message | "Send a message on Meshtastic" | Composes and sends a text message to a contact or channel |
| Search Messages | "Search Meshtastic messages" | Searches message history |
| Mark as Read | "Mark Meshtastic message as read" | Marks a conversation as read |

With more than one radio, CarPlay and Siri use the radio chosen for them in [Settings › App Settings](settings.md#tak-carplay--siri-and-apple-watch). The app asks you to choose when you add a second radio, and the **Set the Radio for Siri and CarPlay** shortcut changes it. A reply to a message Siri read out goes through the radio the message came in on, on that radio's channel, and a channel is announced by its name. CarPlay's lists count only the chosen radio's messages. The **Send a Direct Message** and **Send a Group Message** shortcuts also take an optional radio, picked by name. A shortcut fails rather than sending from another radio when the radio it names, or with none named the chosen radio, isn't connected.

> **Warning — Message Limits:**
> Messages are limited to **200 bytes** (UTF-8). Siri will not send messages that exceed this limit. Only a **single recipient** per message is supported — no group direct messages. Emoji-only messages and admin messages are excluded from CarPlay.

## Incoming Message Announcements

When CarPlay is connected and **Announce Notifications** is enabled in iOS Settings → Siri, Siri reads incoming Meshtastic messages aloud. Only non-emoji, non-admin text messages trigger announcements.

Up to 50 unread messages that arrived before the CarPlay session started are donated to Siri at connection time so they can be read back on demand.

After Siri reads messages aloud, they are automatically marked as read so they no longer appear as unread in the app or in future CarPlay sessions.

## Live Activity

When a Meshtastic device connects during a CarPlay session and no Live Activity is running, a **mesh status Live Activity** starts automatically (iOS only, not available on macOS). It shows the connection, nodes online, unread messages and the radio's battery. On iOS 26 it appears on the CarPlay Dashboard as well as the Lock Screen and Dynamic Island.

With more than one radio, it shows the radio chosen for CarPlay and Siri, starts when that radio connects, and waits while none is chosen. The connection, nodes online and battery are that radio's. The unread count is the app's, which with several radios connected counts every radio's messages. Disconnecting or removing that radio ends it. Choosing another radio for CarPlay and Siri during the drive ends it too, and a new one starts for the radio you chose, right away if it's connected or once it connects; a Live Activity you started yourself is left as it is. Other Live Activities, and the widgets, show the radio that connected first (see [Managing Multiple Radios](bluetooth.md#managing-multiple-radios)).

When CarPlay disconnects, the Live Activity it started ends. A Live Activity you started yourself — mesh status or tracking a node — keeps running. See [Live Activity](bluetooth.md#live-activity).

> **Tip —** For implementation details and component architecture, see the [CarPlay Developer Guide](../developer/carplay.md).

