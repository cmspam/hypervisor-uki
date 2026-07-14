#!/usr/bin/env bash
#
# hypervisor-uki live launcher: a small whiptail menu that runs the Incus or
# Proxmox installer from the live environment. Autostarted on the console.
#
set -uo pipefail
LIB=/usr/local/lib/hypervisor-uki

net_summary(){
  local ip
  ip=$(ip -4 -o addr show scope global 2>/dev/null | awk '{print $2": "$4}' | paste -sd', ' -)
  [ -n "$ip" ] && echo "Network: $ip" || echo "Network: no IPv4 address yet (use 'Network settings')"
}

run_installer(){ # run_installer NAME DIR
  local name="$1" dir="$2"
  clear
  echo "Starting the $name installer. Answer the prompts; it will confirm before writing."
  echo
  ( cd "$dir" && bash ./install.sh )
  local rc=$?
  echo
  if [ "$rc" = 0 ]; then
    whiptail --title "$name" --yesno "The $name install finished.\n\nReboot into the new system now?" 12 60 && { clear; systemctl reboot; }
  else
    whiptail --title "$name" --msgbox "The $name installer exited with status $rc.\nReview the messages above, then choose another action." 12 64
  fi
}

# give NetworkManager a moment to bring the network up so the first menu shows it
command -v nm-online >/dev/null 2>&1 && nm-online -q -t 20 >/dev/null 2>&1 || true

while :; do
  choice=$(whiptail --title "hypervisor-uki installer" \
    --menu "$(net_summary)\n\nInstall a hypervisor with a signed UKI boot chain (systemd-boot + dracut),\nZFS root, and optional LUKS/TPM2 and Secure Boot.\n\nChoose an action:" 20 74 8 \
      "incus"   "Install Incus (Debian or Ubuntu + Zabbly kernel + ZFS)" \
      "proxmox" "Install Proxmox VE (with optional ZFS root)" \
      "network" "Network settings (nmtui)" \
      "shell"   "Drop to a shell" \
      "reboot"  "Reboot" \
      "poweroff" "Power off" \
    3>&1 1>&2 2>&3) || { choice=shell; }

  case "$choice" in
    incus)    run_installer "Incus"   "$LIB/incus" ;;
    proxmox)  run_installer "Proxmox VE" "$LIB/proxmox" ;;
    network)  nmtui ;;
    shell)    clear; echo "Type 'exit' or run 'hypervisor-uki' to return to the menu."; bash -i ;;
    reboot)   clear; systemctl reboot ;;
    poweroff) clear; systemctl poweroff ;;
  esac
done
