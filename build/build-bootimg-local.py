#!/usr/bin/env python3
"""本地重建 fnnas-j716f-boot.img (Windows 可用, 无需 Linux CI)
复刻 build/build-baseline.sh 的 [1]-[3] 步:
  1. 下载内核预编译产物 (Image/dtb/modules)
  2. 组装 initramfs (busybox + init + 模块 + python版depmod)
  3. mkbootimg v2 + avbtool hash footer -> fnnas-j716f-boot.img
"""
import os, sys, io, struct, shutil, subprocess, tarfile, urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT = os.path.join(ROOT, "out")
KB = "https://github.com/wanfanggreat/j716f-mainline-kernel/releases/download/kernel-m10-20261108"
AVB_SALT = "69d8f902460dbab8c79910cdc1338652cc31dee7ca004e13e740b0d0b3ce18aa"
BOOT_PART_SIZE = 100663296
CMDLINE = ("console=ttyMSM1,14745600n8 clk_ignore_unused pd_ignore_unused "
           "root=PARTLABEL=fnnas_root rootfstype=btrfs rootwait rw")
APPLETS = ("sh ash mount umount mknod mkdir ln cat echo ls grep sed sleep seq readlink "
           "tar gzip gunzip zcat modprobe insmod switch_root chroot sync dd realpath basename "
           "dirname chmod cp mv rm find head tail cut awk test printf uname mkfifo mdev").split()

os.makedirs(OUT, exist_ok=True)


def fetch(url, dest):
    if os.path.exists(dest) and os.path.getsize(dest) > 0:
        print(f"  缓存命中: {os.path.basename(dest)}")
        return
    print(f"  下载: {os.path.basename(dest)} ...", flush=True)
    # 走环境代理, 断点续传 + 多轮重试
    subprocess.run(["curl", "-fL", "--retry", "5", "--retry-all-errors",
                    "-C", "-", "-o", dest + ".tmp", url], check=True)
    os.replace(dest + ".tmp", dest)


print("=== [1/4] 内核产物 ===")
for f in ("Image", "sm8250-lenovo-j716f.dtb", "modules-phase-m10.tar.gz", "module-meta.txt"):
    fetch(f"{KB}/{f}", os.path.join(OUT, f))

meta = open(os.path.join(OUT, "module-meta.txt"), "r", errors="replace").read()
KVER = next((l.split("=", 1)[1].strip() for l in meta.splitlines()
             if l.startswith("kernel=")), "7.3.1-sm8250")
print(f"  KVER = {KVER}")

print("=== [2/4] initramfs 组装 ===")
INITFS = os.path.join(OUT, "initfs")
if os.path.exists(INITFS):
    shutil.rmtree(INITFS)
for d in ("bin", "sbin", "dev/pts", "proc", "sys", "tmp", "run", "mnt/fnnas", "etc", "modules"):
    os.makedirs(os.path.join(INITFS, d), exist_ok=True)

BB_PATH = os.path.join(INITFS, "bin", "busybox")
try:
    fetch("https://busybox.net/downloads/binaries/busybox-aarch64", BB_PATH)
except subprocess.CalledProcessError:
    print("  busybox.net 404, 回退 Debian busybox-static (python 解 deb)")
    import glob
    DEBURL = "http://ftp.debian.org/debian/pool/main/b/busybox/"
    listing = urllib.request.urlopen(DEBURL, timeout=30).read().decode(errors="replace")
    import re
    debs = sorted(set(re.findall(r'busybox-static_[^"]*_arm64\.deb', listing)))
    deb = debs[-1]
    fetch(DEBURL + deb, os.path.join(OUT, "busybox-static.deb"))
    # deb = ar 归档: global header + debian-binary + control.tar.* + data.tar.*
    raw = open(os.path.join(OUT, "busybox-static.deb"), "rb").read()
    assert raw[:8] == b"!<arch>\n", raw[:8]
    off = 8
    while off < len(raw):
        name = raw[off:off+16].decode(errors="replace").strip()
        size = int(raw[off+48:off+58].strip())
        body = raw[off+60:off+60+size]
        if name.startswith("data.tar"):
            with tarfile.open(fileobj=io.BytesIO(body), mode="r:*") as tf:
                for m in tf.getmembers():
                    if os.path.basename(m.name) == "busybox" and m.isfile():
                        tf.extract(m, INITFS)  # 提取到包内路径
                        # 找到实际路径
                        cand = os.path.join(INITFS, m.name)
                        shutil.copy(cand, BB_PATH)
                        break
            break
        off += 60 + size + (size % 2)
    assert os.path.exists(BB_PATH), "busybox 提取失败"
os.chmod(os.path.join(INITFS, "bin", "busybox"), 0o755)
for a in APPLETS:
    os.symlink("busybox", os.path.join(INITFS, "bin", a))
os.symlink("../bin/busybox", os.path.join(INITFS, "sbin", "modprobe"))
os.symlink("../bin/busybox", os.path.join(INITFS, "sbin", "mdev"))

MODDIR = os.path.join(INITFS, "lib", "modules", KVER)
os.makedirs(MODDIR, exist_ok=True)
with tarfile.open(os.path.join(OUT, "modules-phase-m10.tar.gz")) as tf:
    tf.extractall(MODDIR)
