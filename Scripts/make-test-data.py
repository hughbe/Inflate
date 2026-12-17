#!/usr/bin/env python3
"""Writes the compressed test data in Tests/InflateTests/Resources with Python's zlib module.

The inputs come from a seeded generator that the tests repeat (see TestInputs.swift), so only the compressed files are
kept. Run it from the package's folder: python3 Scripts/make-test-data.py
"""

import gzip
import json
import os
import zlib

MASK = (1 << 64) - 1
WORDS = ["the", "message", "from", "to", "subject", "calendar", "meeting", "attachment", "inflate", "deflate",
         "block", "stored", "fixed", "dynamic", "huffman", "code", "length", "distance", "literal", "window",
         "a", "of", "and", "in", "is", "for", "with", "on", "at", "by",
         "\n", "Alice", "Bob", "Carol", "2026", "12", "17", "rights", "protected", "outlook"]


class Generator:
    def __init__(self, seed):
        self.state = seed

    def next(self):
        self.state = (self.state * 6364136223846793005 + 1442695040888963407) & MASK
        return self.state


def random_bytes(count, seed):
    g = Generator(seed)
    return bytes(g.next() >> 56 for _ in range(count))


def text(count, seed):
    g = Generator(seed)
    out = bytearray()
    while len(out) < count:
        out += WORDS[g.next() % len(WORDS)].encode() + b" "
    return bytes(out[:count])


def repeats(count):
    out = bytearray(b"a" * 30000)
    for period in range(2, 8):
        pattern = bytes(range(0x41, 0x41 + period))
        out += (pattern * (10000 // period + 1))[:10000]
    out += text(count - len(out), 7)
    return bytes(out[:count])


INPUTS = {
    "empty": b"",
    "byte": b"x",
    "text": text(120_000, 1),
    "random": random_bytes(40_000, 2),
    "repeats": repeats(120_000),
}

DICTIONARY = text(2_000, 99)


def compress(data, level=6, wbits=15, mem_level=8, strategy=zlib.Z_DEFAULT_STRATEGY, zdict=None):
    if zdict is not None:
        c = zlib.compressobj(level, zlib.DEFLATED, wbits, mem_level, strategy, zdict)
    else:
        c = zlib.compressobj(level, zlib.DEFLATED, wbits, mem_level, strategy)
    return c.compress(data) + c.flush()


def main():
    folder = os.path.join("Tests", "InflateTests", "Resources")
    os.makedirs(folder, exist_ok=True)
    for name in os.listdir(folder):
        os.remove(os.path.join(folder, name))

    cases = []

    def add(file, input_name, fmt, data, dictionary=False):
        with open(os.path.join(folder, file), "wb") as f:
            f.write(data)
        cases.append({"file": file, "input": input_name, "format": fmt, "dictionary": dictionary})

    for name, data in INPUTS.items():
        for level in [0, 1, 6, 9]:
            add(f"{name}-level{level}.zz", name, "zlib", compress(data, level))
        if len(data) > 1:
            add(f"{name}-huffman.zz", name, "zlib", compress(data, strategy=zlib.Z_HUFFMAN_ONLY))
            add(f"{name}-rle.zz", name, "zlib", compress(data, strategy=zlib.Z_RLE))
            add(f"{name}-fixed.zz", name, "zlib", compress(data, strategy=zlib.Z_FIXED))
            add(f"{name}-window9.zz", name, "zlib", compress(data, wbits=9))
            add(f"{name}-memlevel1.zz", name, "zlib", compress(data, 9, mem_level=1))
        add(f"{name}.deflate", name, "deflate", compress(data, 6, wbits=-15))
        add(f"{name}.gz", name, "gzip", gzip.compress(data, mtime=0))

    add("text-dictionary.zz", "text", "zlib", compress(INPUTS["text"], zdict=DICTIONARY), dictionary=True)
    add("text-dictionary.deflate", "text", "deflate", compress(INPUTS["text"], wbits=-15, zdict=DICTIONARY), dictionary=True)

    # A gzip member with a file name, comment, extra field and header CRC, as gzip.compress writes none of these.
    payload = INPUTS["text"][:5000]
    header = bytearray(b"\x1f\x8b\x08\x1e\x00\x00\x00\x00\x00\x03")
    header += b"\x04\x00EXTR" + b"name.txt\x00" + b"a comment\x00"
    header += (zlib.crc32(bytes(header)) & 0xFFFF).to_bytes(2, "little")
    member = bytes(header) + compress(payload, wbits=-15) + zlib.crc32(payload).to_bytes(4, "little") + len(payload).to_bytes(4, "little")
    add("text-5000-header.gz", "text-5000", "gzip", member)
    # Two members one after another decompress to the two inputs joined.
    add("text-5000-twice.gz", "text-5000-twice", "gzip", member + member)

    with open(os.path.join(folder, "cases.json"), "w") as f:
        json.dump(cases, f, indent=1)
        f.write("\n")


if __name__ == "__main__":
    main()
