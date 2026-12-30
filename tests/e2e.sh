#!/bin/bash
# End-to-end test. Builds the whole chain out of network namespaces:
#
#   app -> vpn2 -> vpn1 -> inet -> { proton, mullvad, web }
#
# vpn1 and vpn2 load the original Qubes nftables rules (tests/qubes/) and run
# the real setup.sh. Only qubesdb, systemd and the journal are stubbed.
set -uo pipefail

W=/work; R=/repo; FAILED=0
PROTON=198.51.100.10 MULLVAD=198.51.100.20
mkdir -p $W/bin /run/netns

ok()    { echo "ok    $*"; }
bad()   { echo "FAIL  $*"; FAILED=1; }
check() { local d=$1; shift; if "$@" >/dev/null 2>&1; then ok "$d"; else bad "$d"; fi; }
deny()  { local d=$1; shift; if "$@" >/dev/null 2>&1; then bad "$d"; else ok "$d"; fi; }
in_ns() { local n=$1; shift; nsenter --net="/run/netns/$n" "$@"; }
ipn()   { local n=$1; shift; in_ns "$n" ip "$@"; }
wait_for() { local i; for ((i = 0; i < ${T:-30}; i++)); do "$@" >/dev/null 2>&1 && return 0; sleep 1; done; return 1; }

# --- stubs -----------------------------------------------------------------
cat > $W/bin/qubesdb-read <<'X'
#!/bin/bash
case $1 in
    /name) cat /rw/name ;;
    /qubes-vm-type) echo ProxyVM ;;
    /qubes-netvm-network) echo 10.137.0.1 ;;
    *) exit 2 ;;
esac
X
# Runs the generated unit like systemd would, including Restart= .
cat > $W/bin/systemctl <<'X'
#!/bin/bash
unit=/run/systemd/system/double-vpn.service
stop() {
    [ -e /run/svc.pid ] || return 0
    kill -- -"$(cat /run/svc.pid)" 2>/dev/null; rm -f /run/svc.pid; sleep 1
    bash /rw/config/double-vpn/double-vpn stop
}
case "$*" in
    *is-active*) exit 1 ;;
    *stop*double-vpn*) stop ;;
    *restart*double-vpn*)
        stop
        cmd=$(sed -n 's/^ExecStart=//p' $unit)
        setsid bash -c "while :; do $cmd; grep -q ^Restart=always $unit || exit; sleep 2; done" >>/run/svc.log 2>&1 </dev/null &
        echo $! > /run/svc.pid ;;
