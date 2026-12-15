#!/bin/sh
# Run as root, from a terminal on the desktop's SystemRescue session:
#   sh arch-workstation-install.sh [path-to-laptop-public-key]
# Installs headless Arch on the already-empty WD NVMe. Plain ext4, zram-only swap.
set -eu
umask 022

DISK=/dev/disk/by-id/nvme-eui.e8238fa6bf530001001b448b4f650b29
EFI=$DISK-part1
LINUX=$DISK-part2
TARGET=/mnt
HOST=workstation
LOGIN=juan
TIMEZONE=America/Bogota
WIRED_MAC=fc:9d:05:03:24:92
KEY=${1:-/root/.ssh/authorized_keys}
MIRROR_FALLBACK='https://geo.mirror.pkgbuild.com/$repo/os/$arch'

fail() {
    printf '%s\n' "$*" >&2
    exit 1
}

# Refuse to run on the wrong machine, an occupied disk, or without our SSH key.
[ "$(id -u)" -eq 0 ] && [ -t 0 ] ||
    fail 'Run as root in an interactive terminal.'
[ "$(hostname)" = sysrescue ] && [ -d /sys/firmware/efi/efivars ] ||
    fail 'Boot SystemRescue in UEFI mode first.'
[ "$(dmidecode -s baseboard-product-name)" = 'B850 GAMING PLUS WIFI (MS-7E56)' ] ||
    fail 'Wrong motherboard; stopping.'
[ -b "$DISK" ] &&
    [ "$(lsblk -dnro TYPE,TRAN,SERIAL "$DISK")" = 'disk nvme 25401P802112' ] ||
    fail 'Expected WD Green SN3000 not found.'

signatures=$(wipefs --no-act --noheadings --output TYPE "$DISK") ||
    fail 'Could not inspect the NVMe signatures.'
[ "$(lsblk -nro TYPE "$DISK")" = disk ] && [ -z "$signatures" ] ||
    fail 'The NVMe is not blank.'
[ -z "$(lsblk -nro MOUNTPOINTS "$DISK" | tr -d '[:space:]')" ] ||
    fail 'The NVMe is in use.'
[ -d "$TARGET" ] && ! mountpoint -q "$TARGET" && [ -z "$(ls -A "$TARGET")" ] ||
    fail '/mnt must be empty and unmounted.'

[ -r "$KEY" ] &&
    [ "$(ssh-keygen -lf "$KEY" | awk '{print $2}')" = \
        'SHA256:lWuKG8U6N7wA6NTq33D+SFsqe7ojjhR9+aKXn/R6nvg' ] ||
    fail 'Expected laptop public key not found.'

printf 'Install Arch on the 1 TB WD Green NVMe (UEFI + plain ext4)? Type INSTALL: '
read -r answer
[ "$answer" = INSTALL ] || fail 'Cancelled; no disk changes made.'

WORK=$(mktemp -d)
PACCONF=$WORK/pacman.conf
MIRRORLIST=$WORK/mirrorlist

