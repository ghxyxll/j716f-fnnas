#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""解析 QFIL Read Data 读出的 GPT, 生成刷写 rawprogram XML。

用法:
    python make-ufs-program.py --gpt gpt_dump.bin --list            # 只列出分区
    python make-ufs-program.py --gpt gpt_dump.bin --boot fnnas-j716f-boot.img \
        --rootfs fnnas_j716f_rootfs.img --rootfs-part userdata     # 生成 rawprogram XML

gpt_dump.bin 必须从 LBA0 开始连续读取 (QFIL Read Data: Start Sector 0)。
"""
import argparse
import math
import struct

EFI_PART = b"EFI PART"


def parse_gpt(dump):
    """dump: 从 LBA0 开始的字节流。返回 (sector_size, [(name, start, count), ...])"""
    sector_size = 512
    # 定位 GPT 头 (LBA1, 但有些设备 4K 扇区)
    for ss in (512, 4096):
        if dump[ss:ss + 5] == EFI_PART[:5]:
            sector_size = ss
            break
    hdr_off = sector_size  # GPT 头在 LBA1
    hdr = dump[hdr_off:hdr_off + 92]
    sig, _, _, _, _, _, _, _, _, _, ptab_lba, n_parts, psize, _ = \
        struct.unpack("<8sIIIIQQQQ16sQIII", hdr[:92])
    assert sig == EFI_PART, f"GPT 头不存在: {sig}"
    parts = []
    base = ptab_lba * sector_size
    for i in range(n_parts):
        e = dump[base + i * psize: base + (i + 1) * psize]
        if e[:16] == b"\x00" * 16:
            continue
        _, pstart, pend, _, name = struct.unpack("<16sQQQ64s", e[:80])
        label = name.decode("utf-16-le").rstrip("\x00")
        parts.append((label, pstart, pend - pstart + 1))
    return sector_size, parts


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--gpt", required=True, help="QFIL Read Data 导出的 LBA0 起始 dump")
    ap.add_argument("--list", action="store_true", help="仅列出分区")
    ap.add_argument("--boot", help="boot_a 镜像 (fnnas-j716f-boot.img)")
    ap.add_argument("--rootfs", help="rootfs 整盘 btrfs 镜像")
    ap.add_argument("--rootfs-part", default="userdata",
                    help="rootfs 目标分区名 (默认 userdata)")
    ap.add_argument("--out", default="rawprogram_ufs.xml")
    args = ap.parse_args()

    dump = open(args.gpt, "rb").read()
    ss, parts = parse_gpt(dump)
    print(f"扇区大小: {ss}")
    print(f"{'#':<3}{'分区名':<28}{'起始扇区':>12}{'扇区数':>14}{'大小':>12}")
    for i, (name, start, cnt) in enumerate(parts):
        print(f"{i+1:<3}{name:<28}{start:>12}{cnt:>14}{cnt * ss / 1024**3:>10.2f} GiB")
    if args.list or (not args.boot and not args.rootfs):
        return

    entries = []
    if args.boot:
        pm = [p for p in parts if p[0].lower() in ("boot_a", "boot")]
        assert pm, "GPT 里找不到 boot_a 分区"
        entries.append(("boot_a", pm[0][1], args.boot))
    if args.rootfs:
        pm = [p for p in parts if p[0].lower() == args.rootfs_part.lower()]
        assert pm, f"GPT 里找不到分区 {args.rootfs_part}"
        entries.append((args.rootfs_part, pm[0][1], args.rootfs))

    xml = ['<?xml version="1.0" ?>\n<data>']
    ok = True
    for name, start, img_path in entries:
        img_size = __import__("os").path.getsize(img_path)
        need = math.ceil(img_size / ss)
        avail = [p[2] for p in parts if p[0] == name][0]
        print(f"\n{name}: 镜像 {img_path} ({img_size / 1024**3:.2f} GiB, "
              f"{need} 扇区) -> 起始扇区 {start} (分区容量 {avail} 扇区)")
        if need > avail:
            print(f"  *** 错误: 镜像比分区大 ({need} > {avail}), 未写入此条目 ***")
            ok = False
            continue
        xml.append(
            f'<program sector_size="{ss}" file_sector_offset="0" '
            f'filename="{img_path}" label="{name}" '
            f'physical_partition_number="0" start_sector="{start}" '
            f'num_sectors="{need}"/>')
    xml.append("</data>")
    if ok:
        open(args.out, "w", encoding="ascii").write("\n".join(xml) + "\n")
        print(f"\n已生成 {args.out}, 在 QFIL 中: 选 'Flat Build' 目录含镜像文件, "
              f"加载该 XML 后 Download。")


if __name__ == "__main__":
    main()
