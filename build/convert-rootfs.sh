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
if [ -f /mnt/ext4/etc/fstab ]; then
  sudo sed -i 's#^PARTLABEL=fnnas_root.*#PARTLABEL=fnnas_root  /  ext4  noatime  0 1#' /mnt/ext4/etc/fstab
  # 若原本没有根行则补一条
  grep -q '^PARTLABEL=fnnas_root' /mnt/ext4/etc/fstab || \
    echo 'PARTLABEL=fnnas_root  /  ext4  noatime  0 1' | sudo tee -a /mnt/ext4/etc/fstab >/dev/null
  echo "--- fstab ---"; cat /mnt/ext4/etc/fstab
fi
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
