#!/bin/bash
#
# Sets up the VPN in a Qubes OS VPN qube. The same script is used in both:
#
#   sys-vpn-1  needs proton.ovpn + userpass.txt   (OpenVPN)
#   sys-vpn-2  needs wg0.conf                     (WireGuard)
#
# See README.md for the qubes that have to exist first.

set -euo pipefail

CONF_DIR=/rw/config/double-vpn
FIREWALL_HOOK=/rw/config/qubes-firewall.d/50-double-vpn
BOOT_HOOK=/rw/config/rc.local.d/50-double-vpn.rc
RUN_DIR=/run/double-vpn
UPLINK=eth0

# MTU for WireGuard when wg0.conf has none. WireGuard adds 60 bytes per packet
# and the outer tunnel carries 1500, so this leaves a good margin.
DEFAULT_WG_MTU=1380

SCRIPT_DIR=$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)

info() { echo "==> $*"; }
warn() { echo "WARNING: $*" >&2; }
die()  { echo "ERROR: $*" >&2; exit 1; }

usage() {
    cat <<EOF
Usage: ./setup.sh [command] [--role openvpn|wireguard]

Commands:
  install     (default) install the VPN config, connect, and test it
  status      test the connection and show what is wrong
  uninstall   remove the VPN and its kill switch from this qube

The config files are looked for in the current folder, the folder of this
script, the folder above it, and ~/src:
  proton.ovpn + userpass.txt   -> OpenVPN   (sys-vpn-1)
  wg0.conf                     -> WireGuard (sys-vpn-2)
--role is only needed if both kinds of files are present.
EOF
}

