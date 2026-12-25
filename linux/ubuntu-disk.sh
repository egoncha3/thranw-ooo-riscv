#!/bin/bash
# A complete Ubuntu 24.04 for the RFSoC 4x2: linux/ubuntu-disk.sh DISK.img [MB]        (linux/board.sh ubuntu calls it)
#
# systemd, udev, network, ssh, apt; no snap, no cloud-init, no automatic updates. User ubuntu, password ubuntu (sudo).
# Network: 10.0.0.2, gateway 10.0.0.1 = the ARM (fpga/rfsoc4x2/host/net.sh). First boot: makes the ssh key and a swap file.
# Works without root: only Ubuntu's small base system is unpacked here, the packages are installed by that system itself, in QEMU.
# Needs qemu-system-misc, e2fsprogs, fakeroot, and the network. About 10 minutes. PACKAGES="gcc make ..." adds more.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
out=${LINUX_BUILD:-$here/../build/linux}
img=$(realpath "$1"); size=${2:-4000}; work=$img.work
packages="systemd systemd-sysv systemd-resolved systemd-timesyncd udev dbus libpam-systemd openssh-server sudo apt-utils ca-certificates
    iproute2 iputils-ping netbase curl less nano vim-tiny procps psmisc kmod bash-completion lsb-release e2fsprogs file htop zstd ${PACKAGES:-}"

# --- the base system, as published
tar=$(ls "$out"/ubuntu/ubuntu-base-*-riscv64.tar.gz 2> /dev/null | tail -1) || true
[ -n "$tar" ] || { "$here/ubuntu.sh"; tar=$(ls "$out"/ubuntu/ubuntu-base-*-riscv64.tar.gz | tail -1); }
rm -rf --one-file-system "$work" "$img"; mkdir -p "$work/root"; : > "$work/owners"
run() { if [ "$(id -u)" = 0 ]; then "$@"; else fakeroot -i "$work/owners" -s "$work/owners" "$@"; fi; }
run tar xzf "$tar" -C "$work/root" --exclude='./dev/*' --exclude='dev/*' 2> /dev/null

# --- our settings
o=$work/root; mkdir -p "$o"/etc/{systemd/{system,network,journald.conf.d,system.conf.d},ssh/sshd_config.d,sudoers.d,apt/apt.conf.d,dpkg/dpkg.cfg.d} "$o/usr/local/sbin"
echo rv64 > "$o/etc/hostname"
printf '127.0.0.1 localhost\n127.0.1.1 rv64\n::1 localhost ip6-localhost\n' > "$o/etc/hosts"
echo '/dev/vda / ext4 defaults,noatime 0 1' > "$o/etc/fstab"
: > "$o/etc/machine-id"                              # (empty: made at the first boot, without treating it as a new installation)
cat > "$o/etc/systemd/network/10-arm.network" <<'E'
[Match]
Driver=virtio_net
[Network]
Address=10.0.0.2/24
Gateway=10.0.0.1
DNS=1.1.1.1
DNS=8.8.8.8
LinkLocalAddressing=no
E
printf '[Journal]\nSystemMaxUse=64M\nRuntimeMaxUse=16M\n' > "$o/etc/systemd/journald.conf.d/size.conf"
# Everything takes 20 to 50 times as long as on a PC: 90 seconds aren't enough for some
printf '[Manager]\nDefaultTimeoutStartSec=15min\nDefaultTimeoutStopSec=5min\nDefaultDeviceTimeoutSec=15min\n' > "$o/etc/systemd/system.conf.d/slow.conf"
printf 'HostKey /etc/ssh/ssh_host_ed25519_key\nLoginGraceTime 600\nUseDNS no\n' > "$o/etc/ssh/sshd_config.d/10-rv64.conf"
printf 'APT::Install-Recommends "false";\nAcquire::Languages "none";\n' > "$o/etc/apt/apt.conf.d/90rv64"
cat > "$o/usr/local/sbin/first-boot" <<'E'
#!/bin/sh
# ssh key and swap file, once
[ -e /etc/ssh/ssh_host_ed25519_key ] || ssh-keygen -q -t ed25519 -N '' -f /etc/ssh/ssh_host_ed25519_key
[ -e /swapfile ] || { fallocate -l "${SWAP_MB:-512}M" /swapfile && chmod 600 /swapfile && mkswap /swapfile > /dev/null; }
swapon /swapfile
E
cat > "$o/etc/systemd/system/first-boot.service" <<'E'
[Unit]
Description=ssh key and swap file
DefaultDependencies=no
After=systemd-remount-fs.service systemd-random-seed.service
Before=ssh.service ssh.socket multi-user.target
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/first-boot
[Install]
WantedBy=multi-user.target
E


