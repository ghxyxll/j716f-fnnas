#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""把 fnnas rootfs 裸镜像写入 USB 移动硬盘（Windows / Linux 通用）。

用法 (Windows 管理员 PowerShell/CMD):
    python write-usb-image.py --list                 # 列出物理磁盘
    python write-usb-image.py --image fnnas_j716f_rootfs.img --disk 2

危险操作: 目标磁盘全部数据会被覆盖。必须先用 --list 和系统磁盘管理确认
目标盘编号, 整盘写入后移动硬盘上原有数据不可恢复。
"""
import argparse
import os
import sys
import time

CHUNK = 4 * 1024 * 1024  # 4 MiB


def list_disks():
    if os.name == "nt":
        os.system("powershell -NoProfile -Command \"Get-Disk | "
                  "Format-Table Number,FriendlyName,Size,PartitionStyle,OperationalStatus -Auto\"")
    else:
        os.system("lsblk -d -o NAME,SIZE,MODEL,TRAN")


def target_path(disk):
    if os.name == "nt":
        return f"\\\\.\\PhysicalDrive{disk}"
    return f"/dev/{disk}"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--list", action="store_true", help="仅列出磁盘")
    ap.add_argument("--image", help="要写入的裸镜像文件 (解压后的 .img)")
    ap.add_argument("--disk", help="目标磁盘编号 (Windows: Get-Disk 的 Number; Linux: sdb 等)")
    args = ap.parse_args()

    if args.list or (not args.image and not args.disk):
        list_disks()
        return

    if not (args.image and args.disk):
        ap.error("需要同时提供 --image 和 --disk")
    if not os.path.isfile(args.image):
        sys.exit(f"镜像文件不存在: {args.image}")

    tgt = target_path(args.disk)
    img_size = os.path.getsize(args.image)

    print(f"目标磁盘 : {tgt}")
    print(f"镜像     : {args.image}  ({img_size / 1024**3:.2f} GiB)")
    if os.name == "nt":
        os.system("powershell -NoProfile -Command \"Get-Partition -DiskNumber "
                  f"{args.disk} 2>$null | Format-Table DriveLetter,Size -Auto\"")
    print()
    print("*** 该磁盘上的全部数据将被覆盖删除！***")
    confirm = input("请输入要继续写入的磁盘编号 (输入错误编号可中止): ").strip()
    if confirm != str(args.disk):
        sys.exit("编号不一致, 已中止。")

    flags = os.O_WRONLY | os.O_BINARY if os.name == "nt" else os.O_WRONLY
    with open(args.image, "rb") as src, open(tgt, "wb", buffering=0) as dst:
        # 打开前防止 Windows 句柄缓存问题: 写零触发对齐
        written = 0
        t0 = time.time()
        while True:
            buf = src.read(CHUNK)
            if not buf:
                break
            dst.write(buf)
            written += len(buf)
            pct = written * 100 // img_size
            speed = written / max(time.time() - t0, 0.1) / 1024**2
            print(f"\r写入 {pct:3d}%  {written / 1024**3:6.2f} GiB  {speed:5.1f} MiB/s", end="")
        dst.flush()
        os.fsync(dst.fileno())
    print("\n完成。USB 盘可以拔出并接到平板上了。")


if __name__ == "__main__":
    main()
