#!/bin/bash
# 只构建 boot.img (内核产物 + initramfs + mkbootimg + AVB footer)
# 复用 build-baseline.sh 的 [1]-[3] 步, 不下载/构建 rootfs
set -euo pipefail

OUT="$PWD/out"
mkdir -p "$OUT"
KERNEL_TAG="${KERNEL_TAG:-kernel-m10-20261108}"
KB="https://github.com/wanfanggreat/j716f-mainline-kernel/releases/download/${KERNEL_TAG}"
AVB_SALT="69d8f902460dbab8c79910cdc1338652cc31dee7ca004e13e740b0d0b3ce18aa"
BOOT_PART_SIZE=100663296   # boot_a = 0x6000000
CMDLINE="console=ttyMSM1,14745600n8 clk_ignore_unused pd_ignore_unused root=PARTLABEL=fnnas_root rootfstype=ext4 rootwait rw"

echo "=== [1/3] 下载内核预编译产物 ==="
for f in Image sm8250-lenovo-j716f.dtb modules-phase-m10.tar.gz module-meta.txt; do
  [ -s "$OUT/$f" ] || curl -fL --retry 3 "$KB/$f" -o "$OUT/$f"
done
KVER=$(grep -m1 '^kernel=' "$OUT/module-meta.txt" | cut -d= -f2)
[ -n "$KVER" ] || KVER=7.3.1-sm8250
echo "内核版本: $KVER"

echo "=== [2/3] 组装 initramfs ==="
INITFS="$OUT/initfs"
rm -rf "$INITFS"
mkdir -p "$INITFS"/{bin,sbin,dev/pts,proc,sys,tmp,run,mnt/fnnas,etc,modules}

BB="$INITFS/bin/busybox"
if ! curl -fL --retry 3 "https://busybox.net/downloads/binaries/busybox-aarch64" -o "$BB"; then
  echo "busybox.net 下载失败, 回退 Debian busybox-static"
  DEBURL="http://ftp.debian.org/debian/pool/main/b/busybox/"
  DEB=$(curl -fsSL "$DEBURL" | grep -oP 'busybox-static_[^"]*_arm64\.deb' | sort -V | tail -1)
  curl -fL "$DEBURL/$DEB" -o /tmp/busybox-static.deb
  dpkg-deb -x /tmp/busybox-static.deb /tmp/busybox-x
  find /tmp/busybox-x -name 'busybox' -type f -exec cp {} "$BB" \;
fi
chmod 755 "$BB"
for a in sh ash mount umount mknod mkdir ln cat echo ls grep sed sleep seq readlink \
         tar gzip gunzip zcat modprobe insmod switch_root chroot sync dd realpath basename \
         dirname chmod cp mv rm find head tail cut awk test printf uname mkfifo mdev \
         ifconfig dmesg; do
  ln -sf busybox "$INITFS/bin/$a"
done
ln -sf busybox "$INITFS/sbin/modprobe"
ln -sf busybox "$INITFS/sbin/mdev"

MODDIR="$INITFS/lib/modules/$KVER"
mkdir -p "$MODDIR"
tar xzf "$OUT/modules-phase-m10.tar.gz" -C "$MODDIR"
rm -f "$MODDIR"/module-meta.txt "$MODDIR"/module-manifest.sha256
depmod -b "$INITFS" "$KVER"

cp "$PWD/initramfs/init_fnos_j716f.sh" "$INITFS/init"
sed -i 's/\r$//' "$INITFS/init"
chmod 755 "$INITFS/init"

( cd "$INITFS" && find . -print0 | cpio --null -o -H newc --owner=0:0 2>/dev/null | zstd -3 -T0 -q ) > "$OUT/initramfs.img"
ls -lh "$OUT/initramfs.img"

echo "=== [3/3] mkbootimg v2 + AVB footer ==="
MB="$PWD/build/tools/mkbootimg.py"
AVB="$PWD/build/tools/avbtool.py"
python3 "$MB" --header_version 2 --pagesize 4096 --base 0 \
  --kernel_offset 0x8000 --ramdisk_offset 0x1000000 \
  --second_offset 0 --tags_offset 0x100 --dtb_offset 0x1f00000 \
  --board "" \
  --cmdline "$CMDLINE" \
  --kernel "$OUT/Image" \
  --dtb "$OUT/sm8250-lenovo-j716f.dtb" \
  --ramdisk "$OUT/initramfs.img" \
  --output "$OUT/boot.img"
python3 "$AVB" add_hash_footer --image "$OUT/boot.img" \
  --partition_name boot --partition_size "$BOOT_PART_SIZE" \
  --hash_algorithm sha256 --salt "$AVB_SALT" --algorithm NONE
( cd "$OUT" && python3 "$AVB" verify_image --image boot.img )
mv "$OUT/boot.img" "$OUT/fnnas-j716f-boot.img"
ls -lh "$OUT/fnnas-j716f-boot.img"

( cd "$OUT" && sha256sum fnnas-j716f-boot.img initramfs.img > SHA256SUMS )
cat "$OUT/SHA256SUMS"
