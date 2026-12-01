#!/usr/bin/env python3
"""A stand-in for `uvcctl serve` that acts like a Pocket 3, so the server can be tested
without the camera. Same protocol: one request per stdin line, one reply line each.

Holds zoom, pan/tilt and roll in memory. If the file named by FAKE_HANG_FILE exists, it
stops answering (to test the server's timeout).
"""
import os
import struct
import sys
import time

FIRMWARE = os.environ.get("FAKE_FIRMWARE", "0100")
A = 3600   # arcseconds per degree
# selector: (struct format, min, max, current)
CTRL = {
    11: ["<H", (100,), (400,), [100]],                       # zoom 1.0-4.0x
    13: ["<ii", (-180 * A, -90 * A), (180 * A, 30 * A), [0, 0]],  # pan, tilt
    15: ["<h", (-10,), (10,), [0]],                          # roll
    6: ["<H", (0,), (4095,), [800]],                         # focus position
    8: ["<B", (0,), (1,), [1]],                              # autofocus on
}


def reply(words):
    hang = os.environ.get("FAKE_HANG_FILE")
    if hang and os.path.exists(hang):
        time.sleep(60)
    if words == ["info"]:
        return FIRMWARE
    if len(words) == 5 and words[0] == "get" and words[2] == "1" and int(words[3]) in CTRL:
        fmt, lo, hi, cur = CTRL[int(words[3])]
        vals = {"81": cur, "82": lo, "83": hi}.get(words[1])
        return struct.pack(fmt, *vals).hex() if vals is not None else "ERR 0xe0004051"
    if len(words) == 4 and words[0] == "set" and words[1] == "1" and int(words[2]) in CTRL:
        c = CTRL[int(words[2])]
        c[3] = list(struct.unpack(c[0], bytes.fromhex(words[3])))
        return ""
    return "ERR bad args"


if __name__ == "__main__":
    assert sys.argv[1:] == ["serve"], "the fake only does serve mode"
    for line in sys.stdin:
        print(reply(line.split()), flush=True)
