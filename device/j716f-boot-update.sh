#!/bin/bash
# j716f-boot-update.sh — 板端内核安装脚本 (TARGET 板上执行, 在已运行的 Linux 中)
# 职责: 写入 /boot/j716f/linux/<ver>/, 原子替换 previous/current 符号链接 (对齐 U-Boot 约定)
# 用法: j716f-boot-update.sh <payload-dir>
#   payload-dir 必须包含: vmlinuz dtb initramfs.img (ver 由 --ver 或文件内容推断)
# 验证状态: 待板测 (current/previous 原子替换逻辑对齐 U-Boot doc)
set -euo pipefail
PAYLOAD="$1"; shift || true
VER="${1:-}"
[[ -d "$PAYLOAD" ]] || { grep '^#' "$0" | sed 's/^# \{0,1\}//'; exit 1; }
[[ -n "$VER" ]] || VER="$(basename "$(readlink -f /boot/j716f/linux/current 2>/dev/null || echo x)")-new"
[[ -f "$PAYLOAD/vmlinuz" && -f "$PAYLOAD/dtb" && -f "$PAYLOAD/initramfs.img" ]] || {
  echo "ERR: payload 缺 vmlinuz/dtb/initramfs.img" >&2; exit 1; }

BOOT=/boot/j716f
mkdir -p "$BOOT/linux/.rollback"

# 1) 落盘新版本目录
NEW="$BOOT/linux/$VER"
if [[ -e "$NEW" ]]; then echo "ERR: $NEW 已存在" >&2; exit 1; fi
mkdir -p "$NEW"
install -m 644 "$PAYLOAD/vmlinuz" "$NEW/vmlinuz"
install -m 644 "$PAYLOAD/dtb"     "$NEW/dtb"
install -m 644 "$PAYLOAD/initramfs.img" "$NEW/initramfs.img"
sync

# 2) 原子替换: previous -> 旧 current; current -> 新 (先 previous 后 current)
CUR="$(readlink -f "$BOOT/linux/current" 2>/dev/null || true)"
if [[ -n "$CUR" && -d "$CUR" ]]; then
  ROLL="$BOOT/linux/.rollback/$(basename "$CUR")-$(date +%s)"
  cp -a "$CUR" "$ROLL"
  ln -sfn "$ROLL" "$BOOT/linux/previous.new" && mv -T "$BOOT/linux/previous.new" "$BOOT/linux/previous"
fi
ln -sfn "$VER" "$BOOT/linux/current.new" && mv -T "$BOOT/linux/current.new" "$BOOT/linux/current"
sync

echo "OK: current=$VER"
readlink -f "$BOOT/linux/current" "$BOOT/linux/previous" || true
echo "提示: U-Boot 菜单 entry 1 'Linux (previous)' 依赖 previous 指向有效版本目录"
