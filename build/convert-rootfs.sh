#!/bin/bash
# 把 baseline-v0.1 的 btrfs rootfs 镜像转成 ext4
# 原因: J716F 主线内核 (7.3.1-sm8250) defconfig 无 CONFIG_BTRFS_FS,
#       /proc/filesystems 只有 ext2/3/4 squashfs vfat, 也没有 btrfs.ko 模块。
set -euo pipefail

REPO="$PWD"
OUT="$REPO/out"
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
# J716F 系统空间固定 24GiB: 剩余 UFS userdata (~84GiB) 留给 fnOS 存储池/数据分区
SIZE=24576
echo "内容 ${USED} MiB -> ext4 镜像 ${SIZE} MiB (固定 24GiB)"
echo $(( SIZE * 1024 * 1024 )) > ROOTFS_SIZE
truncate -s "${SIZE}M" rootfs-ext4.img
mkfs.ext4 -q -F -L ROOTFS rootfs-ext4.img
sudo mount -o loop rootfs-ext4.img /mnt/ext4

echo "=== [4/6] 复制内容并适配 fstab ==="
sudo cp -a /mnt/btrfs/. /mnt/ext4/
# 重写 fstab: 原 v0.1 btrfs 镜像的 /boot UUID 与重复 / 条目在 J716F 上不存在,
# 会导致 systemd 等待 90s 超时进入 emergency.target, 所有 trim_* 服务(含 nginx)不启动。
# 根分区由内核 cmdline root=/dev/sda18 挂载, fstab 只保留 tmpfs。
sudo cp -a /mnt/ext4/etc/fstab /mnt/ext4/etc/fstab.j716f.orig 2>/dev/null || true
printf '# J716F fnOS: root 由 cmdline 挂载 (/dev/sda18 ext4)\ntmpfs /tmp tmpfs defaults,nosuid 0 0\n' | \
  sudo tee /mnt/ext4/etc/fstab >/dev/null
echo "--- fstab ---"; cat /mnt/ext4/etc/fstab
# 离线内置 iw (Wi-Fi 调试工具, rootfs 原本只有 wpa_supplicant/nmcli 没有 iw)
IW_DEB=$(curl -fsSL "http://ftp.debian.org/debian/pool/main/i/iw/" | \
  grep -oP 'iw_[0-9][^"]*_arm64\.deb' | sort -V | tail -1)
if [ -n "$IW_DEB" ]; then
  curl -fL "http://ftp.debian.org/debian/pool/main/i/iw/$IW_DEB" -o /tmp/iw.deb
  dpkg-deb -x /tmp/iw.deb /tmp/iw-x
  sudo cp -a /tmp/iw-x/usr/sbin/iw /mnt/ext4/usr/sbin/iw
  sudo chmod 755 /mnt/ext4/usr/sbin/iw
  echo "内置 iw: $IW_DEB"
fi
# 禁用 fnnas-tf 的 resize-rootfs.service: 其默认 rootfs_limit_gib=16 会调用 parted resizepart
# 将 J716F 的 108G userdata 分区缩到 16GiB, 且 /dev/console 不存在时还会 STDIN 失败。
# 本镜像固定 24GiB 作为系统空间, 剩余 userdata 留给 fnOS 数据分区, 因此禁止任何自动扩容。
sudo rm -f /mnt/ext4/etc/systemd/system/basic.target.wants/resize-rootfs.service
sudo rm -f /mnt/ext4/etc/systemd/system/multi-user.target.wants/j716f-expand-rootfs.service

# 固化禁止自动挂起: 默认 s2idle 30s 一次 → USB gadget 断连; 只 mask 会让 logind 死循环刷屏
sudo mkdir -p /mnt/ext4/etc/systemd/logind.conf.d /mnt/ext4/etc/systemd/system
sudo tee /mnt/ext4/etc/systemd/logind.conf.d/99-j716f-no-suspend.conf >/dev/null <<'EOF'
[Login]
HandleLidSwitch=ignore
HandleLidSwitchExternalPower=ignore
HandleLidSwitchDocked=ignore
HandleSuspendKey=ignore
HandleHibernateKey=ignore
IdleAction=ignore
EOF
for t in sleep.target suspend.target hibernate.target hybrid-sleep.target; do
  sudo ln -sf /dev/null "/mnt/ext4/etc/systemd/system/$t"
