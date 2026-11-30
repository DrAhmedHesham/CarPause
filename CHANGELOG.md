# Changelog

## 1.3.1

- Fixed CarPlay not coming back after an auto resume, since the car stops listening after a few minutes, so `carkitd` now restarts the car's Bluetooth link through `CRBluetoothManager` when the first `attemptConnectionWithVehicles:` call doesn't bring a session up
- The Bluetooth restart is skipped during a phone call, checked through `CXCallObserver`, so a call through the car never drops
- Fixed the paused button in Control Center showing a dim wheel with no badge, since iOS 16 tints the normal glyph instead of using the selected one, so both glyphs now follow the full state

## 1.3.0

- Redesigned Settings with a status card at the top that shows the current state, the car's name and the one action that fits, updating live
- The car's name comes from the connected `CRVehicle`, passed from the sandboxed `carkitd` through `notifyd` and remembered for "Last used with"
- The card and the Control Center button now share one glyph renderer in `CPGlyphs.h`, so they always match

## 1.2.4

- Fixed updates not restarting `carkitd`, since it ignores SIGTERM, so the install scripts now use `launchctl kickstart -k`
- `carkitd` keeps its own resume timer, so an auto resume always ends the pause and reconnects even if `SpringBoard` misses it
- New Reset CarPlay Connection option under Experimental, which clears any pause and restarts `carkitd` for a fresh connection
- The button now shows a play badge while connected and a pause badge while paused, drawn as template glyphs so Control Center tints them correctly

## 1.2.3

- `carkitd` now restarts after install or update through a `postinst` script, so new hooks load right away
- `carkitd` also restarts on removal through a `postrm` script, so no hooks stay loaded and CarPlay is never left paused

## 1.2.2

- Fixed a crash on tap caused by calling `contentViewController`, which doesn't exist on iOS 16, now captured from `contentViewControllerForContext:`
- CarPlay now reconnects after a long pause by calling `attemptConnectionWithVehicles:` in `carkitd`, retrying for about 30 seconds
- The Control Center button updates live through `setGlyphImage:`, since Control Center caches glyphs
- Active state is now a green wheel so a live connection is easy to spot

## 1.2.1

- CarPlay now reconnects after a long pause by calling `attemptConnectionWithVehicles:` in `carkitd`, with retries
- The Control Center button updates live through `setGlyphImage:`, since Control Center caches glyphs
- Active state is now a green wheel so a live connection is easy to spot
- Known issue: tapping the button can crash `SpringBoard` on iOS 16, fixed in 1.2.2

## 1.2.0

- Redesigned Settings page with live status, read from the shared `notifyd` state
- Email support through `MFMailComposeViewController`, with the report, event log and crash logs attached
- Each injected process now records which of its hooks loaded, shown in the report
- `SpringBoard` keeps a small event log of pauses, resumes and CarPlay connections in `CarPause.log`

## 1.1.2

- Pause CarPlay from Control Center by hooking `CRIsCarPlayAllowed`, the same switch Screen Time uses, with Wi-Fi and Bluetooth left on
- Three button states (inactive, active, paused), drawn as centered glyphs with `UIGraphicsImageRenderer`
- The "Turn On Wi-Fi" alert is suppressed by hooking `_presentReconnectionEnableWiFiAlertForVehicle:` in `carkitd`
- Auto resume after 2 to 30 minutes, using a `dispatch_walltime` timer in `SpringBoard` that survives sleep

## 1.1.0

- The Control Center button shows inactive, active and paused, with CarPlay connections tracked through `CARSessionStatus` in `carkitd`
- Tapping the button with no car connected does nothing

## 1.0.2

- Fixed a `SpringBoard` crash on tap caused by calling `setSelected:` on `CCUIToggleModule`, which has no implementation of its own

## 1.0.0

- First release, with pause from Control Center, a hidden "Turn On Wi-Fi" alert while paused and auto resume
