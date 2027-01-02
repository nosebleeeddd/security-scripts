#!/usr/bin/env bash
# Anonymizer v2 - temporary Wi-Fi MAC and optional DHCP hostname via NetworkManager.
# Does not change the system hostname, /etc/hostname, or /etc/hosts.
# Use only on devices and networks you own or are authorized to administer.

#Installation/Run
#chmod +x shapeshifter.sh
#sudo apt update
#sudo apt install -y network-manager iproute2
#sudo --preserve-env=SSH_CONNECTION ./shapeshifter.sh

set -uo pipefail

readonly ANON_NAME='Desktop'
readonly PROPS=(
    802-11-wireless.cloned-mac-address
    ipv4.dhcp-hostname
    ipv4.dhcp-send-hostname
    ipv6.dhcp-hostname
    ipv6.dhcp-send-hostname
)

OLD=()
IFACE=''
CON_UUID=''
CHANGED=0
RESTORING=0

info()  { printf '[*] %s\n' "$*"; }
warn()  { printf '[!] %s\n' "$*" >&2; }
die()   { warn "$*"; exit 1; }

ask() {
    local answer
    while true; do
        if ! read -r -p "$1 (yes/no): " answer; then
            return 1
        fi
        case "${answer,,}" in
            yes|y) return 0 ;;
            no|n)  return 1 ;;
            *) printf 'Please answer yes or no.\n' ;;
        esac
    done
}

require_commands() {
    local cmd
    for cmd in nmcli ip ss awk od tr sort systemctl; do
        command -v "$cmd" >/dev/null 2>&1 || die "Missing command: $cmd"
    done
    systemctl is-active --quiet NetworkManager 2>/dev/null ||
        die 'NetworkManager is not active. This script requires NetworkManager.'
}

select_interface() {
    local list=() path choice index
    shopt -s nullglob
    for path in /sys/class/net/*; do
        [[ -d "$path/wireless" ]] && list+=("${path##*/}")
    done
    shopt -u nullglob