esac
X
printf '#!/bin/bash\ntail -n 60 /run/svc.log\n' > $W/bin/journalctl
chmod +x $W/bin/*

# --- network ---------------------------------------------------------------
link() { # link NS_A IF_A NS_B IF_B
    ip link add tmpa type veth peer name tmpb
    ip link set tmpa netns "$1" name "$2"; ip link set tmpb netns "$3" name "$4"
    ipn "$1" link set "$2" up; ipn "$3" link set "$4" up
}
qube_link() { # qube_link NETVM NETVM_IP VIF QUBE IP : like Qubes' vif-route-qubes + setup-ip
    link "$1" "$3" "$4" eth0
    ipn "$1" link set "$3" group 2
    ipn "$1" addr add "$2/32" dev "$3"
    ipn "$1" route add "$5" dev "$3"
    ipn "$4" link set eth0 group 1
    ipn "$4" addr add "$5/32" dev eth0
    ipn "$4" route add "$2" dev eth0 scope link
    ipn "$4" route add default via "$2" dev eth0 onlink
}
for n in inet proton mullvad web vpn1 vpn2 app; do
    ip netns add $n; ipn $n link set lo up
    in_ns $n sysctl -qw net.ipv4.ip_forward=1 net.ipv6.conf.all.disable_ipv6=1
done
for h in "proton $PROTON" "mullvad $MULLVAD" "web 1.1.1.1"; do
    set -- $h
    link inet "to-$1" "$1" eth0
    ipn inet addr add 192.0.2.1/32 dev "to-$1"; ipn inet route add "$2" dev "to-$1"
    ipn "$1" addr add "$2/32" dev eth0
    ipn "$1" route add 192.0.2.1 dev eth0; ipn "$1" route add default via 192.0.2.1
done
qube_link inet 10.137.0.1  vif1.0 vpn1 10.137.0.11
qube_link vpn1 10.137.0.11 vif2.0 vpn2 10.137.0.12
qube_link vpn2 10.137.0.12 vif3.0 app 10.137.0.13
in_ns inet nft 'add table ip n; add chain ip n p { type nat hook postrouting priority 100; }; add rule ip n p ip saddr 10.137.0.0/16 masquerade'

# Rebuilt by Qubes on every network change. With systemd-resolved it ends up
# pointing the Qubes DNS address at itself, which leads nowhere in a tunnel.
qubes_dnat_dns() {
    in_ns "$1" nft -f - <<'X'
table ip qubes
add chain ip qubes dnat-dns
delete chain ip qubes dnat-dns
table ip qubes {
    chain dnat-dns {
        type nat hook prerouting priority dstnat; policy accept;
        ip daddr 10.139.1.1 udp dport 53 dnat to 10.139.1.1
        ip daddr 10.139.1.1 tcp dport 53 dnat to 10.139.1.1
    }
}
X
}
for n in vpn1 vpn2; do
    in_ns $n nft -f $R/tests/qubes/qubes-ipv4.nft
    in_ns $n nft -f $R/tests/qubes/qubes-antispoof.nft
    qubes_dnat_dns $n
done
in_ns vpn1 nft 'add element ip qubes allowed { "vif2.0" . 10.137.0.12 }; add element ip qubes downstream { 10.137.0.12 }'
in_ns vpn2 nft 'add element ip qubes allowed { "vif3.0" . 10.137.0.13 }; add element ip qubes downstream { 10.137.0.13 }'

# --- servers ---------------------------------------------------------------
mkdir -p $W/pki && cd $W/pki
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=ca -keyout ca.key -out ca.crt 2>/dev/null
cert() {
    openssl req -newkey rsa:2048 -nodes -subj "/CN=$1" -keyout "$1.key" -out "$1.csr" 2>/dev/null
    openssl x509 -req -in "$1.csr" -CA ca.crt -CAkey ca.key -CAcreateserial -days 2 -out "$1.crt" \
        -extfile <(printf 'extendedKeyUsage=serverAuth\nkeyUsage=digitalSignature,keyEncipherment\n%s\n' "${2:-}") 2>/dev/null
}
cert server; cert web subjectAltName=IP:1.1.1.1
openvpn --genkey tls-crypt tc.key
cp ca.crt /usr/local/share/ca-certificates/test.crt; update-ca-certificates >/dev/null 2>&1

cat > auth.sh <<'X'
#!/bin/bash
[ "$(sed -n 1p "$1")" = 'user+f1' ] && [ "$(sed -n 2p "$1")" = 'p@ss w0rd$' ]
X
chmod +x auth.sh
cat > server.conf <<X
dev tun
proto tcp-server
disable-dco
port 443
server 10.96.0.0 255.255.0.0
topology subnet
ca ca.crt
cert server.crt
key server.key
tls-crypt tc.key
dh none
verify-client-cert none
username-as-common-name
duplicate-cn
script-security 2
auth-user-pass-verify $W/pki/auth.sh via-file
push "redirect-gateway def1"
push "dhcp-option DNS 10.96.0.1"
push "persist-tun"
push "route-ipv6 2000::/3"
push "ifconfig-ipv6 fdee::2/64 fdee::1"
push "ping 10"
push "ping-restart 60"
verb 3
X
start_proton() { in_ns proton openvpn --cd $W/pki --config server.conf >>$W/proton.log 2>&1 & }
stop_proton()  { pkill -f 'config server.conf'; sleep 3; }
start_proton
in_ns proton nft 'add table ip n; add chain ip n p { type nat hook postrouting priority 100; }; add rule ip n p oifname "eth0" masquerade'

wg genkey > s.key; wg genkey > c.key
ipn mullvad link add wg0 type wireguard
in_ns mullvad wg set wg0 private-key s.key listen-port 51820 peer "$(wg pubkey < c.key)" allowed-ips 10.70.0.2/32
ipn mullvad addr add 10.64.0.1/32 dev wg0; ipn mullvad link set wg0 up
ipn mullvad route add 10.70.0.2 dev wg0
in_ns mullvad nft 'add table ip n; add chain ip n p { type nat hook postrouting priority 100; }; add rule ip n p oifname "eth0" masquerade'

# DNS server that answers every question with 1.1.1.1, and an HTTPS server
# that reports the client's IP the way 1.1.1.1/cdn-cgi/trace does.
cat > dns.py <<'X'
import socket, sys
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.bind((sys.argv[1], 53))
while True:
    q, a = s.recvfrom(4096)
    open(sys.argv[2], "a").write(a[0] + "\n")
    end = q.index(b"\0", 12) + 5
    isa = q[end-4:end-2] == b"\0\1"
    s.sendto(q[:2] + b"\x81\x80\0\1" + (b"\0\1" if isa else b"\0\0") + b"\0\0\0\0" + q[12:end]
             + (b"\xc0\x0c\0\1\0\1\0\0\0\0\0\4\1\1\1\1" if isa else b""), a)
X
cat > web.py <<'X'
import http.server, socket, ssl
socket.getfqdn = lambda *a: 'web'  # no slow reverse lookup
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = f"ip={self.client_address[0]}\n".encode()
        if self.path == "/big": body = b"x" * 3000000
        self.send_response(200); self.send_header("Content-Length", str(len(body))); self.end_headers()
        self.wfile.write(body)
    def do_POST(self):
        n = len(self.rfile.read(int(self.headers["Content-Length"])))
        self.send_response(200); self.end_headers(); self.wfile.write(str(n).encode())
    def log_message(self, *a): pass
srv = http.server.ThreadingHTTPServer(("1.1.1.1", 443), H)
c = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER); c.load_cert_chain("web.crt", "web.key")
srv.socket = c.wrap_socket(srv.socket, server_side=True); srv.serve_forever()
X
in_ns mullvad python3 dns.py 10.64.0.1 $W/mullvad-dns.log &
in_ns web python3 web.py &
(until ipn proton addr show 2>/dev/null | grep -q 10.96.0.1; do sleep .2; done
 exec nsenter --net=/run/netns/proton python3 dns.py 10.96.0.1 $W/proton-dns.log) &

# --- the two VPN qubes -----------------------------------------------------
# Each gets a private mount namespace with its own /rw, /run, /etc and ~/src.
mkdir -p $W/rw1 $W/rw2 $W/run1 $W/run2 $W/src1 $W/src2
for i in 1 2; do
    cp -aL /etc $W/etc$i 2>/dev/null
    printf 'nameserver 10.139.1.1\n' > $W/etc$i/resolv.conf
    mkdir -p $W/rw$i/config $W/run$i/systemd/system $W/run$i/qubes-service
    touch $W/run$i/qubes-service/qubes-firewall
    echo sys-vpn-$i > $W/rw$i/name
done
mkdir -p /rw
qube() { # qube N CMD... : run a command inside VPN qube N
    local i=$1; shift
    nsenter --net=/run/netns/vpn$i unshare -m bash -c '
        i=$1; shift; umount -q /etc/resolv.conf /etc/hosts /etc/hostname
        for d in rw run etc; do mount --bind /work/$d$i /$d; done
        cd /work/src$i; export PATH=/work/bin:$PATH; exec "$@"' _ "$i" "$@"
}

{
    printf 'client\r\ndev tun\r\nproto tcp\r\n\r\n'
    printf 'remote %s 443\r\nremote %s 443 # second\r\n' $PROTON $PROTON
    printf 'remote-random\r\nresolv-retry infinite\r\nnobind\r\ncipher AES-256-GCM\r\nsetenv CLIENT_CERT 0\r\n'
    printf 'tun-mtu 1500\r\nmssfix 0\r\npersist-key\r\npersist-tun\r\nreneg-sec 0\r\nremote-cert-tls server\r\n'
    printf 'auth-user-pass\r\nscript-security 2\r\nup /etc/openvpn/update-resolv-conf\r\ndown /etc/openvpn/update-resolv-conf\r\n'
    echo '<ca>'; cat ca.crt; echo '</ca>'; echo '<tls-crypt>'; cat tc.key; echo '</tls-crypt>'
} > $W/src1/proton.ovpn
printf 'user+f1\r\np@ss w0rd$' > $W/src1/userpass.txt

cat > $W/src2/wg0.conf <<X
[Interface]
# Device: Test Device
PrivateKey = $(cat c.key)
Address = 10.70.0.2/32,fc00:bbbb::2/128
DNS = 10.64.0.1

[Peer]
PublicKey = $(wg pubkey < s.key)
AllowedIPs = 0.0.0.0/0,::0/0
Endpoint = $MULLVAD:51820
X

# --- app qube --------------------------------------------------------------
app_ip()  { in_ns app curl -s --max-time 5 https://1.1.1.1/cdn-cgi/trace; }
app_dns() { in_ns app dig +short +tries=1 +time=3 "$@" @10.139.1.1 example.com; }
app_exits_via() { [ "$(app_ip)" = "ip=$1" ]; }
app_resolves()  { [ "$(app_dns)" = 1.1.1.1 ]; }

echo "=== sys-vpn-1"
wait_for grep -q 'Initialization Sequence Completed' $W/proton.log
wait_for in_ns web curl -sk https://1.1.1.1/
if qube 1 bash $R/setup.sh > $W/setup1.log 2>&1; then ok "setup.sh succeeds"; else bad "setup.sh"; tail -n 40 $W/setup1.log $W/run1/svc.log; fi
cat $W/setup1.log
grep -q "exit IP is $PROTON" $W/setup1.log && ok "exits through Proton" || bad "exits through Proton"
check "DNS answered by Proton" test -s $W/proton-dns.log

echo "=== sys-vpn-2"
in_ns inet tcpdump -lnni vif1.0 > $W/uplink.txt 2>/dev/null & DUMP=$!
if qube 2 bash $R/setup.sh > $W/setup2.log 2>&1; then ok "setup.sh succeeds"; else bad "setup.sh"; tail -n 40 $W/setup2.log $W/run2/svc.log; fi
cat $W/setup2.log

check "Qubes firewall learns the VPN DNS from resolv.conf" grep -qx 'nameserver 10.64.0.1' $W/etc2/resolv.conf

echo "=== app qube"
check "app exits through Mullvad" app_exits_via $MULLVAD
check "app resolves names" app_resolves
check "app resolves names over any DNS address" test "$(in_ns app dig +short +tries=1 +time=3 @9.9.9.9 example.com)" = 1.1.1.1
qubes_dnat_dns vpn1; qubes_dnat_dns vpn2
check "app still resolves after Qubes rebuilds dnat-dns" app_resolves
check "large download" test "$(in_ns app curl -s --max-time 20 https://1.1.1.1/big | wc -c)" = 3000000
head -c 3000000 /dev/zero > $W/big
check "large upload" test "$(in_ns app curl -s --max-time 20 --data-binary @$W/big https://1.1.1.1/)" = 3000000

echo "=== what the outside sees"
sleep 1; kill $DUMP; wait $DUMP 2>/dev/null
echo "($(wc -l < $W/uplink.txt) packets captured between sys-vpn-1 and the internet)"
check "only TCP to Proton leaves sys-vpn-1" test -s $W/uplink.txt -a -z "$(grep ' IP ' $W/uplink.txt | grep -v "$PROTON\.443")"

echo "=== kill switch"
qube 2 wg-quick down /rw/config/double-vpn/wg0.conf >/dev/null 2>&1
deny "app is offline without WireGuard" app_ip
deny "app has no DNS without WireGuard" app_resolves
deny "sys-vpn-2 itself is offline without WireGuard" qube 2 curl -s --max-time 3 https://1.1.1.1/
qube 2 systemctl restart double-vpn.service
check "app is back after restarting WireGuard" wait_for app_exits_via $MULLVAD

stop_proton
deny "app is offline without Proton" app_ip
deny "sys-vpn-1 itself is offline without Proton" qube 1 curl -s --max-time 3 https://1.1.1.1/

echo "=== recovery"
start_proton
T=90; check "everything reconnects when Proton is back" wait_for app_exits_via $MULLVAD
# What happens after suspend or when the upstream qube restarts.
ipn vpn1 route flush dev eth0
ipn vpn1 route add 10.137.0.1 dev eth0 scope link
ipn vpn1 route add default via 10.137.0.1 dev eth0 onlink
in_ns vpn1 ss -K dst $PROTON >/dev/null 2>&1
T=120; check "reconnects after the uplink was reset" wait_for app_exits_via $MULLVAD

echo "=== other"
check "status command" qube 1 bash $R/setup.sh status
check "running setup again works" qube 2 bash $R/setup.sh
check "secrets are readable by root only" test "$(stat -c %a $W/rw1/config/double-vpn/userpass)" = 600
printf 'wrong\nwrong\n' > $W/src1/userpass.txt
out=$(qube 1 bash $R/setup.sh 2>&1) && bad "wrong password is reported" || { grep -q 'rejected the login' <<< "$out" && ok "wrong password is explained" || { bad "wrong password is explained"; echo "$out"; }; }
rm $W/src1/userpass.txt
out=$(qube 1 bash $R/setup.sh 2>&1); grep -q 'userpass.txt not found' <<< "$out" && ok "missing userpass.txt is explained" || bad "missing userpass.txt"
sed -i 's/^Endpoint.*/Endpoint = se1.example.net:51820/' $W/src2/wg0.conf
out=$(qube 2 bash $R/setup.sh 2>&1); grep -q 'not a hostname' <<< "$out" && ok "hostname endpoint is explained" || bad "hostname endpoint"
check "a rejected config leaves the running tunnel alone" qube 2 wg show wg0
check "uninstall" qube 2 bash $R/setup.sh uninstall
deny "uninstall removes the files" test -e $W/rw2/config/double-vpn

echo
[ $FAILED = 0 ] && echo "ALL TESTS PASSED" || echo "SOME TESTS FAILED"
pkill -P $$ 2>/dev/null
exit $FAILED