is_ipv4() {
    local IFS=. octet
    [[ $1 =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
    for octet in $1; do ((10#$octet <= 255)) || return 1; done
}

is_port() { [[ $1 =~ ^[0-9]{1,5}$ ]] && ((10#$1 >= 1 && 10#$1 <= 65535)); }

# ---------------------------------------------------------------------------
# Finding and converting the config files
# ---------------------------------------------------------------------------

find_file() {
    local dir home=$HOME
    [ -z "${SUDO_USER:-}" ] || home=$(getent passwd "$SUDO_USER" | cut -d: -f6)
    for dir in "$PWD" "$SCRIPT_DIR" "$SCRIPT_DIR/.." "$home/src"; do
        if [ -f "$dir/$1" ]; then
            readlink -f "$dir/$1"
            return 0
        fi
    done
    return 1
}

detect_role() {
    local ovpn='' wg=''
    ovpn=$(find_file proton.ovpn) || :
    wg=$(find_file wg0.conf) || :
    if [ -n "$ovpn" ] && [ -n "$wg" ]; then
        die "found both $ovpn and $wg. Remove one, or choose with --role."
    elif [ -n "$ovpn" ]; then
        echo openvpn
    elif [ -n "$wg" ]; then
        echo wireguard
    else
        die "found neither proton.ovpn nor wg0.conf (see ./setup.sh --help)"
    fi
}

# prepare_openvpn OUTDIR: writes client.ovpn, userpass, endpoints and settings
prepare_openvpn() {
    local out=$1 src creds user pass line key value rest block=''
    local proto=udp port=1194 mtu=1500 remotes=() remote host rport rproto
    src=$(find_file proton.ovpn) || die "proton.ovpn not found"
    creds=$(find_file userpass.txt) || die "userpass.txt not found (line 1: username, line 2: password)"
    info "Using $src and $creds"

    # Tolerate Windows line endings and a missing newline at the end.
    { IFS= read -r user || :; IFS= read -r pass || :; } < <(tr -d '\r' < "$creds")
    if [ -z "${user:-}" ] || [ -z "${pass:-}" ]; then
        die "$creds must have the username on line 1 and the password on line 2"
    fi
    printf '%s\n%s\n' "$user" "$pass" > "$out/userpass"

    # Copy the provider's config, minus the options we decide ourselves and
    # anything that would run scripts.
    while IFS= read -r line || [ -n "$line" ]; do
        if [ -n "$block" ]; then
            echo "$line"
            [[ $line != "</$block>"* ]] || block=''
            continue
        fi
        read -r key value rest <<< "$line"
        case $key in
            '<connection>') die "<connection> blocks in $src are not supported, use plain 'remote' lines" ;;
            '<'[a-z]*'>') block=${key:1:-1} ;;
            proto) proto=$value ;;
            port|rport) port=$value ;;
            tun-mtu) mtu=$value ;;
            remote) remotes+=("$value $rest"); continue ;;
            ca|cert|key|tls-auth|tls-crypt|tls-crypt-v2|pkcs12|crl-verify|secret)
                [ "$value" = '[inline]' ] ||
                    die "$src refers to a separate file ('$key $value'). Use a config with inline certificates." ;;
            auth-user-pass|auth-nocache|dev|dev-type|dev-node|persist-tun|remap-usr1|remote-random|\
            ping|ping-restart|ping-exit|keepalive|redirect-gateway|route-nopull|route-noexec|\
            daemon|log|log-append|syslog|status|writepid|user|group|chroot|cd|config|management*|verb|mute|\
            script-security|up|down|up-restart|down-pre|up-delay|route-up|route-pre-down|ipchange|\
            tls-verify|auth-user-pass-verify|client-connect|client-disconnect|learn-address|plugin|iproute|\
            dns-updown)
                continue ;;
        esac
        echo "$line"
    done < <(tr -d '\r' < "$src") > "$out/client.ovpn"

    [ ${#remotes[@]} -gt 0 ] || die "no 'remote' line in $src"
    : > "$out/endpoints"
    for remote in "${remotes[@]}"; do
        read -r host rport rproto _ <<< "$remote"
        # Strip trailing comments, as in "remote 1.2.3.4 443 # NO-01"
        [[ $rport != [#\;]* ]] || rport='' rproto=''
        [[ $rproto != [#\;]* ]] || rproto=''
        rport=${rport:-$port}
        rproto=${rproto:-$proto}
        is_ipv4 "$host" ||
            die "'remote $host' in $src is not an IPv4 address. The kill switch blocks DNS outside the" \
                "tunnel, so download the config for a single server, or replace the name with its IP."
        is_port "$rport" || die "bad port in 'remote $remote' in $src"
        case $rproto in
            tcp*) rproto=tcp ;;
            udp*) rproto=udp
                  warn "$src uses UDP. This setup is meant for OpenVPN over TCP on the first hop." ;;
            *)    die "unknown protocol '$rproto' in $src" ;;
        esac
        echo "remote $host $rport $rproto" >> "$out/client.ovpn"
        echo "$rproto $host $rport" >> "$out/endpoints"
    done
    [[ $mtu =~ ^[0-9]{3,5}$ ]] || die "bad tun-mtu in $src"

    cat >> "$out/client.ovpn" <<EOF

# --- added by qubes-double-vpn ---
dev tun0
dev-type tun
auth-user-pass $CONF_DIR/userpass
auth-nocache
verb 3
remote-random

# Send all traffic through the tunnel. IPv4 only.
redirect-gateway def1
pull-filter ignore "redirect-gateway"
pull-filter ignore "ifconfig-ipv6"
pull-filter ignore "route-ipv6"

# Exit when the connection is lost and let systemd start over. With the usual
# persist-tun, the route to the server can go missing after suspend or when
# the upstream qube restarts, and OpenVPN then never gets out again.
pull-filter ignore "persist-tun"
remap-usr1 SIGTERM
connect-timeout 20
ping 10
ping-restart 60
pull-filter ignore "ping"

# Apply the DNS server that the VPN server pushes.
script-security 2
up "/bin/bash $CONF_DIR/double-vpn dns-up"

ignore-unknown-option disable-dco
disable-dco
EOF

    printf 'ROLE=openvpn\nTUN=tun0\nMTU=%s\nSTATIC_DNS=\n' "$mtu" > "$out/settings"
}

# first_ipv4 "a, b, c": prints the first plain IPv4 address
first_ipv4() {
    local item
    for item in ${1//,/ }; do
        if is_ipv4 "$item"; then echo "$item"; return 0; fi
    done
    return 1
}

# prepare_wireguard OUTDIR: writes wg0.conf, endpoints and settings
prepare_wireguard() {
    local out=$1 src line key value section='' item peers=0
    local private='' addresses='' dns='' mtu=$DEFAULT_WG_MTU
    local public='' psk='' endpoint='' keepalive=25
    src=$(find_file wg0.conf) || die "wg0.conf not found"
    info "Using $src"

    while IFS= read -r line || [ -n "$line" ]; do
        line=${line%%#*}
        line=${line//[[:space:]]/}
        case ${line,,} in
            '') continue ;;
            '[interface]') section=interface; continue ;;
            '[peer]') section=peer; peers=$((peers + 1)); continue ;;
        esac
        key=${line%%=*} value=${line#*=}
        case $section:${key,,} in
            interface:privatekey) private=$value ;;
            interface:address)    addresses+=",$value" ;;
            interface:dns)        dns+=",$value" ;;
            interface:mtu)        mtu=$value ;;
            peer:publickey)       public=$value ;;
            peer:presharedkey)    psk=$value ;;
            peer:endpoint)        endpoint=$value ;;
            peer:persistentkeepalive) keepalive=$value ;;
        esac
    done < <(tr -d '\r' < "$src")

    [ "$peers" -eq 1 ] || die "$src must have exactly one [Peer] section, found $peers"
    [ -n "$private" ] || die "no PrivateKey in $src"
    [ -n "$public" ] || die "no PublicKey in $src"
    [[ $mtu =~ ^[0-9]{3,4}$ ]] || die "bad MTU in $src"
    [[ $keepalive =~ ^[0-9]{1,5}$ ]] && [ "$keepalive" -gt 0 ] || keepalive=25
    is_ipv4 "${endpoint%:*}" && is_port "${endpoint##*:}" ||
        die "Endpoint '$endpoint' in $src must be <IPv4 address>:<port>, not a hostname or IPv6 address"
    dns=$(first_ipv4 "$dns") ||
        die "no IPv4 DNS server in $src. Add the VPN's own DNS under [Interface], for example" \
            "'DNS = 10.64.0.1' for Mullvad."

    {
        echo "# Generated by qubes-double-vpn from $src"
        echo "[Interface]"
        echo "PrivateKey = $private"
        # IPv6 is usually off in Qubes, and wg-quick fails on IPv6 addresses then.
        local found=''
        for item in ${addresses//,/ }; do
            if is_ipv4 "${item%/*}"; then echo "Address = $item"; found=1; fi
        done
        [ -n "$found" ] || die "no IPv4 Address in $src"
        echo "MTU = $mtu"
        echo
        echo "[Peer]"
        echo "PublicKey = $public"
        [ -z "$psk" ] || echo "PresharedKey = $psk"
        echo "AllowedIPs = 0.0.0.0/0"
        echo "Endpoint = $endpoint"
        echo "PersistentKeepalive = $keepalive"
    } > "$out/wg0.conf"

    echo "udp ${endpoint%:*} ${endpoint##*:}" > "$out/endpoints"
    printf 'ROLE=wireguard\nTUN=wg0\nMTU=%s\nSTATIC_DNS=%s\n' "$mtu" "$dns" > "$out/settings"
}

