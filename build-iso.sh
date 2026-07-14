#!/usr/bin/env bash
#
# Build a Secure Boot capable Ubuntu-based live ISO for the hypervisor-uki
# installers. The live system boots under Secure Boot using Ubuntu's
# Microsoft-signed shim -> signed GRUB -> signed kernel, and that kernel ships a
# signed zfs.ko, so `zpool` works in the live environment under lockdown without
# enrolling any keys. On boot it brings up the network with NetworkManager and
# autostarts a text menu that runs the Incus or Proxmox installer.
#
# Runs on an Ubuntu host (the GitHub Actions ubuntu-latest runner, or an Ubuntu
# VM) as root. Configuration via the environment:
#
#   SUITE     Ubuntu codename for the live base            [noble]
#   MIRROR    Ubuntu mirror                                [http://archive.ubuntu.com/ubuntu]
#   ARCH      architecture                                 [amd64]
#   OUT       output ISO path                              [hypervisor-uki-<suite>.iso]
#   INCUS_REF / PROXMOX_REF  git ref of the installer scripts to bundle  [main]
#
set -euo pipefail

SUITE="${SUITE:-noble}"
MIRROR="${MIRROR:-http://archive.ubuntu.com/ubuntu}"
ARCH="${ARCH:-amd64}"
OUT="${OUT:-hypervisor-uki-${SUITE}.iso}"
INCUS_REF="${INCUS_REF:-main}"
PROXMOX_REF="${PROXMOX_REF:-main}"
INCUS_RAW="https://raw.githubusercontent.com/cmspam/incus-uki-installer/${INCUS_REF}"
PROXMOX_RAW="https://raw.githubusercontent.com/cmspam/proxmox-uki-installer/${PROXMOX_REF}"

HERE="$(cd "$(dirname "$0")" && pwd)"
WORK="${WORK:-$(pwd)/work}"
ROOT="$WORK/chroot"
ISO="$WORK/iso"

[ "$(id -u)" = 0 ] || { echo "run as root"; exit 1; }
log(){ printf '\n\033[1;36m### %s\033[0m\n' "$*"; }

# ---------------- 0. host build tools ----------------
log "install host build tools"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq \
  debootstrap squashfs-tools xorriso mtools dosfstools e2fsprogs \
  grub-efi-amd64-bin curl ca-certificates rsync

rm -rf "$WORK"; mkdir -p "$ROOT" "$ISO"

# ---------------- 1. debootstrap the live base ----------------
log "debootstrap ubuntu $SUITE"
debootstrap --arch="$ARCH" --variant=minbase \
  --components=main,restricted,universe,multiverse \
  "$SUITE" "$ROOT" "$MIRROR"

# ---------------- 2. base configuration in the chroot ----------------
log "configure chroot"
cat > "$ROOT/etc/apt/sources.list" <<EOF
deb $MIRROR $SUITE main restricted universe multiverse
deb $MIRROR $SUITE-updates main restricted universe multiverse
deb http://security.ubuntu.com/ubuntu $SUITE-security main restricted universe multiverse
EOF
echo "hypervisor-uki" > "$ROOT/etc/hostname"
printf '127.0.0.1 localhost\n127.0.1.1 hypervisor-uki\n' > "$ROOT/etc/hosts"

for d in proc sys dev dev/pts; do mount --rbind "/$d" "$ROOT/$d"; mount --make-rslave "$ROOT/$d" 2>/dev/null || true; done
mkdir -p "$ROOT/run"; mount -t tmpfs tmpfs "$ROOT/run"
cp /etc/resolv.conf "$ROOT/etc/resolv.conf" 2>/dev/null || printf 'nameserver 1.1.1.1\n' > "$ROOT/etc/resolv.conf"
cleanup(){ set +e; umount -Rl "$ROOT/run" "$ROOT/dev" "$ROOT/proc" "$ROOT/sys" 2>/dev/null; }
trap cleanup EXIT

