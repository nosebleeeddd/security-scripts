#!/usr/bin/env bash

# Anonymizer v2
# Temporarily changes a connected Wi-Fi interface's MAC address
# and the system hostname. Attempts to restore both on exit.
# Designed for Debian / Raspberry Pi OS using NetworkManager.

# Use only on networks and devices you are authorized to manage.
# Use on your Machine or VPS for an added layer of local obscurity.
# MAY DISRUPT YOUR SSH CONNECTION! 
# USE ON EXTERNAL ADAPTER OR INTERFACE THAT IS TESTING NETWORK!

#Update/Install Dependencies
#sudo apt update
#sudo apt install network-manager macchanger iproute2

set -Eeuo pipefail

RED='\033[1;31m'
GREEN='\033[1;32m'
YELLOW='\033[1;33m'
CYAN='\033[1;36m'
RESET='\033[0m'

APP_NAME="Anonymizer"
IFACE=""
CON_UUID=""
OLD_MAC=""
NEW_MAC=""
OLD_HOSTNAME=""
NEW_HOSTNAME=""
OLD_CLONED_MAC=""
PROFILE_CHANGED=0
HOSTNAME_CHANGED=0
CLEANUP_DONE=0
CONNECTED_BY_SCRIPT=0

ANON_NAME="Desktop"

# Utility functions

error() {
    echo -e "${RED}[!] $*${RESET}" >&2
}

success() {
    echo -e "${GREEN}[+] $*${RESET}"
}

info() {
    echo -e "${CYAN}[*] $*${RESET}"
}

warning() {
    echo -e "${YELLOW}[!] $*${RESET}"
}

pause() {
    echo
    read -r -p "Press Enter to continue..."
}

