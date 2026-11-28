# Smoker710 (iOS)

SwiftUI app for a Masterbuilt 710 running the
[FreeFall 710 firmware](https://github.com/jason4short/freefall-710).

* **Control:** chamber temperature, setpoint wheel, presets, temperature chart,
  power, door and heater-fault banners.
* **Food:** racks, foods with several probes each, "almost done" / done alarms and
  a finish-time estimate.
* **Settings:** connection, Bluetooth Wi-Fi setup, PID gains, chip-tray reminder.

## Connection modes

| Mode | Talks to | Notes |
|---|---|---|
| Direct | the smoker's web API (`http://freefall710.local`) | No broker needed. Polls every 2 s |
| MQTT | an MQTT broker | Full features: PID gains, probe targets for push notifications |
| Demo | a simulated smoker on the phone | |

Remote power-on needs a key press on the smoker since it last started (the
firmware's "local arm").

## Build

Needs Xcode 26 and [XcodeGen](https://github.com/yonaskolb/XcodeGen).

```sh
cd ios/Smoker710
echo <your Apple team ID> > .team   # untracked
./deploy.sh                         # generates the project, builds, installs on the connected iPhone
```

Or `xcodegen generate` and open `Smoker710.xcodeproj`.
