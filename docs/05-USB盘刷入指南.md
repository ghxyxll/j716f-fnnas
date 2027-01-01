# 05 - USB 移动硬盘刷入指南（推荐首刷路线）

> 适用: baseline-v0.1-usbroot 及之后版本。**零分区风险**：平板只刷 boot_a 一个分区，
> rootfs 在外接 USB 盘上，stock boot_a 一刷即回 Android。全程无需屏幕。

## 0. 硬件清单

| 物品 | 要求 |
|---|---|
| USB-C 数据线 | 数据线（非充电线），插电脑要能识别设备 |
| 移动硬盘/固态/U 盘 | **推荐固态移动硬盘或 U 盘**；机械 2.5" 盘需平板 USB 口供电足够（不稳定则用带外供电的扩展坞）；总容量 > 8G |
| USB-C 扩展坞（可选） | 若硬盘是 USB-A 口则需要；**注意电源需求** |
| 电脑 | Windows（管理员 PowerShell）+ PuTTY（读 COM 日志） |

⚠️ 机械硬盘注意：平板 USB-C 口供电能力有限，3.5" 盘必须外供电；2.5" 盘若启动卡死也换外供电坞。

## 1. 电脑侧准备

1. 下载 Release `baseline-v0.1-usbroot` 的两个文件（本仓库 Releases 页）；
2. 下载 TWRP/ADB 不需要——本路线不用；下载平台工具:
   https://dl.google.com/android/repository/platform-tools-latest-windows.zip 解压备用；
3. 解压 rootfs: 任选其一
   - 7-Zip（≥21.06）右键解压 `fnnas_j716f_rootfs.img.zst` → 得到约 8G 的 `.img`；
   - 或命令行: 下载 [zstd.exe](https://github.com/facebook/zstd/releases) 后
     `zstd.exe -d fnnas_j716f_rootfs.img.zst`；
4. 校验 SHA256（可选但建议）: 对比 Releases 页 SHA256SUMS。

## 2. 把 rootfs 镜像写入移动硬盘（⚠️ 整盘清空）

1. 插上移动硬盘，管理员 PowerShell 里列出磁盘编号:
   ```
   python device/write-usb-image.py --list
   ```
   对照"磁盘管理"（Win+X）确认目标盘编号——**认错盘 = 格错电脑硬盘**；
2. 写入（假设目标盘编号为 2）:
   ```
   python device/write-usb-image.py --image fnnas_j716f_rootfs.img --disk 2
   ```
   按提示输入编号确认。8G 镜像 USB3 约 2~5 分钟；
3. 写完系统可能提示"需要格式化"——**一律拒绝**（Windows 看不懂 btrfs 是正常的）。

## 3. 备份 stock boot_a（保命步骤，不可跳过）

1. 平板进 bootloader: 关机状态按住 **音量下 + 电源键**（或 adb 能连时 `adb reboot bootloader`）；
2. 电脑确认: `fastboot devices` 有输出（BL 已解锁，应该在）；
3. 临时引导 TWRP 备份（不写入任何分区；TWRP 镜像从
   https://twrp.me/lenovo/xiaoxinpadpro2021.html 下载 `twrp-3.7.0_12-0-p11_pro_plus.img`）:
   ```
   fastboot boot twrp.img
   # 等 TWRP 起来后 (约 30s):
   adb shell "dd if=/dev/block/bootdevice/by-name/boot_a of=/tmp/boot_a-stock.img"
   adb shell "dd if=/dev/block/bootdevice/by-name/vbmeta_a of=/tmp/vbmeta_a-stock.img"
   adb shell "dd if=/dev/block/bootdevice/by-name/dtbo_a of=/tmp/dtbo_a-stock.img"
   adb pull /tmp/boot_a-stock.img .
   adb pull /tmp/vbmeta_a-stock.img .
   adb pull /tmp/dtbo_a-stock.img .
   ```
   这三个文件存好电脑上——回 Android 的门票。

## 4. 刷入 boot_a

```
fastboot flash boot_a fnnas-j716f-boot.img
```

若启动卡在 AVB 校验（极少见，日志可见），再补一步禁用校验:
```
fastboot flash vbmeta_a vbmeta_a-stock.img --disable-verity --disable-verification
```

## 5. 首次启动

1. 移动硬盘接好扩展坞，插到平板 USB-C 口；
2. `fastboot reboot`；
3. **判断成功（无屏幕信号链）**:
   - USB 线插电脑 → 设备管理器出现 `USB 串行设备 (COMx)` + NCM 网卡 → 启动链已通；
   - PuTTY 连 COMx → 看到 `j716f-init: rootdev=/dev/sda`（或 sda1）→ USB 盘已被找到；
   - `j716f-init: root-mounted` → fnOS 根已挂载；
   - 随后 systemd 输出 → 系统起来了；
4. 网络通道（二选一）:
   - **电脑直连**（最快）: 平板 USB 线连电脑，电脑多出一块 NCM 网卡，给它配静态 IP
     （fnOS 侧默认 DHCP；进 fnOS 后在 Web 界面改网络配置）；
   - **USB 网卡**: RTL8152 芯片网卡 + 网线，路由器 DHCP 列表找新设备；
   - WiFi: 见 docs/03 驱动清单（ath11k 待板测，作为第二阶段验证项）；
5. 浏览器访问 `http://<IP>:5666` → fnOS 初始化向导 = **基线点亮**。

## 6. 回退

- 回 Android: `fastboot flash boot_a boot_a-stock.img`（+vbmeta/dtbo 备份）；
- USB 盘数据不想要了: Windows 磁盘管理直接重新分区格式化即可；
- 平板内置存储全程未动，任何情况下 9008 都能救。

## 7. 常见问题

| 现象 | 排查 |
|---|---|
| COM 口不出现 | 启动链没走通: 确认 fastboot 刷的是新 boot.img；换数据线 |
| COM 有日志但停在 `root-scan-still-waiting` | USB 盘没被识别: 换坞/换线；确认硬盘在别的电脑上能读到；机械盘换外供电 |
| `rescue: btrfs rootfs not found` | 镜像写入位置不对——必须整盘裸写（不是写到分区里）；PuTTY 救援 shell 里 `ls /dev/sd*` 发我看 |
| fnOS 起来了但 NCM 没网 | 电脑上给 NCM 网卡配同网段 IP 或共享网络；或插 USB 网卡走 DHCP |
