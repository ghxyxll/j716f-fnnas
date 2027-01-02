#!/bin/sh
# J716F fnnas initramfs init — 借鉴 K40 init_fnos_generic.sh, 适配 J716F 分区布局
# 流程: 隐藏 Android 二级 LUN → 找 PARTLABEL=fnnas_root (btrfs) → 挂载 → chroot fnOS
# 失败 → USB gadget (ACM+NCM) + tty0 救援 shell
# 验证状态: 逻辑就绪; rescue gadget 与 Android LUN 块名待板测
export PATH=/bin:/sbin:/usr/bin:/usr/sbin

ROOT=/mnt/fnnas
kmark() {
  printf 'j716f-init: %s\n' "$1" > /dev/kmsg 2>/dev/null
  printf 'j716f-init: %s\n' "$1" > /dev/ttyGS0 2>/dev/null
}

setup_gadget() {
  G=/sys/kernel/config/usb_gadget/g1
  mount -t configfs configfs /sys/kernel/config 2>/dev/null
  if [ ! -d "$G" ]; then
    mkdir -p "$G/strings/0x409" "$G/configs/c.1/strings/0x409"
    echo 0x1d6b > "$G/idVendor"; echo 0x0104 > "$G/idProduct"
    echo j716f > "$G/strings/0x409/serialnumber"
    echo Lenovo > "$G/strings/0x409/manufacturer"
    echo j716f-fnnas-rescue > "$G/strings/0x409/product"
    echo "ACM+NCM" > "$G/configs/c.1/strings/0x409/configuration"
    mkdir -p "$G/functions/acm.usb0" "$G/functions/ncm.usb0"
    ln -s "$G/functions/acm.usb0" "$G/configs/c.1/acm.usb0" 2>/dev/null
    ln -s "$G/functions/ncm.usb0" "$G/configs/c.1/ncm.usb0" 2>/dev/null
  fi
  UDC=$(ls /sys/class/udc 2>/dev/null | head -1)
  [ -n "$UDC" ] && echo "$UDC" > "$G/UDC" 2>/dev/null
  # NCM netdev 在 UDC 绑定后需等主机枚举完成才创建; 立刻 ifconfig 会静默失败
  for i in $(seq 1 15); do
    NETDEV=$(ls /sys/class/net 2>/dev/null | grep -v '^lo$' | head -1)
    [ -n "$NETDEV" ] && break
    sleep 1
  done
  if [ -n "$NETDEV" ]; then
    # 用链路本地 169.254.1.1/16: Windows 主机侧 DHCP 无服务器时会自动 APIPA 169.254.x.x,
    # 无需管理员权限改主机 IP, 也不依赖设备侧跑 DHCP 服务
    ifconfig "$NETDEV" 169.254.1.1 netmask 255.255.0.0 up 2>/dev/null
    kmark "gadget-ready:netdev=$NETDEV ip=169.254.1.1"
  else
    kmark "gadget-ready:no-netdev"
  fi
}

mount -t proc proc /proc 2>/dev/null
mount -t sysfs sysfs /sys 2>/dev/null
mount -t devtmpfs devtmpfs /dev 2>/dev/null
mkdir -p /dev/pts /dev/shm /tmp /run "$ROOT"
mount -t devpts devpts /dev/pts 2>/dev/null
kmark "fs-mounted"

# 常驻观测通道: 无论进 fnOS 还是 rescue, 都保留 ACM 串口与 NCM 网卡
# 屏幕坏时这是唯一的启动日志/访问入口; UDC 绑定在 chroot 后依然有效
setup_gadget 2>/dev/null
dmesg > /dev/ttyGS0 2>/dev/null

# btrfs 若为模块则加载: 模块已在构建期解到 /lib/modules/<KVER>/ (depmod 已跑), 直接 modprobe
if [ ! -d /sys/fs/btrfs ]; then
  modprobe btrfs 2>/dev/null; kmark "modprobe-btrfs"
fi

# 隐藏 Android 二级 LUN: 板测时将 ANDROID_LUN 块名标定后写入 /etc/j716f-lun
# (K40 上是 sde; J716F 的二级 LUN 块名待确认, 未标定时跳过, 仅日志提醒)
ANDROID_LUN="$(cat /etc/j716f-lun 2>/dev/null || true)"
if [ -n "$ANDROID_LUN" ] && [ -e "/sys/block/$ANDROID_LUN/device/delete" ]; then
  echo 1 > "/sys/block/$ANDROID_LUN/device/delete" 2>/dev/null
  sleep 0.3
  if [ -e "/sys/block/$ANDROID_LUN" ]; then
    kmark "android-lun-hide-failed"
  else
    kmark "android-lun-hidden:$ANDROID_LUN"
  fi
else
  kmark "android-lun-unknown-skip"