cleanup() {
    if mountpoint -q "$TARGET"; then
        umount -R "$TARGET" || :
    fi
    rm -f "$PACCONF" "$MIRRORLIST"
    rmdir "$WORK"
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# A correct clock matters for TLS, signatures, and mirror freshness checks.
timedatectl set-ntp true
seconds=0
while [ "$(timedatectl show -p NTPSynchronized --value)" != yes ]; do
    [ "$seconds" -lt 30 ] || fail 'Clock did not synchronize; no disk changes made.'
    sleep 1
    seconds=$((seconds + 1))
done

# Rank fresh HTTPS mirrors from this machine before making disk changes.
reflector --protocol https --ipv4 --country CO,EC,BR,CL,AR,MX,US \
    --age 12 --delay 2 --completion-percent 100 --score 24 \
    --sort rate --number 8 --connection-timeout 4 --download-timeout 5 \
    --save "$MIRRORLIST"

awk '
    /^Server[[:space:]]*=/ {
        if ($3 !~ /^https:\/\//) bad = 1
        count++
    }
    END { exit (bad || count < 3) }
' "$MIRRORLIST" || fail 'Need at least three HTTPS mirrors; no disk changes made.'
if ! grep -Fxq "Server = $MIRROR_FALLBACK" "$MIRRORLIST"; then
    printf 'Server = %s\n' "$MIRROR_FALLBACK" >> "$MIRRORLIST"
fi

# GPT: 1 GiB EFI system partition, then ext4 for the rest of the disk.
sfdisk --lock=yes "$DISK" <<'PARTITIONS'
label: gpt

size=1GiB, type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B, name="EFI System"
type=0FC63DAF-8483-4772-8E79-3D69D8477DE4, name="Arch Linux"
PARTITIONS
udevadm settle
[ -b "$EFI" ] && [ -b "$LINUX" ] || fail 'Expected partitions did not appear.'
mkfs.fat -F 32 -n ARCHBOOT "$EFI"
mkfs.ext4 -L arch-root "$LINUX"
mount "$LINUX" "$TARGET"
mkdir -p "$TARGET/boot"
mount "$EFI" "$TARGET/boot"

# Use the ranked Arch mirrors, not SystemRescue's snapshot. Require package signatures.
cat > "$PACCONF" <<PACMAN
[options]
Architecture = auto
SigLevel = Required DatabaseOptional

[core]
Include = $MIRRORLIST

[extra]
Include = $MIRRORLIST
PACMAN

pacstrap -K -M -C "$PACCONF" "$TARGET" \
    base linux-lts linux-firmware amd-ucode \
    dosfstools openssh sudo ethtool nftables zram-generator reflector which \
    zsh zsh-autosuggestions zsh-syntax-highlighting \
    nodejs corepack jdk-openjdk go rust
install -m 644 "$MIRRORLIST" "$TARGET/etc/pacman.d/mirrorlist"
genfstab -U "$TARGET" > "$TARGET/etc/fstab"

# Compressed swap in RAM. systemd creates it on boot; no fstab entry needed.
cat > "$TARGET/etc/systemd/zram-generator.conf" <<'ZRAM'
[zram0]
zram-size = ram / 2
compression-algorithm = zstd
swap-priority = 100
ZRAM

# ArchWiki's zram-only starting profile.
install -d -m 755 "$TARGET/etc/sysctl.d"
cat > "$TARGET/etc/sysctl.d/99-zram.conf" <<'SYSCTL'
vm.swappiness = 180
vm.watermark_boost_factor = 0
vm.watermark_scale_factor = 125
vm.page-cluster = 0
SYSCTL

# Host, locale, and wired networking. Match the MAC used by the reservation.
printf '%s\n' "$HOST" > "$TARGET/etc/hostname"
ln -sf "/usr/share/zoneinfo/$TIMEZONE" "$TARGET/etc/localtime"
printf 'en_US.UTF-8 UTF-8\n' > "$TARGET/etc/locale.gen"
printf 'LANG=en_US.UTF-8\n' > "$TARGET/etc/locale.conf"
arch-chroot "$TARGET" locale-gen
install -d -m 755 "$TARGET/etc/systemd/network"
cat > "$TARGET/etc/systemd/network/20-wired.network" <<NETWORK
[Match]
MACAddress=$WIRED_MAC

[Network]
DHCP=ipv4

[DHCPv4]
ClientIdentifier=mac
NETWORK

cat > "$TARGET/etc/systemd/network/10-wired.link" <<LINK
[Match]
MACAddress=$WIRED_MAC

[Link]
NamePolicy=keep kernel database onboard slot path
WakeOnLan=magic
LINK
ln -sf /run/systemd/resolve/stub-resolv.conf "$TARGET/etc/resolv.conf"

# Create the user with Zsh and set a local console/sudo password.
arch-chroot "$TARGET" useradd -m -U -G wheel -s /usr/bin/zsh "$LOGIN"
arch-chroot "$TARGET" passwd "$LOGIN"

# Configure sudo and SSH key-only login.
install -d -m 755 "$TARGET/etc/sudoers.d"
printf '%%wheel ALL=(ALL:ALL) ALL\n' > "$TARGET/etc/sudoers.d/10-wheel"
chmod 440 "$TARGET/etc/sudoers.d/10-wheel"
arch-chroot "$TARGET" visudo -c
install -d -m 700 "$TARGET/home/$LOGIN/.ssh"
install -m 600 "$KEY" "$TARGET/home/$LOGIN/.ssh/authorized_keys"
arch-chroot "$TARGET" chown -R "$LOGIN:$LOGIN" "/home/$LOGIN/.ssh"

cat > "$TARGET/etc/ssh/sshd_config" <<SSHD
UsePAM yes
PermitRootLogin no
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
AllowUsers $LOGIN
Subsystem sftp internal-sftp
SSHD
arch-chroot "$TARGET" ssh-keygen -A
arch-chroot "$TARGET" /usr/bin/sshd -t

# Keep LAN SSH limited to the laptop and allow development TCP from the WireGuard peers.
cat > "$TARGET/etc/nftables.conf" <<'NFTABLES'
#!/usr/bin/nft -f
# This only replaces our own table; it never flushes the whole ruleset.
destroy table inet workstation_firewall

table inet workstation_firewall {
    chain input {
        type filter hook input priority filter; policy drop;
        iifname "lo" accept
        ct state invalid drop
        ct state established,related accept

        iifname "enp10s0" udp sport 67 udp dport 68 accept
        iifname "enp10s0" ip6 saddr fe80::/10 udp sport 547 udp dport 546 accept
        ip protocol icmp icmp type { destination-unreachable, time-exceeded, parameter-problem, echo-request } accept
        meta l4proto ipv6-icmp accept

        # The router forwards traffic from these two authenticated WireGuard peers.
        iifname "enp10s0" ip saddr { 10.5.5.2, 10.5.5.3 } meta l4proto tcp counter accept
        iifname "enp10s0" ip saddr 192.168.0.108 tcp dport 22 counter accept
    }

    chain forward {
        type filter hook forward priority filter; policy drop;
    }
}
NFTABLES

systemctl --root="$TARGET" enable \
    systemd-networkd.service systemd-resolved.service systemd-timesyncd.service \
    sshd.service nftables.service

# Install systemd-boot and register the Arch boot entry on this motherboard.
arch-chroot "$TARGET" bootctl --esp-path=/boot --variables=no install
root_uuid=$(blkid -s UUID -o value "$LINUX")

cat > "$TARGET/boot/loader/loader.conf" <<'BOOT'
default arch.conf
timeout 3
BOOT

cat > "$TARGET/boot/loader/entries/arch.conf" <<ARCH
title Arch Linux (LTS)
linux /vmlinuz-linux-lts
initrd /initramfs-linux-lts.img
options root=UUID=$root_uuid rw zswap.enabled=0
ARCH
efibootmgr --create --disk "$(readlink -f "$DISK")" --part 1 \
    --label 'Arch Linux' --loader '\EFI\systemd\systemd-bootx64.efi'

printf '\nArch installed. Record this SSH fingerprint before rebooting:\n'
ssh-keygen -lf "$TARGET/etc/ssh/ssh_host_ed25519_key.pub"
printf '\nRemove the SystemRescue USB on reboot, then connect with ssh %s@192.168.0.109.\n' "$LOGIN"
