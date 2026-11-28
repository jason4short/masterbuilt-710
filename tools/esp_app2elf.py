#!/usr/bin/env python3
"""Turn an ESP32 flash dump's app partition into an ELF that Ghidra can load.

Reads the partition table and otadata to find the app that actually boots,
splits its ESP image into segments, and writes a minimal ELF32 (Xtensa) with
one PT_LOAD per segment at its real load address. Local-only; reads the dump.

Usage: esp_app2elf.py DUMP.bin OUT.elf [--partition factory|ota_0|ota_1]
"""
import argparse
import struct

PT_OFFSET = 0x8000


def partitions(d):
    out = {}
    for i in range(PT_OFFSET, PT_OFFSET + 0xC00, 32):
        e = d[i:i + 32]
        if e[:2] != b"\xaa\x50":
            break
        t, s, off, size = e[2], e[3], *struct.unpack("<II", e[4:12])
        name = e[12:28].split(b"\0")[0].decode()
        out[name] = (t, s, off, size)
    return out


def active_app(d, parts):
    """factory unless otadata selects an ota slot (highest valid seq wins)."""
    ota = [n for n in ("ota_0", "ota_1") if n in parts]
    if "otadata" not in parts or not ota:
        return "factory"
    off = parts["otadata"][2]
    best = None
    for k in range(2):
        seq = struct.unpack("<I", d[off + k * 0x1000:off + k * 0x1000 + 4])[0]
        if seq not in (0, 0xFFFFFFFF) and (best is None or seq > best):
            best = seq
    if best is None:
        return "factory"
    return ota[(best - 1) % len(ota)]


def segments(img):
    assert img[0] == 0xE9, "not an ESP image"
    count = img[1]
    entry = struct.unpack("<I", img[4:8])[0]
    pos = 24  # 8-byte header + 16-byte extended header
    segs = []
    for _ in range(count):
        addr, length = struct.unpack("<II", img[pos:pos + 8])
        segs.append((addr, img[pos + 8:pos + 8 + length]))
        pos += 8 + length
    return entry, segs


def write_elf(path, entry, segs):
    ehsize, phsize = 52, 32
    data_off = ehsize + phsize * len(segs)
    ph, blob = b"", b""
    for addr, data in segs:
        flags = 5 if 0x40000000 <= addr < 0x40400000 or 0x400D0000 <= addr < 0x40400000 else 6  # R+X code, else R+W
        ph += struct.pack("<IIIIIIII", 1, data_off + len(blob), addr, addr, len(data), len(data), flags, 4)
        blob += data
    eh = struct.pack("<4sBBBBB7sHHIIIIIHHHHHH", b"\x7fELF", 1, 1, 1, 0, 0, b"\0" * 7,
                     2, 94, 1, entry, ehsize, 0, 0, ehsize, phsize, len(segs), 40, 0, 0)  # EM_XTENSA = 94
    with open(path, "wb") as f:
        f.write(eh + ph + blob)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("dump")
    ap.add_argument("out")
    ap.add_argument("--partition")
    a = ap.parse_args()
    d = open(a.dump, "rb").read()
    parts = partitions(d)
    name = a.partition or active_app(d, parts)
    _, _, off, size = parts[name]
    entry, segs = segments(d[off:off + size])
    print(f"partition {name} @ {off:#x}, entry {entry:#x}")
    for addr, data in segs:
        print(f"  segment {addr:#010x}  {len(data):#8x} bytes")
    write_elf(a.out, entry, segs)
    print(f"wrote {a.out}")


if __name__ == "__main__":
    main()
