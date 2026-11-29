<p align="center">
  <img src="assets/icon.png" width="132" alt="CarPause icon">
</p>

<h1 align="center">CarPause</h1>

<p align="center"><b>Pause CarPlay with one tap.</b></p>

<p align="center">
  <img src="https://img.shields.io/badge/version-1.2.0-ff9f0a?style=flat-square" alt="version 1.2.0">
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

- **One button in Control Center** with three states:
  - **Inactive**: no car connected.
  - **Active**: CarPlay is connected. Tap to pause.
  - **Paused**: CarPlay is off. Tap to bring it back.
- **Ends the CarPlay session** and keeps the car from reconnecting while paused.
- **No Wi-Fi alert.** "Turn On Wi-Fi to Use Wireless CarPlay" stays quiet while paused.
- **Everything else stays on.** Wi-Fi, Bluetooth, AirPods and Apple Watch are not touched.
- **Resumes on its own** after 2, 5, 10, 15 or 30 minutes, or only when you tap again. Set it in Settings, CarPause.
- **Live status in Settings** showing whether CarPlay is connected, paused, and until when.
- **Built-in support.** Settings, CarPause, Email sends a report with device details, package versions, hook status, recent events and crash logs attached.
- **Scriptable.** Other tools can toggle it with the Darwin notification `com.drahmedhesham.carpause.toggle`.

## Install

1. Install [CCSupport](https://github.com/opa334/CCSupport) if you don't have it.
2. Download the latest `.deb` from [Releases](https://github.com/DrAhmedHesham/CarPause/releases) and install it with Sileo, Zebra or `dpkg -i`.
3. Add **CarPause** in Settings, Control Center.

Requires iOS 15 or later with a rootless jailbreak.

## How it works

CarPause uses the same switch iOS uses when CarPlay is turned off in Screen Time. While paused, CarKit reports CarPlay as not allowed, so `carkitd` cancels the session, turns down new connection requests and stops wireless reconnection. When you resume, the car reconnects by itself.

The pause state is held by the system notification service rather than a file, so the sandboxed daemons can read it. No system setting is changed. The only file CarPause writes is a short event log in `/var/mobile/Library/Logs/CarPause.log`, used for support reports.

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
