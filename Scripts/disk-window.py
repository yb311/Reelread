#!/usr/bin/env python3
"""Writes the .DS_Store that tells the Finder how the disk image opens: a small window without bars, the app on the
left and the Applications folder on the right. Written directly, because asking the Finder to arrange a window needs
somebody at the screen. Usage: disk-window.py <file>"""
import plistlib
import struct
import sys

WIDTH, HEIGHT, ICON = 540, 340, 112


def record(name, code, kind, data):
    if kind == b"blob":
        data = struct.pack(">I", len(data)) + data
    return (name.lower(), code), struct.pack(">I", len(name)) + name.encode("utf-16-be") + code + kind + data


def plist(value):
    return plistlib.dumps(value, fmt=plistlib.FMT_BINARY)


def place(x, y):
    return struct.pack(">IIII", x, y, 0xFFFFFFFF, 0xFFFF0000)


window = {
    "WindowBounds": "{{240, 200}, {%d, %d}}" % (WIDTH, HEIGHT),
    "ShowSidebar": False, "ContainerShowSidebar": False, "ShowToolbar": False,
    "ShowStatusBar": False, "ShowPathbar": False, "ShowTabView": False,
}
icons = {
    "viewOptionsVersion": 1, "backgroundType": 0, "arrangeBy": "none", "iconSize": float(ICON), "textSize": 13.0,
    "gridSpacing": 100.0, "gridOffsetX": 0.0, "gridOffsetY": 0.0, "labelOnBottom": True,
    "showIconPreview": True, "showItemInfo": False,
    "backgroundColorRed": 1.0, "backgroundColorGreen": 1.0, "backgroundColorBlue": 1.0,
}
records = sorted([
    record(".", b"bwsp", b"blob", plist(window)),
    record(".", b"icvp", b"blob", plist(icons)),
    record(".", b"vSrn", b"long", struct.pack(">I", 1)),
    record("Applications", b"Iloc", b"blob", place(390, 140)),
    record("Reelread.app", b"Iloc", b"blob", place(150, 140)),
])

# The file is a small heap of blocks whose sizes are powers of two: 32 bytes for its header, 32 that describe the tree,
# 2048 that list the blocks, and the one page of the tree.
LIST, PAGE = 0x800, 0x1000
tree = struct.pack(">IIIII", 2, 0, len(records), 1, PAGE)
page = struct.pack(">II", 0, len(records)) + b"".join(data for _, data in records)
assert len(page) <= PAGE
blocks = [LIST | 11, 0x20 | 5, PAGE | 12]
listing = struct.pack(">II", len(blocks), 0) + struct.pack(">256I", *blocks, *[0] * (256 - len(blocks)))
listing += struct.pack(">IB4sI", 1, 4, b"DSDB", 1)
for size in range(32):
    free = [1 << size] if 6 <= size <= 10 or 13 <= size <= 30 else []
    listing += struct.pack(">I", len(free)) + b"".join(struct.pack(">I", at) for at in free)

heap = bytearray(PAGE * 2)
heap[0:32] = struct.pack(">4sIII", b"Bud1", LIST, 0x800, LIST) + bytes.fromhex("0000100c000000870000200b00000000")
heap[0x20:0x20 + len(tree)] = tree
heap[LIST:LIST + len(listing)] = listing
heap[PAGE:PAGE + len(page)] = page
with open(sys.argv[1], "wb") as file:
    file.write(struct.pack(">I", 1) + heap)
