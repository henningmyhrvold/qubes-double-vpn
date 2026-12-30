# qubes-double-vpn

Sets up two chained VPNs from two different companies on Qubes OS:

```
app qube -> sys-vpn-2 -> sys-vpn-1 -> sys-firewall -> sys-net -> internet
            WireGuard    OpenVPN
            (UDP)        (TCP)
            exit VPN     entry VPN
```

`sys-vpn-1` (e.g. Proton) sees your home IP but not what you visit. `sys-vpn-2`
(e.g. Mullvad) sees what you visit, but only the first VPN's IP.

You create the template and the qubes by hand (steps 1 and 2). The script does
the VPN part inside each VPN qube: tunnel, DNS, kill switch and autostart.

## 1. Prepare the template

Clone a template in **dom0**, so your normal one stays clean. Use the name of a
template you have:

```bash
qvm-clone debian-13-xfce debian-13-vpn
```

Install the packages in a terminal in the **new template**:

```bash
# Debian
sudo apt update && sudo apt install openvpn wireguard-tools curl git

# Fedora
sudo dnf install openvpn wireguard-tools curl git
```

On a *minimal* template you also need `qubes-core-agent-networking` and
`qubes-core-agent-passwordless-root`.

Then shut the template down in **dom0**:

```bash
qvm-shutdown --wait debian-13-vpn
```

## 2. Create the VPN qubes

In **dom0**:

```bash
qvm-create --class AppVM --template debian-13-vpn --label orange \
    --property netvm=sys-firewall --property provides_network=True sys-vpn-1
qvm-create --class AppVM --template debian-13-vpn --label green \
    --property netvm=sys-vpn-1 --property provides_network=True sys-vpn-2

for q in sys-vpn-1 sys-vpn-2; do
    qvm-service $q qubes-firewall on
    qvm-service $q network-manager off
done
```

Leave `network-manager` off. The script doesn't use NetworkManager.

If you already tried to set up VPNs by hand in `sys-vpn-1` or `sys-vpn-2`,
start with fresh qubes. The script stops if it finds an old VPN profile.

## 3. Set up sys-vpn-1 (OpenVPN over TCP)

From [account.protonvpn.com](https://account.protonvpn.com):

- **Downloads → OpenVPN configuration files**: choose **TCP** and a single
  server. The `remote` lines in the file must contain IP addresses.
- **Account → OpenVPN username**: the username and password shown there. They
  are *not* your normal Proton login.

In **sys-vpn-1**, clone this repo into `~/src` and add the two files:

```
~/src/proton.ovpn
~/src/userpass.txt          line 1: username, line 2: password
~/src/qubes-double-vpn/     this repo
```

The files can also be inside the repo folder, where git ignores them. Then run:

```bash
cd ~/src
./qubes-double-vpn/setup.sh
```

It should end with four `[ OK ]` lines and Proton's exit IP.

## 4. Set up sys-vpn-2 (WireGuard)

Do this after `sys-vpn-1` works. Save the WireGuard config as `~/src/wg0.conf`
in **sys-vpn-2**. It needs an IPv4 `Endpoint` and a `DNS` line, which Mullvad's
files have. Then run the same script:

```bash
cd ~/src
./qubes-double-vpn/setup.sh
```

The exit IP should now belong to the second VPN.

If the second VPN should never see your home IP, also create that account and
download the config from a qube that is behind `sys-vpn-1`.

## 5. Use it

In **dom0**, for each qube that should use both VPNs:

```bash
qvm-prefs my-app netvm sys-vpn-2
```

Both VPNs start by themselves when the qubes start.

## 6. Lock each qube to its VPN server (recommended)

The script ends by printing `qvm-firewall` commands for **dom0**. They are
enforced outside the VPN qube, so they hold even if that qube is compromised.
If you change servers later, run `qvm-firewall <qube> reset` first, then the
script, then the new commands.

## Test

| Where | Command | Expected |
|---|---|---|
| Each VPN qube | `./setup.sh status` | Four `[ OK ]` lines |
| App qube | An IP and DNS leak test in the browser | Only the second VPN |
| sys-vpn-1 | `sudo tcpdump -nni eth0` (install it in the template) | Only TCP to the first VPN's server, apart from ARP |
| sys-vpn-2 | `sudo systemctl stop double-vpn` | App qube goes offline |
| sys-vpn-2 | `sudo systemctl start double-vpn` | App qube is back |

Repeat the last two in `sys-vpn-1`. Also test once after suspend and once after
a full reboot.

## Everyday use

- **Change server or password:** replace the file in `~/src` and run `setup.sh`
  again. A config with errors is rejected before anything is changed.
- **Log:** `sudo journalctl -u double-vpn -f`
- **Remove:** `./setup.sh uninstall`. This removes the kill switch too, so
  move the app qubes to another net qube first.
- The script copies the configs to `/rw/config/double-vpn` (root only). You can
  delete the originals in `~/src` afterwards.

## Troubleshooting

| Problem | Try |
|---|---|
| Login rejected | Use the OpenVPN username and password, not the Proton login |
| `sys-vpn-2` gets no answer | Run `status` in `sys-vpn-1` first, then check the dom0 firewall rules |
| Some sites hang | Set `MTU = 1280` under `[Interface]` in `wg0.conf` and run the script again |
| `status` is fine but an app qube has no internet | Check `qvm-prefs my-app netvm` and the app qube's own firewall rules in dom0 |

## How it works

- `openvpn` and `wg-quick` run directly from a systemd service called
  `double-vpn`. If OpenVPN loses its connection it exits and is started from
  scratch, which also repairs the routes after suspend.
- Qubes runs two small hooks at boot: `/rw/config/qubes-firewall.d/50-double-vpn`
  loads the kill switch before forwarding is enabled, and
  `/rw/config/rc.local.d/50-double-vpn.rc` starts the service.
- **Kill switch:** the qubes behind can only use the tunnel. The VPN qube
  itself can only reach its VPN server outside the tunnel. All IPv6 is blocked.
- **DNS:** all DNS from the qubes behind is sent to the VPN's own DNS server.
  The rule has a higher priority than Qubes' own DNS rule. With equal priority,
  Qubes' rule wins each time it is rebuilt, and DNS then goes to an address
  (`10.139.1.1`) that doesn't exist inside the tunnel. The VPN then looks
  connected, but no website opens.

## Tests

`tests/run.sh` (needs `podman`) builds the whole chain with fake VPN servers in
a container and checks connectivity, DNS, leaks, the kill switch and
reconnecting. It uses Qubes' real nftables rules, but it is not a real Qubes
system. `tests/qubes/` holds rule files copied from
[qubes-core-agent-linux](https://github.com/QubesOS/qubes-core-agent-linux) (GPL-2.0).