fi

rescue() {
  echo "=== J716F fnnas init rescue: $1 ===" > /dev/tty0 2>/dev/null
  kmark "rescue: $1"
  for t in /dev/ttyGS0 /dev/tty0; do
    [ -c "$t" ] && echo "=== RESCUE SHELL: $1 ===" > "$t" 2>/dev/null
  done
  while true; do
    if [ -c /dev/ttyGS0 ]; then
      sh -i < /dev/ttyGS0 > /dev/ttyGS0 2>&1
    else
      sh -i < /dev/tty0 > /dev/tty0 2>&1
    fi
    sleep 1
  done
}

# 找 ROOTFS: 扫描所有块设备试挂 btrfs（无 udev，/dev/disk/by-* 链接不可用）
# 覆盖: UFS LUN 分区（9008 重分区方案）+ USB 整盘（镜像裸写 USB 盘）+ USB 分区
# USB 硬盘需枚举 + 旋转就绪, 等待窗口 90s
modprobe uas 2>/dev/null
modprobe usb_storage 2>/dev/null
modprobe xhci_hcd 2>/dev/null
kmark "usb-modules-loaded"

probe() { # 只读试挂, 回显 "<dev>:<fstype>"; 必须含 init 才算 rootfs (跳过 Android 小 ext4 分区)
  for fs in ext4 btrfs; do
    if mount -t "$fs" -o ro "$1" "$ROOT" 2>/dev/null; then
      if [ -x "$ROOT/lib/systemd/systemd" ] || [ -x "$ROOT/sbin/init" ] || [ -L "$ROOT/sbin/init" ]; then
        umount "$ROOT" 2>/dev/null
        echo "$1:$fs"
        return 0
      fi
      umount "$ROOT" 2>/dev/null
    fi
  done
  return 1
}

ROOTINFO=""
for try in $(seq 1 90); do
  for d in /sys/block/sd*; do
    [ -e "$d" ] || continue
    DEV="/dev/$(basename "$d")"
    ROOTINFO=$(probe "$DEV") && break           # 整盘（USB 裸写方案）
    # 分区: 从 sysfs 枚举 (sda1..sda19 等多位数也能覆盖, 通配符 ? 只匹配 1 位是坑)
    for P in "$DEV"[0-9]*; do
      [ -b "$P" ] || continue
      ROOTINFO=$(probe "$P") && break
    done
    [ -n "$ROOTINFO" ] && break
  done
  [ -n "$ROOTINFO" ] && break
  [ "$try" = "30" ] && kmark "root-scan-still-waiting"   # 30s 提示点
  sleep 1
done
[ -n "$ROOTINFO" ] || rescue "rootfs not found (no ext4/btrfs root on UFS or USB)"
ROOTDEV="${ROOTINFO%:*}"
FSTYPE="${ROOTINFO##*:}"
kmark "rootdev=$ROOTDEV fstype=$FSTYPE"

OK=0
case "$FSTYPE" in
  btrfs) OPTS="rw,compress=zstd:1 rw,compress=zstd:1,subvol=@ rw,compress=zstd:1,subvol=@root" ;;
  *)     OPTS="rw,noatime" ;;
esac
for opts in $OPTS; do
  if mount -t "$FSTYPE" -o "$opts" "$ROOTDEV" "$ROOT" 2>/dev/null; then
    [ -x "$ROOT/lib/systemd/systemd" ] || [ -L "$ROOT/sbin/init" ] || { umount "$ROOT" 2>/dev/null; continue; }
    OK=1; kmark "mount-opts=$opts"
    break
  fi
done
[ "$OK" = "1" ] || rescue "cannot mount root $FSTYPE ($ROOTDEV)"
kmark "root-mounted"

# ---- 固化到 rootfs 的运行期修复 (rootfs 不重刷也能生效) ----
# 1) 固件: 把 initramfs 内的 QC 固件 (a650_sqe/gmu, 板级签名 zap, adsp/cdsp/slpi/venus)
#    同步到 rootfs /lib/firmware/qcom。旧 rootfs 镜像缺这些, rootfs 阶段重试会报 -2;
#    用 boot 构建指纹避免每次启动重复拷贝 30MB。
BOOTID="$(cat /j716f-boot-id 2>/dev/null || true)"
ROOTID="$(cat "$ROOT/etc/j716f-boot-id" 2>/dev/null || true)"
if [ -n "$BOOTID" ] && [ "$BOOTID" != "$ROOTID" ] && [ -d /lib/firmware ]; then
  for d in qcom ath11k qca; do
    if [ -d "/lib/firmware/$d" ]; then
      mkdir -p "$ROOT/lib/firmware/$d"
      cp -a "/lib/firmware/$d/." "$ROOT/lib/firmware/$d/" 2>/dev/null
    fi
  done
  for f in regulatory.db regulatory.db.p7s; do
    if [ -f "/lib/firmware/$f" ]; then
      rm -f "$ROOT/lib/firmware/$f"
      cp -f "/lib/firmware/$f" "$ROOT/lib/firmware/$f" 2>/dev/null
    fi
  done
  echo "$BOOTID" > "$ROOT/etc/j716f-boot-id" 2>/dev/null
  kmark "rootfs-fw-synced"
