<p align="center">
  <img src="assets/icon.png" width="132" alt="CarPause icon">
</p>

<h1 align="center">CarPause</h1>

<p align="center"><b>Pause CarPlay with one tap.</b></p>

<p align="center">
  <img src="https://img.shields.io/badge/version-1.3.3-ff9f0a?style=flat-square" alt="version 1.3.3">
  <img src="https://img.shields.io/badge/iOS-15%2B-111111?style=flat-square&logo=apple&logoColor=white" alt="iOS 15 and later">
  <img src="https://img.shields.io/badge/jailbreak-rootless-0a84ff?style=flat-square" alt="rootless">
  <img src="https://img.shields.io/badge/needs-CCSupport-30d158?style=flat-square" alt="needs CCSupport">
  <img src="https://img.shields.io/badge/built%20with-Theos-e07b39?style=flat-square" alt="built with Theos">
</p>

<p align="center">
  Pause CarPlay from Control Center without turning off Wi-Fi or Bluetooth.<br>
  It stays off until you tap again or the timer runs out.
</p>

<p align="center">
  <img src="assets/screenshots/states.png" width="70%" alt="The Control Center button: inactive, active and paused">
</p>

<p align="center">
  <a href="#why">Why</a> ·
  <a href="#features">Features</a> ·
  <a href="#install">Install</a> ·
  <a href="#how-it-works">How it works</a> ·
  <a href="#building">Building</a>
</p>

## Why

Sometimes you want the phone back for a moment, to play a voice note or take a call on the phone itself. Turning off Wi-Fi does not really work: the car keeps finding the phone over Bluetooth and iOS keeps asking you to "Turn On Wi-Fi to Use Wireless CarPlay". Turning off Bluetooth drops your AirPods and Watch too.

CarPause gives you a clean pause instead.

## Features

- One Control Center button with three states: a dimmed wheel when no car is connected, a play badge while CarPlay is live and an orange pause badge while paused
- Pausing ends the CarPlay session and keeps the car from reconnecting, with Wi-Fi, Bluetooth, AirPods and Apple Watch left on
- The "Turn On Wi-Fi to Use Wireless CarPlay" alert is suppressed in `carkitd` while paused
- Resuming reconnects on its own, even after a long pause, by calling `attemptConnectionWithVehicles:` in `carkitd` and restarting the car's Bluetooth link if the car has stopped listening, for up to 10 minutes
- A Reconnecting state on the button while it tries, an alert with Try Again if CarPlay doesn't come back, and a Reconnect Now option in Settings and on the button
- Pausing never leaves the volume muted, an auto resume waits for a phone call to end, and a pause set to Never ends once you've left the car
- Auto resume after 2, 5, 10, 15 or 30 minutes, or only when you tap again, set in Settings, CarPause
- Settings opens on a live status card naming your car, such as "Connected To BMW" or "Paused On BMW", with the right action under it
- Settings also has an Email option that attaches a full report and logs, and an experimental Reset CarPlay Connection that restarts `carkitd`
- Other tools can toggle it with the Darwin notification `com.drahmedhesham.carpause.toggle`

## Install

1. Install [CCSupport](https://github.com/opa334/CCSupport) if you don't have it
2. Download the latest `.deb` from [Releases](https://github.com/DrAhmedHesham/CarPause/releases) and install it with Sileo, Zebra or `dpkg -i`, then respring
3. Add CarPause in Settings, Control Center

Requires iOS 15 or later with a rootless jailbreak. `carkitd` restarts on its own after install, update and removal through `launchctl kickstart -k` in the package's `postinst` and `postrm` scripts.

## How it works

- Pausing hooks `CRIsCarPlayAllowed` and `-[CRCarPlayPreferences isCarPlayAllowed]`, the same switch Screen Time uses, then calls `handleCarPlayAllowedDidChange` so `carkitd` ends the session and turns down new connections
- The connected car is matched to the CarPlay session by its MFi certificate serial or name and remembered by its `CRVehicle` identifier
- Resuming flips the switch back and calls `attemptConnectionWithVehicles:` with the car that was connected, then restarts that car's Bluetooth link through `CRBluetoothManager` if no session is up after a few seconds, retrying for up to 10 minutes and again whenever `carkitd` sees the car come back on Bluetooth or iAP2
- `carkitd` keeps its own resume timer, so an auto resume never depends on `SpringBoard`
- The button follows CarPlay through `CARSessionStatus` in `carkitd` and updates live through `setGlyphImage:`, since Control Center caches glyphs
- Pause and connection state live in `notifyd` rather than a file, so sandboxed daemons can read them and no system setting is changed
- The only file CarPause writes is a short event log at `/var/mobile/Library/Logs/CarPause.log`, used for support reports

## Building

With [Theos](https://theos.dev) installed at `~/theos`:

```
make package FINALPACKAGE=1
```

The package lands in `packages/`.

| Folder | What's inside |
| --- | --- |
| `tweak/` | Hooks in SpringBoard, carkitd, bluetoothd and iaptransportd |
| `controlcenter/` | The Control Center button |
| `settings/` | The Settings page |
| `shared/` | Pause state shared by all three |
| `assets/` | Icon and README images |

## Works with CarHub

CarPause and [CarHub](https://github.com/DrAhmedHesham/CarHub) can be installed together. They hook different parts of CarPlay.
