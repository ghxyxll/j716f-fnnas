#!/bin/bash
# 把 baseline-v0.1 的 btrfs rootfs 镜像转成 ext4
# 原因: J716F 主线内核 (7.3.1-sm8250) defconfig 无 CONFIG_BTRFS_FS,
#       /proc/filesystems 只有 ext2/3/4 squashfs vfat, 也没有 btrfs.ko 模块。
set -euo pipefail

OUT="$PWD/out"
mkdir -p "$OUT"
cd "$OUT"

echo "=== [0/6] 腾出 runner 磁盘空间 ==="
sudo rm -rf /usr/share/dotnet /usr/local/lib/android /opt/ghc /opt/hostedtoolcache/CodeQL /usr/local/share/boost || true
df -h /

TAG="${ROOTFS_TAG:-baseline-v0.1-usbroot}"
echo "=== [1/6] 下载 btrfs rootfs 镜像 ($TAG) ==="
curl -fL --retry 3 -H "Authorization: token ${GH_TOKEN}" \
  "https://github.com/ghxyxll/j716f-fnnas/releases/download/${TAG}/fnnas_j716f_rootfs.img.zst" \
  -o rootfs-btrfs.img.zst
ls -lh rootfs-btrfs.img.zst

echo "=== [2/6] 解压并挂载 btrfs 镜像 ==="
zstd -d -q --rm rootfs-btrfs.img.zst -o rootfs-btrfs.img
sudo mkdir -p /mnt/btrfs /mnt/ext4
sudo mount -t btrfs -o ro,loop rootfs-btrfs.img /mnt/btrfs
sudo du -sh /mnt/btrfs
echo "根内容:"; sudo ls /mnt/btrfs | head -30

echo "=== [3/6] 生成 ext4 镜像 ==="
USED=$(sudo du -s --block-size=1M /mnt/btrfs | cut -f1)
SIZE=$(( USED + 1536 ))
[ "$SIZE" -lt 4096 ] && SIZE=4096
echo "内容 ${USED} MiB -> ext4 镜像 ${SIZE} MiB"
echo $(( SIZE * 1024 * 1024 )) > ROOTFS_SIZE
truncate -s "${SIZE}M" rootfs-ext4.img
mkfs.ext4 -q -F -L ROOTFS rootfs-ext4.img
sudo mount -o loop rootfs-ext4.img /mnt/ext4

echo "=== [4/6] 复制内容并适配 fstab ==="
sudo cp -a /mnt/btrfs/. /mnt/ext4/
# 重写 fstab: 原 v0.1 btrfs 镜像的 /boot UUID 与重复 / 条目在 J716F 上不存在,
# 会导致 systemd 等待 90s 超时进入 emergency.target, 所有 trim_* 服务(含 nginx)不启动。
# 根分区由内核 cmdline root=/dev/sda18 挂载, fstab 只保留 tmpfs。
sudo cp -a /mnt/ext4/etc/fstab /mnt/ext4/etc/fstab.j716f.orig 2>/dev/null || true
printf '# J716F fnOS: root 由 cmdline 挂载 (/dev/sda18 ext4)\ntmpfs /tmp tmpfs defaults,nosuid 0 0\n' | \
  sudo tee /mnt/ext4/etc/fstab >/dev/null
echo "--- fstab ---"; cat /mnt/ext4/etc/fstab
# 离线内置 iw (Wi-Fi 调试工具, rootfs 原本只有 wpa_supplicant/nmcli 没有 iw)
IW_DEB=$(curl -fsSL "http://ftp.debian.org/debian/pool/main/i/iw/" | \
  grep -oP 'iw_[0-9][^"]*_arm64\.deb' | sort -V | tail -1)
if [ -n "$IW_DEB" ]; then
  curl -fL "http://ftp.debian.org/debian/pool/main/i/iw/$IW_DEB" -o /tmp/iw.deb
  dpkg-deb -x /tmp/iw.deb /tmp/iw-x
  sudo cp -a /tmp/iw-x/usr/sbin/iw /mnt/ext4/usr/sbin/iw
  sudo chmod 755 /mnt/ext4/usr/sbin/iw
  echo "内置 iw: $IW_DEB"
fi
# 禁用 fnnas-tf 的 resize-rootfs.service: 其默认 rootfs_limit_gib=16 会调用 parted resizepart
# 将 J716F 的 108G userdata 分区缩到 16GiB, 且 /dev/console 不存在时还会 STDIN 失败。
# 改为只在线扩 ext4 文件系统(不动 GPT 分区表), 与分区实际大小对齐。
sudo rm -f /mnt/ext4/etc/systemd/system/basic.target.wants/resize-rootfs.service
sudo mkdir -p /mnt/ext4/etc/systemd/system/multi-user.target.wants
sudo tee /mnt/ext4/etc/systemd/system/j716f-expand-rootfs.service >/dev/null <<'EOF'
[Unit]
Description=J716F online expand rootfs ext4 to partition size
After=local-fs.target
[Service]
Type=oneshot
ExecStart=/bin/sh -c 'resize2fs $(findmnt -n -o SOURCE /)'
TimeoutStartSec=6min
[Install]
WantedBy=multi-user.target
EOF
sudo ln -sf /etc/systemd/system/j716f-expand-rootfs.service \
  /mnt/ext4/etc/systemd/system/multi-user.target.wants/j716f-expand-rootfs.service
sudo umount /mnt/ext4
sudo umount /mnt/btrfs
rm -f rootfs-btrfs.img

echo "=== [5/6] 压缩 ==="
zstd -3 -T0 -q --rm rootfs-ext4.img -o fnnas_j716f_rootfs_ext4.img.zst
ls -lh fnnas_j716f_rootfs_ext4.img.zst

echo "=== [6/6] 记录解压后大小与校验和 ==="
python3 - <<'PY'
import re, subprocess
out = subprocess.run(["zstd", "-l", "fnnas_j716f_rootfs_ext4.img.zst"],
                     capture_output=True, text=True).stdout
print(out)
m = re.search(r"Decompressed Size:\s*([\d.]+)\s*(GiB|MiB|GB|MB)", out)
if m:
    v = float(m.group(1))
    size = int(v * (1024**3 if m.group(2) in ("GiB", "GB") else 1024**2))
    open("ROOTFS_SIZE", "w").write(str(size) + "\n")
    print("解压后字节数:", size)
PY
sha256sum fnnas_j716f_rootfs_ext4.img.zst > SHA256SUMS
cat SHA256SUMS
