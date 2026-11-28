# Masterbuilt 710: project roadmap

Written 2026-11-25. The USB serial adapter (CP2104) arrives around 2026-11-27.
Findings so far are in [README.md](README.md). Firmware fork notes are in
[freefall_800/doc/electric_710.md](freefall_800/doc/electric_710.md).

## Goals

1. **Local control, no AWS.** The smoker talks MQTT to a broker on the LAN. Nothing
   leaves the house.
2. **BLE, documented.** First-time setup over BLE (WiFi SSID and password, broker
   settings) plus basic control. A written spec, not guesswork.
3. **Better temperature control.** Time-proportioning PID on the relay, plus
   food-load (thermal mass) estimation from a cabinet heat model.
4. **iOS app.** SwiftUI app that controls the smoker over MQTT, with BLE for setup.

## Architecture

```
 iOS app ──MQTT──┐                      ┌── Home Assistant (MQTT discovery, optional)
                 ├── broker (mosquitto) ┤
 Python sim ─────┘   on the LAN         └── FreeFall 710 on the smoker's ESP32
 iOS app ──BLE (setup, fallback)──────────── FreeFall 710
 Remote: Tailscale/WireGuard into the LAN (no cloud)
```

One **device contract** (MQTT topics plus BLE GATT service) is the spec that the
firmware, the simulator and the app all implement. Write it first.

## The device contract (to write: `freefall_800/doc/contract.md`)

**MQTT.** Telemetry keeps the Stage 1 names, so existing clients keep working:
`masterbuilt/710/{status,state,temp,target,heating,power,door,timer/current,timer/target,rssi,errors,unit}`,
retained, with `status` as the last-will message (`online`/`offline`).

New topics:

* Commands: `masterbuilt/710/set/{target,power,timer}`
* Probes: `masterbuilt/710/probe/{1..4}`
* Real relay state, separate from the old "wants heat" `heating`: `masterbuilt/710/relay`
* Thermal estimate: `masterbuilt/710/model/{load,eta}`

Broker requires a username and password.

**BLE GATT service** (custom UUIDs, every readable value supports notifications,
unlike stock):

* Provisioning: WiFi SSID, WiFi password (write-only), broker host/port/user/password,
  apply/reboot, provisioning status.
* Control: target, power, timer.
* Telemetry: one notify characteristic with a compact state struct.

**Safety rules in the contract.** Firmware enforces them whatever a client sends:

* Setpoint clamped to 100 to 275 F. Every `HeaterLogic` trip stays latched.
* **Local arm:** after a power-up, remote commands can't start heating until someone
  presses a button on the unit.
* No commands accepted over unauthenticated MQTT.

## Phases

### Phase 0: before the cable (now, about 2 days)

- [ ] **Write the contract doc** (above).
- [ ] **Python simulator** (`sim/fake710.py`). It speaks the contract against the
      local mosquitto and models the cabinet as
      `P·duty = C·dT/dt + (T − T_amb)/R`, with a door-open loss and meat probes.
      The app gets something to talk to on day one, and it's the PID tuning testbed.
- [ ] **Fit the heat model from real data.** Use `logs/cook-*.csv` and
      `logs/session-*.json` to get first estimates of C, R and dead time.
- [ ] **Measure element power.** Use a plug-in watt meter during heat-up.
      Note the volts too: power scales with V².
- [ ] **Hardware notes while the unit is open** (into `electric_710.md`):
      - thermal cutoff on the element: present? rating?
      - door switch: where it lands
      - chamber sensor type and connector
      - CON1 wire colors and pin-to-pin map
      - photos of both board sides
- [ ] **Optional: capture stock BLE pairing.** Use the iOS Bluetooth logging profile
      plus PacketLogger while re-pairing in the Masterbuilt app. This documents how
      the stock app sends WiFi credentials before the stock firmware is gone.
- [x] **Contract doc**: `freefall_800/doc/contract.md` (MQTT topics and command acks).
- [x] **iOS app v0** (`ios/Smoker710`, `xcodegen generate` then open in Xcode).
      - Control tab: gauge, presets, chart.
      - Food tab: cabinet drawing with racks, probes and doneness alarms.
      - Settings: PID, Wi-Fi, alarms.
      - Built-in demo smoker with a thermal model.
      - Own MQTT 3.1.1 client on Network.framework.
      - Reads the real smoker today through the cloud bridge. Commands need FreeFall.

### Phase 1: backup and assess (DONE 2026-11-27)

Result: ESP32-D0WD rev 1.1, 8 MB flash, no flash encryption, no secure boot.
`backup/stock_710_3.2.00.bin` (sha256 `39cf4f4a…72c5`), eFuse records in `backup/efuse_*`.
Partitions: nvs, otadata, phy_init, factory/ota_0/ota_1 (2 MB each).

What it took (for next time):
- 2 kΩ in series with FTDI TX → pin 5 (stops back-feed and coupling).
- Cold start: FTDI unplugged, jumper pin 3→2, supply on, **pull the jumper out**
  (it puts ~800 Ω on TX), then plug in the FTDI.
