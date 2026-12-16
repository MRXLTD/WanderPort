# WanderPort

On-device GPS simulation for iPhone: **teleport** and **routes** (stops, walk/drive street routing, GPX), with no jailbreak and no computer after setup. No ads, no account, no subscription. The layout is sized for 4.7" phones (iPhone 8 / SE).

Built for **iOS 16.x** (tested target: iPhone 8 on iOS 16.7). iOS 17+ uses a different Apple service and isn't supported in this version.

## How it works

1. **LocalDevVPN** makes the iPhone reachable from itself at `10.7.0.1`. Only that address goes through it; your internet traffic doesn't.
2. With your **pairing file**, WanderPort talks to the phone's own `lockdownd`, the same service Xcode or a desktop tool uses over Wi‑Fi.
3. The first time it connects after a reboot, WanderPort mounts the iOS 16 **developer image** (it downloads the 16.4 image once, about 7 MB, which works on 16.4–16.7). Then it sends coordinates to Apple's `com.apple.dt.simulatelocation` service. All apps see the simulated location until you tap **Real GPS**.

The device protocol comes from the MIT‑licensed [idevice](https://github.com/jkcoxson/idevice) library, compiled into the app.

## Build the IPA (from Windows, no Mac needed)

iOS apps must be compiled on macOS, so a free GitHub Actions macOS runner does it:

1. Create a GitHub repository (private is fine) and upload the contents of this `WanderPort` folder to it, including `.github/`.
2. Push to `main`, or open **Actions → Build IPA → Run workflow**.
3. When it finishes, download `WanderPort.ipa` from the **latest** release (or the run's artifacts).
   If the build fails, download the `build-logs` artifact. `xcodebuild.log` shows the exact compile error.

## Install on the iPhone

1. Install the `.ipa` with **SideStore** or with a sideloader on a PC (iLoader, Sideloadly). Free Apple ID signing works because WanderPort needs no special entitlements. Re-sign every 7 days.
2. Make sure **Developer Mode** is on (Settings → Privacy & Security).
3. Open WanderPort → **Setup** (gear icon). It has three steps:
   1. **Turn on LocalDevVPN** (tap Connect in LocalDevVPN). On iOS 16, set LocalDevVPN's **Tunnel IP** to `10.7.1.1/32` and **Device IP** to `10.7.0.0/24` first. With Device IP `10.7.0.1/32`, iOS routes `10.7.0.1` out over Wi‑Fi (it's treated as the VPN server address), and nothing answers.
   2. **Add your pairing file**: the `.mobiledevicepairing` / `.plist` SideStore uses. Tap *Choose pairing file*, or open the file in WanderPort from Files, Mail or AirDrop, or drop it into *Files → On My iPhone → WanderPort*.
   3. **Connect.** The status pill turns green and shows your iOS version.

The device address (`10.7.0.1`) and the log are under *Advanced* in Setup.

## Using it

- **Teleport:** long‑press the map (or search for a place / paste `lat, lon`), then tap **Teleport**. ★ saves the pin. ↩︎ restores real GPS.
- **Route:** switch to *Route*, long‑press to add stops, then pick *Straight / Walk / Drive*. Set the speed (1–120 km/h), then tap **Play**. Pause, stop and loop are available, and ⬇︎ imports a `.gpx` track.
- Playback keeps going in the background. The blue arrow in the status bar shows that background mode is active.

## Troubleshooting

| Symptom | Fix |
|---|---|
| “Create device connection failed” / timeouts | LocalDevVPN is off, or the device address under *Advanced* isn't `10.7.0.1`. On iOS 16, use LocalDevVPN Tunnel IP `10.7.1.1/32` and Device IP `10.7.0.0/24`. |
| “Start lockdown session failed” | The pairing file belongs to another device or was invalidated (iOS update, “Reset Location & Privacy”). Make a new one. |
| “Developer image is not mounted and could not be downloaded” | The first connect needs internet to fetch the image once. Connect to Wi‑Fi and tap Connect again. |
| “Start location service failed” | Developer Mode is off, or the DDI didn't mount. Check the log in Setup. |
| Connected, teleport “works”, but other apps keep the real location | Over a network connection iOS kills services unless the client answers the heartbeat service; WanderPort does this while connected. Reconnect in Setup. |
| Location “sticks” after uninstalling | Reinstall and tap **Real GPS**, or reboot the phone. |
