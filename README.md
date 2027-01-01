# J716F-fnos 工作区

联想小新 Pad Pro 2021（J716F，SM8250-AC）移植 FnNAS 的方案与构建骨架。

```
docs/
  01-移植方案.md      总体方案：启动链、分区、内核、initramfs、rootfs、里程碑
  02-分区与安装.md    板端分区/写入/首刷检查单（破坏性操作，待板测）
  03-驱动清单.md      驱动现状与完善清单（对照 K40/alioth）
build/
  fnnas-j716f.config         内核配置增量（BTRFS=y、MD、WireGuard、充电控制等）
  build-kernel-j716f.sh      内核交叉编译（defconfig + phase-m10.config + 本增量）
  make-kernel-pkg-j716f.sh   boot-files.tar + ophub 兼容四件套
  make-rootfs-j716f.sh       fnnas rootfs 制作（需官方 fnOS arm64 base 镜像）
boot/uEnv.txt                U-Boot 环境模板（root=UUID btrfs）
initramfs/
  init_fnos_j716f.sh         busybox init（PARTLABEL=fnnas_root → chroot fnOS）
  build-initramfs.sh         initramfs 打包（gzip 裸流）
device/
  j716f-boot-update.sh       板端内核安装（current/previous 原子替换）
  extract-firmware.sh        板端固件提取（adsp/cdsp/slpi/venus）
repos/                       调研克隆（K40-fnOS / ophub-fnnas / j716f-u-boot / j716f-kernel）
work/                        调研中间产物（DTS、phase-m10.config、U-Boot 文档重排版）
```

## 基线版本（baseline-v0，当前主线）

**直启方案**（借鉴 K40-fnOS 已验证模式，不依赖 U-Boot）：boot_a 放主线内核
boot image（M10 预编译 Image + DTB + busybox initramfs），initramfs 找
`PARTLABEL=fnnas_root`（btrfs）挂根进 fnOS。

- 构建入口：GitHub Actions `build-baseline-j716f`（workflow_dispatch，全部在
  CI 内完成——下载 M10 内核 Release 产物 + fnnas 基底镜像 + 固件，产出
  `fnnas-j716f-boot.img` 与 `fnnas_j716f_rootfs.img.zst`）
- 刷入步骤：`docs/04-基线刷入指南.md`（TWRP 分区 + dd rootfs + fastbootd 刷 boot_a）
- 回退：恢复 stock boot_a；9008 为最终救砖

## U-Boot 链（后续升级路径）

作者 wanguanggreat 的 U-Boot 启动链（c4a7d730ddb 已板测通过）为升级方向：
boot_a 放 U-Boot → GPT `linux_root` 分区 ext4 → current/previous 版本化内核。
步骤见 `docs/02-分区与安装.md`，内核配置增量见 `build/fnnas-j716f.config`。
