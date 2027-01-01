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

## 快速路径

1. Linux 构建机：`build-kernel-j716f.sh --src repos/j716f-kernel --out out/kbuild`
2. `build-initramfs.sh`（需 aarch64 静态 busybox）
3. `make-kernel-pkg-j716f.sh --out out/kbuild --initramfs out/initramfs.img --ver 7.3.1-j716f-1 --rootfs-uuid <rootfs制作后输出>`
4. `make-rootfs-j716f.sh --base fnos_arm_*.img --fnnas repos/fnnas --kpkg build-pkg/j716f-pkg-* --fw <固件>`
5. 板端：`docs/02-分区与安装.md`（9008 救砖确认后执行）

所有板级操作**待板测**；构建脚本已通过语法检查，实际构建需 Linux 环境。
