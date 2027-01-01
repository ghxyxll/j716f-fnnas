#!/usr/bin/env bash
# J716F FnNAS 基线版本构建（在 Ubuntu x86_64 构建机/GitHub Actions 上运行）
#
# 产物:
#   out/fnnas-j716f-boot.img        Android boot image v2（主线 Image + DTB + initramfs）+ AVB footer, 刷 boot_a
#   out/fnnas_j716f_rootfs.img.zst  btrfs 裸分区镜像, 写入 PARTLABEL=fnnas_root
#   out/SHA256SUMS
#
# 依赖: curl tar cpio zstd gzip losetup mkfs.btrfs depmod mkbootimg avbtool python3
set -euo pipefail

OUT="$PWD/out"
mkdir -p "$OUT"
KERNEL_TAG="${KERNEL_TAG:-kernel-m10-20261108}"
KB="https://github.com/wanfanggreat/j716f-mainline-kernel/releases/download/${KERNEL_TAG}"
AVB_SALT="69d8f902460dbab8c79910cdc1338652cc31dee7ca004e13e740b0d0b3ce18aa"
BOOT_PART_SIZE=100663296   # boot_a = 0x6000000
CMDLINE="console=ttyMSM1,14745600n8 clk_ignore_unused pd_ignore_unused root=PARTLABEL=fnnas_root rootfstype=btrfs rootwait rw"

echo "=== [1/6] 下载内核 M10 预编译产物 ==="
for f in Image sm8250-lenovo-j716f.dtb modules-phase-m10.tar.gz module-meta.txt; do
  [ -s "$OUT/$f" ] || curl -fL --retry 3 "$KB/$f" -o "$OUT/$f"
done
# 内核版本取自 module-meta.txt (作者构建元数据), 实测 7.3.1-sm8250
KVER=$(grep -m1 '^kernel=' "$OUT/module-meta.txt" | cut -d= -f2)
[ -n "$KVER" ] || KVER=7.3.1-sm8250
echo "内核版本: $KVER"

echo "=== [2/6] 组装 initramfs (busybox aarch64 static + init + 内核模块) ==="
INITFS="$OUT/initfs"
rm -rf "$INITFS"
mkdir -p "$INITFS"/{bin,sbin,dev,proc,sys,tmp,run,mnt/fnnas,etc,modules}

# aarch64 静态 busybox: busybox.net 官方预编译, 失败则用 Debian arm64 busybox-static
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
         dirname chmod cp mv rm find head tail cut awk test printf uname mkfifo mdev; do
  ln -sf busybox "$INITFS/bin/$a"
done
ln -sf busybox "$INITFS/sbin/modprobe"
ln -sf busybox "$INITFS/sbin/mdev"

# 启动期模块 (btrfs 等): 原始模块包为 ./kernel/ 布局, 解到标准 lib/modules/$KVER/ 后
# depmod 生成 modules.dep, busybox modprobe 即可在 initramfs 内直接加载
MODDIR="$INITFS/lib/modules/$KVER"
mkdir -p "$MODDIR"
tar xzf "$OUT/modules-phase-m10.tar.gz" -C "$MODDIR"
rm -f "$MODDIR"/module-meta.txt "$MODDIR"/module-manifest.sha256
depmod -b "$INITFS" "$KVER"

# init 脚本 (仓库 initramfs/init_fnos_j716f.sh)
cp "$PWD/initramfs/init_fnos_j716f.sh" "$INITFS/init"
sed -i 's/\r$//' "$INITFS/init"
chmod 755 "$INITFS/init"

# initramfs 内嵌模块解包逻辑已写入 init; 打包为 raw zstd cpio 流 (U-Boot/booti 按 addr:filesize 传递)
( cd "$INITFS" && find . -print0 | cpio --null -o -H newc --owner=0:0 2>/dev/null | zstd -3 -T0 -q ) > "$OUT/initramfs.img"

echo "=== [3/6] 打包 Android boot image v2 + AVB footer ==="
# mkbootimg/avbtool: 仓库内置 AOSP 脚本 (LineageOS 镜像, 本机已端到端验证), 不依赖 apt/pip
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
# AVB footer: 未签名(NONE), 固定 salt, 尺寸对齐 boot_a
# 注意: verify_image 内部按 image_dir/分区名(boot.img) 重开文件做哈希校验,
#       因此打包/加 footer/校验全程用 boot.img, 校验通过后改为交付名
python3 "$AVB" add_hash_footer --image "$OUT/boot.img" \
  --partition_name boot --partition_size "$BOOT_PART_SIZE" \
  --hash_algorithm sha256 --salt "$AVB_SALT" --algorithm NONE
( cd "$OUT" && python3 "$AVB" verify_image --image boot.img )
mv "$OUT/boot.img" "$OUT/fnnas-j716f-boot.img"
ls -lh "$OUT/fnnas-j716f-boot.img"

echo "=== [4/6] 下载 fnnas 基底镜像并提取 rootfs ==="
FNNAS_TAG="${FNNAS_TAG:-fnnas_rockchip_3132}"
# 选一个 rockchip 板镜像 (rootfs 内容通用, 板级启动件全部弃用)
# GH_TOKEN 认证避免 Actions runner 共享 IP 的匿名 API 限流(403)
GH_AUTH=()
[ -n "${GH_TOKEN:-}" ] && GH_AUTH=(-H "Authorization: Bearer $GH_TOKEN")
ASSET=$(curl -fsSL "${GH_AUTH[@]}" "https://api.github.com/repos/ophub/fnnas/releases/tags/${FNNAS_TAG}" \
  | python3 -c "import json,sys; rs=json.load(sys.stdin)['assets']; print(next(a['browser_download_url'] for a in rs if a['name'].endswith('.img.gz')))")
