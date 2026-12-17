# WanderPort

Move your iPhone's location from the iPhone itself. **Teleport** to any spot, or **drive** or **walk** a real route at realistic speeds. No jailbreak, no subscription, no ads, and no computer needed once it's set up.

Built for **iOS 16** (tested on an iPhone 8 with iOS 16.7). The layout is sized for 4.7" phones (iPhone 8 / SE) and works on larger ones.

<p align="center">
  <img src="docs/screenshots/teleport.png" width="200" alt="Teleport to a pin">
  <img src="docs/screenshots/route.png" width="200" alt="Planning a drive">
  <img src="docs/screenshots/driving.png" width="200" alt="Driving a route">
</p>
<p align="center">
  <img src="docs/screenshots/favourites.png" width="200" alt="Favourite places and routes">
  <img src="docs/screenshots/settings.png" width="200" alt="Settings">
  <img src="docs/screenshots/driving-dark.png" width="200" alt="Driving in dark mode">
</p>

<sub>Screenshots are taken automatically in the iOS Simulator with demo data (London landmarks) whenever the screens change.</sub>

## Features

### Teleport
- Long‑press the map, search for a place, or paste `lat, lon`, then tap **Teleport**. Every app on the phone sees the new location.
- **Natural drift**: the location mostly stays exactly on the pin. Every few minutes, at random, it wanders a few metres and settles back, the way real GPS does.
- **Stop** in the *Virtual location* pill brings back your real GPS.

### Routes
- **Drive** or **walk** along real streets (Apple Maps directions), with optional stops along the way.
- **Real speed limits** while driving. Limits come from OpenStreetMap where roads are tagged. Where they aren't, the country's default limits apply: built‑up areas, rural roads, expressways and motorways for 30+ countries. Built‑up areas are detected from how often side streets join the road.
- **Realistic driving**: smooth acceleration and braking, slowing for corners based on how tight they are, and small speed changes so it never looks robotic.
- **Traffic lights**: stops at some real traffic signals, with a green **Skip** button while you wait at a red light.
- Or set a fixed speed: driving 1–150 km/h, walking 1–20 km/h (1–12 mph).
- A live countdown: distance left, time left, current speed and arrival time.
- **Pause**, **Resume** and **Finish** while a route plays. Finish ends the route early and keeps you where you are.
- Keeps going in the background, and pauses by itself if the connection drops.

### Favourites
- Save places and routes with ★.
- Start any favourite place as a **Drive**, **Walk** or **Teleport** in one tap, and replay saved routes with their own settings.

### Map
- Locate button zooms in close on where the phone is (virtual or real).
- Compass button switches between north‑up and turning with the phone.
- The map keeps the important point visible between the top buttons and the bottom panel as the panel changes size.
- Short notifications for what just happened: *Location set*, *Driving started*, *Arrived*, *Paused*, *Real GPS restored* and others.

### Settings
- **Preferences**: light, dark or system appearance; km/h or mph; kilometres or miles; what happens to a virtual location when WanderPort is closed.
- **Setup**: LocalDevVPN, pairing file (add, replace, remove), connection status, reconnect and disconnect, device address.
- **Signing**: how long WanderPort stays signed, your Apple ID, and *Refresh signing now*.
- **Advanced**: the log, with export and copy.

### Keeps itself signed
Apps signed with a free Apple ID stop opening after 7 days. With your Apple ID saved, WanderPort renews its own signing after 6.5 days whenever it runs, with nothing reinstalled. It only notifies you if renewing fails.

### WanderPort PC (Windows)
A small step‑by‑step Windows app that replaces sideloading tools: connect the iPhone over USB, pair, sign in with your Apple ID, and it installs the newest WanderPort from this repository. It then hands WanderPort its pairing file and Apple ID, so there's nothing to copy by hand.

- **One verification code, on the PC.** Apple's code is asked for on the Apple ID step. WanderPort gets that verified sign‑in along with your Apple ID, so renewing its signing on the iPhone never asks for a code.
- **Update checks.** When it opens, WanderPort PC checks GitHub for a newer version of itself (*Update and restart*) and compares the WanderPort on your iPhone with the newest build (*Update WanderPort*, which keeps your settings and favourites).

## What you need

- An iPhone on iOS 16 with **Developer Mode** on (Settings → Privacy & Security → Developer Mode).
- **LocalDevVPN** from the App Store.
- An Apple ID (a free one works).
- A Windows PC with **Apple Devices** (Microsoft Store) or iTunes, for the first install and pairing.

## Install

### With WanderPort PC (recommended)

1. Download **WanderPortPC.exe** from the [`pc` release](../../releases/tag/pc) and run it.
2. Follow the screens: **Connect** (USB cable, unlock the iPhone, tap Trust) → **Pair** → **Apple ID** (enter the verification code Apple sends, if asked) → **Install**.
3. On the iPhone, if asked: trust your Apple ID under Settings → General → VPN & Device Management.

WanderPort PC always installs the newest build, and keeps itself up to date. It never saves your password. Its sign‑in identity (the "computer" Apple remembers after the code) and signing files are kept under `%APPDATA%\WanderPortPC`; WanderPort on the iPhone gets a copy of the identity, so Apple treats its sign‑ins as coming from the same, already verified, computer.

### With another sideloader

