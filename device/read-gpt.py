#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""只读解析物理磁盘的 GPT 分区表, 显示分区名(不需要识别文件系统)。

用法 (管理员 PowerShell):
    python read-gpt.py 2
"""
import struct
import sys

DISK = sys.argv[1] if len(sys.argv) > 1 else "0"
SECTOR = 512

f = open(rf"\\.\PhysicalDrive{DISK}", "rb")
f.seek(SECTOR)  # GPT header 在 LBA1
hdr = f.read(92)
sig, rev, hsize, crc, _, cur, bak, first, last, guid, \
    ptab_lba, n_parts, psize, pcrc = struct.unpack("<8sIIIIQQQQ16sQIII", hdr[:92])
assert sig == b"EFI PART", f"不是 GPT 磁盘: {sig}"
print(f"GPT 头: {n_parts} 个分区条目, 条目大小 {psize}, 表位于 LBA {ptab_lba}")
f.seek(ptab_lba * SECTOR)
count = 0
for i in range(n_parts):
    e = f.read(psize)
    if e[:16] == b"\x00" * 16:
        continue
    pguid, pstart, pend, attrs, name = struct.unpack("<16sQQQ64s", e[:80])
    label = name.decode("utf-16-le").rstrip("\x00")
    size_gb = (pend - pstart + 1) * SECTOR / 1024**3
    count += 1
    print(f"{count}: name={label!r:24} start LBA={pstart:>10}  size={size_gb:.2f} GiB")
if count == 0:
    print("(GPT 头存在但分区表里没有条目)")
f.close()
