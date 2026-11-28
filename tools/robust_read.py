#!/usr/bin/env python3
"""Noise-tolerant ESP32 flash dump.

Reads flash in small chunks, checks each against the chip's own MD5
(flash_md5sum, computed on the ESP32), and retries a chunk after re-syncing
when the serial link glitches. Progress is kept in <out>.part so a later run
resumes where it stopped. Read-only: never writes to the chip.

Usage: robust_read.py PORT OUT [--size 0x800000] [--chunk 0x4000] [--baud 115200]
The chip must already be in download mode (IO0 low at reset).
"""
import argparse
import hashlib
import os
import sys
import time

from esptool.cmds import detect_chip


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("port")
    ap.add_argument("out")
    ap.add_argument("--size", type=lambda s: int(s, 0), default=0x800000)
    ap.add_argument("--chunk", type=lambda s: int(s, 0), default=0x4000)
    ap.add_argument("--baud", type=int, default=115200)
    ap.add_argument("--retries", type=int, default=20)
    args = ap.parse_args()

    part = args.out + ".part"
    done = os.path.getsize(part) if os.path.exists(part) else 0
    done -= done % args.chunk  # only keep whole chunks
    print(f"resuming at 0x{done:x}" if done else "starting at 0", flush=True)

    deadline = time.time() + 1800  # keep trying for 30 min; cold-start the chip if it wedges
    while True:
        esp = None
        try:
            esp = detect_chip(args.port, args.baud, "no-reset", connect_attempts=3)
            print(f"connected: {esp.get_chip_description()}", flush=True)
            esp = esp.run_stub()
            print("stub running", flush=True)
            break
        except Exception as e:
            if esp is not None:
                print(f"setup failed ({e}); retrying — cold-start the chip if this repeats", flush=True)
                try:
                    esp._port.close()
                except Exception:
                    pass
            if time.time() > deadline:
                sys.exit(f"never got a working session: {e}")
            time.sleep(2)

    with open(part, "r+b" if os.path.exists(part) else "wb") as f:
        f.truncate(done)
        f.seek(done)
        offset, t0, glitches = done, time.time(), 0
        while offset < args.size:
            length = min(args.chunk, args.size - offset)
            for attempt in range(1, args.retries + 1):
                try:
                    data = esp.read_flash(offset, length)
                    if hashlib.md5(data).hexdigest() != esp.flash_md5sum(offset, length):
                        raise ValueError("md5 mismatch")
                    break
                except Exception as e:  # noise: resync and retry this chunk
                    glitches += 1
                    print(f"  0x{offset:06x} attempt {attempt}: {e}", flush=True)
                    time.sleep(0.5)
                    try:
                        esp._port.reset_input_buffer()
                        esp.sync()
                    except Exception:
                        pass
            else:
                sys.exit(f"gave up at 0x{offset:x} after {args.retries} tries; rerun to resume")
            f.write(data)
            f.flush()
            offset += length
            if offset % 0x80000 == 0:
                rate = (offset - done) / max(time.time() - t0, 1)
                print(f"0x{offset:06x}/{args.size:#x}  {offset * 100 // args.size}%  "
                      f"{rate / 1024:.1f} KB/s  glitches={glitches}", flush=True)

    os.replace(part, args.out)
    os.chmod(args.out, 0o600)
    with open(args.out, "rb") as f:
        print("sha256", hashlib.sha256(f.read()).hexdigest())
    print(f"DONE -> {args.out}  ({glitches} glitches recovered)")


if __name__ == "__main__":
    main()