# ---------------------------------------------------------------------------
# Checks on the qube itself
# ---------------------------------------------------------------------------

check_qube() {
    local name
    command -v qubesdb-read >/dev/null || die "this is not a Qubes OS qube"
    name=$(qubesdb-read /name 2>/dev/null) || name='<this qube>'

    [ "$(qubesdb-read /qubes-vm-type 2>/dev/null)" != TemplateVM ] ||
        die "this is a template. Run the script in the VPN qube."
    qubesdb-read /qubes-netvm-network >/dev/null 2>&1 ||
        die "this qube does not provide network. In dom0, with the qube shut down:" \
            "qvm-prefs $name provides_network True"
    [ -e /run/qubes-service/qubes-firewall ] ||
        die "the qubes-firewall service is off, so the kill switch would not load at boot." \
            "In dom0: qvm-service $name qubes-firewall on   (then restart the qube)"
    [ ! -e /run/qubes-service/custom-persist ] ||
        die "custom-persist is enabled, and Qubes then ignores the startup files this script needs"
    ip link show dev "$UPLINK" >/dev/null 2>&1 ||
        die "no $UPLINK interface. Give the qube a net qube: qvm-prefs $name netvm <name>"
}

check_packages() {
    local role=$1 cmd missing=''
    local cmds=(nft curl)
    if [ "$role" = openvpn ]; then cmds+=(openvpn); else cmds+=(wg wg-quick); fi
    for cmd in "${cmds[@]}"; do
        command -v "$cmd" >/dev/null || missing+=" $cmd"
    done
    [ -z "$missing" ] ||
        die "missing programs:$missing. Install the packages openvpn and wireguard-tools in the TEMPLATE" \
            "(see README.md), shut the template down, then restart this qube."
}

