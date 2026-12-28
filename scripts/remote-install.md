# remote-install.sh — GNS3 server on a bare Ubuntu server

`remote-install.sh` installs the GNS3 server on a **bare Ubuntu server** (a
non-VM install). It implements the same install mechanism as the GNS3 VM
image, outside of the VM, and replaces the legacy `scripts/remote-install.sh`
from the gns3-server repository (see
[GNS3/gns3-server#3362](https://github.com/GNS3/gns3-server/issues/3362)):

- support packages (`dynamips`, `vpcs`, `ubridge`) come from the **GNS3 PPA**
  (`ppa-v3`, the stable channel)
- `gns3-server` itself is installed **with pip** into
  `/home/gns3/.venv/gns3server-venv`, exactly like on the GNS3 VM
- QEMU, Docker and the rest of the dependency set are installed explicitly
- a dedicated **NAT bridge** is set up so the NAT node works out of the box

The script is self-contained: all configuration files are generated inline
and nothing is downloaded from this repository at run time.

## Requirements

- **Ubuntu** (the GNS3 PPA only publishes Ubuntu packages). Tested on
  Ubuntu 26.04 "resolute", x86_64.
- `root` privileges.
- KVM hardware acceleration for QEMU nodes (nested virtualization when the
  server itself is a VM). KVM is always enabled.

## Network reachability

The server must be able to reach:

| Host | Used for |
|---|---|
| `archive.ubuntu.com`, `security.ubuntu.com` | apt packages and upgrades |
| `ppa.launchpadcontent.net` (`gns3/ppa-v3`) | dynamips, vpcs, ubridge |
| `keyserver.ubuntu.com` | GNS3 PPA GPG key |
| `download.docker.com` | Docker GPG key and packages |
| `pypi.org` | gns3-server and version auto-detection |
| `github.com` | websocat static binary (see below) |

Notes:

- If `pypi.org` is not reachable, export `PIP_INDEX_URL` to a usable mirror
  (e.g. `https://pypi.tuna.tsinghua.edu.cn/simple`) **and** pass
  `--server-version`, since the automatic version detection queries
  `pypi.org` directly.
- If `github.com` is not reachable, either pre-place websocat 1.14.1 at
  `/usr/local/bin/websocat` or point `WEBSOCAT_URL_OVERRIDE` to a reachable
  copy of `websocat.x86_64-unknown-linux-musl` (the script verifies its
  SHA256 either way).

## Usage

```bash
curl -fsSL https://raw.githubusercontent.com/GNS3/gns3-vm/resolute-stable/scripts/remote-install.sh -o remote-install.sh
sudo -E bash remote-install.sh
```

Use `sudo -E` to keep proxy variables and `PIP_INDEX_URL` from your
environment.

### Options

| Option | Description |
|---|---|
| `--server-version <x.y.z>` | Install a specific gns3-server release from PyPI. Default: latest stable 3.x (pre-releases such as the 3.1 alphas are filtered out). Exact pins like `3.1.0a8` work without `--pre`. |
| `--with-openvpn` | Install OpenVPN for remote access over the internet. **Warning:** the server then only listens on the VPN interface (`172.16.253.1:3080`), direct LAN access stops working. |
| `--custom-repository <URI>` | Use a custom PPA URI instead of `ppa-v3`. |
| `--help` | Show the options. |

The script is idempotent and can be re-run: already installed components are
detected and skipped (the summary marks them `INSTALLED`), and a failed run
can simply be fixed and started again.

## What the NAT node gets

The NAT node requires a dedicated interface. Instead of libvirt (which the
GNS3 VM explicitly removes), the script reproduces the GNS3 VM bridge
mechanism:

- **`gns3br0`** bridge, `192.168.122.1/24` (netplan, `60-gns3-nat-bridge.yaml`)
- **`gns3-dnsmasq.service`**: DHCP/DNS on the bridge
  (`192.168.122.2` – `192.168.122.254`)
- **`gns3-bridge.service`**: iptables rules — DNS/DHCP allowed on the bridge,
  the bridge subnet is masqueraded to the outside world
- `net.ipv4.ip_forward=1` and `net.bridge.bridge-nf-call-iptables=0` (Docker
  loads `br_netfilter`, which would otherwise filter traffic between GNS3
  nodes)
- `default_nat_interface = gns3br0` in `/etc/gns3/gns3_server.conf`

The **Cloud** node is unaffected by all this: it binds to any host interface
you select in the topology.

## After the installation

```bash
systemctl status gns3                          # service should be active
curl -s http://localhost:3080/v3/version       # API version check
```

- Open the web UI on `http://<server IP>:3080`
- Default login: **admin / admin** — change it afterwards (web UI user
  management, or `PUT /v3/access/users/{user_id}` on the API)
- Firewall: allow `3080/tcp`; allow the console port range (typically
  `5000-10000/tcp`) for node consoles; with OpenVPN also `1194/udp` and
  `8003/tcp` for the client certificate download

### Installation summary

The script prints a summary table at the end (also printed on failure):

- `OK` — step completed
- `FAILED` — the step that interrupted the run (the `FAILED: error at ...
  line N` message above it shows where)
- `INSTALLED` — requirement already satisfied, nothing to do (e.g. websocat
  already present at the pinned version)
- `SKIPPED` — step not requested (e.g. OpenVPN without `--with-openvpn`)

## Differences from the GNS3 VM

| Topic | GNS3 VM | bare server install |
|---|---|---|
| libvirt | removed to avoid bridge conflicts | not installed; the script creates `gns3br0` directly via netplan |
| IOU (gns3-iou) | not shipped on 3.x | not installed |
| websocat | installed | installed; **only** used by the gns3-server MCP agent `console_exec` tool (web UI consoles do not need it) |
| PPA channel | `ppa-v3` | `ppa-v3` (`--custom-repository` to override) |
| KVM group | pre-created in the cloud image | created by the script if missing (resolute qemu packages do not create it) |

## Troubleshooting

- Service does not start: `journalctl -u gns3 -e`
- A step failed: fix the cause shown by the summary/`FAILED` line and run the
  script again
- Version detection fails: pass `--server-version` (and set `PIP_INDEX_URL`
  if PyPI is unreachable from your network)
- NAT node errors with `NAT interface gns3br0 is missing`: `netplan apply`
  failed during the run (a warning was printed) — apply it manually or
  reboot, then restart GNS3