check_dependencies() {
    local missing=()

    for cmd in nmcli macchanger ip hostnamectl awk sed; do
        command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
    done

    if ((${#missing[@]})); then
        error "Missing dependencies: ${missing[*]}"
        echo "Install them with:"
        echo "sudo apt install network-manager macchanger iproute2"
        exit 1
    fi

    if ! systemctl is-active --quiet NetworkManager; then
        error "NetworkManager is not running."
        exit 1
    fi
}

banner() {
    clear

    cat <<'EOF'
    _    _   _  ___  _   ___   ____  __ ___ __________ ____
   / \  | \ | |/ _ \| \ | \ \ / /  \/  |_ _|__  / ____|  _ \
  / _ \ |  \| | | | |  \| |\ V /| |\/| || |  / /|  _| | |_) |
 / ___ \| |\  | |_| | |\  | | | | |  | || | / /_| |___|  _ <
/_/   \_\_| \_|\___/|_| \_| |_| |_|  |_|___/____|_____|_| \_\
EOF

    echo
    echo "             Network Identity Utility v2"
    echo
}


# Interface selection

get_wireless_interfaces() {
    local interfaces=()
    local path

    for path in /sys/class/net/*; do
        [[ -d "$path/wireless" ]] || continue
        interfaces+=("${path##*/}")
    done

    printf '%s\n' "${interfaces[@]}"
}

select_interface() {
    local interfaces=()
    local iface
    local index=1
    local state
    local connection
    local answer

    mapfile -t interfaces < <(get_wireless_interfaces)

    if ((${#interfaces[@]} == 0)); then
        error "No wireless interfaces detected."
        return 1
    fi

    echo
    echo "Detected wireless interfaces:"
    echo

    for iface in "${interfaces[@]}"; do
        state=$(nmcli -g GENERAL.STATE device show "$iface" 2>/dev/null || true)
        connection=$(nmcli -g GENERAL.CONNECTION device show "$iface" 2>/dev/null || true)

        [[ -n "$connection" && "$connection" != "--" ]] || connection="Not connected"

        printf "  %d) %-12s State: %-18s Connection: %s\n" \
            "$index" "$iface" "${state:-Unknown}" "$connection"

        ((index++))
    done

    echo
    read -r -p "Select interface number (or 0 to cancel): " answer

    [[ "$answer" =~ ^[0-9]+$ ]] || {
        error "Invalid selection."
        return 1
    }

    if ((answer == 0)); then
        return 1
    fi

    if ((answer < 1 || answer > ${#interfaces[@]})); then
        error "Selection out of range."
        return 1
    fi

    IFACE="${interfaces[$((answer - 1))]}"

    success "Selected interface: $IFACE"
}

# Connection validation

validate_connection() {
    local device_type

    device_type=$(nmcli -g GENERAL.TYPE device show "$IFACE" 2>/dev/null || true)

    if [[ "$device_type" != "wifi" ]]; then
        error "$IFACE is not an active NetworkManager Wi-Fi device."
        return 1
    fi

    CON_UUID=$(nmcli -g GENERAL.CON-UUID device show "$IFACE" 2>/dev/null || true)

    if [[ -z "$CON_UUID" || "$CON_UUID" == "--" ]]; then
        error "$IFACE has no active NetworkManager connection."
        warning "Connect this interface to a saved Wi-Fi profile first."
        return 1
    fi

    local connection_type
    connection_type=$(nmcli -g connection.type connection show "$CON_UUID" 2>/dev/null || true)

    if [[ "$connection_type" != "802-11-wireless" ]]; then
        error "The active connection is not a Wi-Fi profile."
        return 1
    fi

    OLD_MAC=$(cat "/sys/class/net/$IFACE/address")

    OLD_CLONED_MAC=$(nmcli -g 802-11-wireless.cloned-mac-address \
        connection show "$CON_UUID" 2>/dev/null || true)

    [[ "$OLD_CLONED_MAC" != "--" ]] || OLD_CLONED_MAC=""

    OLD_HOSTNAME=$(hostnamectl --static)

    if [[ -z "$OLD_MAC" || -z "$OLD_HOSTNAME" ]]; then
        error "Unable to save the original system state."
        return 1
    fi
}


# SSH safety check

check_ssh_connection() {
    local ssh_peer
    local route_device

    [[ -n "${SSH_CONNECTION:-}" ]] || return 0

    ssh_peer=$(awk '{print $1}' <<< "$SSH_CONNECTION")

    route_device=$(ip route get "$ssh_peer" 2>/dev/null |
        awk '{for (i=1; i<=NF; i++) if ($i=="dev") {print $(i+1); exit}}')

    if [[ "$route_device" == "$IFACE" ]]; then
        warning "Your SSH session appears to use $IFACE."
        warning "Changing this interface may disconnect your session."
        echo

        read -r -p "Continue anyway? (yes/no): " answer

        [[ "$answer" == "yes" ]] || return 1
    fi
}


# Generate a random hostname

generate_hostname() {
    local suffix

    suffix=$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')

    NEW_HOSTNAME="$ANON_NAME-$suffix"
}

# Apply changes

apply_changes() {
    generate_hostname

    echo
    info "Original interface MAC: $OLD_MAC"
    info "Original hostname: $OLD_HOSTNAME"
    echo

    warning "The Wi-Fi connection will briefly disconnect."
    warning "This changes the identity presented by the selected interface."
    echo

    read -r -p "Apply temporary changes? (yes/no): " answer

    [[ "$answer" == "yes" ]] || return 1

    info "Disconnecting NetworkManager connection..."

    nmcli connection down uuid "$CON_UUID"

    info "Generating a temporary MAC address..."

    ip link set dev "$IFACE" down
    macchanger -r "$IFACE"
    ip link set dev "$IFACE" up

    NEW_MAC=$(cat "/sys/class/net/$IFACE/address")

    if [[ ! "$NEW_MAC" =~ ^([[:xdigit:]]{2}:){5}[[:xdigit:]]{2}$ ]]; then
        error "Could not verify the new MAC address."
        return 1
    fi

    info "Applying temporary MAC to NetworkManager profile..."

    nmcli connection modify "$CON_UUID" \
        802-11-wireless.cloned-mac-address "$NEW_MAC"

    PROFILE_CHANGED=1

    info "Reconnecting Wi-Fi..."

    nmcli connection up uuid "$CON_UUID" ifname "$IFACE"

    CONNECTED_BY_SCRIPT=1

    info "Changing system hostname..."

    hostnamectl set-hostname "$NEW_HOSTNAME"
    HOSTNAME_CHANGED=1

    echo
    success "Temporary changes applied."
    echo

    echo "Interface:       $IFACE"
    echo "Original MAC:    $OLD_MAC"
    echo "Temporary MAC:   $NEW_MAC"
    echo "Original host:   $OLD_HOSTNAME"
    echo "Temporary host:  $NEW_HOSTNAME"
    echo

    macchanger -s "$IFACE"
}


# Restore original state

cleanup() {
    local restore_failed=0

    ((CLEANUP_DONE == 0)) || return 0
    CLEANUP_DONE=1

    trap - EXIT INT TERM HUP

    echo
    info "Restoring original state..."

    if ((PROFILE_CHANGED == 1)); then
        info "Disconnecting temporary connection..."

        nmcli connection down uuid "$CON_UUID" >/dev/null 2>&1 || true

        info "Restoring original MAC configuration..."

        # Temporarily set the exact MAC that was active before
        # Anonymizer started.
        if ! nmcli connection modify "$CON_UUID" \
            802-11-wireless.cloned-mac-address "$OLD_MAC"; then
            error "Could not configure original MAC."
            restore_failed=1
        fi

        if ((restore_failed == 0)); then
            info "Reconnecting with original MAC..."

            if nmcli connection up uuid "$CON_UUID" ifname "$IFACE"; then
                # Restore the original profile policy without
                # forcing a different MAC on the active connection.
                if ! nmcli connection modify "$CON_UUID" \
                    802-11-wireless.cloned-mac-address "$OLD_CLONED_MAC"; then
                    warning "Could not restore the original profile MAC policy."
                    restore_failed=1
                fi
            else
                error "Could not reconnect using the original MAC."
                restore_failed=1
            fi
        fi
    fi

    if ((HOSTNAME_CHANGED == 1)); then
        info "Restoring original hostname..."

        if ! hostnamectl set-hostname "$OLD_HOSTNAME"; then
            error "Could not restore hostname."
            restore_failed=1
        fi
    fi

    echo

    if ((restore_failed == 0)); then
        success "Restoration completed."
        echo "Hostname: $OLD_HOSTNAME"
        if [[ -n "$OLD_MAC" ]]; then
            echo "Original MAC: $OLD_MAC"
        fi
    else
        error "Restoration was incomplete."
        warning "Check the interface and NetworkManager profile manually."
    fi
}


# Main

main() {
    if [[ "$EUID" -ne 0 ]]; then
        error "Run anonymizer as root."
        echo "Example: sudo ./anonymizer.sh"
        exit 1
    fi

    banner
    check_dependencies

    if ! select_interface; then
        exit 0
    fi

    if ! validate_connection; then
        exit 1
    fi

    if ! check_ssh_connection; then
        warning "Operation cancelled."
        exit 0
    fi

    # Install cleanup before modifying the system.
    trap cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP

    if ! apply_changes; then
        warning "Operation stopped."
        exit 1
    fi

    echo
    info "Anonymizer is active."
    echo "Press Enter to restore the original settings."

    read -r -r || true
    exit 0
}

main "$@"