for junk in ("module-meta.txt", "module-manifest.sha256"):
    p = os.path.join(MODDIR, junk)
    if os.path.exists(p):
        os.remove(p)

# --- python 版 depmod: 扫描 .ko 的 modinfo depends, 生成 modules.dep ---
def modinfo_depends(path):
    data = open(path, "rb").read()
    deps = []
    i = 0
    key = b"depends="
    while True:
        i = data.find(key, i)
        if i < 0:
            break
        j = data.find(b"\x00", i + len(key))
        s = data[i + len(key):j].decode(errors="replace")
        if s:
            deps.extend(s.split(","))
        i = j
    return deps

mod_by_name, mod_paths, mod_deps = {}, [], {}
for dirpath, _, files in os.walk(MODDIR):
    for fn in files:
        if fn.endswith(".ko"):
            p = os.path.join(dirpath, fn)
            rel = os.path.relpath(p, MODDIR).replace(os.sep, "/")
            name = fn[:-3]
            mod_by_name[name] = rel
            mod_paths.append(rel)
            mod_deps[name] = modinfo_depends(p)
print(f"  模块数: {len(mod_paths)}")
with open(os.path.join(MODDIR, "modules.dep"), "w", newline="\n") as f:
    for rel in sorted(mod_paths):
        name = os.path.basename(rel)[:-3]
        dep = " ".join(mod_by_name[d] for d in mod_deps[name] if d in mod_by_name)
        f.write(f"{rel}: {dep}\n".rstrip() + "\n")

init_src = os.path.join(ROOT, "initramfs", "init_fnos_j716f.sh")
init_dst = os.path.join(INITFS, "init")
init_data = open(init_src, "rb").read().replace(b"\r\n", b"\n")
open(init_dst, "wb").write(init_data)
os.chmod(init_dst, 0o755)

# --- python 版 cpio newc 打包 ---
def cpio_newc(tree):
    buf = io.BytesIO()
    ino = 100

    def entry(name, mode, data=b"", links=1):
        nonlocal ino
        ino += 1
        nb = name.encode() + b"\x00"
        hdr = struct.pack(">13s", b"070701")
        fields = (ino, mode, 0, 0, links, 0, len(data), 0, 0, 0, 0, len(nb), 0)
        hdr += b"".join(struct.pack(">08X" if False else ">8X", v) for v in fields)
        # 8X 十六进制每字段 8 字符
        buf.write(hdr)
        buf.write(nb)
        buf.write(b"\x00" * ((4 - buf.tell() % 4) % 4))
        buf.write(data)
        buf.write(b"\x00" * ((4 - buf.tell() % 4) % 4))

    def walk(rel):
        full = os.path.join(tree, rel)
        st = os.lstat(full)
        if os.path.islink(full):
            entry(rel if rel != "." else "/", 0o120777, os.readlink(full).encode())
        elif os.path.isdir(full):
            entry(rel + "/", 0o040755, b"")
            for c in sorted(os.listdir(full)):
                walk(os.path.join(rel, c) if rel != "." else c)
        else:
            mode = 0o100755 if st.st_mode & 0o111 else 0o100644
            entry(rel, mode, open(full, "rb").read())
    walk(".")
    entry("TRAILER!!!", 0o000000, b"", links=1)
    buf.write(b"\x00" * ((512 - buf.tell() % 512) % 512))
    return buf.getvalue()

import zstandard
cpio = cpio_newc(INITFS)
comp = zstandard.ZstdCompressor(level=3, threads=0)
initramfs = comp.compress(cpio)
open(os.path.join(OUT, "initramfs.img"), "wb").write(initramfs)
print(f"  initramfs.img: {len(initramfs)/1024/1024:.1f} MB (cpio {len(cpio)/1024/1024:.1f} MB)")

print("=== [3/4] mkbootimg v2 + AVB footer ===")
r = subprocess.run([sys.executable, os.path.join(ROOT, "build", "tools", "mkbootimg.py"),
                    "--header_version", "2", "--pagesize", "4096", "--base", "0",
                    "--kernel_offset", "0x8000", "--ramdisk_offset", "0x1000000",
                    "--second_offset", "0", "--tags_offset", "0x100",
                    "--dtb_offset", "0x1f00000", "--board", "",
                    "--cmdline", CMDLINE,
                    "--kernel", os.path.join(OUT, "Image"),
                    "--dtb", os.path.join(OUT, "sm8250-lenovo-j716f.dtb"),
                    "--ramdisk", os.path.join(OUT, "initramfs.img"),
                    "--output", os.path.join(OUT, "boot.img")], check=True)
r = subprocess.run([sys.executable, os.path.join(ROOT, "build", "tools", "avbtool.py"),
                    "add_hash_footer", "--image", os.path.join(OUT, "boot.img"),
                    "--partition_name", "boot", "--partition_size", str(BOOT_PART_SIZE),
                    "--hash_algorithm", "sha256", "--salt", AVB_SALT, "--algorithm", "NONE"],
                   check=True)

print("=== [4/4] 交付 ===")
final = os.path.join(OUT, "fnnas-j716f-boot.img")
shutil.move(os.path.join(OUT, "boot.img"), final)
size = os.path.getsize(final)
print(f"  {final}  {size/1024/1024:.1f} MB")
assert size == BOOT_PART_SIZE, f"尺寸异常: {size}"
print("OK")
