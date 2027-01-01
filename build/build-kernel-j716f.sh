#!/bin/bash
# build-kernel-j716f.sh — 交叉编译 J716F 主线内核 (HOST 构建机执行)
# 依赖: aarch64 Linux 主机或 Linux 容器; clang; ccache 可选
# 输入: --src  j716f-mainline-kernel 克隆 (dev 分支, 含 j716f/config/phase-m10.config)
#       --out  构建输出目录
# 产物: Image / dtbs / modules / .config / 构建身份记录
# 验证状态: 脚本结构就绪; 实际交叉编译需 Linux 构建环境 (本会话 Windows 主机未执行)
set -euo pipefail

SRC=""
OUT=""
JOBS="$(nproc 2>/dev/null || echo 8)"
CLANG_BIN="${TB_J716F_CLANG_BIN:-}"
NAME="fnnas-$(date +%Y%m%d)"

usage() { grep '^#' "$0" | sed 's/^# \{0,1\}//'; exit 1; }
while [[ $# -gt 0 ]]; do
  case "$1" in
    --src)  SRC="$2"; shift 2 ;;
    --out)  OUT="$2"; shift 2 ;;
    --jobs) JOBS="$2"; shift 2 ;;
    --clang-bin) CLANG_BIN="$2"; shift 2 ;;
    --name) NAME="$2"; shift 2 ;;
    *) usage ;;
  esac
done

[[ -d "$SRC" && -f "$SRC/j716f/config/phase-m10.config" ]] || { echo "ERR: --src 必须指向含 j716f/config 的内核源码树" >&2; exit 1; }
[[ -n "$OUT" ]] || { echo "ERR: 需要 --out" >&2; exit 1; }
FRAG_DIR="$(cd "$(dirname "$0")" && pwd)"
[[ -f "$FRAG_DIR/fnnas-j716f.config" ]] || { echo "ERR: 缺少 fnnas-j716f.config" >&2; exit 1; }

if [[ -n "$CLANG_BIN" ]]; then
  export PATH="$CLANG_BIN/bin:$PATH"
fi
LLVM_PREFIX="${LLVM_PREFIX:-llvm-}"
CC="${LLVM_PREFIX}clang"

mkdir -p "$OUT"
cd "$SRC"

# 1) 基线 defconfig + 板级 fragment + fnnas 增量, 顺序合并不回退
make O="$OUT" ARCH=arm64 LLVM=$LLVM_PREFIX CC="$CC" defconfig
scripts/kconfig/merge_config.sh -m -r \
    "$OUT/.config" \
    "$SRC/j716f/config/phase-m10.config" \
    "$FRAG_DIR/fnnas-j716f.config"
make O="$OUT" ARCH=arm64 LLVM=$LLVM_PREFIX CC="$CC" olddefconfig

# 2) 核对关键选项未被回退 (合并不保证全 y)
for opt in CONFIG_BTRFS_FS=y CONFIG_BLK_DEV_MD=y CONFIG_ATH11K=m \
           CONFIG_SCSI_UFS_QCOM=m CONFIG_USB_DWC3=y CONFIG_XHCI_HCD=y; do
  if ! grep -q "^${opt%%=*}=${opt##*=}\$" "$OUT/.config"; then
    echo "WARN: ${opt%%=*} 未达到期望值 ($(grep "^${opt%%=*}=" "$OUT/.config" || echo '未启用'))" >&2
  fi
done

# 3) 构建
make O="$OUT" ARCH=arm64 LLVM=$LLVM_PREFIX CC="$CC" -j"$JOBS" Image dtbs modules

# 4) 构建身份
{
  echo "name=$NAME"
  echo "src_commit=$(git -C "$SRC" rev-parse HEAD)"
  echo "compiler=$($CC --version | head -1)"
  echo "date=$(date -u +%FT%TZ)"
  sha256sum "$OUT/arch/arm64/boot/Image" "$OUT/arch/arm64/boot/dts/qcom/sm8250-lenovo-j716f.dtb"
} > "$OUT/build-identity.txt"

echo "OK: 产物在 $OUT (Image, dtbs, modules), 身份记录 $OUT/build-identity.txt"