echo "基底镜像: $ASSET"
curl -fL --retry 3 "$ASSET" -o "$OUT/base.img.gz"
gunzip -f "$OUT/base.img.gz"

BASEDEV=$(sudo losetup --find --show -P "$OUT/base.img")
trap 'sudo losetup -d "$BASEDEV" 2>/dev/null || true' EXIT
sleep 1
# rootfs 分区 = 编号最大的分区 (ophub 布局: p1 boot, p2 rootfs)
ROOTPART=$(ls "${BASEDEV}p"* | sort -V | tail -1)
mkdir -p "$OUT/mnt" "$OUT/staging"
sudo mount -o ro "$ROOTPART" $OUT/mnt
sudo rsync -a --exclude '/boot/*' --exclude '/proc/*' --exclude '/sys/*' --exclude '/dev/*' --exclude '/run/*' $OUT/mnt/ "$OUT/staging/"
sudo umount $OUT/mnt
sudo losetup -d "$BASEDEV" || true

echo "=== [5/6] 安装内核模块 + 固件 + fstab 适配 ==="
# 模块: 与 M10 Image vermagic 一致 (KVER 来自 module-meta.txt)
sudo mkdir -p "$OUT/staging/lib/modules/$KVER"
sudo tar xf "$OUT/modules-phase-m10.tar.gz" -C "$OUT/staging/lib/modules/$KVER"
sudo rm -f "$OUT/staging/lib/modules/$KVER"/module-meta.txt "$OUT/staging/lib/modules/$KVER"/module-manifest.sha256
sudo depmod -b "$OUT/staging" "$KVER"

# 固件: kernel.org linux-firmware 提取 ath11k(QCA6390→WCN6855) + qca(BT)
# 路径为 /pub/linux/kernel/firmware/ (无 software 段); 版本动态解析, 解析失败用已知版本兜底
FW_VER="${FW_VER:-}"
if [ -z "$FW_VER" ]; then
  FW_VER=$(curl -fsSL "https://cdn.kernel.org/pub/linux/kernel/firmware/" 2>/dev/null \
    | grep -oP 'linux-firmware-\K[0-9]{8}(?=\.tar\.xz)' | sort -V | tail -1 || true)
fi
[ -n "$FW_VER" ] || FW_VER=20251125
echo "固件版本: $FW_VER"
if [ ! -s "$OUT/linux-firmware.tar.xz" ]; then
  curl -fL --retry 3 "https://cdn.kernel.org/pub/linux/kernel/firmware/linux-firmware-${FW_VER}.tar.xz" -o "$OUT/linux-firmware.tar.xz" \
    || curl -fL --retry 3 "https://mirror.iscas.ac.cn/kernel/firmware/linux-firmware-${FW_VER}.tar.xz" -o "$OUT/linux-firmware.tar.xz"
fi
xz -t "$OUT/linux-firmware.tar.xz" && echo "固件包完整性 OK"  # xz 流校验(避免 tar|head 的 SIGPIPE 假失败)
sudo tar xf "$OUT/linux-firmware.tar.xz" -C "$OUT" --strip-components=1 \
  "linux-firmware-${FW_VER}/ath11k" "linux-firmware-${FW_VER}/qca"
sudo mkdir -p "$OUT/staging/usr/lib/firmware"
sudo cp -a "$OUT/ath11k" "$OUT/qca" "$OUT/staging/usr/lib/firmware/"

# fstab: 根分区统一为 PARTLABEL=fnnas_root (btrfs 默认子卷, 我们构建时写入 default subvol)
sudo sed -i -E 's#^([^#].*[[:space:]]/[[:space:]][[:space:]]*(btrfs|ext4).*)$#\# baseline: & #' "$OUT/staging/etc/fstab" 2>/dev/null || true
echo "PARTLABEL=fnnas_root  /  btrfs  noatime,compress=zstd:1  0 1" | sudo tee -a "$OUT/staging/etc/fstab" >/dev/null

# 屏蔽 ophub 板级自启服务 (amlogic/rockchip 专属, J716F 不适用)
for svc in ophub-boot-select armbian-ramlog armbian-zram-config; do
  sudo find "$OUT/staging/etc/systemd/system" -name "${svc}*" -delete 2>/dev/null || true
done

echo "=== [6/6] 生成 fnnas_root btrfs 裸分区镜像 ==="
ROOTFS_IMG="$OUT/fnnas_j716f_rootfs.img"
rm -f "$ROOTFS_IMG"
truncate -s "${ROOTFS_SIZE:-8G}" "$ROOTFS_IMG"
sudo mkfs.btrfs -f -L ROOTFS "$ROOTFS_IMG"
sudo mount "$ROOTFS_IMG" $OUT/mnt
sudo rsync -a "$OUT/staging/" $OUT/mnt/
sudo umount $OUT/mnt
zstd -3 -T0 -q --rm "$ROOTFS_IMG"

( cd "$OUT" && sha256sum fnnas-j716f-boot.img fnnas_j716f_rootfs.img.zst > SHA256SUMS )
echo "=== 完成 ==="
ls -lh "$OUT"/*.img "$OUT"/*.zst "$OUT"/SHA256SUMS 2>/dev/null || ls -lh "$OUT"
