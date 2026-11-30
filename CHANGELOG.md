# Changelog

## 1.2.3

- carkitd restarts on install, update and removal, so the new version takes effect without a manual `killall carkitd` and nothing is left behind after uninstalling.

## 1.2.2

- Fixed a SpringBoard crash when tapping the Control Center button.
- The button now updates as soon as CarPlay connects, disconnects or is paused.
- The active state is a green wheel, easier to see at a glance.
- CarPlay now reconnects after a longer pause. On resume, CarPause asks the car to reconnect and retries a few times.

## 1.2.0

- Redesigned Settings page with a header, live status and a Support section.
- Email sends a full report with logs and recent crash reports attached.
- Each part of CarPause records whether its hooks loaded, shown in the report.
- SpringBoard keeps a short event log of pauses, resumes and CarPlay connections.

## 1.1.2

- Steering wheel icon for the package, Settings and Control Center.
- Cleaner wheel shape, and the dimmed state no longer shows darker spots where lines cross.

## 1.1.0

- The Control Center button now has three states: inactive, active and paused.
- The button shows when CarPlay is connected.
- Tapping with no car connected does nothing.

## 1.0.2

- Fixed a SpringBoard crash when tapping the Control Center button.

## 1.0.0

- First release. Pause CarPlay from Control Center, hide the Wi-Fi alert while paused, resume automatically.
