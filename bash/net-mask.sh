#!/usr/bin/env bash
# NET-MASK v2 - temporary Wi-Fi MAC and optional DHCP hostname via NetworkManager.
# Does not change the system hostname, /etc/hostname, or /etc/hosts.
# Use only on devices and networks you own or are authorized to administer.

#Installation/Run
#chmod +x net-mask.sh
#sudo apt update
#sudo apt install -y network-manager iproute2
#sudo --preserve-env=SSH_CONNECTION ./net-mask.sh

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

# Banner
banner() {
    clear 2>/dev/null || true
    cat <<'BANNER'
     ...     ...                     s                 ...     ..      ..                    .x+=:.         ..
  .=*8888n.."%888:                  :8               x*8888x.:*8888: -"888:                 z`    ^%  < .z@8"`
 X    ?8888f '8888                 .88              X   48888X `8888H  8888                    .   <k  !@88E
 88x. '8888X  8888>       .u      :888ooo          X8x.  8888X  8888X  !888>        u        .@8Ned8"  '888E   u
'8888k 8888X  '"*8h.   ud8888.  -*8888888          X8888 X8888  88888   "*8%-    us888u.   .@^%8888"    888E u@8NL
 "8888 X888X .xH8    :888'8888.   8888             '*888!X8888> X8888  xH8>   .@88 "8888" x88:  `)8b.   888E`"88*"
   `8" X888!:888X    d888 '88%"   8888               `?8 `8888  X888X X888>   9888  9888  8888N=*8888   888E .dN.
  =~`  X888 X888X    8888.+"      8888               -^  '888"  X888  8888>   9888  9888   %8"    R88   888E~8888
   :h. X8*` !888X    8888L       .8888Lu= 88888888    dx '88~x. !88~  8888>   9888  9888    @8Wou 9%    888E '888&
  X888xX"   '8888..: '8888c. .+  ^%888*   88888888  .8888Xf.888x:!    X888X.: 9888  9888  .888888P`     888E  9888.
:~`888f     '*888*"   "88888%      'Y"             :""888":~"888"     `888*"  "888*""888" `   ^"F     '"888*" 4888"
    ""        `"`       "YP'                           "~'    "~        ""     ^Y"   ^Y'                 ""    ""

                            Network Interface Utility v2
BANNER
    echo
}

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

    ((${#list[@]})) || die 'No wireless interfaces found.'

    printf '\nAvailable wireless interfaces:\n'
    for index in "${!list[@]}"; do
        printf '  %d) %s\n' "$((index + 1))" "${list[index]}"
    done
    printf '  0) Cancel\n'

    read -r -p 'Select interface: ' choice || exit 0
    [[ "$choice" =~ ^[0-9]+$ ]] || die 'Invalid selection.'
    # Avoid octal interpretation of values such as 08.
    choice=$((10#$choice))
    ((choice == 0)) && exit 0
    ((choice >= 1 && choice <= ${#list[@]})) || die 'Selection out of range.'
    IFACE=${list[choice - 1]}
}

save_settings() {
    local prop value state type

    state=$(nmcli -g GENERAL.STATE device show "$IFACE" 2>/dev/null) ||
        die "Could not query NetworkManager state for $IFACE."
    [[ "$state" == *"(connected)"* ]] || die "$IFACE is not connected according to NetworkManager."

    CON_UUID=$(nmcli -g GENERAL.CON-UUID device show "$IFACE" 2>/dev/null) ||
        die "Could not identify the active connection on $IFACE."
    [[ -n "$CON_UUID" && "$CON_UUID" != '--' ]] || die "$IFACE has no active NetworkManager connection."

    type=$(nmcli -g connection.type connection show uuid "$CON_UUID" 2>/dev/null) ||
        die 'Could not read the active connection profile type.'
    [[ "$type" == '802-11-wireless' ]] ||
        die "Active profile is '$type', not a Wi-Fi profile; refusing to modify it."

    for prop in "${PROPS[@]}"; do
        value=$(nmcli --escape no -g "$prop" connection show uuid "$CON_UUID" 2>/dev/null) ||
            die "Could not read $prop; nothing has been changed."
        [[ "$value" != '--' ]] || value=''
        OLD+=("$value")
    done
}

route_dev() {
    ip route get "$1" 2>/dev/null |
        awk '{for (i=1; i<NF; i++) if ($i == "dev") {print $(i+1); exit}}'
}

check_ssh() {
    local peer dev
    local peers=()

    if [[ -n "${SSH_CONNECTION:-}" ]]; then
        # SSH_CONNECTION: client_ip client_port server_ip server_port
        read -r peer _ _ _ <<< "$SSH_CONNECTION"
        [[ -n "$peer" ]] && peers+=("$peer")
    else
        # ss columns: State Recv-Q Send-Q Local-Address Peer-Address Process
        mapfile -t peers < <(
            ss -Htnp state established 2>/dev/null |
                awk '/sshd/ {p=$5; sub(/:[0-9]+$/, "", p); gsub(/^\[|\]$/, "", p); if (p != "") print p}' |
                sort -u
        )
    fi

    if ((${#peers[@]} == 0)); then
        ask 'Could not identify an SSH session. Are you at the Pi console or do you have alternate access?' ||
            die 'Cancelled to avoid losing remote access.'
        return 0
    fi

    for peer in "${peers[@]}"; do
        peer=${peer#::ffff:}
        dev=$(route_dev "$peer")
        if [[ -z "$dev" ]]; then
            ask "Could not determine the route to SSH peer $peer. Do you have console or alternate access?" ||
                die 'Cancelled because the SSH route could not be verified.'
        elif [[ "$dev" == "$IFACE" ]]; then
            die "SSH traffic routes through $IFACE (peer $peer); refusing to change the interface."
        fi
    done
}


restore() {
    local index args=() attempt
    ((CHANGED)) || return 0
    ((RESTORING)) && return 0
    RESTORING=1

    info 'Restoring original NetworkManager profile settings...'

    for index in "${!PROPS[@]}"; do
        args+=("${PROPS[index]}" "${OLD[index]}")
    done

    # Disconnect the profile before restoring its settings.
    nmcli connection down uuid "$CON_UUID" >/dev/null 2>&1 || true

    # Retry restoring the original profile settings up to 3 times.
    for attempt in 1 2 3; do
        info "Restoration attempt $attempt/3..."

        if nmcli connection modify uuid "$CON_UUID" "${args[@]}"; then
            CHANGED=0
            info 'Original NetworkManager settings restored.'
            break
        fi

        warn "Restoration attempt $attempt failed."

        if ((attempt < 3)); then
            sleep 2
        fi
    done

    # If settings could not be restored, stop and report manual recovery.
    if ((CHANGED)); then
        warn "RESTORE FAILED after 3 attempts."
        warn "Manually check NetworkManager profile: $CON_UUID"
        return 1
    fi

    # Retry reconnecting the original profile up to 3 times.
    for attempt in 1 2 3; do
        info "Reconnection attempt $attempt/3..."

        if nmcli connection up uuid "$CON_UUID" ifname "$IFACE"; then
            info 'Original settings restored and connection successfully reconnected.'
            return 0
        fi

        warn "Reconnection attempt $attempt failed."

        if ((attempt < 3)); then
            sleep 2
        fi
    done

    warn 'Original settings were restored, but reconnection failed.'
    warn "Reconnect manually using: nmcli connection up uuid $CON_UUID ifname $IFACE"
    return 1
}


on_signal() {
    local code=$1
    exit "$code" # EXIT trap performs restoration.
}

main() {
    banner

    local hex mac name='' args=()

    ((EUID == 0)) || die 'Run with: sudo --preserve-env=SSH_CONNECTION ./net-mask.sh'
    require_commands
    select_interface
    save_settings
    check_ssh

    hex=$(od -An -N5 -tx1 /dev/urandom | tr -d ' \n')
    [[ "$hex" =~ ^[0-9a-fA-F]{10}$ ]] || die 'Could not generate a valid random MAC address.'
    mac="02:${hex:0:2}:${hex:2:2}:${hex:4:2}:${hex:6:2}:${hex:8:2}"
    args=(802-11-wireless.cloned-mac-address "$mac")

    if ask 'Also set a temporary DHCP hostname?'; then
        name="${ANON_NAME}-${hex:0:8}"
        args+=(ipv4.dhcp-send-hostname yes ipv4.dhcp-hostname "$name"
               ipv6.dhcp-send-hostname yes ipv6.dhcp-hostname "$name")
    fi

    printf '\nSelected interface: %s\n' "$IFACE"
    printf 'Temporary MAC:      %s\n' "$mac"
    printf 'DHCP hostname:      %s\n' "${name:-unchanged}"
    printf 'System hostname:    unchanged\n\n'
    ask 'Apply these temporary profile changes? Wi-Fi will disconnect briefly' || exit 0

    # Install traps before the first operation that can interrupt connectivity.
    trap restore EXIT
    trap 'on_signal 130' INT
    trap 'on_signal 143' TERM
    trap 'on_signal 129' HUP
    CHANGED=1

    if ! nmcli connection down uuid "$CON_UUID"; then
        die 'Could not disconnect the selected profile; attempting restoration.'
    fi
    if ! nmcli connection modify uuid "$CON_UUID" "${args[@]}"; then
        die 'Could not apply the temporary settings; attempting restoration.'
    fi
    if ! nmcli connection up uuid "$CON_UUID" ifname "$IFACE"; then
        die 'Could not reconnect with the temporary settings; attempting restoration.'
    fi

    info "Temporary settings active on $IFACE."
    read -r -p 'Press Enter to restore the original settings...' _ || true
}

main "$@"