done

# mount 包装: 飞牛闭源流程用 `-o trimacl,prjquota` 挂 ext4 池, 主线内核 ext4 不认识
# trimacl 选项导致 triminit 挂载 /vol2 失败 (fnOS Web 无法识别存储空间)。
# 用脚本包装 /usr/bin/mount, 剥掉 trimacl 后透传其余参数; 原始二进制保留为 mount.real。
if [ ! -f /mnt/ext4/usr/bin/mount.real ]; then
  sudo cp -a /mnt/ext4/usr/bin/mount /mnt/ext4/usr/bin/mount.real
  sudo tee /mnt/ext4/usr/bin/mount >/dev/null <<'EOF'
#!/bin/sh
# j716f: 主线内核 ext4 不支持 trimacl 选项, 剥掉后透传 (原二进制: /usr/bin/mount.real)
LOG=/tmp/j716f-mount-wrapper.log
args=""
for a in "$@"; do
  case "$a" in
    *trimacl*)
      a=$(printf "%s" "$a" | sed -e "s/trimacl,//g" -e "s/,trimacl//g" -e "s/trimacl//g")
      echo "$(date +%T) strip: [$a]" >> $LOG
      ;;
  esac
  args="$args \"$a\""
done
echo "$(date +%T) exec:" $args >> $LOG
eval "exec /usr/bin/mount.real $args"
EOF
  sudo chmod 755 /mnt/ext4/usr/bin/mount
fi

