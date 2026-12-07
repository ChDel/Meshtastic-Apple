---
title: Bluetooth Device Connection
parent: User Guide
nav_order: 2
---

# Bluetooth Device Connection

The Meshtastic app connects to your radio over Bluetooth Low Energy (BLE). You can keep up to four radios connected at once and switch between them without re-pairing.

## Connecting a Radio

1. Power on your Meshtastic radio.
2. Open the app and tap the **Connect** tab.
3. The app scans for nearby devices automatically when you are not connected.
4. Tap your device name in the list to connect.

The app remembers your preferred device and reconnects automatically when the radio is in range.

The first time a radio connects with no LoRa region set, the radio setup flow opens (region, preset and name, and on firmware 2.8 status and nearby meshes). With several radios, it opens in the window showing that radio: on iPhone and iPad when the window shows it, and on the Mac in the radio's own window. On iPhone and iPad it waits its turn: while the **Choose Radios** sheet, another radio's prompt or passphrase sheet, or anything else is open, it opens once they have closed. **Set Up Radio** on the Connect screen opens it again any time, and reads **Edit Radio Settings** once the radio has a region; see [Getting Started](getting-started.md#step-3-set-up-your-radio).

## Connecting from a QR Code or NFC Tag

Some radios show a connect code on their screen, and provisioning tools print one on a label. Scan it with the Camera app, or read an NFC tag with **Settings → Tools → Scan NFC Tag**, and the app asks **Connect to this device?** with the radio's address. Nothing happens until you tap **Connect**, and **Cancel** leaves your current connection alone.

- **Bluetooth radio:** iOS doesn't let apps pick a radio by its Bluetooth address, so the Connect screen opens and you tap the radio in the list. If the code has a pairing PIN, the prompt shows it and the app copies it when you tap **Connect**; paste it when iOS asks to pair. The copied PIN stays on this device and clears after five minutes.
- **Network radio:** the app connects to it over TCP, the same as a manual connection.

A code with an address the app can't read opens the Connect screen without connecting. A code scanned before you finish first-time setup waits until setup is done. On the Mac, the radio window you used last asks, or the Connect window when no radio's window is open.

## Disconnecting a Radio

Swipe left on a connected radio in the Connect view and tap **Disconnect**. The radio continues operating on the mesh — it just stops syncing with the app.

With other radios connected, they stay connected, and the radio you disconnected isn't reconnected automatically.

## Powering Off a Radio

Long press a connected radio row and choose **Power Off** to shut the radio down completely. Unlike **Disconnect** — which only stops the app from syncing — Power Off turns the radio off entirely, and you must physically power it back on to use it again.

Because that is hard to undo on a roof, tower, or other remote node, the app asks you to confirm before sending the shutdown, so an accidental tap (or a misplaced finger) won't power the device off.

## Live Activity

A Live Activity keeps the mesh on your Lock Screen and in the Dynamic Island. It shows one of two things, chosen when you start it:

- **Mesh status** — the connection, nodes online, unread messages and the radio's battery.
- **One node** — its battery, signal, when it was last heard and how far away it is.

Tap **Widgets** on the Connect screen while a radio is connected (with several radios, the radio that connected first), choose what to show (for a node, tap **Node** and pick it from the list; favorites come first), and tap **Start Live Activity**. You can also open a node and choose **Track in Live Activity**.

Only one runs at a time; starting the other kind switches it. Stop it from the same **Widgets** sheet, or from the node's detail screen.

If the radio's link drops, the Live Activity shows **Disconnected** and picks up again when the app reconnects. Disconnecting the radio yourself, or switching to a different radio, ends it. iOS stops updating a Live Activity after 8 hours, and the Connect screen shows when that will be.

On iOS 18 and later, a running Live Activity also appears in the Smart Stack on a paired Apple Watch, and on iOS 26 on the CarPlay Dashboard.

### Widgets and controls

The same **Widgets** sheet lists the Meshtastic Home Screen and Lock Screen widgets (Mesh Status, Node Tracker, Telemetry, Messages, Node Map and Trace Route) and the Control Center controls, and shows which ones are on your screens. iOS doesn't let an app place a widget or a control, so the sheet gives the steps. On the Home Screen, touch and hold an empty spot, tap **Edit**, then **Add Widget**, and search for Meshtastic. On the Lock Screen, touch and hold it, tap **Customize**, then **Lock Screen**, tap the widget area and choose Meshtastic.

Every widget has settings. On the Home Screen, touch and hold it and choose **Edit Widget**. On the Lock Screen, touch and hold it, tap **Customize**, then **Lock Screen**, and tap the widget.

Tapping a widget that shows a node opens that node's details. If the node has since been removed from the app, it opens the node list instead.

- **Mesh Status**: **Readings** picks what the small size shows and in what order, up to six of nodes online, battery, channel utilization, airtime, unread messages, uptime, and packets sent, received and relayed, and duplicates.
- **Node Tracker**: the node, and on the small size **Readings Shown**, 2, 3, 6 or 8 of the node's telemetry readings under its battery and signal.
- **Messages**: **Show** picks all messages, direct messages or one channel, and **Unread Only** leaves out what you've read.
- **Node Map**: **Nodes** picks all nodes, online nodes or favorites (your radio is always on the map), and on the small size **Show Labels** turns the counts over the map off.
- **Trace Route**: **Minimum Hops** shows the newest trace route with at least that many hops, or the newest of any length.

The small Node Map and Trace Route widgets draw the map across the whole widget, with their labels along the top.

A Node Tracker widget keeps showing the node it's set to, however long ago the node was heard. If that node is deleted, or you switch to a radio that doesn't have it, the widget keeps its name and says it's no longer in your node list; edit the widget, as above, to choose another node, or it fills in again when the node is next heard. Deleting a node that's on a Node Tracker widget says so in the confirmation.

A Telemetry widget shows one node's sensor readings, using the same tiles as the node's details: environment readings such as temperature, humidity and pressure, air quality (PM1.0, PM2.5, PM10 and CO2) and power channels, named with the node's channel labels. It shows every reading the node reports. Touch and hold it and choose **Edit Widget** to pick the node (only nodes that have sent these readings are listed, your connected radio first), and add any readings you don't want to **Hidden Readings**. On the small size, **Readings Shown** picks 2, 3, 6 or 12 readings; more fit on a screen that draws widgets larger, like a home view. The medium size shows the first four, and the large size four at a time: when there are more, tap the page button in its corner to see the rest. The extra large portrait size (iOS 27 and Apple Vision Pro) fits up to six readings to the whole widget and pages beyond that, and on Apple Vision Pro the extra large size shows eight at a time. A reading the node no longer sends shows a dash, and when the newest reading is more than two hours old, the line under the tiles turns orange and says so; the small size shows that line only then, giving its room to the tiles. Tap the widget to open the node's Environment Metrics Log.

## Managing Multiple Radios

You can connect up to four radios at once, over Bluetooth, TCP, or serial in any mix. All of them share one database: every message, node, and position they hear is stored once, and the app remembers which radio heard what.

Each window works with one radio, as if it were its own copy of the app. That radio is the one at the top of the window's Connect tab, the one whose settings you see and change, and the one its messages go through. A channel your radios share shows the same history in every window; direct messages belong to the radio that sent or received them. With **Share Location** on, every connected radio gets your phone's position, and each radio with MQTT **Proxy to Client** on gets its own MQTT connection (see [MQTT](mqtt.md)).

- **iPhone and iPad:** the window shows one radio at a time. The other connected radios keep receiving in the background and are listed under **Also Connected**, with their battery, Bluetooth signal and unread direct messages. In a conversation on a channel several of your radios share, **Via** sends through another of them (see [Messages](messages.md)).
- **Mac:** each radio has its own window, so your radios can sit side by side. Closing a radio's window only hides it: the radio stays connected, and the **Window** menu, the **Radios** menu or the Connect window brings it back. With every window closed, clicking Meshtastic in the Dock opens the radio window you closed last. A radio keeps its one window however it's connected: unplug its USB cable and connect it over Bluetooth, say, and its window shows it connected again and comes to the front, rather than a second window opening. Plug another radio into the same USB port and it gets a window of its own; the first radio's window keeps showing that radio. A firmware update that gives the radio a new node number doesn't change its window either.

![A radio listed under Also Connected](../assets/screenshots/additionalRadioRow_connected.png)

Radios connect one at a time: while one downloads its settings and node list, another waits its turn, so connecting several at once takes a little longer than one.

A few things show only the radio that connected first: the Home Screen and Lock Screen widgets, the Live Activity, **Device Screen**, and the [Hardware Showcase](showcase.md) and [Cinema](cinema.md) on Apple Vision Pro. The Live Activity that CarPlay starts shows the radio chosen for CarPlay instead (see [CarPlay](carplay.md#live-activity)).

### Adding a Radio

While a radio is connected, the Connect tab lists nearby radios and your saved manual connections under **Add a Radio**. Tap one to connect it, or use **Manual** in the section header to enter a TCP radio's address. Adding a radio never disconnects another: the new radio connects alongside the ones you have. On iPhone and iPad the window then shows the new radio. On the Mac it opens in its own window, and **Radios › Add Radio…** (⇧⌘N) opens the Connect window to add one. With four radios connected, the section says so; disconnect one to add another.

### Showing Another Radio

On iPhone and iPad, the window switches between your connected radios. Switching never disconnects anything. When you open the app, the window goes back to the radio it showed last as soon as that radio connects; until then it shows the first radio to connect, unless you pick one yourself.

> **Tip — Show another radio**
> In **Also Connected**, tap the **⋯** button next to a radio and choose **Show This Radio**. The window switches to it, and the radio it showed before moves to **Also Connected**. Both keep receiving.

With more than one radio connected, the radio indicator at the top of each screen shows **+1**, **+2** or **+3** for the other radios. Tap it to see them all and show a different one. On the Mac, **Show This Radio** and the indicator open that radio's own window instead.

Some radios need you before they can be used, whether the window shows them or not. They stay connected, and the app asks about them by name:

- **A locked radio** (lock-down firmware) needs its passphrase. A radio with a passphrase the app has saved is unlocked on its own. Otherwise the app says the radio is locked; **Unlock** opens a passphrase sheet for that radio, and the window keeps showing the radio it was showing. The passphrase is saved for the radio once it unlocks. Its row under **Also Connected** says **Locked** until then.
- **A radio on firmware the app no longer supports** needs an update. **Update** shows it in the window, with the firmware update screen. Its row says **Needs a firmware update** until then.

With more than one radio connected, the passphrase sheet and the update screen show the name of the radio they're for. On the Mac, each radio's own window shows them.

### Reconnecting

Every radio you've connected is remembered. If it drops out of range or restarts, the app reconnects it as soon as it sees it again, and its window keeps showing it meanwhile. The app remembers every way you've connected each radio, over Bluetooth, USB and the network, and reconnects it whichever way it sees it first, with a single radio too: a radio you plugged in by USB comes back over Bluetooth once you unplug it, when it's in range. If the app doesn't know how your radio connects over Bluetooth, it recognises it by the name it shows there, its short name and the last four characters of its ID (for example GoDP_8e70), connects it, and remembers it from then on. On a USB port, the app connects on its own only the radio you used there, or another of your radios you haven't disconnected, which connects as itself. Anything else plugged into that port is left alone: a radio you disconnected, someone else's radio, or a device that isn't a radio. The app then doesn't try that port again until you unplug it and plug it back in, which it notices even if it wasn't looking for radios at the time. The same goes for your own radio if it doesn't answer in time, for example while another app has the port open. Picking the port from the radios the app finds still connects whatever radio is there. On iPhone and iPad, when the radio the app connected first drops and isn't back within a minute, the window shows another connected radio until it is, if you haven't picked one. When you open the app, all of your radios reconnect as the app sees them, each on its own: no radio waits for another, and whichever connects first simply connects first. Radios connect one after another, a few seconds each, as the app sets each one up in turn.

Choosing **Disconnect** on a radio stops this until you press **Connect** on it again, also after you quit and reopen the app, with a single radio too.

On iPhone and iPad, the app stops looking for radios when it goes to the background. While it's there, it looks only for a radio that drops out then. It looks for your other radios again when you return to the app, and a radio it found while it was away shows up then. On the Mac, a radio the app finds while its windows are hidden shows up right away.

If iOS closes the app in the background while Bluetooth radios are connected, it relaunches the app when one of them has something to send. The app reconnects your radios, and the window keeps the radio it was showing. A radio the app doesn't bring back within a few minutes is let go, so it's free for another connection.

### Disconnecting a Radio

**Disconnect** disconnects only that radio, and it isn't reconnected until you connect it again. With more than one radio, its window stays on it: the Connect tab shows the radio, with **Connect** and **Remove**, until you pick another radio. On iPhone and iPad with a single radio, the Connect tab shows **No device connected** and the radios nearby, as before.

A radio that isn't connected says what's happening to it:

- **Connecting…** while the app is connecting it, with the attempt number when it tries again. **Disconnect** stops it.
- **Not seen yet** while the app waits to see it nearby, any way you've connected it, to reconnect it.
- **Couldn't connect**, with the reason, when its last connect failed. The app tries again when it sees the radio.
- **Not connected** when you disconnected it, or when automatic connecting is turned off.

**Connect** connects the radio now, over Bluetooth or the network, also another way than it was connected before. It uses any way the app sees the radio now, usually the way you last connected it first, then Bluetooth and the network. A USB port you plugged it into at another time is used only when the app sees the radio no other way. **Connect** connects only that radio: if another radio answers on a USB port or at a saved address, it isn't connected, and the row says why. A USB port where another radio or nothing answers is then left alone until you unplug it and plug it back in, so pressing **Connect** again uses another way, such as Bluetooth. A radio you've connected over Bluetooth that the app hasn't seen yet is connected by the identifier your device knows it by, as soon as it's in range, for up to 20 seconds, also when you've connected it over USB or the network since. A radio last connected at a saved manual connection is connected at that address. A radio never connected over Bluetooth, last connected over USB or found on the network, needs to be seen first; until then **Connect** isn't available.

On the Mac, the radio's window stays open after **Disconnect**. The Connect window lists **Your Radios**, connected or not, each with **Open**, and the **Radios** menu lists them too. macOS reopens the radio windows that were open when you quit.

### Resetting or Removing a Radio

With one radio, **Reset NodeDB** and **Factory Reset** (in the radio's **Device** settings) clear the app's data as they always have. After a factory reset that also clears the radio's Bluetooth bonds, the radio no longer counts as one of your radios, and on the Mac its window closes; connect it again to add it back. When the app holds more than one radio's data, a reset only affects the radio you reset:

- Only that radio disconnects, and your other radios stay connected. A reset radio restarts and reconnects on its own, except after a factory reset that also clears its Bluetooth bonds.
- Nodes stay when another of your radios is on the same mesh: the same region, the same preset (or bandwidth, spreading factor and coding rate) and the same frequency. When the reset radio is on a mesh of its own, the nodes only it heard are removed, keeping favorites if you chose to preserve them.
- The app asks whether to delete the radio's messages too. If you do, its direct messages are deleted, and so are its messages on channels none of your other radios has. A channel another radio has keeps all its messages.

**Remove Radio** takes a radio out of the app without resetting it. You'll find it:

- On the Connect tab: in the menu of the connected radio at the top (touch and hold it, or right-click on the Mac), and in the **⋯** menu of a radio under **Also Connected**, next to **Disconnect**.
- On a radio that isn't connected, as **Remove**.
- On the Mac, in the Connect window's **Your Radios**, and in the **Radios** menu for the radio of the window in front.
- In the radio's **Device** settings, as **Remove This Radio**.

It isn't offered while the radio is still connecting. The app asks first. The radio disconnects and isn't reconnected, its window closes, and it no longer counts as one of your radios. On the Mac, if that was the last window open, the Connect window opens in its place. While the app holds another radio's data, the removed radio's data is removed as for a reset with its messages deleted, and favorites are kept. Its messages on channels another of your radios has are kept, and move to that radio's channel. When the app holds no other radio's data, removing a radio erases all app data, as **Clear App Data** in App Settings does: messages, nodes, favorites, saved routes and backups. Your app settings are kept. The radio itself isn't changed: connect it again to add it back.

> **Warning — Removing deletes data**
> Removing a radio deletes its direct messages and anything only it heard. This can't be undone.

A radio that isn't connected (one that stopped working, one you gave away, or one only known from an earlier version's backup) can also be removed from **Settings › App Settings › Your Radios**, which lists the radios the app knows that aren't connected or connecting now.

### Switching Radios

Switching the radio a window shows never disconnects a radio, and adding one never replaces another; disconnecting is always its own action. The database stays as it is, so every radio's messages and nodes remain in the app. When a radio finishes its initial config handshake with no other radio connected, the app first reapplies the bundled Meshtastic hardware catalog that ships with the app, then refreshes the same catalog from the Meshtastic API in the background so hardware names, images, and firmware-target metadata stay current.

If you connect to the same radio another way, such as by its IP address instead of its hostname, the app keeps its messages and nodes as they are, and the radio keeps its window.

> **Warning — Restoring a backup**
> Restoring a backup from **Settings › Backups** replaces the whole database, so all your radios disconnect first.

Earlier versions kept each radio's messages and nodes in a separate backup and swapped them in when you switched radios. The first time you open this version, those backups are merged into the one database, so every radio's history is there at once. Anything already in the database is kept as it is; only messages, nodes and history it doesn't have are added. A backup of a radio the database already holds isn't merged, so messages you deleted don't come back. The backup files themselves aren't changed or deleted. A backup that can't be merged after three launches is left alone; you can still restore it from **Settings › Backups**.

## BLE Signal Strength

The app displays the Bluetooth signal strength of nearby devices during scanning:

![BLE Signal Strength](../assets/screenshots/bleSignalStrength.png)

## Connection Status Icons

| Icon | Meaning |
|------|---------|
| ![BLE connected](../assets/screenshots/btConnected.png) | Connected via BLE |
| ![Reconnecting](../assets/screenshots/btReconnecting.png) | Reconnecting / retrying |
| ![TCP connected](../assets/screenshots/tcpConnected.png) | Connected via TCP/IP |
| ![Serial connected](../assets/screenshots/serialConnected.png) | Connected via serial (macOS) |

## Troubleshooting

**Radio not appearing in the list**
- Ensure Bluetooth is enabled in iOS Settings → Bluetooth. If Bluetooth is off, the Connect tab's Available Radios section shows a "Bluetooth is off" row — tap it to jump straight to Settings.

  ![Bluetooth is off row](../assets/screenshots/bluetoothOff.png)
- Move within 10 meters of the radio.
- Restart the radio.
- The app continuously listens for BLE advertisements — nearby radios should appear within a few seconds. If a device disappears from the list, it will reappear automatically when next heard.

**Connection drops repeatedly**
- Check battery level on the radio.
- Try forgetting the device in iOS Settings → Bluetooth and reconnecting.

**App asks for Bluetooth permission**
- Grant permission in iOS Settings → Privacy & Security → Bluetooth → Meshtastic.

**Apple Vision Pro: pairing stops where the PIN would go**
- visionOS can't enter a Bluetooth PIN, so a radio set to a Random or Fixed PIN can't pair with the headset. The Connect screen says so when it happens.
- Set the radio's Bluetooth pairing mode to **No PIN (Just Works)** from another device (Settings → Bluetooth in the app on an iPhone, iPad or Mac), then connect again.

---

{: .tip }
> **Tip — Connected Radio**
> Swipe left to disconnect. Long press for more options, such as powering off the radio (you'll be asked to confirm).