# ---------------- 3. install the live system + installer toolchain ----------------
# The signed kernel (linux-generic) carries a signed zfs.ko, so ZFS works under
# Secure Boot lockdown. live-boot provides the live init. The rest are the tools
# the installers need in the live environment plus NetworkManager and whiptail.
log "install packages in chroot"
cat > "$ROOT/tmp/setup.sh" <<CHROOT
set -e
export DEBIAN_FRONTEND=noninteractive
echo 'APT::Install-Recommends "false";' > /etc/apt/apt.conf.d/90norecommends
apt-get update -qq
apt-get install -y -qq \
  ubuntu-minimal linux-generic \
  live-boot live-boot-initramfs-tools \
  systemd-sysv network-manager \
  zfsutils-linux cryptsetup gdisk dosfstools parted lvm2 btrfs-progs xfsprogs \
  debootstrap ubuntu-keyring ca-certificates curl gnupg \
  shim-signed grub-efi-amd64-signed grub-efi-amd64-bin efibootmgr \
  whiptail dialog nano less openssh-client iproute2 iputils-ping tmux
# NetworkManager manages all interfaces (bring the network up on boot via DHCP)
mkdir -p /etc/NetworkManager/conf.d
printf '[main]\nno-auto-default=\n[keyfile]\nunmanaged-devices=none\n' > /etc/NetworkManager/conf.d/10-live.conf
systemctl enable NetworkManager.service >/dev/null 2>&1 || true
systemctl mask systemd-networkd.service systemd-networkd-wait-online.service >/dev/null 2>&1 || true
# passwordless root for the live session
passwd -d root || true
CHROOT
chroot "$ROOT" /bin/bash /tmp/setup.sh
rm -f "$ROOT/tmp/setup.sh"

# ---------------- 4. bundle the installers + launcher ----------------
log "bundle installers + launcher"
mkdir -p "$ROOT/usr/local/lib/hypervisor-uki/incus" "$ROOT/usr/local/lib/hypervisor-uki/proxmox"
for f in install.sh stage2.sh; do
  curl -fsSL "$INCUS_RAW/$f"   -o "$ROOT/usr/local/lib/hypervisor-uki/incus/$f"
  curl -fsSL "$PROXMOX_RAW/$f" -o "$ROOT/usr/local/lib/hypervisor-uki/proxmox/$f"