# 隐藏高通 UFS 固件 LUN (sdb..sdf): fnOS resmon_service 通过 sysfs_devname_is_hidden 跳过
# /sys/block/<dev>/hidden=1 的设备; 本内核该属性只读, 故用 SCSI device/delete 热移除固件 LUN,
# 这样硬盘页只显示 sda (24GiB 系统 + 84GiB 存储空间), 不再出现 sde 的 60 个固件分区
# 和外置挂载。固件分区必须保留在 GPT 中(ABL/modem/DSP 依赖), 只是不暴露给 fnOS。
sudo mkdir -p /mnt/ext4/usr/local/bin
sudo tee /mnt/ext4/usr/local/bin/j716f-hide-fw-luns.sh >/dev/null <<'EOF'
#!/bin/sh
# UFS 固件 LUN 不是数据盘, 其中 sde 是 2GB boot LUN (含 boot_a/b、vbmeta、dtbo 等 60 个分区)
for m in /vol00/*; do
    [ -d "$m" ] || continue
    dev=$(findmnt -n -o SOURCE "$m" 2>/dev/null) || continue
    case "$dev" in /dev/sd[b-f]*) umount -l "$m" 2>/dev/null || true;; esac
done
for d in sdb sdc sdd sde sdf; do
    # 内核 7.3.1 的 /sys/block/<dev>/hidden 为只读(0444), 改为热删除 SCSI LUN 设备:
    # GPT 分区与固件数据保持不变, 只是不向 fnOS resmon 暴露固件 LUN
    [ -e "/sys/block/$d/device/delete" ] || continue
    echo 1 > "/sys/block/$d/device/delete" 2>/dev/null || true
done
EOF
sudo chmod 755 /mnt/ext4/usr/local/bin/j716f-hide-fw-luns.sh
sudo tee /mnt/ext4/etc/systemd/system/j716f-hide-fw-luns.service >/dev/null <<'EOF'
[Unit]
Description=Hide Qualcomm UFS firmware LUNs from fnOS disk scanner
After=systemd-udev-settle.service
Before=extdev_service.service resmon_service.service trim_init.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/bin/j716f-hide-fw-luns.sh

[Install]
WantedBy=multi-user.target
EOF
sudo mkdir -p /mnt/ext4/etc/systemd/system/multi-user.target.wants
sudo ln -sf ../j716f-hide-fw-luns.service \
  /mnt/ext4/etc/systemd/system/multi-user.target.wants/j716f-hide-fw-luns.service

# TF 卡自动挂载固化: 内核已启用 CONFIG_MMC_SDHCI_MSM / MMC_BLOCK, 枚举出 /dev/mmcblk*p1 后
# 自动挂到 fnOS 外置存储目录 /vol00/tfcard (vfat/exfat/ext4/ntfs)
sudo tee /mnt/ext4/usr/local/bin/j716f-mount-tf.sh >/dev/null <<'EOF'
#!/bin/sh
dev="/dev/$1"
[ -b "$dev" ] || exit 0
mountpoint -q /vol00/tfcard && exit 0
fs=$(blkid -o value -s TYPE "$dev" 2>/dev/null)
[ -n "$fs" ] || exit 0
case "$fs" in
  vfat|exfat|ext4|ext3|ext2|ntfs|fuseblk) ;;
  *) exit 0 ;;
esac
mkdir -p /vol00/tfcard
opts="noatime,nodiratime"
case "$fs" in vfat|exfat) opts="$opts,utf8=1,iocharset=utf8";; esac
case "$fs" in ntfs|fuseblk) opts="$opts,uid=0,gid=0";; esac
mount -t "$fs" -o "$opts" "$dev" /vol00/tfcard
EOF
sudo chmod 755 /mnt/ext4/usr/local/bin/j716f-mount-tf.sh
sudo mkdir -p /mnt/ext4/etc/udev/rules.d
sudo tee /mnt/ext4/etc/udev/rules.d/99-j716f-tfcard.rules >/dev/null <<'EOF'
ACTION=="add|change", SUBSYSTEM=="block", KERNEL=="mmcblk[0-9]p1", RUN+="/usr/local/bin/j716f-mount-tf.sh %k"
EOF
sudo tee /mnt/ext4/etc/systemd/system/j716f-tfcard-mount.service >/dev/null <<'EOF'
[Unit]
Description=Mount TF card first partition on J716F
After=systemd-udev-settle.service
Before=extdev_service.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh -c 'for p in /dev/mmcblk*p1; do [ -b "$p" ] && /usr/local/bin/j716f-mount-tf.sh "${p#/dev/}"; done'

[Install]
WantedBy=multi-user.target
EOF
sudo ln -sf ../j716f-tfcard-mount.service \
  /mnt/ext4/etc/systemd/system/multi-user.target.wants/j716f-tfcard-mount.service

# 固化 QC 固件到 rootfs (/usr/lib/firmware), 与 boot initramfs 内那份保持一致:
# 上游 a650_sqe.fw / a650_gmu.bin / a650_zap.mbn + 原厂板级 adsp/cdsp/venus.mbn
FW="$REPO/device/firmware"
if [ -d "$FW/j716f" ]; then
  sudo mkdir -p /mnt/ext4/usr/lib/firmware/qcom/sm8250/LENOVO/J716F
  sudo cp -a "$FW/upstream/qcom/." /mnt/ext4/usr/lib/firmware/qcom/
  sudo cp -a "$FW/j716f/." /mnt/ext4/usr/lib/firmware/qcom/sm8250/LENOVO/J716F/
  # 原厂板级签名 zap 优先 (linux-firmware 通用版在本机 SCM PAS init 报 -22)
  if [ -s "$FW/j716f/a650_zap.mbn" ]; then
    sudo cp "$FW/j716f/a650_zap.mbn" \
      /mnt/ext4/usr/lib/firmware/qcom/sm8250/LENOVO/J716F/a650_zap.mbn
  else
    sudo cp "$FW/upstream/qcom/sm8250/a650_zap.mbn" \
      /mnt/ext4/usr/lib/firmware/qcom/sm8250/LENOVO/J716F/a650_zap.mbn
  fi
  if [ -d "$FW/upstream/ath11k" ]; then
    sudo mkdir -p /mnt/ext4/usr/lib/firmware/ath11k
    sudo cp -a "$FW/upstream/ath11k/." /mnt/ext4/usr/lib/firmware/ath11k/
  fi
  if [ -d "$FW/upstream/qca" ]; then
    sudo mkdir -p /mnt/ext4/usr/lib/firmware/qca
    sudo cp -a "$FW/upstream/qca/." /mnt/ext4/usr/lib/firmware/qca/
  fi
  if [ -s "$FW/upstream/regulatory.db" ]; then
    sudo rm -f /mnt/ext4/usr/lib/firmware/regulatory.db /mnt/ext4/usr/lib/firmware/regulatory.db.p7s
    sudo cp "$FW/upstream/regulatory.db" /mnt/ext4/usr/lib/firmware/regulatory.db
    sudo cp "$FW/upstream/regulatory.db.p7s" /mnt/ext4/usr/lib/firmware/regulatory.db.p7s
  fi
  echo "rootfs 固件: $(sudo find /mnt/ext4/usr/lib/firmware/qcom /mnt/ext4/usr/lib/firmware/ath11k /mnt/ext4/usr/lib/firmware/qca -type f 2>/dev/null | wc -l) 个文件"
fi

# fnOS mdadm v4.6 (私有 fork) 的 --bitmap=lockless 写出私有格式 bitmap
# (magic "bitm", version 0x02020206), 主线内核 md 无法识别 -> 数组重启后无法装配。
# 包装 mdadm, 将 --bitmap=lockless 改为 --bitmap=internal (标准格式)。
# 注意: /usr/trim/bin/mdadm 是指向 /usr/sbin/mdadm 的 symlink, 必须解引用备份真身,
# 并把包装装在真实路径上, exec 用绝对路径真身 (否则 symlink 透写覆盖真身 -> 无限递归)。
if [ ! -f /mnt/ext4/usr/sbin/mdadm.real ]; then
  REALBIN=$(sudo readlink -f /mnt/ext4/usr/trim/bin/mdadm)
  sudo cp -aL "$REALBIN" /mnt/ext4/usr/sbin/mdadm.real
  sudo chmod 755 /mnt/ext4/usr/sbin/mdadm.real
  sudo tee "$REALBIN" >/dev/null <<'MDADMWRAP'
#!/bin/sh
# j716f: fnOS mdadm v4.6 的私有 lockless bitmap 格式主线内核不认, 换标准 internal
args=""
for a in "$@"; do
  case "$a" in
    --bitmap=lockless) a=--bitmap=internal ;;
  esac
  args="$args \"$a\""
done
echo "$(date +%T) mdadm-wrap:" $args >> /tmp/j716f-mdadm-wrapper.log
eval "exec /usr/sbin/mdadm.real $args"
MDADMWRAP
  sudo chmod 755 "$REALBIN"
fi

# UPS 页转圈修复: nut-server 要求 ups.conf 至少定义一台 UPS, 否则 upsd 直接退出。
# 把 bq27541 内置电池桥接为 NUT dummy-ups 设备, fnOS UPS 页可识别并可配低电量关机。
if ! sudo grep -q "j716f-battery" /mnt/ext4/etc/nut/ups.conf 2>/dev/null; then
  sudo tee -a /mnt/ext4/etc/nut/ups.conf >/dev/null <<'NUTCONF'

[j716f-battery]
	driver = dummy-ups
	port = /etc/nut/j716f-battery.dummy
	desc = "PadPro 2021 internal battery (bq27541)"
NUTCONF
  sudo tee /mnt/ext4/etc/nut/j716f-battery.dummy >/dev/null <<'NUTDUMMY'
ups.status: OL
battery.charge: 100
battery.voltage: 4.2
battery.runtime: 3600
ups.model: bq27541 internal battery
ups.mfr: Lenovo
NUTDUMMY
  sudo tee /mnt/ext4/usr/local/bin/j716f-battery-sync.sh >/dev/null <<'NUTSYNC'
#!/bin/sh
# 把 bq27541 内置电池桥接为 NUT dummy-ups, 供 fnOS UPS 页面与自动关机使用
DUMMY=/etc/nut/j716f-battery.dummy
PS=/sys/class/power_supply/bq27541-0
while :; do
  cap=$(cat $PS/capacity 2>/dev/null || echo 100)
  st=$(cat $PS/status 2>/dev/null || echo Full)
  case "$st" in
    Charging)  o=OL CHRG ;;
    Full)      o=OL ;;
    Discharging)
      if [ "$cap" -le 10 ]; then o="DISCHRG LB CB"; elif [ "$cap" -le 20 ]; then o="DISCHRG LB"; else o=DISCHRG; fi ;;
    *) o=OL ;;
  esac
  volt=$(cat $PS/voltage_now 2>/dev/null)
  v=$(echo "scale=2; ${volt:-0}/1000000" | bc 2>/dev/null || echo 0)
  cat > "$DUMMY" <<EOT
ups.status: $o
battery.charge: $cap
battery.voltage: $v
battery.runtime: 3600
ups.model: bq27541 internal battery
ups.mfr: Lenovo
EOT
  sleep 10
done
NUTSYNC
  sudo chmod 755 /mnt/ext4/usr/local/bin/j716f-battery-sync.sh
  sudo tee /mnt/ext4/etc/systemd/system/j716f-battery-sync.service >/dev/null <<'NUTUNIT'
[Unit]
Description=J716F battery to NUT dummy-ups bridge
After=multi-user.target

[Service]
Type=simple
ExecStart=/usr/local/bin/j716f-battery-sync.sh
Restart=always

[Install]
WantedBy=multi-user.target
NUTUNIT
  sudo mkdir -p /mnt/ext4/etc/systemd/system/multi-user.target.wants
  sudo ln -sf /etc/systemd/system/j716f-battery-sync.service \
    /mnt/ext4/etc/systemd/system/multi-user.target.wants/j716f-battery-sync.service
fi

# 用户目录权限守护 (参考 K40-fnOS k40-appcenter-permfix 模式):
# fnOS 在主线内核上创建的用户目录是 0000 权限且无 trim ACL (其目录创建
# 流程依赖私有内核 ACL 继承), 这里周期扫描 /vol1/1000, 给缺权限的目录
# 补 owner ACL + u+rwx, 文件补 u+rw, 保证 POSIX 兜底路径可用。
if [ ! -f /mnt/ext4/usr/local/bin/j716f-permfix ]; then
  sudo tee /mnt/ext4/usr/local/bin/j716f-permfix >/dev/null <<'PERMFIX'
#!/bin/sh
# j716f: fnOS user dir permission guard
UID2=1000
BASE=/vol1/1000
TRIMACL=/usr/trim/bin/trimacl
scan() {
  find "$BASE" -maxdepth 4 2>/dev/null | while IFS= read -r p; do
    [ "$p" = "$BASE" ] && continue
    m=$(stat -c %a "$p" 2>/dev/null) || continue
    if [ -d "$p" ]; then
      if [ "$m" -lt 300 ] 2>/dev/null; then
        $TRIMACL -m a:u:$UID2:rwx:sfd "$p" >/dev/null 2>&1
        chmod u+rwx "$p" 2>/dev/null
        echo "$(date +%T) fixed dir $p (mode $m)"
      fi
    else
      if [ "$m" -lt 400 ] 2>/dev/null; then
        $TRIMACL -m a:u:$UID2:rw-:sfd "$p" >/dev/null 2>&1
        chmod u+rw "$p" 2>/dev/null
        echo "$(date +%T) fixed file $p (mode $m)"
      fi
    fi
  done
}
while true; do scan; sleep 10; done
PERMFIX
  sudo chmod 755 /mnt/ext4/usr/local/bin/j716f-permfix
  sudo tee /mnt/ext4/etc/systemd/system/j716f-permfix.service >/dev/null <<'PERMUNIT'
[Unit]
Description=j716f user dir permission guard
After=multi-user.target

[Service]
Type=simple
ExecStart=/usr/local/bin/j716f-permfix
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
PERMUNIT
  sudo mkdir -p /mnt/ext4/etc/systemd/system/multi-user.target.wants
  sudo ln -sf /etc/systemd/system/j716f-permfix.service \
    /mnt/ext4/etc/systemd/system/multi-user.target.wants/j716f-permfix.service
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
