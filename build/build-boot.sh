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
BB_LOCAL="$PWD/build/tools/busybox-aarch64"
valid_bb() {
  [ -s "$1" ] || return 1
  [ "$(head -c 4 "$1" | od -An -tx1 | tr -d ' \n')" = "7f454c46" ] || return 1
  [ "$(stat -c %s "$1")" -gt 500000 ] || return 1
}
# 优先用仓库内已验证的 aarch64 ELF; busybox.net 曾返回 16B 的 BUSYBOXDIR 片段导致 init 崩溃
if valid_bb "$BB_LOCAL"; then
  echo "使用仓库内置 busybox: $(stat -c %s "$BB_LOCAL") B"
  cp "$BB_LOCAL" "$BB"
else
  curl -fL --retry 3 "https://busybox.net/downloads/binaries/busybox-aarch64" -o "$BB" || true
  if ! valid_bb "$BB"; then
    echo "busybox.net 下载无效, 回退 Debian busybox-static"
    DEBURL="http://ftp.debian.org/debian/pool/main/b/busybox/"
    DEB=$(curl -fsSL "$DEBURL" | grep -oP 'busybox-static_[^"]*_arm64\.deb' | sort -V | tail -1)
    curl -fL "$DEBURL/$DEB" -o /tmp/busybox-static.deb
    dpkg-deb -x /tmp/busybox-static.deb /tmp/busybox-x
    find /tmp/busybox-x -name 'busybox' -type f -exec cp {} "$BB" \;
  fi
fi
valid_bb "$BB" || { echo "FATAL: busybox 不是有效 aarch64 ELF"; exit 1; }
chmod 755 "$BB"
for a in sh ash mount umount mknod mkdir ln cat echo ls grep sed sleep seq readlink \
         tar gzip gunzip zcat modprobe insmod switch_root chroot sync dd realpath basename \
         dirname chmod cp mv rm find head tail cut awk test printf uname mkfifo mdev \
         ifconfig dmesg telnetd; do
  ln -sf busybox "$INITFS/bin/$a"
done
ln -sf busybox "$INITFS/sbin/modprobe"
ln -sf busybox "$INITFS/sbin/mdev"

MODDIR="$INITFS/lib/modules/$KVER"
mkdir -p "$MODDIR"
tar xzf "$OUT/modules-phase-m10.tar.gz" -C "$MODDIR"
rm -f "$MODDIR"/module-meta.txt "$MODDIR"/module-manifest.sha256
depmod -b "$INITFS" "$KVER"

# 固化 QC 固件到 initramfs: GPU/DSP/Venus platform driver 在 rootfs 挂载前 probe,
# 固件必须随 boot.img 一起提供, 否则 request_firmware 失败后不会自动重试。
FW_LOCAL="$PWD/device/firmware"
if [ -d "$FW_LOCAL/j716f" ]; then
  mkdir -p "$INITFS/lib/firmware/qcom/sm8250/LENOVO/J716F"
  cp -a "$FW_LOCAL/upstream/qcom/." "$INITFS/lib/firmware/qcom/"
  cp -a "$FW_LOCAL/j716f/." "$INITFS/lib/firmware/qcom/sm8250/LENOVO/J716F/"
  # DTB zap-shader 声明板级路径 qcom/sm8250/LENOVO/J716F/a650_zap.mbn
  # 原厂板级签名 zap (从原厂 super.img vendor 分区提取) 优先于 linux-firmware 通用版:
  # 上游 a650_zap.mbn 在本机 SCM PAS init 返回 -EINVAL(-22), 必须用板级签名。
  if [ -s "$FW_LOCAL/j716f/a650_zap.mbn" ]; then
    cp "$FW_LOCAL/j716f/a650_zap.mbn" \
      "$INITFS/lib/firmware/qcom/sm8250/LENOVO/J716F/a650_zap.mbn"
    echo "zap: 使用原厂板级签名 a650_zap.mbn"
  else
    cp "$FW_LOCAL/upstream/qcom/sm8250/a650_zap.mbn" \
      "$INITFS/lib/firmware/qcom/sm8250/LENOVO/J716F/a650_zap.mbn"
    echo "zap: 回退 linux-firmware 通用 a650_zap.mbn"
  fi
  # QCA6390 Wi-Fi 固件: ath11k 为内置 (=y), 在 rootfs 挂载前 probe (mhi),
  # 固件必须随 initramfs 提供, 否则 amss.bin -2 -> "failed to power up mhi: -110"。
  if [ -d "$FW_LOCAL/upstream/ath11k" ]; then
    mkdir -p "$INITFS/lib/firmware/ath11k"
    cp -a "$FW_LOCAL/upstream/ath11k/." "$INITFS/lib/firmware/ath11k/"
  fi
  # 蓝牙 QCA6390 (hci_qca 内置): 固件 qca/htbtfw20.tlv + qca/htnv20.bin
  if [ -d "$FW_LOCAL/upstream/qca" ]; then
    mkdir -p "$INITFS/lib/firmware/qca"
    cp -a "$FW_LOCAL/upstream/qca/." "$INITFS/lib/firmware/qca/"
  fi
  # cfg80211 内置, late_initcall 就请求 regulatory.db (-2 → 无 5GHz 规则);
  # rootfs 的 regulatory.db.p7s 是 Debian 签名, 与内核内置 upstream key 不匹配,
  # 因此放 upstream db+p7s 到 initramfs (同名覆盖)
  if [ -s "$FW_LOCAL/upstream/regulatory.db" ]; then
    cp "$FW_LOCAL/upstream/regulatory.db" "$INITFS/lib/firmware/regulatory.db"
    cp "$FW_LOCAL/upstream/regulatory.db.p7s" "$INITFS/lib/firmware/regulatory.db.p7s"
  fi
  echo "initramfs 固件: $(find "$INITFS/lib/firmware" -type f | wc -l) 个文件"
fi

cp "$PWD/initramfs/init_fnos_j716f.sh" "$INITFS/init"
sed -i 's/\r$//' "$INITFS/init"
chmod 755 "$INITFS/init"
# boot 构建指纹: 每次构建变化, init 用它判断是否需要把固件等同步进 rootfs
date +%s > "$INITFS/j716f-boot-id"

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