# --- what the base system does in QEMU, as its first process
proxy=${http_proxy:-}; proxy=$(sed -E 's,//(localhost|127\.[0-9.]+),//10.0.0.1,' <<< "$proxy")       # (this machine, seen from in there)
cat > "$o/setup" <<E
#!/bin/bash
export PATH=/usr/sbin:/usr/bin:/sbin:/bin HOME=/root LANG=C.UTF-8 DEBIAN_FRONTEND=noninteractive
[ -z "$proxy" ] || export http_proxy=$proxy
packages="$(echo $packages)"
date -s @$(date +%s) > /dev/null
E
cat >> "$o/setup" <<'E'
mount -t proc proc /proc; mount -t sysfs sys /sys; mount -t tmpfs tmp /tmp; mount -t tmpfs run /run
mkdir -p /dev/pts; mount -t devpts devpts /dev/pts
trap 'echo "SETUP FAILED"; sync; echo o > /proc/sysrq-trigger; sleep 100' ERR
set -eE -o pipefail
printf '#!/bin/sh\nexit 101\n' > /usr/sbin/policy-rc.d; chmod 755 /usr/sbin/policy-rc.d         # (start no services now)
echo "nameserver 10.0.0.3" > /etc/resolv.conf
apt-get -q update
apt-get -qy -o Dpkg::Use-Pty=0 -o Dpkg::Options::=--force-confold -o Dpkg::Options::=--force-unsafe-io dist-upgrade
apt-get -qy -o Dpkg::Use-Pty=0 -o Dpkg::Options::=--force-confold -o Dpkg::Options::=--force-unsafe-io install $packages
useradd -m -s /bin/bash -G sudo,adm ubuntu
echo ubuntu:ubuntu | chpasswd
rm -f /etc/ssh/ssh_host_* /usr/sbin/policy-rc.d
chmod 755 /usr/local/sbin/first-boot
systemctl enable first-boot.service systemd-networkd.service systemd-resolved.service systemd-timesyncd.service ssh.socket
systemctl mask systemd-networkd-wait-online.service motd-news.timer apt-daily.timer apt-daily-upgrade.timer dpkg-db-backup.timer \
    e2scrub_all.timer e2scrub_reap.service fstrim.timer getty@tty1.service
systemctl set-default multi-user.target
ln -sf ../run/systemd/resolve/stub-resolv.conf /etc/resolv.conf
journalctl --update-catalog; systemd-hwdb update; systemd-sysusers; ldconfig            # (else at the first boot)
touch /etc/.updated /var/.updated
apt-get clean; rm -rf /var/lib/apt/lists/* /var/log/*.log /var/log/apt /setup
: > /etc/machine-id
echo "SETUP DONE"
sync; echo o > /proc/sysrq-trigger; sleep 100
E
chmod 755 "$o/setup"
ln -s sbin/init "$o/init"                                   # (the board's device tree says init=/init, for both disks)

# --- the image; links to absolute paths are made in it, not in a folder here
run mke2fs -q -t ext4 -b 4096 -L ubuntu -E lazy_itable_init=0,lazy_journal_init=0 -d "$work/root" "$img" "${size}M"
tar tvzf "$tar" | sed -nE 's/^l.* [0-9]{2}:[0-9]{2} (\.\/)?(.*) -> (\/.*)$/\2 \3/p' | while read -r name target; do
    [ -L "$work/root/$name" ] || printf 'rm /%s\nsymlink /%s %s\n' "$name" "$name" "$target"
done > "$work/links.cmd"
debugfs -w -f "$work/links.cmd" "$img" > "$work/links.log" 2>&1
echo "installing packages in QEMU (log: $work/setup.log)"
APPEND="init=/setup ip=10.0.0.2::10.0.0.1:255.255.255.0::eth0:off" "$here/qemu.sh" "$img" < /dev/null > "$work/setup.log" 2>&1
grep -q "SETUP DONE" "$work/setup.log" || { tail -n 20 "$work/setup.log"; echo "failed: $work/setup.log"; exit 1; }
rm -rf --one-file-system "$work/root"
e2fsck -fp "$img" > /dev/null || [ $? -le 1 ]
echo "$img: $(du -m "$img" | cut -f1) MB used of $size"
