#!/bin/bash
# make-kernel-pkg-j716f.sh — 打包内核 boot 文件 (HOST 构建机执行)
# 输入: --out  内核构建输出目录 (build-kernel-j716f.sh 产物)
#       --initramfs  initramfs.img (initramfs/build-initramfs.sh 产物, 裸 zstd 流)
#       --ver  内核版本字符串 (如 7.3.1-j716f-1), 与 modules 目录名一致
# 产物: out/boot-files.tar  — 直接解到 BOOTFS 根 (含 /boot/j716f 布局)
#       out/j716f-pkg-<ver>/{boot,dtb,modules,header}-j716f-<ver>.tar.gz — ophub 兼容四件套
# 依赖: ROOTFS UUID 由 --rootfs-uuid 提供以生成 uEnv.txt
# 验证状态: 逻辑就绪, 待 M-B 主机构建验证
set -euo pipefail

OUT_DIR=""; INITRAMFS=""; VER=""; ROOTFS_UUID=""; BOOT_UUID="JOINED-LATER"
JOBS_DIR="$(cd "$(dirname "$0")/.." && pwd)/build-pkg"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --out) OUT_DIR="$2"; shift 2 ;;
    --initramfs) INITRAMFS="$2"; shift 2 ;;
    --ver) VER="$2"; shift 2 ;;
    --rootfs-uuid) ROOTFS_UUID="$2"; shift 2 ;;
    --boot-uuid) BOOT_UUID="$2"; shift 2 ;;
    *) echo "unknown arg $1" >&2; exit 1 ;;
  esac
done
[[ -n "$OUT_DIR" && -n "$VER" && -n "$ROOTFS_UUID" ]] || { grep '^#' "$0" | sed 's/^# \{0,1\}//'; exit 1; }
[[ -f "$OUT_DIR/arch/arm64/boot/Image" ]] || { echo "ERR: 缺 Image" >&2; exit 1; }
[[ -f "$OUT_DIR/arch/arm64/boot/dts/qcom/sm8250-lenovo-j716f.dtb" ]] || { echo "ERR: 缺 DTB" >&2; exit 1; }
[[ -f "$INITRAMFS" ]] || { echo "ERR: 缺 initramfs.img" >&2; exit 1; }

rm -rf "$JOBS_DIR"; mkdir -p "$JOBS_DIR/j716f/linux/$VER"
CP="cp -a"

# 1) /boot/j716f 版本目录
$CP "$OUT_DIR/arch/arm64/boot/Image"           "$JOBS_DIR/j716f/linux/$VER/vmlinuz"
$CP "$OUT_DIR/arch/arm64/boot/dts/qcom/sm8250-lenovo-j716f.dtb" "$JOBS_DIR/j716f/linux/$VER/dtb"
$CP "$INITRAMFS"                               "$JOBS_DIR/j716f/linux/$VER/initramfs.img"

# 2) uEnv.txt (bootargs: btrfs ROOTFS)
sed -e "s|@ROOTFS_UUID@|$ROOTFS_UUID|g" "$(dirname "$0")/../boot/uEnv.txt" \
    > "$JOBS_DIR/j716f/uEnv.txt"

# 3) current/previous 符号链接 (U-Boot ext4load 跟随)
ln -sfn "$VER" "$JOBS_DIR/j716f/linux/current"

# 4) 打 boot-files.tar (板端: tar -C <BOOTFS挂载点> -xf)
tar -C "$JOBS_DIR" -cf "$JOBS_DIR/boot-files.tar" j716f
sha256sum "$JOBS_DIR/boot-files.tar"

# 5) ophub 兼容四件套
PKG="$JOBS_DIR/j716f-pkg-$VER"; mkdir -p "$PKG"
boot_dir="$PKG/boot"; mkdir -p "$boot_dir"
$CP "$JOBS_DIR/j716f/uEnv.txt" "$boot_dir/"
$CP "$JOBS_DIR/j716f/linux/$VER/vmlinuz" "$boot_dir/vmlinuz-$VER"
$CP "$JOBS_DIR/j716f/linux/$VER/initramfs.img" "$boot_dir/initramfs-$VER.img"
tar -C "$boot_dir" -czf "$PKG/boot-j716f-$VER.tar.gz" .
tar -C "$OUT_DIR/arch/arm64/boot/dts/qcom" -czf "$PKG/dtb-j716f-$VER.tar.gz" sm8250-lenovo-j716f.dtb
( cd "$OUT_DIR" && make ARCH=arm64 LLVM=${LLVM_PREFIX:-llvm-} INSTALL_MOD_PATH="$PKG/modroot" modules_install >/dev/null )
tar -C "$PKG/modroot/lib/modules" -czf "$PKG/modules-j716f-$VER.tar.gz" "$VER"
# header 包: 复用主仓构建身份文件 + 头文件目录 (按需精简)
hdr="$PKG/linux-headers-$VER"; mkdir -p "$hdr"
cp -a "$OUT_DIR/build-identity.txt" "$hdr/" 2>/dev/null || true
tar -C "$PKG" -czf "$PKG/header-j716f-$VER.tar.gz" "linux-headers-$VER"

rm -rf "$PKG/modroot"
echo "OK: $JOBS_DIR"
ls -lh "$JOBS_DIR/boot-files.tar" "$PKG"/*.tar.gz