done
chmod +x "$ROOT"/usr/local/lib/hypervisor-uki/*/*.sh
install -m 0755 "$HERE/launcher.sh" "$ROOT/usr/local/bin/hypervisor-uki"

# autologin root on the VGA console and the serial console, then run the launcher
for tty in getty@tty1 serial-getty@ttyS0; do
  mkdir -p "$ROOT/etc/systemd/system/${tty}.service.d"
  cat > "$ROOT/etc/systemd/system/${tty}.service.d/autologin.conf" <<EOF
[Service]
ExecStart=
ExecStart=-/sbin/agetty --autologin root --noclear %I \$TERM
EOF
done
cat > "$ROOT/root/.bash_profile" <<'EOF'
# launch the installer menu on a real console; plain shell otherwise
case "$(tty)" in
  /dev/tty1|/dev/ttyS0) [ -z "$HYPERVISOR_UKI_STARTED" ] && HYPERVISOR_UKI_STARTED=1 exec hypervisor-uki ;;
esac
EOF

# ---------------- 5. generate the live initrd ----------------
log "build live initrd"
chroot "$ROOT" /bin/bash -c 'update-initramfs -c -k all' >/dev/null 2>&1 || chroot "$ROOT" /bin/bash -c 'update-initramfs -u -k all'

# ---------------- 6. collect kernel + initrd, then clean + squash ----------------
log "collect kernel/initrd + squashfs"
KVER=$(chroot "$ROOT" /bin/bash -c 'ls -1 /boot/vmlinuz-* | sed s@/boot/vmlinuz-@@ | sort -V | tail -1')
mkdir -p "$ISO/live" "$ISO/boot/grub" "$ISO/EFI/BOOT" "$ISO/EFI/ubuntu"
cp "$ROOT/boot/vmlinuz-$KVER" "$ISO/live/vmlinuz"
cp "$ROOT/boot/initrd.img-$KVER" "$ISO/live/initrd"

# shrink: drop apt caches and the initrd/kernel from the squashfs payload
chroot "$ROOT" /bin/bash -c 'apt-get clean; rm -rf /var/lib/apt/lists/* /tmp/* /var/tmp/*' || true
cleanup; trap - EXIT   # release the bind mounts before squashing

mksquashfs "$ROOT" "$ISO/live/filesystem.squashfs" -noappend -comp zstd -e boot -wildcards
printf '%s' "$(du -sx --block-size=1 "$ROOT" | cut -f1)" > "$ISO/live/filesystem.size"

# ---------------- 7. GRUB config (loaded by the signed GRUB) ----------------
log "assemble bootable ISO tree"
VOLID="HYPERVISOR_UKI"
cat > "$ISO/boot/grub/grub.cfg" <<EOF
set default=0
set timeout=5
insmod all_video
menuentry "Install a hypervisor (Incus / Proxmox) - hypervisor-uki" {
    linux /live/vmlinuz boot=live components quiet splash console=tty0 console=ttyS0,115200
    initrd /live/initrd
}
menuentry "Install (serial console only)" {
    linux /live/vmlinuz boot=live components quiet console=ttyS0,115200
    initrd /live/initrd
}
EOF
# The Ubuntu-signed GRUB's built-in prefix looks here first; point it at the ISO.
cat > "$ISO/EFI/ubuntu/grub.cfg" <<EOF
search --no-floppy --set=root --file /live/filesystem.squashfs
set prefix=(\$root)/boot/grub
configfile (\$root)/boot/grub/grub.cfg
EOF

# ---------------- 8. EFI boot files: signed shim + signed grub ----------------
# BOOTX64.EFI = Microsoft-signed shim; it loads grubx64.efi (Canonical-signed);
# grub loads the signed kernel. This is what makes the ISO boot under Secure Boot.
cp "$ROOT/usr/lib/shim/shimx64.efi.signed" "$ISO/EFI/BOOT/BOOTX64.EFI" 2>/dev/null \
  || cp "$ROOT/usr/lib/shim/shimx64.efi.signed.latest" "$ISO/EFI/BOOT/BOOTX64.EFI"
cp "$ROOT/usr/lib/grub/x86_64-efi-signed/grubx64.efi.signed" "$ISO/EFI/BOOT/grubx64.efi"
[ -f "$ROOT/usr/lib/shim/mmx64.efi.signed" ] && cp "$ROOT/usr/lib/shim/mmx64.efi.signed" "$ISO/EFI/BOOT/mmx64.efi" || true

# ---------------- 9. EFI System Partition image (El Torito EFI) ----------------
log "build EFI boot image"
ESP="$WORK/efi.img"
# size the FAT image to the EFI payload + slack
espkb=$(( ( $(du -sk "$ISO/EFI" | cut -f1) + 2048 ) ))
dd if=/dev/zero of="$ESP" bs=1024 count="$espkb" status=none
mkfs.vfat -n ESP "$ESP" >/dev/null
mmd -i "$ESP" ::/EFI ::/EFI/BOOT ::/EFI/ubuntu
mcopy -i "$ESP" "$ISO/EFI/BOOT/BOOTX64.EFI" ::/EFI/BOOT/
mcopy -i "$ESP" "$ISO/EFI/BOOT/grubx64.efi" ::/EFI/BOOT/
[ -f "$ISO/EFI/BOOT/mmx64.efi" ] && mcopy -i "$ESP" "$ISO/EFI/BOOT/mmx64.efi" ::/EFI/BOOT/ || true
mcopy -i "$ESP" "$ISO/EFI/ubuntu/grub.cfg" ::/EFI/ubuntu/
cp "$ESP" "$ISO/boot/grub/efi.img"

# ---------------- 10. master the ISO (UEFI El Torito, GPT hybrid for USB) ----------------
log "xorriso -> $OUT"
xorriso -as mkisofs \
  -iso-level 3 -volid "$VOLID" \
  -eltorito-alt-boot -e boot/grub/efi.img -no-emul-boot \
  -isohybrid-gpt-basdat \
  -o "$OUT" "$ISO"

log "DONE: $OUT ($(du -h "$OUT" | cut -f1)), live kernel $KVER"
