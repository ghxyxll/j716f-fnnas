#!/bin/bash
# make-rootfs-j716f.sh — 制作 J716F fnnas rootfs 分区镜像 (HOST Linux 构建机, Ubuntu 24.04)
# 输入: --base <官方 fnOS arm64 base 镜像 img/img.xz> (fnnas.com 下载)
#       --fnnas <ophub/fnnas 克隆路径> (提供 common-files 覆盖层)
#       --kpkg <make-kernel-pkg-j716f.sh 产出的 j716f-pkg-<ver> 目录>
#       --fw   <extract-firmware.sh 产出目录> (设备侧固件)
#       --out  产物路径 (默认 out/fnnas_j716f_rootfs.img, btrfs 分区镜像)
# 验证状态: 流程骨架; 需用户提供 fnOS base 镜像后实测 (M-C)
set -euo pipefail
BASE=""; FNNAS=""; KPKG=""; FW=""; OUT="out/fnnas_j716f_rootfs.img"; ROOT_GB=24

while [[ $# -gt 0 ]]; do
  case "$1" in
    --base) BASE="$2"; shift 2 ;;
    --fnnas) FNNAS="$2"; shift 2 ;;
    --kpkg) KPKG="$2"; shift 2 ;;
    --fw) FW="$2"; shift 2 ;;
    --out) OUT="$2"; shift 2 ;;
    --root-gb) ROOT_GB="$2"; shift 2 ;;
    *) echo "unknown arg $1" >&2; exit 1 ;;
  esac
done
for p in BASE FNNAS KPKG; do
  [[ -n "${!p}" && -e "${!p}" ]] || { echo "ERR: --${p,,} 缺失" >&2; grep '^#' "$0" | sed 's/^# \{0,1\}//'; exit 1; }
done

WRK="$(mktemp -d /tmp/j716f-rootfs.XXXX)"
trap 'umount "$WRK/root" "$WRK/base" 2>/dev/null || true; losetup -d "${LOOP:-}" 2>/dev/null || true' EXIT

# 1) 解 base 镜像, 提取其 rootfs 分区 (btrfs) 内容
case "$BASE" in
  *.xz) xz -dk "$BASE"; BASE="${BASE%.xz}" ;;
esac
LOOP=$(losetup -P -f --show "$BASE")
partprobe "$LOOP" 2>/dev/null || true
echo "base 分区: $(lsblk "$LOOP")  # 人工核对 ROOTFS 分区号 (通常 p2)"
BASEPART="${LOOP}p2"
[[ -b "$BASEPART" ]] || { echo "ERR: 未找到 base 镜像分区2, 见上方 lsblk 调整 BASEPART" >&2; exit 1; }
mkdir -p "$WRK/base" "$WRK/root"
mount -t btrfs -o ro "$BASEPART" "$WRK/base"

# 2) 拷贝为工作树
cp -a "$WRK/base/." "$WRK/root/"
umount "$WRK/base"

# 3) fnnas common-files 覆盖层
cp -a "$FNNAS/make-fnnas/fnnas-files/common-files/." "$WRK/root/"

# 4) 内核模块 + header
KVER="$(ls "$KPKG" | grep -oP 'modules-j716f-\K.*(?=\.tar\.gz)' | head -1)"
mkdir -p "$WRK/root/usr/lib/modules"
tar --no-same-owner -xzf "$KPKG/modules-j716f-$KVER.tar.gz" -C "$WRK/root/usr/lib/modules"
mkdir -p "$WRK/root/usr/src/linux-headers-$KVER"
tar --no-same-owner -xzf "$KPKG/header-j716f-$KVER.tar.gz" -C "$WRK/root/usr/src/"
ln -sf "/usr/src/linux-headers-$KVER" "$WRK/root/usr/lib/modules/$KVER/build"

# 5) 固件 (设备提取 + linux-firmware 由构建机包管理提供后合并)
mkdir -p "$WRK/root/lib/firmware"
[[ -n "$FW" && -d "$FW" ]] && cp -a "$FW/." "$WRK/root/lib/firmware/"
apt-get download firmware-linux-free 2>/dev/null || true   # 按需: linux-firmware 子集

# 6) J716F 适配 (fstab 由首刷脚本按实际 UUID 生成; 这里放身份唯一化占位)
mkdir -p "$WRK/root/etc/systemd/system/multi-user.target.wants"
cat > "$WRK/root/etc/systemd/system/j716f-identity.service" <<'EOF'
[Unit]
Description=J716F fnnas first-boot identity init
ConditionPathExists=!/etc/j716f-identity-done
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/j716f-identity-fix
[Install]
WantedBy=multi-user.target
EOF
mkdir -p "$WRK/root/usr/local/sbin"
cat > "$WRK/root/usr/local/sbin/j716f-identity-fix" <<'EOF'
#!/bin/bash
# 唯一化 device_id / machine_id / SSH host key (对齐 K40 fn-identity-fix 思路)
[ -f /etc/device_id ] || tr -dc A-Za-z0-9 </dev/urandom | head -c 16 > /etc/device_id
[ -f /usr/trim/etc/machine_id ] || cp /etc/machine-id /usr/trim/etc/machine_id 2>/dev/null || \
  systemd-machine-id-setup && cp /etc/machine-id /usr/trim/etc/machine_id 2>/dev/null || true
ls /etc/ssh/ssh_host_* 2>/dev/null | grep -q key || ssh-keygen -A
touch /etc/j716f-identity-done
EOF
chmod 755 "$WRK/root/usr/local/sbin/j716f-identity-fix"

# 7) btrfs 镜像 + 填充
rm -f "$OUT"; truncate -s "${ROOT_GB}G" "$OUT"
mkfs.btrfs -f -L ROOTFS "$OUT"
LOOPR=$(losetup -P -f --show "$OUT")
mount "$LOOPR" "$WRK/base"   # 复用挂载点目录
cp -a "$WRK/root/." "$WRK/base/"
umount "$WRK/base"; losetup -d "$LOOPR"
sync

# 8) 输出 ROOTFS UUID (uEnv.txt/安装脚本用)
UUID=$(blkid -s UUID -o value "$OUT" 2>/dev/null || true)
echo "OK: $OUT"
echo "ROOTFS_UUID=$UUID  # 用于 make-kernel-pkg-j716f.sh --rootfs-uuid"