# A second VPN client in the same qube would fight over the routes.
check_leftovers() {
    local file found='' name
    for file in /etc/NetworkManager/system-connections/*; do
        [ -f "$file" ] && grep -qE '^type=(vpn|wireguard)$' "$file" || continue
        name=$(sed -n 's/^id=//p' "$file" | head -n 1)
        found+=$'\n'"  sudo nmcli connection delete '$name' || sudo rm '$file'"
    done
    if [ -e /rw/config/proton-keepalive.sh ]; then
        found+=$'\n''  sudo systemctl stop proton-keepalive; sudo rm /rw/config/proton-keepalive.sh'
        found+=$'\n''  sudo sed -i "/proton-keepalive/d" /rw/config/rc.local'
    fi
    [ -z "$found" ] ||
        die "this qube still has a VPN from an earlier manual setup, which would conflict." \
            "Use a fresh qube, or remove it with:$found"
    if [ -e /run/qubes-service/network-manager ]; then
        warn "the network-manager service is on. It is not needed and can interfere with DNS." \
            "In dom0: qvm-service $(qubesdb-read /name) network-manager off"
    fi
}

# ---------------------------------------------------------------------------
# Commands
# ---------------------------------------------------------------------------

STAGE=''
cleanup() { [ -z "$STAGE" ] || rm -rf "$STAGE"; }
trap cleanup EXIT

cmd_install() {
    local role=$1
    [ -n "$role" ] || role=$(detect_role)
    check_qube
    check_packages "$role"
    check_leftovers

    # Validate everything before touching a working installation.
    umask 077
    STAGE=$(mktemp -d)
    "prepare_$role" "$STAGE"
    cp "$SCRIPT_DIR/double-vpn" "$STAGE/double-vpn"

    info "Installing to $CONF_DIR"
    systemctl stop double-vpn.service 2>/dev/null || :
    rm -rf "$CONF_DIR" "$RUN_DIR"
    mkdir -p "$CONF_DIR"
    cp "$STAGE"/* "$CONF_DIR/"
    chmod 755 "$CONF_DIR/double-vpn"

    # Qubes runs these two hooks at boot, the first one before it enables
    # forwarding, so there is no moment without a kill switch.
    mkdir -p "$(dirname "$FIREWALL_HOOK")" "$(dirname "$BOOT_HOOK")"
    printf '#!/bin/bash\nexec /bin/bash %s/double-vpn firewall\n' "$CONF_DIR" > "$FIREWALL_HOOK"
    printf '#!/bin/bash\nexec /bin/bash %s/double-vpn boot\n' "$CONF_DIR" > "$BOOT_HOOK"
    chmod 755 "$(dirname "$FIREWALL_HOOK")" "$(dirname "$BOOT_HOOK")" "$FIREWALL_HOOK" "$BOOT_HOOK"

    "$FIREWALL_HOOK" || die "could not load the kill switch, not starting the VPN"
    "$BOOT_HOOK" || die "could not start the VPN service"

    info "Waiting for the tunnel (up to 60 seconds)"
    local i
    for ((i = 0; i < 30; i++)); do
        sleep 2
        ! tunnel_is_up || break
    done
    cmd_status || exit 1
    print_dom0_rules
}

tunnel_is_up() {
    local ROLE TUN MTU STATIC_DNS handshake
    # shellcheck source=/dev/null
    . "$CONF_DIR/settings"
    ip link show dev "$TUN" >/dev/null 2>&1 || return 1
    if [ "$ROLE" = wireguard ]; then
        handshake=$(wg show "$TUN" latest-handshakes 2>/dev/null | awk '{print $2; exit}')
        # WireGuard renews the handshake at least every three minutes.
        [ "${handshake:-0}" -gt $(($(date +%s) - 200)) ]
    else
        [ -s "$RUN_DIR/dns" ] && ip route show dev "$TUN" | grep '^0\.0\.0\.0/1 ' >/dev/null
    fi
}

cmd_status() {
    local ROLE TUN MTU STATIC_DNS dns trace
    [ -r "$CONF_DIR/settings" ] || die "not installed in this qube, run ./setup.sh first"
    # shellcheck source=/dev/null
    . "$CONF_DIR/settings"

    ok()   { echo "  [ OK ] $*"; }
    fail() { echo "  [FAIL] $*"; }

    info "Testing the $ROLE tunnel"
    if nft list table ip double_vpn >/dev/null 2>&1; then
        ok "kill switch is loaded"
    else
        fail "kill switch is NOT loaded. Run ./setup.sh again."
        return 1
    fi

    if tunnel_is_up; then
        ok "tunnel $TUN is up"
    else
        fail "tunnel $TUN is not up"
        if [ "$ROLE" = openvpn ]; then
            if journalctl -u double-vpn.service -n 60 --no-pager 2>/dev/null | grep AUTH_FAILED >/dev/null; then
                echo "         The server rejected the login. userpass.txt needs the OpenVPN username and"
                echo "         password from account.protonvpn.com, not your normal Proton login."
            else
                echo "         Is the net qube of this qube online? Do the dom0 firewall rules match the server?"
            fi
        else
            echo "         No answer from the WireGuard server. Run './setup.sh status' in sys-vpn-1 first."
            echo "         If that is fine, check the keys and Endpoint in wg0.conf, and the dom0 firewall rules."
        fi
        echo "         Last log lines:"
        journalctl -u double-vpn.service -n 15 --no-pager 2>/dev/null | sed 's/^/           /'
        return 1
    fi

    if trace=$(curl -4 -sS --max-time 15 https://1.1.1.1/cdn-cgi/trace 2>&1); then
        ok "internet works, exit IP is $(sed -n 's/^ip=//p' <<< "$trace")"
    else
        fail "the tunnel is up, but no traffic gets through: $trace"
        [ "$ROLE" != wireguard ] ||
            echo "         Try 'MTU = 1280' under [Interface] in wg0.conf, and run setup again."
        return 1
    fi

    dns=${STATIC_DNS:-$(cat "$RUN_DIR/dns" 2>/dev/null || :)}
    if getent ahostsv4 example.com >/dev/null; then
        ok "DNS works (through $dns)"
    else
        fail "DNS does not work (through $dns), so websites will not open"
        return 1
    fi
}

print_dom0_rules() {
    local name proto addr port
    name=$(qubesdb-read /name)
    echo
    info "Optional but recommended: also lock this qube to its VPN server from dom0."
    echo "    qvm-firewall $name reset"
    while read -r proto addr port; do
        echo "    qvm-firewall $name add accept dsthost=$addr proto=$proto dstports=$port"
    done < <(sort -u "$CONF_DIR/endpoints")
    echo "    qvm-firewall $name del --rule-no 0"
}

cmd_uninstall() {
    systemctl stop double-vpn.service 2>/dev/null || :
    rm -f /run/systemd/system/double-vpn.service "$FIREWALL_HOOK" "$BOOT_HOOK"
    systemctl daemon-reload
    rm -rf "$CONF_DIR" "$RUN_DIR"
    nft delete table ip double_vpn 2>/dev/null || :
    nft delete table ip6 double_vpn 2>/dev/null || :
    info "Removed. Restart this qube to get its normal DNS back."
    warn "the kill switch is gone too: qubes behind this one now connect WITHOUT this VPN."
}

main() {
    local command=install role=''
    while [ $# -gt 0 ]; do
        case $1 in
            install|status|uninstall) command=$1 ;;
            --role) role=${2:-}; shift
                    [[ $role =~ ^(openvpn|wireguard)$ ]] || die "--role must be openvpn or wireguard" ;;
            -h|--help) usage; return 0 ;;
            *) usage >&2; return 2 ;;
        esac
        shift
    done
    if [ "$(id -u)" -ne 0 ]; then
        exec sudo -- "$BASH" "$SCRIPT_DIR/setup.sh" "$command" ${role:+--role "$role"}
    fi
    case $command in
        install)   cmd_install "$role" ;;
        status)    cmd_status ;;
        uninstall) cmd_uninstall ;;
    esac
}

main "$@"
