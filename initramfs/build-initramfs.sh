#!/bin/bash
# build-initramfs.sh — 打包 J716F initramfs (HOST Linux 构建机执行)
# 依赖: busybox 静态二进制 (busybox-aarch64, 需含 modprobe/mount/switch 需要的 applet)
# 产物: out/initramfs.img (gzip 流, U-Boot booti 按 addr:filesize 传入)
# 验证状态: 逻辑就绪, 待 M-B 主机构建验证; rescue gadget 待板测
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
BUSYBOX="${BUSYBOX:-/usr/bin/busybox}"   # aarch64 静态版
OUT_DIR="${1:-$HERE/out}"
WRK="$OUT_DIR/initramfs-work"

[[ -x "$BUSYBOX" ]] || { echo "ERR: 需要 aarch64 静态 busybox, BUSYBOX=路径 指定" >&2; exit 1; }
file "$BUSYBOX" 2>/dev/null | grep -qi 'static\|ARM aarch64' || echo "WARN: busybox 非静态/架构未确认"

rm -rf "$WRK"; mkdir -p "$WRK"/{bin,sbin,dev,proc,sys,etc,usr/bin,usr/sbin,mnt/fnnas,run,sys/kernel/config}
cp "$BUSYBOX" "$WRK/bin/busybox"
chmod 755 "$WRK/bin/busybox"
for a in sh mount umount mkdir mknod ln chmod ls grep sed sleep cat echo seq readlink \
         switch_root modprobe depmod dmesg find head dirname basename rm cp sync; do
  "$WRK/bin/busybox" --list 2>/dev/null | grep -qx "$a" && ln -sf busybox "$WRK/bin/$a"
done

cp "$HERE/init_fnos_j716f.sh" "$WRK/init"
sed -i 's/\r$//' "$WRK/init"
chmod 755 "$WRK/init"

# 设备节点由内核 devtmpfs 提供, 仅保留必需目录
mkdir -p "$WRK/dev/pts" "$WRK/dev/shm"

( cd "$WRK" && find . -print0 | cpio --null -o -H newc 2>/dev/null ) | gzip -9 -n > "$OUT_DIR/initramfs.img"
sha256sum "$OUT_DIR/initramfs.img"
echo "OK: $OUT_DIR/initramfs.img ($(du -h "$OUT_DIR/initramfs.img" | cut -f1))"
