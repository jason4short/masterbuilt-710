#!/usr/bin/env python3
"""Smoker push notifications: watch the FreeFall 710 over MQTT, alert via ntfy.

Runs next to the MQTT broker (the Mac today, a Raspberry Pi later). Reads the
topics in freefall_800/doc/contract.md and POSTs alerts to
https://ntfy.sh/<topic>, which the ntfy iOS app turns into push notifications.

The topic name is private (anyone who knows it can read or send) and lives in
~/.config/masterbuilt/ntfy_topic.

Probe targets: retained MQTT messages on masterbuilt/710/alarm/probe/<n> with a
temperature in F (empty to clear). Set them with:
    ntfy_watch.py --target 1 165      # probe 1 done at 165 F
    ntfy_watch.py --target 1 off
    ntfy_watch.py --test              # send a test notification

Stdlib only; uses mosquitto_sub / mosquitto_pub for MQTT.
"""

import argparse
import json
import os
import subprocess
import sys
import time
import urllib.request

ROOT = "masterbuilt/710"
BROKER = os.environ.get("MQTT_HOST", "127.0.0.1")
SUB = os.environ.get("MOSQUITTO_SUB", "/opt/homebrew/bin/mosquitto_sub")
PUB = os.environ.get("MOSQUITTO_PUB", "/opt/homebrew/bin/mosquitto_pub")
NTFY = os.environ.get("NTFY_SERVER", "https://ntfy.sh")
TOPIC_FILE = os.path.expanduser("~/.config/masterbuilt/ntfy_topic")

OFFLINE_AFTER_S = 900     # offline this long, while cooking, before alerting (short drops aren't actionable)
DOOR_OPEN_AFTER_S = 120   # door open while powered
DROP_BELOW_F = 25         # this far under the setpoint (after reaching it)...
DROP_AFTER_S = 300        # ...for this long
NEAR_F = 10               # probe "almost done" margin
AT_TEMP_F = 3             # chamber "at temperature" margin

FAULT_TEXT = {
    "overTemp": "over-temperature",
    "sensorLost": "chamber sensor lost",
    "noTempRise": "heating but the temperature isn't rising",
}


def topic_name():
    with open(TOPIC_FILE) as f:
        return f.read().strip()


def notify(title, message, priority="default", tags=""):
    """POST one notification to ntfy. Never raises: a failed alert is logged."""
    req = urllib.request.Request(
        f"{NTFY}/{topic_name()}",
        data=message.encode(),
        headers={"Title": title, "Priority": priority, "Tags": tags},
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=10) as r:
            ok = r.status == 200
    except Exception as e:  # network down, ntfy unreachable
        ok = False
        print(f"{time.strftime('%H:%M:%S')} ntfy failed: {e}", flush=True)
    print(f"{time.strftime('%H:%M:%S')} {'sent' if ok else 'FAILED'} [{priority}] {title}: {message}", flush=True)


def num(text):
    try:
        return float(text)
    except ValueError:
        return None


