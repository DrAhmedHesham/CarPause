# Changelog

## 1.3.3

- Fixed CarPause saving the wrong car when you paused, which made every reconnect call that car instead of yours, so the car is now matched to the live CarPlay session through its MFi certificate serial or name, then Bluetooth or iAP2
- When no car can be matched, nothing is guessed, and a reconnect calls every car in reach instead of one picked at random
- The matched car is remembered by its `CRVehicle` identifier in `notifyd` and preferences, so it survives a `carkitd` restart, a respring and a reboot
- Fixed Reconnect Now and the Control Center button refusing to run with "no car nearby", since that's exactly when the car's Bluetooth link needs bringing back
- Fixed pausing again before CarPlay came back replacing the saved car with a guess, so it now keeps the car from the first pause
- Taps within a second of each other now count as one, so quick taps never leave `carkitd` between pausing and resuming
- Reset CarPlay Connection now starts a reconnect once the new `carkitd` is ready, instead of waiting for the car
- If a car comes back on Bluetooth and CarPlay doesn't start within 15 seconds, `carkitd` now nudges it the same way a resume does
- A pause set to Never now ends after 10 minutes with no car on Bluetooth or iAP2, instead of 5 minutes based on Bluetooth alone
- The event log now says which car was saved and how it was matched

## 1.3.2

- Fixed CarPlay not coming back after a long pause, since `carkitd` now keeps trying for up to 10 minutes instead of about one, every 45 seconds after the first few tries
- `carkitd` also tries again each time the car comes back on its own, hooked through `handleDidConnectBluetoothAddress:reply:` and `handleDidConnectMessagingToVehicles:`
- The car's Bluetooth link is restarted three times across the window instead of once, still never during a phone call
- Only the car CarPlay was connected to when you paused is brought back, so a second paired car is no longer tried by mistake
- New Reconnect Now in Settings, on the status card and in the Control Center button when no car is connected, which runs the whole sequence again
- The Control Center button and the status card show a Reconnecting state with a dotted badge while `carkitd` is still trying
- An alert says when CarPlay did not come back after 10 minutes, with a Try Again button, shown only while a car is still on Bluetooth
- Fixed pausing leaving the volume muted, since `SpringBoard` now notes the volume through `AVSystemController` and sets it back if it drops to zero, capped at half on the new output
- An auto resume that runs out during a phone call now waits for the call to end, checked through `CXCallObserver`
- A pause set to Never now ends once no car has been on Bluetooth for 5 minutes, so the next drive doesn't start with CarPlay blocked
- The report now shows the reconnect state, the last attempt, Bluetooth devices and Wi-Fi, and each attempt in the event log says what was on Bluetooth and iAP2 and whether the car was asked for its Wi-Fi details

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
