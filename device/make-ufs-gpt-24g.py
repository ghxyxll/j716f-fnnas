#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""把 J716F UFS 的 userdata 分区收缩为固定 24GiB, 剩余空间新建 fnnas_data 分区。

这样 fnOS 与 x86 机型一样: 同一块磁盘上 sda18 = 系统安装(24GiB),
sda19 = 空闲分区, 在「创建存储空间」中选它即可建存储空间 1 (84GiB)。

用法:
    python make-ufs-gpt-24g.py --gpt-dir work/gpt --out-dir D:/FNNAS/9008

输入 gpt_primary.bin / gpt_backup.bin 从已启动设备导出:
    dd if=/dev/sda bs=4096 count=34 of=/tmp/gpt_primary.bin
    dd if=/dev/sda bs=4096 skip=30693342 count=34 of=/tmp/gpt_backup.bin
(扇区大小 4096, 磁盘总扇区 30693376)
"""
import argparse
import os
import struct
import uuid
import zlib

SS = 4096
DISK_SECTORS = 30693376
USERDATA_START = 2315048
ROOTFS_SECTORS = 24 * 1024**3 // SS  # 6291456 = 24GiB
LINUX_FS_GUID = uuid.UUID("0FC63DAF-8483-4772-8E79-3D69D8477DE4")
HDR_FMT = "<8sIIIIQQQQ16sQIII"


def parse_hdr(buf, off):
    h = struct.unpack(HDR_FMT, buf[off:off + 92])
    assert h[0] == b"EFI PART", f"GPT header missing at {off}"
    return dict(zip(
        ("sig", "rev", "hsize", "crc", "res", "cur", "bak", "first", "last",
         "guid", "ptab", "nparts", "psize", "pcrc"), h))


def fix_hdr_crc(buf, off, h):
    h["crc"] = 0
    b = bytearray(buf)
    b[off:off + 92] = struct.pack(HDR_FMT, *[h[k] for k in
        ("sig", "rev", "hsize", "crc", "res", "cur", "bak", "first", "last",
         "guid", "ptab", "nparts", "psize", "pcrc")])
    crc = zlib.crc32(bytes(b[off:off + h["hsize"]])) & 0xffffffff
    h["crc"] = crc
    b[off:off + 92] = struct.pack(HDR_FMT, *[h[k] for k in
        ("sig", "rev", "hsize", "crc", "res", "cur", "bak", "first", "last",
         "guid", "ptab", "nparts", "psize", "pcrc")])
    return bytes(b)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--gpt-dir", default="work/gpt")
    ap.add_argument("--out-dir", default="D:/FNNAS/9008")
    ap.add_argument("--boot", default="fnnas-j716f-boot-v9.img")
    ap.add_argument("--rootfs", default="fnnas_j716f_rootfs_ext4_24g.img")
    ap.add_argument("--boot-xml", default="rawprogram_boot_v9.xml")
    args = ap.parse_args()

    prim = open(os.path.join(args.gpt_dir, "gpt_primary.bin"), "rb").read()
    bak = open(os.path.join(args.gpt_dir, "gpt_backup.bin"), "rb").read()
    hp = parse_hdr(prim, SS)
    hb = parse_hdr(bak, 33 * SS)
    assert hp["nparts"] == 32 and hp["psize"] == 128
    assert hp["ptab"] == 2 and hp["last"] == 30693370

    pt_off = hp["ptab"] * SS
    entries = [bytearray(prim[pt_off + i * 128: pt_off + (i + 1) * 128])
               for i in range(hp["nparts"])]

    # 条目 17: userdata -> 24GiB
    e = entries[17]
    tp, pg, st, en, attr, nm = struct.unpack("<16s16sQQQ64s", bytes(e[:120]))
    assert st == USERDATA_START
    assert nm.decode("utf-16-le").rstrip("\x00") == "userdata"
    new_end = st + ROOTFS_SECTORS - 1
    struct.pack_into("<QQ", e, 32, st, new_end)

    # 条目 18: fnnas_data -> 剩余全部空间
    e2 = entries[18]
    assert e2[:16] == b"\x00" * 16, "条目 18 已被占用"
    struct.pack_into("<16s16sQQQ64s", e2, 0,
                     LINUX_FS_GUID.bytes_le,
                     uuid.uuid4().bytes_le,
                     new_end + 1, hp["last"], 0,
                     "fnnas_data".encode("utf-16-le").ljust(72, b"\x00"))

    table = b"".join(bytes(x) for x in entries)
    pcrc = zlib.crc32(table) & 0xffffffff
    hp["pcrc"] = pcrc
    hb["pcrc"] = pcrc
    prim = bytearray(prim)
    prim[pt_off:pt_off + len(table)] = table
    prim = fix_hdr_crc(prim, SS, hp)

    # 备份 GPT: 只需写 LBA30693371(表) + LBA30693375(头) 共 5 扇区
    bak_patch = bytearray(5 * SS)
    bak_patch[0:len(table)] = table
    hb["ptab"] = DISK_SECTORS - 5
    bak_patch = fix_hdr_crc(bak_patch, 4 * SS, hb)

    os.makedirs(args.out_dir, exist_ok=True)
    pnew = os.path.join(args.out_dir, "gpt_primary_24g.bin")
    bnew = os.path.join(args.out_dir, "gpt_backup_24g.bin")
    # 主表补丁从 LBA1 开始 (33 扇区: 头 + 表 + 保留)
    open(pnew, "wb").write(prim[SS:34 * SS])
    open(bnew, "wb").write(bak_patch)

    print(f"userdata: {st}..{new_end} ({ROOTFS_SECTORS} 扇区 = 24GiB)")
    print(f"fnnas_data: {new_end + 1}..{hp['last']} "
          f"({hp['last'] - new_end} 扇区 = {(hp['last'] - new_end) * SS / 1024**3:.2f} GiB)")
    print(f"GPT CRC: {hex(pcrc)}, 主表补丁 {os.path.getsize(pnew)} B, 备份补丁 {os.path.getsize(bnew)} B")

    # 读取已验证的 boot XML 条目, 加上 GPT 补丁和 24G rootfs
    boot_entries = []
    for line in open(args.boot_xml, encoding="ascii"):
        if "<program" in line:
            boot_entries.append(line.strip())

    xml = ['<?xml version="1.0" ?>', '<data>']
    xml.append(f'  <program SECTOR_SIZE_IN_BYTES="4096" file_sector_offset="0" '
               f'filename="gpt_primary_24g.bin" label="gpt" '
               f'physical_partition_number="0" start_sector="1" '
               f'num_partition_sectors="33" num_sectors="33"/>')
    xml.append(f'  <program SECTOR_SIZE_IN_BYTES="4096" file_sector_offset="0" '
               f'filename="gpt_backup_24g.bin" label="gpt_backup" '
               f'physical_partition_number="0" start_sector="30693371" '
               f'num_partition_sectors="5" num_sectors="5"/>')
    xml.extend(boot_entries)
    xml.append(f'  <program SECTOR_SIZE_IN_BYTES="4096" file_sector_offset="0" '
               f'filename="{args.rootfs}" label="userdata" '
               f'physical_partition_number="0" start_sector="{USERDATA_START}" '
               f'num_partition_sectors="28378323" num_sectors="{ROOTFS_SECTORS}"/>')
    xml.append("</data>")
    out_xml = os.path.join(args.out_dir, "rawprogram_24g.xml")
    open(out_xml, "w", encoding="ascii").write("\n".join(xml) + "\n")
    print("已生成", out_xml)


if __name__ == "__main__":
    main()
