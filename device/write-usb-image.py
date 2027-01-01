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
import ctypes
import os
import subprocess
import sys
import time

CHUNK = 4 * 1024 * 1024  # 4 MiB


def ps_run(cmd):
    """静默执行 PowerShell 命令, 返回是否成功。"""
    r = subprocess.run(["powershell", "-NoProfile", "-Command", cmd],
                       capture_output=True, text=True)
    return r.returncode == 0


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


INVALID_HANDLE = ctypes.c_void_p(-1).value  # 0xFFFFFFFFFFFFFFFF


def _make_k32():
    k32 = ctypes.WinDLL("kernel32", use_last_error=True)
    k32.CreateFileW.restype = ctypes.c_void_p
    k32.CreateFileW.argtypes = [ctypes.c_wchar_p, ctypes.c_ulong, ctypes.c_ulong,
                                ctypes.c_void_p, ctypes.c_ulong, ctypes.c_ulong,
                                ctypes.c_void_p]
    k32.WriteFile.restype = ctypes.c_int
    k32.WriteFile.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_ulong,
                              ctypes.POINTER(ctypes.c_ulong), ctypes.c_void_p]
    k32.FlushFileBuffers.argtypes = [ctypes.c_void_p]
    k32.CloseHandle.argtypes = [ctypes.c_void_p]
    return k32


def _try_open(k32, tgt):
    return k32.CreateFileW(tgt, 0x40000000, 0x1 | 0x2,  # GENERIC_WRITE, share R|W
                           None, 0x3, 0, None)          # OPEN_EXISTING


def win_open_raw(tgt, disk):
    """Windows: 以 FILE_SHARE_READ|WRITE 共享模式打开物理磁盘句柄。
    打开失败时自动把磁盘脱机(释放卷句柄)后重试。"""
    k32 = _make_k32()
    h = _try_open(k32, tgt)
    if h is None or h == INVALID_HANDLE:
        err = ctypes.get_last_error()
        if err == 5:
            sys.exit("拒绝访问: 请务必以管理员身份运行 PowerShell。")
        print(f"直接打开失败 (WinError {err}, 卷可能被占用), 自动将磁盘脱机后重试...")
        ps_run(f"Set-Disk -Number {disk} -IsOffline $true")
        time.sleep(1.5)
        h = _try_open(k32, tgt)
        if h is None or h == INVALID_HANDLE:
            err = ctypes.get_last_error()
            ps_run(f"Set-Disk -Number {disk} -IsOffline $false")
            sys.exit(f"打开 {tgt} 失败, WinError {err} (已将磁盘重新联机)。")
        print("脱机后打开成功。")
        return h, k32, True
    return h, k32, False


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

    t0 = time.time()
    written = 0
    was_offlined = False
    with open(args.image, "rb") as src:
        if os.name == "nt":
            handle, k32, was_offlined = win_open_raw(tgt, args.disk)
            read = src.read(CHUNK)
            while read:
                to_write = ctypes.c_ulong(0)
                if not k32.WriteFile(handle, read, len(read),
                                     ctypes.byref(to_write), None):
                    err = ctypes.get_last_error()
                    sys.exit(f"写入失败 WinError {err} (写到 {written} 字节处)")
                written += to_write.value
                pct = written * 100 // img_size
                speed = written / max(time.time() - t0, 0.1) / 1024**2
                print(f"\r写入 {pct:3d}%  {written / 1024**3:6.2f} GiB  "
                      f"{speed:5.1f} MiB/s", end="")
                read = src.read(CHUNK)
            k32.FlushFileBuffers(handle)
            k32.CloseHandle(handle)
            if was_offlined:
                print("磁盘重新联机...")
                ps_run(f"Set-Disk -Number {args.disk} -IsOffline $false")
        else:
            with open(tgt, "wb", buffering=0) as dst:
                while True:
                    read = src.read(CHUNK)
                    if not read:
                        break
                    dst.write(read)
                    written += len(read)
                    pct = written * 100 // img_size
                    speed = written / max(time.time() - t0, 0.1) / 1024**2
                    print(f"\r写入 {pct:3d}%  {written / 1024**3:6.2f} GiB  "
                          f"{speed:5.1f} MiB/s", end="")
                dst.flush()
                os.fsync(dst.fileno())
    print("\n完成。USB 盘可以拔出并接到平板上了。")


if __name__ == "__main__":
    main()
