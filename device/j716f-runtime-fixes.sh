#!/bin/sh
# TARGET (J716F 已启动 fnOS): 立即应用固件 LUN 隐藏 + TF 卡自动挂载,
# 与 build/convert-rootfs.sh 中固化的内容一致, 用于当前已刷镜像无需重做 24G 镜像。
set -e

mkdir -p /usr/local/bin /etc/systemd/system/multi-user.target.wants /etc/udev/rules.d

cat > /usr/local/bin/j716f-hide-fw-luns.sh <<'EOF'
#!/bin/sh
for m in /vol00/*; do
    [ -d "$m" ] || continue
    dev=$(findmnt -n -o SOURCE "$m" 2>/dev/null) || continue
    case "$dev" in /dev/sd[b-f]*) umount -l "$m" 2>/dev/null || true;; esac
done
for d in sdb sdc sdd sde sdf; do
    # /sys/block/<dev>/hidden 在本内核只读(0444), 用 SCSI device delete 热移除固件 LUN
    [ -e "/sys/block/$d/device/delete" ] || continue
    echo 1 > "/sys/block/$d/device/delete" 2>/dev/null || true
done
EOF
chmod 755 /usr/local/bin/j716f-hide-fw-luns.sh

cat > /etc/systemd/system/j716f-hide-fw-luns.service <<'EOF'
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

cat > /usr/local/bin/j716f-mount-tf.sh <<'EOF'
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
chmod 755 /usr/local/bin/j716f-mount-tf.sh

cat > /etc/udev/rules.d/99-j716f-tfcard.rules <<'EOF'
ACTION=="add|change", SUBSYSTEM=="block", KERNEL=="mmcblk[0-9]p1", RUN+="/usr/local/bin/j716f-mount-tf.sh %k"
EOF

cat > /etc/systemd/system/j716f-tfcard-mount.service <<'EOF'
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

ln -sf ../j716f-hide-fw-luns.service /etc/systemd/system/multi-user.target.wants/j716f-hide-fw-luns.service
ln -sf ../j716f-tfcard-mount.service /etc/systemd/system/multi-user.target.wants/j716f-tfcard-mount.service
udevadm control --reload-rules
systemctl daemon-reload
systemctl enable j716f-hide-fw-luns.service j716f-tfcard-mount.service
/usr/local/bin/j716f-hide-fw-luns.sh
echo "DONE: fw LUNs hidden, TF auto-mount installed"
