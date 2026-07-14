# hypervisor-uki

A Secure Boot capable live ISO that installs a hypervisor with a signed Unified
Kernel Image (UKI) boot chain, a ZFS root, and optional LUKS/TPM2. Boot it, pick
**Incus** or **Proxmox VE** from the text menu, answer a few prompts, and reboot
into the installed system.

It is the front door to two installers, which also work standalone:

- [incus-uki-installer](https://github.com/cmspam/incus-uki-installer) - Debian or
  Ubuntu with the Zabbly kernel, Incus, and ZFS.
- [proxmox-uki-installer](https://github.com/cmspam/proxmox-uki-installer) -
  Proxmox VE with an optional ZFS root.

## Why a custom ISO

A ZFS root has to be created from the live environment, so the live environment
needs working ZFS. And to be convenient it should boot on a Secure Boot machine
without turning Secure Boot off. Ubuntu's kernel is the one that satisfies both:
it is Microsoft-signed (so it boots under Secure Boot through the signed
`shim` -> `grub` -> kernel chain) **and** it ships a signed `zfs.ko`, so `zpool`
works in the live session under kernel lockdown with no key enrollment.

So the ISO is Ubuntu based. On boot it:

- brings the network up with NetworkManager (DHCP; `nmtui` for static),
- autostarts a `whiptail` menu that runs the Incus or Proxmox installer.

The installers themselves replace GRUB with a signed UKI booted by systemd-boot;
see their repositories for the boot-chain details.

## Getting the ISO

Built by GitHub Actions. Download the latest build from the Actions artifacts, or
a tagged release from the Releases page. Verify it:

```sh
sha256sum -c hypervisor-uki.iso.sha256
```

Write it to a USB stick (it is a GPT hybrid image):

```sh
sudo dd if=hypervisor-uki.iso of=/dev/sdX bs=4M status=progress oflag=sync
```

Boot the target machine from it (UEFI; Secure Boot may stay on) and follow the
menu.

## Building it yourself

On an Ubuntu host (or the `ubuntu-latest` runner), as root:

```sh
sudo SUITE=noble bash build-iso.sh
```

The script debootstraps an Ubuntu base, installs the signed kernel plus the
installer toolchain (ZFS, cryptsetup, debootstrap, NetworkManager, whiptail),
fetches the two installers, and masters a UEFI/Secure-Boot El Torito ISO with
Ubuntu's signed `shim` and `grub`.

Settings (environment): `SUITE` (Ubuntu codename, default `noble`), `MIRROR`,
`ARCH`, `OUT`, `INCUS_REF` / `PROXMOX_REF` (git ref of the installer scripts to
bundle).

## Status

The build and the resulting ISO were verified on a UEFI VM:

- The ISO builds (Ubuntu 24.04 base, live kernel 6.8), boots through GRUB into the
  live system, autologs in, and shows the installer menu.
- NetworkManager brings the interface up over DHCP.
- ZFS works in the live session (`zpool version` reports OpenZFS 2.2).
- The boot chain is genuinely signed: `BOOTX64.EFI` by *Microsoft Corporation UEFI
  CA 2011*, and `grubx64.efi` and the kernel by *Canonical Ltd. Secure Boot
  Signing* - the same chain Ubuntu's own images use, so it boots under enforced
  Secure Boot on hardware whose `db` carries the Microsoft CA (i.e. essentially
  all of it). A VM whose firmware is in Setup Mode does not enforce Secure Boot,
  so enforcement is confirmed by the signatures rather than on such a VM.

## License

MIT
