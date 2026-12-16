# WanderPort

On-device GPS simulation for iPhone: **teleport** and **routes** (stops, walk/drive street routing, GPX), with no jailbreak and no computer after setup. No ads, no account, no subscription. The layout is sized for 4.7" phones (iPhone 8 / SE).

Built for **iOS 16.x** (tested target: iPhone 8 on iOS 16.7). iOS 17+ uses a different Apple service and isn't supported in this version.

## How it works

1. A **loopback VPN** makes the iPhone reachable from itself at `10.7.0.1`. WanderPort has its own: a small built-in WireGuard peer on `127.0.0.1:51821`, used with the free official **WireGuard** app. The WireGuard tunnel only routes `10.7.0.1`; WanderPort's peer mirrors those packets back to the phone, so nothing leaves the device and your internet traffic isn't touched. (LocalDevVPN, StosVPN or SideStore's own WireGuard profile also work; switch the built-in peer off in Setup.)
2. With your **pairing file**, WanderPort talks to the phone's own `lockdownd`, the same service Xcode or a desktop tool uses over Wi‑Fi.
3. It mounts the **Developer Disk Image** (once per reboot), then sends coordinates to Apple's `com.apple.dt.simulatelocation` service. All apps see the simulated location until you tap **Real GPS**.

The device protocol comes from the MIT‑licensed [idevice](https://github.com/jkcoxson/idevice) library, compiled into the app.

## Build the IPA (from Windows, no Mac needed)

iOS apps must be compiled on macOS, so a free GitHub Actions macOS runner does it:

1. Create a GitHub repository (private is fine) and upload the contents of this `WanderPort` folder to it, including `.github/`.
2. Push to `main`, or open **Actions → Build IPA → Run workflow**.
3. When it finishes, download `WanderPort.ipa` from the **latest** release (or the run's artifacts).
   If the build fails, download the `build-logs` artifact. `xcodebuild.log` shows the exact compile error.

## Install on the iPhone

1. Open the `.ipa` with **SideStore** (Safari → download → Share → SideStore, or `+` in SideStore's My Apps). SideStore signs it with your Apple ID, like it does for other apps, and refreshes it every 7 days.
2. In WanderPort, open **Setup** (gear icon):
   - **Loopback VPN:** install **WireGuard** from the App Store. Tap **Export profile to WireGuard**, pick WireGuard in the share sheet, allow adding the VPN configuration, then switch the *WanderPort* tunnel on. The status line turns green after the first connection.
   - **Pairing file:** import the `.mobiledevicepairing` / `.plist` you gave SideStore.
     If you no longer have it, create one once on a PC with *jitterbugpair* or *idevice_pair*. Generating it is the only step that ever needs a computer.
   - **Developer Disk Image:** import `DeveloperDiskImage.dmg` and `DeveloperDiskImage.dmg.signature` for **iOS 16.4**. Apple shipped no newer iOS 16 image, and 16.4 works on 16.5–16.7. Download the 16.4 folder from any public Xcode developer-disk-image mirror in Safari, then tap the zip in Files to unpack it.
   - Make sure **Developer Mode** is on (Settings → Privacy & Security) and the WireGuard tunnel is on.
3. Tap **Connect**. The status pill turns green and shows your iOS version.

### SideStore and LiveContainer

Install WanderPort **directly in SideStore**, without LiveContainer. A free Apple ID allows 3 sideloaded apps at once and this setup uses only 2 (SideStore and WanderPort). Apps run inside LiveContainer share LiveContainer's own settings, so WanderPort's background mode (which keeps routes and the tunnel running) may not work there.

SideStore also needs a loopback VPN to refresh apps every 7 days. Either enable its *EMProxy (WireGuard) Server* option and import SideStore's own WireGuard profile, or keep the WanderPort tunnel on with *Keep tunnel alive in background* enabled while SideStore refreshes.

## Using it

- **Teleport:** long‑press the map (or search for a place / paste `lat, lon`), then tap **Teleport**. ★ saves the pin. ↩︎ restores real GPS.
- **Route:** switch to *Route*, long‑press to add stops, then pick *Straight / Walk / Drive*. Set the speed (1–120 km/h), then tap **Play**. Pause, stop and loop are available, and ⬇︎ imports a `.gpx` track.
- Playback keeps going in the background (toggle in Setup). The blue arrow in the status bar shows that background mode is active.

## Troubleshooting

| Symptom | Fix |
|---|---|
| “Create device connection failed” / timeouts | WireGuard tunnel is off, the device address isn't `10.7.0.1`, or the Setup status line says the peer isn't listening. |
| Peer “port 51821 busy” | Another app is using that port. Reopen WanderPort; if it persists, reboot. |
| WireGuard works for SideStore but not for WanderPort (or the reverse) | Each app has its own profile. Switch to the matching tunnel in the WireGuard app, or turn on *Keep tunnel alive in background* so SideStore can use WanderPort's tunnel. |
| “Start lockdown session failed” | The pairing file belongs to another device or was invalidated (iOS update, “Reset Location & Privacy”). Make a new one. |
| “Developer Disk Image is not mounted” | Import both DDI files. This is needed after each reboot unless the image is still mounted. |
| “Start location service failed” | Developer Mode is off, or the DDI didn't mount. Check the log in Setup. |
| Location “sticks” after uninstalling | Reinstall and tap **Real GPS**, or reboot the phone. |