class Watcher:
    def __init__(self):
        self.v = {}               # latest payload per topic suffix
        self.offline_since = None
        self.offline_alerted = False
        self.faults = []
        self.door_since = None
        self.door_alerted = False
        self.at_temp = False      # reached the setpoint since power-on
        self.drop_since = None
        self.drop_alerted = False
        self.probe_state = {}     # n -> "none" | "near" | "done"
        self.timer_alerted = False

    def get(self, key):
        return self.v.get(key)

    def on_message(self, key, payload):
        prev = self.v.get(key)
        self.v[key] = payload
        if key == "errors":
            try:
                faults = [f for f in json.loads(payload) if isinstance(f, str)]
            except ValueError:
                faults = []
            if faults and faults != self.faults:
                names = ", ".join(FAULT_TEXT.get(f, f) for f in faults)
                notify("Heater shut off", f"{names}. Turn the smoker off and on to reset.", "urgent", "fire,warning")
            self.faults = faults
        elif key == "power" and payload != prev:
            if payload == "true":
                self.at_temp = False
                self.drop_alerted = False
            else:
                self.door_since = None
        elif key == "timer/current":
            minutes = num(payload)
            if minutes is not None and minutes <= 0 and not self.timer_alerted and self.get("timer/target") not in (None, "null"):
                notify("Timer done", "The smoker's timer has finished.", "high", "alarm_clock")
                self.timer_alerted = True
            elif minutes is not None and minutes > 0:
                self.timer_alerted = False
        elif key.startswith("probe/") or key.startswith("alarm/probe/"):
            self.check_probe(key.rsplit("/", 1)[1])

    def check_probe(self, n):
        temp = num(self.get(f"probe/{n}") or "")
        target = num(self.get(f"alarm/probe/{n}") or "")
        if temp is None or target is None:
            self.probe_state.pop(n, None)
            return
        state = self.probe_state.get(n, "none")
        if temp >= target and state != "done":
            notify(f"Probe {n} done", f"Probe {n} reached {temp:.0f}°F (target {target:.0f}°F).", "high", "poultry_leg,tada")
            self.probe_state[n] = "done"
        elif temp >= target - NEAR_F and state == "none":
            notify(f"Probe {n} almost done", f"Probe {n} at {temp:.0f}°F, {target - temp:.0f}°F to go.", "default", "hourglass")
            self.probe_state[n] = "near"
        elif temp < target - NEAR_F - 5:
            self.probe_state[n] = "none"

    def tick(self, now):
        """Time-based rules, run about once a second."""
        status = self.get("status")
        if status == "offline":
            self.offline_since = self.offline_since or now
            # Only while it was last known to be on: an idle smoker dropping off Wi-Fi isn't news.
            if not self.offline_alerted and now - self.offline_since >= OFFLINE_AFTER_S and self.get("power") == "true":
                notify("Smoker offline", "No contact for 15 minutes while cooking. It keeps regulating on its own; check its power and Wi-Fi.", "high", "warning")
                self.offline_alerted = True
        elif status == "online":
            if self.offline_alerted:
                notify("Smoker back online", "Contact restored.", "low", "white_check_mark")
            self.offline_since = None
            self.offline_alerted = False

        powered = self.get("power") == "true"
        door_open = self.get("door") == "open"
        if powered and door_open:
            self.door_since = self.door_since or now
            if not self.door_alerted and now - self.door_since >= DOOR_OPEN_AFTER_S:
                notify("Door open", "The smoker door has been open for 2 minutes; the heater is off while it's open.", "high", "door")
                self.door_alerted = True
        else:
            self.door_since = None
            self.door_alerted = False

        temp = num(self.get("temp") or "")
        target = num(self.get("target") or "")
        if powered and temp is not None and target and target > 0:
            if not self.at_temp and temp >= target - AT_TEMP_F:
                notify("Smoker at temperature", f"Chamber {temp:.0f}°F (set {target:.0f}°F). Food can go in.", "default", "fire")
                self.at_temp = True
            if self.at_temp and temp < target - DROP_BELOW_F and not door_open:
                self.drop_since = self.drop_since or now
                if not self.drop_alerted and now - self.drop_since >= DROP_AFTER_S:
                    notify("Temperature dropping", f"Chamber {temp:.0f}°F, {target - temp:.0f}°F under the setpoint for 5 minutes.", "high", "thermometer")
                    self.drop_alerted = True
            else:
                self.drop_since = None
                if temp >= target - AT_TEMP_F:
                    self.drop_alerted = False


def watch():
    w = Watcher()
    print(f"{time.strftime('%H:%M:%S')} watching {ROOT} on {BROKER}", flush=True)
    while True:
        proc = subprocess.Popen(
            [SUB, "-h", BROKER, "-t", f"{ROOT}/#", "-v"],
            stdout=subprocess.PIPE, text=True, bufsize=1,
        )
        os.set_blocking(proc.stdout.fileno(), False)
        last_tick = 0.0
        while proc.poll() is None:
            line = proc.stdout.readline()
            if line:
                topic, _, payload = line.rstrip("\n").partition(" ")
                if topic.startswith(ROOT + "/"):
                    w.on_message(topic[len(ROOT) + 1:], payload)
            else:
                time.sleep(0.2)
            now = time.time()
            if now - last_tick >= 1:
                w.tick(now)
                last_tick = now
        print(f"{time.strftime('%H:%M:%S')} mosquitto_sub exited ({proc.returncode}); retrying in 5 s", flush=True)
        time.sleep(5)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--test", action="store_true", help="send a test notification and exit")
    ap.add_argument("--target", nargs=2, metavar=("PROBE", "TEMP_F"), help="set probe target (or 'off') and exit")
    args = ap.parse_args()
    if args.test:
        notify("Smoker notifications on", "This is a test from the smoker watcher.", "default", "fire")
        return
    if args.target:
        n, t = args.target
        payload = "" if t.lower() == "off" else str(float(t))
        cmd = [PUB, "-h", BROKER, "-t", f"{ROOT}/alarm/probe/{n}", "-r"]
        cmd += ["-n"] if payload == "" else ["-m", payload]
        subprocess.run(cmd, check=True)
        print(f"probe {n} target {'cleared' if payload == '' else payload + ' F'}")
        return
    watch()


if __name__ == "__main__":
    sys.exit(main())
