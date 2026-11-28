# Masterbuilt 710: local control project

Goal: run the Masterbuilt 710 WiFi electric smoker without Masterbuilt's app or
cloud: our own firmware with PID temperature control, local MQTT, an iOS app and
push notifications.

**Status (2026-11-27): running our firmware in the smoker.** FreeFall 710
([freefall-710](https://github.com/jason4short/freefall-710), branch `electric_710`) is installed and heating
under PID. The app talks to it directly or over MQTT, and the Mac sends push
notifications through ntfy. Remaining work is under [Open items](#open-items).

---

## The smoker

| | |
|---|---|
| Retail SKU | MB20070924 |
| Model string | `E:S:W710:1:D` |
| Stock firmware | `16101401`, software `3.2.00` (backed up, see below) |
| Network name | `freefall710.local` (give it a DHCP reservation) |
| Bluetooth | FreeFall advertises `FreeFall710-XXXX` (last two MAC bytes) |

### Hardware (confirmed on our unit)

* **Display/controller board** `ZH-PCB-332301-C-V04`: an **ESP32-D0WD rev 1.1**
  (WROOM-32U module), 8 MB flash, external antenna on U.FL. It is the only
  processor besides a small front-panel co-processor that digitizes the
  sensors and keys.
  * eFuses: **no flash encryption, no secure boot**, UART download enabled.
  * 5-pin header: 1 = 3.3 V, 2 = GND, 3 = BOOT (IO0), 4 = TXD0, 5 = RXD0 (square pad).
* **Power board** `ZH-PCB-332301-P-V03`, mains: relay RY1 switches the element.
  No thermal fuse on the board.
* Full pin map with evidence: [`doc/electric_710.md`](https://github.com/jason4short/freefall-710/blob/electric_710/doc/electric_710.md). Highlights:

| Function | Pin / detail |
|---|---|
| Heater relay | GPIO14, active high (100 k pull-down holds it off through reset) |
| LCD (HT1621-class) | CS 4, WR 16, DATA 17. **WR clock ≤ 150 kHz** (1 MHz = blank glass) |
| Backlight | GPIO13, **active low** |
| Panel co-processor | UART1 RX on GPIO33, 9600 baud, 16-byte frames: `E1`, 7 × u16 BE, checksum |
| Keys (direction pad, ch0 ladder) | 0x01 Left/Temp, 0x02 Right/Timer, 0x04 Up/Probe, 0x08 Down/Connect, 0x10 Center/Power |
| Knob | encoder 18/19, clockwise = up |
| Door switch | GPIO25, high = open |
| Chamber sensor | ch5 thermistor, 201-point stock table (`re/thermistor_table_710.json`) |
| Probes 1–4 | ch4..ch1 (reversed); untested, no probes on hand yet |
| Buzzer | LEDC on 26/27, 4 kHz |

* The smoker's **power button is soft**: it doesn't cut power to the board.
  To truly restart, unplug it.

### Stock firmware (backup and analysis)

* Back up the full 8 MB flash before flashing anything (`tools/robust_read.py`).
  **Keep it private**: its NVS holds your WiFi password and the AWS device key.
* Findings from studying the stock firmware: PID recomputed only once per 200 s window,
  gains 120/100/40, no watchdog, no frozen-sensor check, door open = **full**
  heat below setpoint, cloud and BLE setpoints not range-checked.
* Stock is no longer in flash (the first WiFi update used its slot). Restore from
  the backup over serial if ever needed.

### Cloud (historical)

The stock app reads the smoker's AWS IoT device shadow through Masterbuilt's
API with a long-lived bearer token. An early bridge mirrored it to local MQTT;
it's retired now that the firmware publishes directly (and isn't in this repo).

---

## FreeFall 710 firmware

Fork of FreeFall 800 (<https://gitlab.com/prbs23/freefall_800>, GPL-3, Rust,
esp-hal + Embassy): **<https://github.com/jason4short/freefall-710>**, branch
**`electric_710`** (checked out locally as `freefall_800/`).

### Features

* **Heater control** (`src/heater.rs`): time-proportioned PID on the relay,
  120 s window, 10 s minimum on/off, derivative on a 30 s smoothed rate,
  anti-windup, feed-forward. Gains **Kp 3 %/°F, Ki 0.35 %/(°F·min),
  Kd 5 %/(°F/min)**, changeable live over MQTT.
* **Safety**: over-temperature trip at 149 °C (300 °F), lost/stale sensor trip,
  no-temperature-rise trip (all latched until power-off), door cuts heat,
  setpoint clamped 100–275 °F, panic forces the relay off, **RTC watchdog**
  (heater task must run every second or the chip resets).
* **MQTT** (`src/network/mqtt.rs`): telemetry and commands per
  [`doc/contract.md`](https://github.com/jason4short/freefall-710/blob/electric_710/doc/contract.md), last will, keepalive pings, **Home Assistant
  auto-discovery**, `heap` and `net` diagnostics.
* **Local arm**: remote power-on (MQTT or HTTP) is refused until a key is pressed
  on the smoker after each start.
* **Web API**: `http://freefall710.local/` (`/api/status` includes a `heater`
  block: relay, duty, faults, RSSI).
* **BLE setup** (`src/ble.rs`): set WiFi and broker from the phone; applying
  needs a press of **Connect** (Down) within 5 minutes. Writing `02` to the apply
  characteristic forces a WiFi reconnect.
* **Updates over WiFi** with a 30 s health check and automatic rollback (verified).
* **Network watchdog**: no broker contact for 3 minutes → rebuild WiFi; after 3
  failed rebuilds, reboot (only while the smoker is off). The 710 never falls back
  to its setup access point.
* **LCD**: startup animation with a full lamp test; **fire screen** after 10 s
  without input (embers when off, flames when on, tall flames while the element
  fires). The first key press only wakes the normal display. **Diagnostic mode**:
  press one key 3 times; the knob pages raw keys, chamber, probes, door, knob, version.

### Build, flash, update

```sh
cd freefall_800 && source ~/export-esp.sh
# Heater enabled + compiled-in broker (BLE can override the broker later):
FREEFALL_HEATER_ENABLE=1 MQTT_HOST=<broker-ip> FREEFALL_MODEL=electric_710 \
  cargo build --release --features ble
# Update over WiFi (builds, appends SHA-256, uploads; refuses if stack < 16 KB):
FREEFALL_HEATER_ENABLE=1 MQTT_HOST=<broker-ip> ./ota.sh -m electric_710 freefall710.local
```

* Without `FREEFALL_HEATER_ENABLE=1` the relay output is compiled out (bench builds).
* Simulator tests (203 pass), from the firmware repo's `sim/`:
  `FREEFALL_MODEL=gravity_800 cargo test --target aarch64-apple-darwin --config 'target.aarch64-apple-darwin.rustflags=["--cfg","freefall_sim"]'`
* **Serial recovery** (header): espflash's flasher clashes, so use esptool with
  images from `espflash save-image --merge`; a background loop of single-connection
  `esptool --connect-attempts 1 write-flash` writes. Cold start: FTDI unplugged,
  jumper 3–2, power on, **pull the jumper** (it holds TX low), FTDI in. 2 kΩ in the
  orange (TX) wire. Plug the FTDI straight into the Mac, not a hub. Never connect
  its red 5 V wire.

### Lessons from bring-up

* ESP32 static RAM sets the main stack size: it boot-looped at 12.8 KB of stack
  (WiFi radio init). Keep `.stack` ≥ 16 KB.
* WiFi + BLE share a ~98 KB heap: trimmed WiFi buffers, 3 HTTP connections,
  heap freed from ~10 KB to ~25 KB.
* The firmware doesn't answer ping (no ICMP); check liveness over MQTT or HTTP.

---

## Heat tests (2026-11-27)

| Run | Gains | Result |
|---|---|---|
| 1: 62 → 150 °F | Kp 3, Ki 0.1, Kd 0 | 9.5 min warm-up, **14 °F overshoot** (heat stored in the element) |
| 2: 86 → 225 °F | Kp 3, Ki 0.05, Kd 10 | no overshoot, but stalled 4–10 °F short |
| 3: 88 → 225 °F | Kp 3, Ki 0.2, Kd 6, then **Ki 0.35, Kd 5** live | reached 225 °F, **no overshoot** |

Fitted oven model (1 °C RMS on run 1): ~800 J/K element behind ~4.5 W/K, ~4.8
kJ/K cabinet, sensor lag ~75 s, heat loss ~4.3 W/°C (about 35% more when hot).
The door cut-off works (relay off within 2 s). Logs of runs 1 and 3, the fitting
and gain-sweep tools and the thermal bench sim are in [`tools/`](https://github.com/jason4short/freefall-710/blob/electric_710/tools) of the firmware repo.

---

## Using it day to day

### iOS app (`ios/Smoker710`)

Build and install with `./deploy.sh` (personal team, connected iPhone). Modes in
Settings → Connection:

| Mode | Talks to | Notes |
|---|---|---|
| **Direct** | the smoker's web API | No Mac or broker needed. No PID changes, no probe-target sync |
| **MQTT** | the broker | Full features; publishes probe targets for notifications |
| Demo | a simulated smoker | |

The app also does BLE WiFi setup and shows a red banner for heater faults.

### MQTT broker and notifications (on the Mac for now)

* **Broker**: Mosquitto as a LaunchAgent `local.masterbuilt.mosquitto`
  (`mqtt/mosquitto.conf`, port 1883, anonymous, persistence on), log
  `logs/mosquitto.log`.
* **Push notifications**: `notify/ntfy_watch.py` as LaunchAgent
  `local.masterbuilt.ntfywatch`, log `logs/ntfy_watch.log`. Sends through
  ntfy.sh to the private topic in `~/.config/masterbuilt/ntfy_topic` (subscribe
  in the ntfy iOS app; treat the name as a password). Alerts: heater fault,
  offline 3 min / back online, at temperature, temperature dropping, door open
  2 min, timer done, probe almost done / done.
  * Probe targets: set by the app in MQTT mode, or
    `python3 notify/ntfy_watch.py --target 1 165`. Test: `--test`.
* **Limits**: needs the Mac awake. The Mac's **WireGuard VPN blocks phone↔Mac
  traffic**, so MQTT mode from the phone fails while it's on (Direct mode is unaffected).

### Topics (`masterbuilt/710/…`, see [`doc/contract.md`](https://github.com/jason4short/freefall-710/blob/electric_710/doc/contract.md))

Telemetry (retained): `status`, `temp`, `target`, `heating`, `relay`, `power`,
`door`, `probe/1..4`, `pid`, `timer/current`, `timer/target`, `rssi`, `errors`,
`unit`, `heap`, `net`. Commands: `set/target`, `set/power`, `set/pid` with
`{"id","value"}`, answered on `ack`. Probe targets: `alarm/probe/<n>`.

---

## Open items

1. **WiFi dropout root cause.** Three drops on the first installed hour; since
   the watchdog and heap fixes, none in 1 h 40 min. If it recurs, the `net`
   topic shows the driver's disconnect reason.
2. **Probes** untested (none on hand).
3. **Raspberry Pi**: move the broker and ntfy watcher off the Mac (systemd
   services), point the smoker at it over BLE and the app in Settings.
4. **Direct-mode probe targets**: app → smoker over HTTP, firmware republishes
   them, so notifications work without the phone reaching the broker.
5. **Lock down updates over WiFi** (no auth on `/api/ota` today); roadmap Phase 7.
6. **Bootloader rollback** isn't enabled: an image that crashes before its health
   check needs the serial header.
7. Hardware: thermal fuse on the element; antenna upgrade.

Full plan and history: [ROADMAP.md](ROADMAP.md).

---

## Other files

| Path | What |
|---|---|
| `tools/robust_read.py` | Chunked, MD5-verified, resumable flash reader (read-only) |
| `tools/esp_app2elf.py` | Turns the active app image into an ELF for Ghidra |
| `logs/` | Broker and watcher logs (local, not in the repo) |

## Capturing an app's traffic (MITM how-to)

How we found the cloud API. Reusable for any iPhone app that respects the system
proxy and doesn't pin certificates.

1. **Proxy:** `.venv/bin/mitmdump --listen-host 0.0.0.0 --listen-port 8888 --set block_global=false -w capture/app.flows`.
   This creates a fresh certificate authority in `~/.mitmproxy/` on first run.
2. **Phone proxy:** WiFi > (i) > Configure Proxy > Manual, Mac IP, port 8888.
3. **Install the certificate:** serve `~/.mitmproxy/mitmproxy-ca-cert.cer` as `.crt`
   (`python3 -m http.server 8000`) and open `http://<mac-ip>:8000/mitm.crt` in Safari.
   `mitm.it` gets upgraded to HTTPS by Safari, so it doesn't work.
   Then Settings > General > VPN & Device Management > Install (asks for your passcode).
4. **Trust it:** Settings > General > About > Certificate Trust Settings > on.
5. **Read flows:** `.venv/bin/mitmdump -nr capture/app.flows --flow-detail 4 "~u <url-part>"`.
6. **If an app is missing from the capture:** it isn't using the proxy, or it pins
   certificates. Use `rvictl -s <UDID>` plus `sudo tcpdump -i rvi0` over USB to see
   every connection, with process names. Encrypted traffic still shows the hostnames.
7. **Clean up every time:** proxy Off, remove the profile, `rm -rf ~/.mitmproxy`
   (the private key is what makes a trusted certificate dangerous). Captures contain
   tokens: keep them private.

Apple and Google apps pin their certificates, so their handshakes fail. That's
expected, not a setup problem.

## Cleanup reminders

* iPhone: WiFi proxy **Off**; remove the mitmproxy profile (Settings > General >
  VPN & Device Management).
* The ESP32 boards at .242 / .230 run a separate `wifi-motion` project. Don't wipe them.
* Secrets to keep private (never committed; see `.gitignore`): flash backups,
  traffic captures, `~/.config/masterbuilt/token`, `~/.config/masterbuilt/ntfy_topic`.

## License

This repo (app, tools, docs): [MIT](LICENSE). The firmware in
[freefall-710](https://github.com/jason4short/freefall-710) is GPL-3.0, as FreeFall is.