Download `WanderPort.ipa` from the [`latest` release](../../releases/tag/latest) and install it with iLoader or a similar tool. Then add your pairing file in WanderPort (Settings → Setup). You can open it in WanderPort from Files, Mail or AirDrop, or drop it into *Files → On My iPhone → WanderPort*.

### LocalDevVPN settings

On iOS 16, set LocalDevVPN's **Tunnel IP** to `10.7.1.1/32` and **Device IP** to `10.7.0.0/24`, then tap Connect. With Device IP `10.7.0.1/32`, iOS sends `10.7.0.1` out over Wi‑Fi (it treats it as the VPN server's address) and nothing answers.

## Using it

1. Turn on LocalDevVPN, then open WanderPort. The status pill turns green: *Connected · iOS 16.x*.
2. **Teleport**: long‑press the map, tap **Teleport**. Tap **Stop** in the *Virtual location* pill to get your real GPS back.
3. **Route**: switch to *Route*, choose a destination, pick Drive or Walk, turn **Limits** and **Lights** on or off, then tap **Start**.

## How speed limits work

OpenStreetMap stores posted limits on roads as `maxspeed` tags (for example `50`, `30 mph` or `LV:urban`). When a drive starts, WanderPort asks the public Overpass API for the roads and traffic signals along the route, splitting long trips into pieces.

The public servers are often busy: the main one can turn queries away or take 30–40 seconds to answer. So the drive doesn't wait. It starts straight away at estimated speeds, and switches to the real limits and traffic lights as soon as the data arrives ("Speed limits loaded"). Meanwhile WanderPort keeps trying the servers, waiting longer between rounds, for a couple of minutes.

Road data is kept on the phone for 30 days, so a route you drive again has its limits from the start.

Each part of the route is matched to the road it runs along, in the direction of travel. Roads without a tag get the country's default for that kind of road. Inside built‑up areas that's the urban limit, which on many roads is the only limit there is.

If no road data can be loaded at all, the drive keeps a cruising speed based on Apple's own estimate for the trip, and WanderPort tells you ("Speed limits unavailable, using estimates").

## How it works

1. **LocalDevVPN** makes the iPhone reachable from itself at `10.7.0.1`. Only that address goes through it; your internet traffic doesn't.
2. With the **pairing file**, WanderPort talks to the phone's own `lockdownd`, the same service Xcode or a desktop tool uses over Wi‑Fi.
3. After a reboot, the first connect mounts the iOS 16 **developer image**. WanderPort downloads it once (about 7 MB). It then sends coordinates to Apple's `com.apple.dt.simulatelocation` service. Every app sees them until you tap Stop or restart the phone.

## Building

iOS apps must be compiled on macOS, so GitHub Actions does it. Every push to `main` builds an unsigned `WanderPort.ipa` and publishes it to the [`latest` release](../../releases/tag/latest), and also as a permanent `v1.x-buildN` release. When the screens change, the same workflow also builds for the Simulator and refreshes the screenshots above. Changes under `PC/` build `WanderPortPC.exe` instead, published to the [`pc` release](../../releases/tag/pc).

If a build fails, the log is published as the `ci-log` release (`ci-log-pc` for the Windows app).

## Troubleshooting

| Symptom | Fix |
|---|---|
| “Create device connection failed”, or timeouts | LocalDevVPN is off, or its settings are wrong (see LocalDevVPN settings above). The device address in Settings → Setup should be `10.7.0.1`. |
| “Start lockdown session failed” | The pairing file is for another device, or iOS invalidated it (an iOS update, or “Reset Location & Privacy”). Pair again with WanderPort PC. |
| “Developer image is not mounted and could not be downloaded” | The first connect after a reboot needs internet to fetch the image once. Connect to Wi‑Fi and reconnect. |
| “Start location service failed” | Developer Mode is off, or the developer image didn't mount. Check the log in Settings → Advanced. |
| A drive seems slow | Look at the log for “Speed limits matched on …%”. Roads without data in OpenStreetMap use the country default. If the road data couldn't load, WanderPort says so, and the log (Settings → Advanced) shows what each server answered. The servers are sometimes overloaded for a while; try again later. |
| The location stays after Stop | WanderPort clears it again on a fresh connection if the iPhone still reports it. If it still sticks, restart the iPhone. |
| WanderPort stopped opening | The 7‑day signing ran out. Open WanderPort PC and install again (*Update WanderPort* keeps your data). Installed with WanderPort PC and *Also give it to WanderPort* on, it renews itself without a code. |

## Privacy

- No account, analytics or tracking.
- Your Apple ID password is kept in the iPhone's keychain and used only to sign in to Apple to renew signing. Sign‑in uses iLoader's anisette server (`ani.iloader.app`), as iLoader does.
- For speed limits, the route's shape is sent to public Overpass API servers. The answers are cached on the phone for 30 days. For directions and place names, it is sent to Apple Maps.

## Credits

- [idevice](https://github.com/jkcoxson/idevice) (MIT): talks to the iPhone's services.
- [isideload](https://github.com/nab138/isideload) (MIT): Apple ID sign‑in and signing.
- Road data © [OpenStreetMap](https://www.openstreetmap.org/copyright) contributors (ODbL), via the [Overpass API](https://overpass-api.de).
- Maps and directions: Apple MapKit.
