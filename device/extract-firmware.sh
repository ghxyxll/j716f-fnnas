#!/bin/bash
# extract-firmware.sh — 从目标板提取 Qualcomm 固件 (TARGET 板上执行, 只读操作)
# DTS 已声明: qcom/sm8250/LENOVO/J716F/{adsp,cdsp,slpi,venus}.mbn
# 分区名在 J716F 上待板测标定 (常见为 adsp_a/cdsp_a/slpi_a/venus_a 或 modem 下的子分区)
# 验证状态: 待板测; 输出目录供拷入 rootfs /lib/firmware/
set -euo pipefail
OUT="${1:-./j716f-firmware}"
mkdir -p "$OUT/qcom/sm8250/LENOVO/J716F"

# 候选分区名 (按 J716F 实际 GPT 核对, 逐个尝试; _b 槽位仅作为后备)
declare -A MAP=(
  [adsp.mbn]="adsp_a adsp"
  [cdsp.mbn]="cdsp_a cdsp"
  [slpi.mbn]="slpi_a slpi sensors"
  [venus.mbn]="venus_a venus"
)

for fw in "${!MAP[@]}"; do
  for part in ${MAP[$fw]}; do
    dev="/dev/disk/by-partlabel/$part"
    if [[ -b "$dev" ]]; then
      echo "提取 $part -> $fw"
      dd if="$dev" of="$OUT/qcom/sm8250/LENOVO/J716F/$fw" bs=4M status=none
      break
    fi
  done
  [[ -f "$OUT/qcom/sm8250/LENOVO/J716F/$fw" ]] || echo "WARN: 未找到 $fw 的分区 (候选: ${MAP[$fw]})"
done

# Adreno 650 GMU/微码与 ath11k/BT 固件来自 linux-firmware, 不从设备提取:
#   /lib/firmware/qcom/a650_gmu.bin, qcom/a650_sq*.bin
#   /lib/firmware/ath11k/qca6390/hw2.0/{amss.mbn,m3.bin,board-2.bin,...}
#   /lib/firmware/qca/{htb-5.2-*.bin, crbtfw21.tlv, ...}
echo "OK: 设备侧固件已提取到 $OUT (缺失项看 WARN); ath11k/BT/GPU 固件用 linux-firmware 覆盖"
ls -lR "$OUT" | head -30