- `tools/robust_read.py`: chunked, MD5-verified, resumable read at 115200.
- Saleae Logic 2 (MCP on 127.0.0.1:10530) to see what's actually on the wires.

Original plan, kept for reference:

Wiring, CP2104 to the smoker header (power board unplugged at CON1):

| CP2104 | Header |
|---|---|
| 3V3 | 3.3v |
| GND | gnd |
| TXD | square pad (RXD) |
| RXD | txd (round, 4th from left) |
| 5V, DTR | not connected |

Jumper `boot` to `gnd` while plugging in USB. That puts the chip into ROM download
mode. If there's no response, swap TXD and RXD.

1. `espflash board-info`: chip, revision, flash size.
2. `espefuse summary` / `dump` → `backup/efuse_summary.{txt,json}`, `backup/efuse_dump.txt`.
   Read only. Never run espefuse burn commands.
3. Read the full flash twice and compare hashes → `backup/stock_710_3.2.00.bin`.
   **Secret:** it holds the WiFi password and likely the AWS device key.
4. Decision point:
   - Secure boot **off**: go to Phase 2.
   - Secure boot **on**: swap the module. ESP32-WROOM-32UE, same or larger flash,
     using hot air. Then Phase 2.
   - Flash encryption on: the backup still restores to this chip but can't be
     analyzed. Map the pins by continuity only.

### Phase 2: pin map and first boot

- Strings and partition table from the dump. Load it in Ghidra 12.2 (installed via
  brew, `ghidraRun`, native Xtensa) with the ESP32 flash loader extension (partition
  split, segment mapping, SVD register names). Find the GPIO/LCD/ADC setup:
  - `gpio_config()` `pin_bit_mask` arguments (each set bit = a GPIO number)
  - `gpio_set_level` calls or `GPIO_OUT_W1TS`/`W1TC` writes for bit-banged GS1621 CS/WR/DATA
  - `adc1_config_channel_atten` channels for the chamber sensor and probes
  - `ESP_LOGx` strings to name functions
- Continuity checks to confirm. Fill in the pin table, then remove the
  `compile_error!` guard in `src/startup.rs`.
- Bench bring-up at 3.3 V, power board disconnected:
  - display
  - knob and buttons
  - chamber sensor and probes
  - door switch and buzzer

### Phase 3: heat, safely

- Connect the power board. Run on/off control with every `HeaterLogic` trip active,
  supervised, with a reference thermometer in the cabinet.
- Hardware watchdog that opens the relay. Publish the real relay state.
- Thermal cutoff confirmed or fitted (about 150 C) in series with the element.

### Phase 4: MQTT, then BLE

- MQTT client on embassy-net. Telemetry plus commands per the contract.
- Home Assistant MQTT discovery (cheap once MQTT works).
- BLE provisioning plus control over the GATT service (trouble-host/esp-radio,
  WiFi/BLE coexistence). Watch RAM.
- Retire the Stage 1 cloud bridge.
- Port FreeFall's web setup (AP `freefall_710_XXXXXX` at 192.168.4.1: WiFi scan, join,
  config) to BLE, so the app provisions it. Then drop or lock down the open AP.
  First flash can skip the AP with `DEFAULT_SSID`/`DEFAULT_PASSWORD` at build time.

### Phase 5: PID and thermal mass

- Time-proportioning PID: 120 s window, 10 s minimum on/off pulse (≤30 relay cycles/h,
  about 300 per 10 h cook). Later option: zero-cross SSR instead of RY1 for 1–2 s
  windows with no contact wear. Reuse
  `PIDConfig`, with feed-forward and anti-windup. Gains come from the fitted model,
  tuned in the simulator first. Details in the README's PID section.
- Online fit of C (heat capacity) from relay duty and dT/dt during heat-up.
  - An empty-cabinet calibration run gives `C_empty`.
  - Food load ≈ `(C − C_empty) / ~3.5 kJ/kg·K`. Expect light/medium/heavy, not grams.
  - The water pan dominates, so fill it consistently or calibrate it separately.
- Same model gives:
  - gain scheduling by load
  - stall detection from the probes
  - finish-time estimate

### Phase 6: iOS app v1

- Pair and provision over BLE, then MQTT for everything else.
- Live chart, setpoint/timer/power, probes, cook history, load estimate, ETA.
- Remote access through Tailscale/WireGuard.
- Background alerts need APNs (a server). Self-hosted ntfy or the Home Assistant
  app avoids that. Live Activities have the same constraint.

### Phase 7 (last): lock down updates over WiFi

FreeFall's `/api/ota` (via `ota.sh -m electric_710 <host>`) works from day one but is
unauthenticated: anyone on the LAN can flash heater firmware. Until this phase, keep
the serial header and FTDI as the recovery path. Add a shared key or signed images.

### Later

Antenna upgrade on the U.FL connector. OTA updates. Cook profiles (multi-step
setpoints). Multiple smokers.

## Open questions

- Flash encryption or secure boot? (Phase 1)
- Flash size, and whether WiFi plus BLE plus MQTT fit in RAM together
- Element wattage, and whether there's a thermal cutoff
- Chamber sensor: thermistor or thermocouple?
- Where the broker lives long term: Mac, Pi or Home Assistant box