fi

# 2) 禁止自动挂起: 默认 s2idle 每 30s 触发一次, USB gadget 断连; 仅 mask 会让
#    systemd-logind 陷入 Suspend/拒绝 死循环刷爆 auth.log, 所以同时固定 logind 配置
mkdir -p "$ROOT/etc/systemd/logind.conf.d" 2>/dev/null
cat > "$ROOT/etc/systemd/logind.conf.d/99-j716f-no-suspend.conf" <<'EOF'
[Login]
HandleLidSwitch=ignore
HandleLidSwitchExternalPower=ignore
HandleLidSwitchDocked=ignore
HandleSuspendKey=ignore
HandleHibernateKey=ignore
IdleAction=ignore
EOF
mkdir -p "$ROOT/etc/systemd/system" 2>/dev/null
for t in sleep.target suspend.target hibernate.target hybrid-sleep.target; do
  ln -sf /dev/null "$ROOT/etc/systemd/system/$t" 2>/dev/null
done
kmark "rootfs-nosleep-fixed"

[ -x "$ROOT/lib/systemd/systemd" ] || [ -L "$ROOT/sbin/init" ] || rescue "/sbin/init missing"
kmark "fnos-root-ready"

# systemd mount namespace 需要: 根设为独立挂载点
mount --bind "$ROOT" "$ROOT" 2>/dev/null
mount --make-rprivate "$ROOT" 2>/dev/null
mount --bind /dev "$ROOT/dev" 2>/dev/null
mount --bind /dev/pts "$ROOT/dev/pts" 2>/dev/null
mount --bind /proc "$ROOT/proc" 2>/dev/null
mount --bind /sys "$ROOT/sys" 2>/dev/null
mkdir -p "$ROOT/run" "$ROOT/tmp"
mount -t tmpfs tmpfs "$ROOT/run" 2>/dev/null
mount -t tmpfs tmpfs "$ROOT/tmp" 2>/dev/null
# 常驻串口登录入口: 屏幕坏时经 COM15 (ttyGS0) 直接操作 fnOS
# 后台 shell 在 exec chroot 后由 PID 1 收养, 不依赖 rootfs 是否安装 agetty
chroot "$ROOT" /bin/sh -c 'while true; do /bin/sh -i < /dev/ttyGS0 > /dev/ttyGS0 2>&1; sleep 1; done' &
kmark "serial-shell-started"

# 双保险 1: 向 rootfs 注入 systemd unit, 由 systemd 自己托管 ttyGS0 串口 shell
# (initramfs 后台进程可能被 systemd 启动期的 devtmpfs/udev 重置打断)
mkdir -p "$ROOT/etc/systemd/system/multi-user.target.wants"
cat > "$ROOT/etc/systemd/system/j716f-serial-shell.service" <<'EOF'
[Unit]
Description=J716F ttyGS0 serial shell
After=systemd-udev-settle.service
[Service]
Type=simple
ExecStart=/bin/sh -c 'while true; do /bin/sh -i < /dev/ttyGS0 > /dev/ttyGS0 2>&1; sleep 1; done'
Restart=always
[Install]
WantedBy=multi-user.target
EOF
ln -sf /etc/systemd/system/j716f-serial-shell.service \
  "$ROOT/etc/systemd/system/multi-user.target.wants/j716f-serial-shell.service" 2>/dev/null

# 双保险 2: NCM 网络 telnetd (169.254.1.1:23), 登录即 chroot 进 fnOS
# telnetd 进程自身未被 chroot, 仍可见 initramfs 的 /mnt/fnnas 挂载点
cat > /sbin/j716f-telnet-shell <<'EOF'
#!/bin/sh
exec chroot /mnt/fnnas /bin/sh
EOF
chmod 755 /sbin/j716f-telnet-shell
# 只绑 NCM 地址: 局域网/Wi-Fi 无法连 telnet, 仅 USB 线缆链路可作维护通道;
# busybox 不支持 -b 时回退全局监听 (功能优先)
telnetd -p 23 -b 169.254.1.1 -l /sbin/j716f-telnet-shell 2>/dev/null \
  || telnetd -p 23 -l /sbin/j716f-telnet-shell 2>/dev/null
kmark "telnetd-started"

kmark "exec-init"
exec chroot "$ROOT" /sbin/init
