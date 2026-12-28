#!/bin/bash
#
# Copyright (C) 2026 GNS3 Technologies Inc.
#
# This program is free software: you can redistribute it and/or modify
# it under the terms of the GNU General Public License as published by
# the Free Software Foundation, either version 3 of the License, or
# (at your option) any later version.
#
# This program is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License
# along with this program.  If not, see <http://www.gnu.org/licenses/>.

#
# Install the GNS3 server on a bare Ubuntu server (non-VM install).
#
# This script implements the GNS3 VM install mechanism outside of the VM.
# It replaces scripts/remote-install.sh in the gns3-server repository
# (see https://github.com/GNS3/gns3-server/issues/3362):
#   - support packages (dynamips, vpcs, ubridge) come from the GNS3 PPA
#   - GNS3 >= 3.x: the server itself is installed with pip into
#     /home/gns3/.venv/gns3server-venv, exactly like on the GNS3 VM
#   - QEMU, Docker and the rest of the dependency set are installed explicitly
#
# The script is self-contained: all configuration files are generated inline
# and nothing is downloaded from this repository at run time. Download it
# from the branch matching your GNS3 series, e.g.:
#
#   curl -fsSL https://raw.githubusercontent.com/GNS3/gns3-vm/resolute-stable/scripts/remote-install.sh -o remote-install.sh
#   sudo -E bash remote-install.sh
#
# Use "sudo -E" if you need proxy variables from your environment. There is
# deliberately no Python version check: the pip dependency resolver reports
# a missing Python requirement by itself (see issue #3362).
#

function help {
  echo "Usage:" >&2
  echo "--server-version <x.y.z>: Install a specific gns3-server release from PyPI (default: latest stable 3.x)" >&2
  echo "--with-openvpn: Install OpenVPN" >&2
  echo "--custom-repository <repository>: Use a custom repository" >&2
  echo "--help: This help" >&2
}

function log {
  echo "=> [$(date '+%H:%M:%S')] $1" >&2
}

# Step tracking: every major step is timed and recorded so a summary table
# can be printed at the end of the installation (and on failure)
SUMMARY_STEPS=()
STEP_CURRENT=""
STEP_STARTED=0
INSTALL_STARTED=$SECONDS

function step_begin {
  if [ -n "$STEP_CURRENT" ]
  then
    step_end "OK"
  fi
  STEP_CURRENT="$1"
  STEP_STARTED=$SECONDS
  log "$1"
}

function step_end {
  if [ -n "$STEP_CURRENT" ]
  then
    SUMMARY_STEPS+=("$(printf '%-44s' "$STEP_CURRENT")|$1|$((SECONDS - STEP_STARTED))")
    STEP_CURRENT=""
  fi
}

function step_skip {
  SUMMARY_STEPS+=("$(printf '%-44s' "$1")|SKIPPED|0")
}

function print_summary {
  echo "" >&2
  echo "==================== Installation summary ====================" >&2
  for entry in "${SUMMARY_STEPS[@]}"
  do
    IFS='|' read -r name status seconds <<< "$entry"
    printf '  %s  %-10s %4ss\n' "$name" "$status" "$seconds" >&2
  done
  if [ -n "$STEP_CURRENT" ]
  then
    printf '  %-44s  %-10s %4ss\n' "$STEP_CURRENT" "FAILED" "$((SECONDS - STEP_STARTED))" >&2
  fi
  printf '  %-44s  %-10s %4ss\n' "Total elapsed" "" "$((SECONDS - INSTALL_STARTED))" >&2
  echo "==============================================================" >&2
}

# Exit immediately if a command exits with a non-zero status.
set -e
# Make failures self-explanatory: report where the script died
trap 'echo "=> [$(date +%H:%M:%S)] FAILED: error at $0 line $LINENO, see the last command output above" >&2; print_summary' ERR

# Read the options
USE_VPN=0
CUSTOM_REPOSITORY=""
SERVER_RELEASE=""

TEMP=`getopt -o h --long server-version:,with-openvpn,custom-repository:,help -n 'remote-install.sh' -- "$@"`
if [ $? != 0 ]
then
  help
  exit 1
fi
eval set -- "$TEMP"

# extract options and their arguments into variables.
while true ; do
    case "$1" in
        --server-version)
          SERVER_RELEASE="$2"
          shift 2
          ;;
        --with-openvpn)
          USE_VPN=1
          shift
          ;;
        --custom-repository)
          CUSTOM_REPOSITORY="$2"
          shift 2
          ;;
        -h|--help)
          help
          exit 1
          ;;
        --) shift ; break ;;
        *) echo "Internal error! $1" ; exit 1 ;;
    esac
done

if [ "$EUID" -ne 0 ]
then
  echo "This script must be run as root"
  exit 1
fi

# The GNS3 PPAs only publish Ubuntu packages
OS_ID="$(grep -E '^ID=' /etc/os-release | cut -d= -f2 | tr -d '"')"
if [ "$OS_ID" != "ubuntu" ]
then
  echo "This script can only be run on Ubuntu"
  exit 1
fi

UBUNTU_CODENAME="$(. /etc/os-release && echo "${UBUNTU_CODENAME:-$VERSION_CODENAME}")"

# Install the latest stable GNS3 3.x release on PyPI (pre-releases such as
# the 3.1 alphas are filtered out): bump when creating a new series branch
# (master + {series}-{stable,unstable})
GNS3_SERIES="3"
PYPI_GNS3SERVER_JSON_URL="https://pypi.org/pypi/gns3-server/json"

# websocat (used by the gns3-server MCP agent console_exec tool; not
# packaged in Ubuntu): downloaded from the upstream GitHub releases
WEBSOCAT_VERSION="1.14.1"

export DEBIAN_FRONTEND="noninteractive"

#############################################
## Connectivity pre-flight checks ##
#############################################

# Fail early with actionable hints instead of dying deep inside a later step

step_begin "Pre-flight connectivity checks"
PIP_INDEX="${PIP_INDEX_URL:-https://pypi.org/simple}"
log "Checking that the pip index ${PIP_INDEX} is reachable"
if ! curl -fsSL --connect-timeout 10 --max-time 15 "${PIP_INDEX}" -o /dev/null
then
  log "WARNING: pip index ${PIP_INDEX} is not reachable"
  log "WARNING: export PIP_INDEX_URL to a reachable mirror, e.g. https://pypi.tuna.tsinghua.edu.cn/simple"
fi

log "Checking that github.com is reachable (needed for websocat)"
if curl -fsSL --connect-timeout 10 --max-time 15 "https://github.com" -o /dev/null
then
  log "github.com is reachable"
else
  log "WARNING: github.com is not reachable"
  log "WARNING: the websocat download will fail unless websocat ${WEBSOCAT_VERSION} is already installed in /usr/local/bin"
  log "WARNING: you can pre-place the websocat binary or set WEBSOCAT_URL_OVERRIDE to a reachable URL"
fi
step_end "OK"

log "Updating system packages, installing curl and ca-certificates"
apt-get update
apt-get install -y ca-certificates curl

log "Upgrading system packages"
apt-get upgrade --yes -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold"

ARCH="$(dpkg --print-architecture)"
if [ "$ARCH" == "arm64" ]
then
  log "Enabling the amd64 architecture for IOU support"
  dpkg --add-architecture amd64
  # The ports repository used on arm64 does not carry amd64 packages:
  # add the main archive for amd64, required for libc6:amd64 (IOU support),
  # same as the GNS3 VM (config/install.sh)
  tee /etc/apt/sources.list.d/ubuntu-amd64.sources <<EOF
Types: deb
URIs: http://archive.ubuntu.com/ubuntu
Suites: ${UBUNTU_CODENAME} ${UBUNTU_CODENAME}-updates ${UBUNTU_CODENAME}-backports
Components: main restricted universe multiverse
Architectures: amd64
Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg

Types: deb
URIs: http://security.ubuntu.com/ubuntu/
Suites: ${UBUNTU_CODENAME}-security
Components: main restricted universe multiverse
Architectures: amd64
Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg
EOF
fi

# /etc/apt/keyrings does not exist on all Ubuntu releases
install -m 0755 -d /etc/apt/keyrings

###########################################
## GNS3 PPA (support packages) ##
###########################################

step_begin "GNS3 PPA setup"

if [ -n "$CUSTOM_REPOSITORY" ]
then
  GNS3_PPA_URI="$CUSTOM_REPOSITORY"
else
  GNS3_PPA_URI="https://ppa.launchpadcontent.net/gns3/ppa-v3/ubuntu"
fi

# Fail early with a clear message if the PPA does not publish this Ubuntu release
log "Checking that the GNS3 repository publishes packages for Ubuntu $UBUNTU_CODENAME"
if ! curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 30 "${GNS3_PPA_URI}/dists/${UBUNTU_CODENAME}/Release" > /dev/null 2>&1
then
  echo "The GNS3 repository (${GNS3_PPA_URI}) does not publish packages for Ubuntu ${UBUNTU_CODENAME}" >&2
  exit 1
fi

# Add the GNS3 PPA official GPG key
if [ ! -f "/etc/apt/keyrings/gns3-ppa.asc" ]
then
  log "Adding the GNS3 PPA GPG key"
  curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 30 'https://keyserver.ubuntu.com/pks/lookup?op=get&search=0xB83AAABFFBD82D21B543C8EA86C22C2EC6A24D7F' -o /etc/apt/keyrings/gns3-ppa.asc
  chmod a+r /etc/apt/keyrings/gns3-ppa.asc
fi

tee /etc/apt/sources.list.d/gns3-ppa.sources <<EOF
Types: deb
URIs: ${GNS3_PPA_URI}
Suites: ${UBUNTU_CODENAME}
Components: main
Architectures: ${ARCH}
Signed-By: /etc/apt/keyrings/gns3-ppa.asc
EOF
step_end "OK"

############################
## Docker repository ##
############################

step_begin "Docker repository setup"

if [ ! -f "/etc/apt/keyrings/docker.asc" ]
then
  log "Adding the Docker repository GPG key"
  curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 30 https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc
fi

tee /etc/apt/sources.list.d/docker.sources <<EOF
Types: deb
URIs: https://download.docker.com/linux/ubuntu
Suites: ${UBUNTU_CODENAME}
Components: stable
Architectures: ${ARCH}
Signed-By: /etc/apt/keyrings/docker.asc
EOF
step_end "OK"

apt-get update

step_begin "GNS3 user and /opt/gns3 directories"
if ! id gns3 > /dev/null 2>&1
then
  useradd -m -d /home/gns3 -s /bin/bash gns3
fi
mkdir -p /opt/gns3/images /opt/gns3/projects /opt/gns3/appliances /opt/gns3/configs
step_end "OK"

step_begin "Installing the GNS3 server dependencies"
# Python (the server runs from a virtualenv on GNS3 3.x), QEMU and UEFI
# firmware, support packages from the GNS3 PPA, and the tools required by
# the server: genisoimage/mtools/e2fsprogs for config extraction,
# tigervnc for Docker VNC consoles, tshark/wireshark-common for packet capture
apt-get install -y \
  python3 python3-venv python3-pip \
  sqlite3 \
  qemu-system-x86 qemu-system-arm qemu-utils cpulimit swtpm \
  ovmf qemu-efi-aarch64 \
  dynamips vpcs ubridge \
  dnsmasq-base iptables \
  mtools genisoimage e2fsprogs \
  tigervnc-standalone-server \
  tshark wireshark-common

if [ "$ARCH" == "arm64" ]
then
  # Qemu user emulation with binfmt_misc for IOU support on arm64
  apt-get install -y binfmt-support qemu-user qemu-user-binfmt
  apt-get install -y libc6:amd64
fi
step_end "OK"

####################
## Docker support ##
####################

step_begin "Docker"
apt-get install -y docker-ce docker-ce-cli containerd.io
usermod -aG docker gns3
step_end "OK"

##########################################
## GNS3 NAT bridge (NAT node support) ##
##########################################

# The NAT node requires a dedicated interface. Same as on the GNS3 VM: the
# gns3br0 bridge (192.168.122.1/24) with its own dnsmasq DHCP server and
# iptables masquerading rules. libvirt is deliberately not used: the GNS3 VM
# removes it to avoid conflicts with this bridge (config/install.sh).

step_begin "GNS3 NAT bridge (gns3br0)"

# /etc/gns3 may not exist yet on a fresh install: the server configuration
# step that creates it runs later in this script (same as the GNS3 VM,
# config/install.sh: "mkdir -p /etc/gns3" before installing the bridge files)
install -d -m 700 /etc/gns3

# Bridge parameters (same as the GNS3 VM, config/gns3-bridge.conf)
cat <<'EOF' > /etc/gns3/gns3-bridge.conf
BRIDGE_NAME="gns3br0"
BRIDGE_IP="192.168.122.1/24"
BRIDGE_SUBNET="192.168.122.0/24"
BRIDGE_DHCP_RANGE="192.168.122.2,192.168.122.254,255.255.255.0"
EOF
chmod 600 /etc/gns3/gns3-bridge.conf
chown root:root /etc/gns3/gns3-bridge.conf

# Create the bridge with netplan (same as the GNS3 VM,
# config/gns3vm_bridge_netcfg.yaml). Existing interfaces are untouched.
mkdir -p /etc/netplan
cat <<'EOF' > /etc/netplan/60-gns3-nat-bridge.yaml
network:
  version: 2
  renderer: networkd
  bridges:
    gns3br0:
      dhcp4: no
      addresses:
        - 192.168.122.1/24
      parameters:
        stp: false
        forward-delay: 0
EOF
chmod 600 /etc/netplan/60-gns3-nat-bridge.yaml
chown root:root /etc/netplan/60-gns3-nat-bridge.yaml
log "Applying netplan to create the gns3br0 bridge"
netplan apply || log "Warning: netplan apply failed, the gns3br0 bridge will be created at the next reboot"

# Isolated DNS/DHCP server for the NAT bridge (same as the GNS3 VM,
# config/gns3-dnsmasq.conf + gns3-dnsmasq.service)
install -d -m 755 /var/lib/misc
cat <<'EOF' > /etc/gns3/gns3-dnsmasq.conf
strict-order
user=gns3
except-interface=lo
bind-dynamic
interface=gns3br0
dhcp-range=192.168.122.2,192.168.122.254,255.255.255.0
dhcp-no-override
dhcp-authoritative
dhcp-lease-max=253
dhcp-leasefile=/var/lib/misc/gns3-dnsmasq.leases
EOF
chmod 600 /etc/gns3/gns3-dnsmasq.conf
chown root:root /etc/gns3/gns3-dnsmasq.conf

# Prevent a system-wide dnsmasq (if installed) from colliding with
# gns3-dnsmasq (same as the GNS3 VM, apply-gns3-bridge-config.sh)
if [ -d /etc/dnsmasq.d ]
then
  cat <<'EOF' > /etc/dnsmasq.d/gns3
bind-interfaces
except-interface=gns3br0
EOF
fi

cat <<'EOF' > /etc/systemd/system/gns3-dnsmasq.service
[Unit]
Description=Isolated DNS/DHCP server for GNS3 NAT Bridge
After=network.target

[Service]
Type=forking
ExecStart=/usr/sbin/dnsmasq --conf-file=/etc/gns3/gns3-dnsmasq.conf
ExecReload=/bin/kill -HUP $MAINPID
Restart=on-failure

[Install]
WantedBy=multi-user.target
EOF
chmod 755 /etc/systemd/system/gns3-dnsmasq.service
chown root:root /etc/systemd/system/gns3-dnsmasq.service

# iptables rules for the NAT bridge: DNS/DHCP allowed on the bridge, bridge
# subnet reaches the outside world with masquerading (same as the GNS3 VM,
# config/gns3-bridge.sh + gns3-bridge.service)
cat <<'EOF' > /usr/local/bin/gns3-bridge
#!/usr/bin/env bash
set -e

# Source central config if not already exported by systemd
[ -f /etc/gns3/gns3-bridge.conf ] && source /etc/gns3/gns3-bridge.conf

BRIDGE="${BRIDGE_NAME:-gns3br0}"
SUBNET="${BRIDGE_SUBNET:-192.168.122.0/24}"

case "$1" in
  start)
    iptables -N GNS3_IN
    iptables -N GNS3_OUT
    iptables -N GNS3_FWX
    iptables -N GNS3_FWI
    iptables -N GNS3_FWO
    iptables -t nat -N GNS3_PRT

    iptables -A INPUT -j GNS3_IN
    iptables -A OUTPUT -j GNS3_OUT
    iptables -A FORWARD -j GNS3_FWX
    iptables -A FORWARD -j GNS3_FWI
    iptables -A FORWARD -j GNS3_FWO
    iptables -t nat -A POSTROUTING -j GNS3_PRT

    # GNS3_IN: Allow inbound DNS (53) and DHCP server (67) requests on the bridge
    iptables -A GNS3_IN -i "$BRIDGE" -p udp --dport 53 -j ACCEPT
    iptables -A GNS3_IN -i "$BRIDGE" -p tcp --dport 53 -j ACCEPT
    iptables -A GNS3_IN -i "$BRIDGE" -p udp --dport 67 -j ACCEPT
    iptables -A GNS3_IN -i "$BRIDGE" -p tcp --dport 67 -j ACCEPT

    # GNS3_OUT: Allow outbound DNS (53) and DHCP client (68) responses from the host
    iptables -A GNS3_OUT -o "$BRIDGE" -p udp --dport 53 -j ACCEPT
    iptables -A GNS3_OUT -o "$BRIDGE" -p tcp --dport 53 -j ACCEPT
    iptables -A GNS3_OUT -o "$BRIDGE" -p udp --dport 68 -j ACCEPT
    iptables -A GNS3_OUT -o "$BRIDGE" -p tcp --dport 68 -j ACCEPT

    # GNS3_FWX: Allow intra-bridge communication (VM to VM on the same bridge)
    iptables -A GNS3_FWX -i "$BRIDGE" -o "$BRIDGE" -j ACCEPT

    # GNS3_FWI: Allow incoming traffic back to the subnet ONLY if established/related
    iptables -A GNS3_FWI -d "$SUBNET" -o "$BRIDGE" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
    iptables -A GNS3_FWI -o "$BRIDGE" -j REJECT --reject-with icmp-port-unreachable

    # GNS3_FWO: Allow outbound traffic originating from the bridge subnet
    iptables -A GNS3_FWO -s "$SUBNET" -i "$BRIDGE" -j ACCEPT
    iptables -A GNS3_FWO -i "$BRIDGE" -j REJECT --reject-with icmp-port-unreachable

    # GNS3_PRT: Outbound masquerading
    iptables -t nat -A GNS3_PRT -s "$SUBNET" -d 224.0.0.0/24 -j RETURN
    iptables -t nat -A GNS3_PRT -s "$SUBNET" -d 255.255.255.255/32 -j RETURN
    iptables -t nat -A GNS3_PRT -s "$SUBNET" -p tcp ! -d "$SUBNET" -j MASQUERADE --to-ports 1024-65535
    iptables -t nat -A GNS3_PRT -s "$SUBNET" -p udp ! -d "$SUBNET" -j MASQUERADE --to-ports 1024-65535
    iptables -t nat -A GNS3_PRT -s "$SUBNET" ! -d "$SUBNET" -j MASQUERADE
    ;;

  stop)
    iptables -D INPUT -j GNS3_IN || true
    iptables -D OUTPUT -j GNS3_OUT || true
    iptables -D FORWARD -j GNS3_FWX || true
    iptables -D FORWARD -j GNS3_FWI || true
    iptables -D FORWARD -j GNS3_FWO || true
    iptables -t nat -D POSTROUTING -j GNS3_PRT || true

    iptables -F GNS3_IN || true
    iptables -F GNS3_OUT || true
    iptables -F GNS3_FWX || true
    iptables -F GNS3_FWI || true
    iptables -F GNS3_FWO || true
    iptables -t nat -F GNS3_PRT || true

    iptables -X GNS3_IN || true
    iptables -X GNS3_OUT || true
    iptables -X GNS3_FWX || true
    iptables -X GNS3_FWI || true
    iptables -X GNS3_FWO || true
    iptables -t nat -X GNS3_PRT || true
    ;;

  *)
    echo "Usage: $0 {start|stop}"
    exit 1
    ;;
esac
EOF
chmod 755 /usr/local/bin/gns3-bridge
chown root:root /usr/local/bin/gns3-bridge

cat <<'EOF' > /etc/systemd/system/gns3-bridge.service
[Unit]
Description=GNS3 NAT bridge service
After=network.target

[Service]
Type=oneshot
RemainAfterExit=yes
EnvironmentFile=/etc/gns3/gns3-bridge.conf
ExecStart=/usr/local/bin/gns3-bridge start
ExecStop=/usr/local/bin/gns3-bridge stop

[Install]
WantedBy=multi-user.target
EOF
chmod 755 /etc/systemd/system/gns3-bridge.service
chown root:root /etc/systemd/system/gns3-bridge.service

# Enable IP forwarding permanently for the NAT bridge (same as the GNS3 VM,
# config/40-ip-forwarding.conf)
cat <<'EOF' > /etc/sysctl.d/40-ip-forwarding.conf
# 40-ip-forwarding.conf - Enable IP forwarding permanently for the GNS3 NAT bridge to communicate with the host and the internet
# Installed to /etc/sysctl.d/40-ip-forwarding.conf
#

# Enable packet forwarding for IPv4
net.ipv4.ip_forward=1
# Enable packet forwarding for IPv6
net.ipv6.conf.all.forwarding=1
EOF
chmod 644 /etc/sysctl.d/40-ip-forwarding.conf
chown root:root /etc/sysctl.d/40-ip-forwarding.conf
sysctl -p /etc/sysctl.d/40-ip-forwarding.conf > /dev/null || true

# Disable iptables filtering of bridged traffic: when br_netfilter is loaded
# (e.g. by Docker) traffic between GNS3 nodes on the bridge would otherwise
# hit the host firewall rules (same as the GNS3 VM, config/99-gns3-bridge.conf)
cat <<'EOF' > /etc/sysctl.d/99-gns3-bridge.conf
# 99-gns3-bridge.conf - Disable iptables filtering of bridged traffic
# Installed to /etc/sysctl.d/99-gns3-bridge.conf
#
# Without this, traffic on GNS3 bridges (e.g. the Cloud node) is passed to
# the host's iptables/nftables rules when the br_netfilter module is loaded
# (e.g. by Docker), which can drop or mangle traffic between GNS3 nodes.
net.bridge.bridge-nf-call-iptables = 0
net.bridge.bridge-nf-call-ip6tables = 0
net.bridge.bridge-nf-call-arptables = 0
EOF
chmod 644 /etc/sysctl.d/99-gns3-bridge.conf
chown root:root /etc/sysctl.d/99-gns3-bridge.conf
sysctl -p /etc/sysctl.d/99-gns3-bridge.conf > /dev/null 2>&1 || true

log "Enabling and starting the NAT bridge services (gns3-bridge, gns3-dnsmasq)"
systemctl daemon-reload
systemctl enable gns3-bridge
systemctl enable gns3-dnsmasq
systemctl start gns3-bridge
systemctl start gns3-dnsmasq
step_end "OK"

##################
## Qemu support ##
##################

step_begin "QEMU / KVM support"

# Add GNS3 to the kvm group. Unlike the GNS3 VM cloud image, a bare server
# does not always have the kvm group (the resolute qemu packages do not
# create it)
getent group kvm > /dev/null || groupadd --system kvm
usermod -aG kvm gns3

# Configure KVM options (same as the GNS3 VM, see https://github.com/GNS3/gns3-vm/issues/128)
cat <<'EOF' > /etc/modprobe.d/kvm.conf
# Disable halt polling to reduce host CPU usage with some appliances.
# Ignore guest accesses to unsupported MSRs and suppress logging for them.
options kvm halt_poll_ns=0 ignore_msrs=Y report_ignored_msrs=N
EOF

# Setup KVM permissions
cat <<'EOF' > /lib/udev/rules.d/60-qemu-system-common.rules
KERNEL=="kvm", GROUP="kvm", MODE="0660"
EOF
chmod 644 /lib/udev/rules.d/60-qemu-system-common.rules
chown root:root /lib/udev/rules.d/60-qemu-system-common.rules

# Additional permissions for swtpm in AppArmor: GNS3 projects may be located
# outside of the default swtpm paths
if [ -f /etc/apparmor.d/local/usr.bin.swtpm ]
then
  echo "owner /opt/gns3/** rwk," > /etc/apparmor.d/local/usr.bin.swtpm
  chown root:root /etc/apparmor.d/local/usr.bin.swtpm
  chmod 644 /etc/apparmor.d/local/usr.bin.swtpm
  service apparmor restart > /dev/null 2>&1 || true
fi
step_end "OK"

########################################
## XRd (containerized IOS XR) support ##
########################################

step_begin "XRd (IOS XR) system tuning"

cat <<'EOF' > /etc/sysctl.d/99-gns3-xrd.conf
# 99-gns3-xrd.conf - System requirements for Cisco XRd (containerized IOS XR)
# Required by XRd, GNS3 checks these on connection and warns if below:
fs.inotify.max_user_instances = 64000
fs.inotify.max_user_watches = 1048576
fs.file-max = 9223372036854775807

# Optional, recommended by Cisco xrdocs (XR internal socket buffers,
# only noticeable with heavy control-plane session scale):
net.core.rmem_default = 67108864
net.core.wmem_default = 67108864
net.core.rmem_max = 67108864
net.core.wmem_max = 67108864
net.core.netdev_max_backlog = 300000
net.core.optmem_max = 67108864
net.ipv4.udp_mem = 186564 248755 373128
EOF
chmod 644 /etc/sysctl.d/99-gns3-xrd.conf
chown root:root /etc/sysctl.d/99-gns3-xrd.conf
sysctl -p /etc/sysctl.d/99-gns3-xrd.conf > /dev/null || true

# Load the FUSE kernel module at boot (required by XRd, /dev/fuse)
mkdir -p /etc/modules-load.d
cat <<'EOF' > /etc/modules-load.d/fuse.conf
# Load the FUSE kernel module at boot.
# Required by XRd (/dev/fuse is passed into the container).
fuse
EOF
chmod 644 /etc/modules-load.d/fuse.conf
chown root:root /etc/modules-load.d/fuse.conf
modprobe fuse || true
step_end "OK"

step_begin "System tuning (qlen, ubridge group)"

# System tuning for IOU support (same as the GNS3 VM)
cat <<'EOF' > /etc/sysctl.d/50-qlen_gns3.conf
# /etc/sysctl.d/50-qlen_gns3.conf - Fix for IOU AMDP2_FE-6-EXCESSCOLL
# https://github.com/GNS3/gns3-gui/issues/1747
net.unix.max_dgram_qlen=200000
EOF
chmod 644 /etc/sysctl.d/50-qlen_gns3.conf
chown root:root /etc/sysctl.d/50-qlen_gns3.conf
sysctl -p /etc/sysctl.d/50-qlen_gns3.conf > /dev/null || true

# Add GNS3 to the ubridge group (create the group if missing, same guard as kvm)
getent group ubridge > /dev/null || groupadd --system ubridge
usermod -aG ubridge gns3
step_end "OK"

####################################
## GNS3 server installation ##
####################################

step_begin "gns3-server install (pip)"

# Install jq to query the PyPI metadata
apt-get install -y jq

if [ -z "$SERVER_RELEASE" ]
then
  log "Detecting the latest stable GNS3 ${GNS3_SERIES} release on PyPI"
  SERVER_RELEASE=$(curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 30 "$PYPI_GNS3SERVER_JSON_URL" | jq -r '.releases | keys | .[]' | grep -E "^${GNS3_SERIES//./\\.}" | grep -v '[abrd]' | sort -V | tail -n 1) || true
  if [ -z "$SERVER_RELEASE" ]
  then
    echo "Could not detect the latest stable GNS3 ${GNS3_SERIES} release on PyPI, use --server-version to force one" >&2
    exit 1
  fi
fi

# Create the virtual environment for gns3server (same path as on the GNS3 VM)
if [ ! -d "/home/gns3/.venv/gns3server-venv" ]
then
  python3 -m venv /home/gns3/.venv/gns3server-venv
fi

source /home/gns3/.venv/gns3server-venv/bin/activate

if [ -n "$HTTP_PROXY" ] || [ -n "$HTTPS_PROXY" ]
then
  PIP_PROXY="--proxy ${HTTP_PROXY:-${HTTPS_PROXY}}"
else
  PIP_PROXY=""
fi

log "Installing gns3-server ${SERVER_RELEASE} from PyPI"
python3 -m pip install --upgrade $PIP_PROXY pip wheel setuptools
# [ai-features] is available on all recent releases, fall back to the base
# package if the extra does not exist for the requested version
python3 -m pip install $PIP_PROXY "gns3-server[ai-features]==${SERVER_RELEASE}" || \
  python3 -m pip install $PIP_PROXY "gns3-server==${SERVER_RELEASE}"
chown -R gns3:gns3 /home/gns3/.venv
step_end "OK"

# Install websocat (not packaged in Ubuntu): use the upstream static musl
# binary from GitHub releases (same as the GNS3 VM). It is only used by the
# gns3-server MCP agent console_exec tool: skip the download when a matching
# version is already installed, and allow overriding the download URL
case "$ARCH" in
  amd64)
    WEBSOCAT_TARGET="x86_64-unknown-linux-musl"
    WEBSOCAT_SHA256="66f8dd3a0394761556339117f8bb5123bddefd44e087af2a72ec22b0bd08d514"
    ;;
  arm64)
    WEBSOCAT_TARGET="aarch64-unknown-linux-musl"
    WEBSOCAT_SHA256="711a69576a2ff473fb01a90ffafb571c2ed019e55479d7ae71b12c2eadeb7011"
    ;;
  *)
    echo "Unsupported architecture for websocat: $ARCH" >&2
    exit 1
    ;;
esac

step_begin "websocat ${WEBSOCAT_VERSION}"
if [ -x /usr/local/bin/websocat ] && /usr/local/bin/websocat --version 2>/dev/null | grep -q "^websocat ${WEBSOCAT_VERSION}$"
then
  log "websocat ${WEBSOCAT_VERSION} is already installed, skipping the download"
  step_end "INSTALLED"
else
  log "Installing websocat ${WEBSOCAT_VERSION} (${WEBSOCAT_TARGET})"
  WEBSOCAT_URL="${WEBSOCAT_URL_OVERRIDE:-https://github.com/vi/websocat/releases/download/v${WEBSOCAT_VERSION}/websocat.${WEBSOCAT_TARGET}}"
  WEBSOCAT_TMP="$(mktemp)"
  trap 'rm -f "${WEBSOCAT_TMP}"' EXIT
  curl -fSL --retry 3 --retry-delay 2 --connect-timeout 30 "${WEBSOCAT_URL}" -o "${WEBSOCAT_TMP}"
  echo "${WEBSOCAT_SHA256}  ${WEBSOCAT_TMP}" | sha256sum -c -
  install -m 0755 -o root -g root "${WEBSOCAT_TMP}" /usr/local/bin/websocat
  rm -f "${WEBSOCAT_TMP}"
  trap - EXIT
  step_end "OK"
fi

##########################################
## GNS3 server configuration ##
##########################################

step_begin "GNS3 server configuration"
mkdir -p /etc/gns3
cat <<'EOFC' > /etc/gns3/gns3_server.conf
[Server]
host = 0.0.0.0
port = 3080
images_path = /opt/gns3/images
projects_path = /opt/gns3/projects
appliances_path = /opt/gns3/appliances
configs_path = /opt/gns3/configs
report_errors = True
default_nat_interface = gns3br0

[Qemu]
enable_hardware_acceleration = True
require_hardware_acceleration = True
EOFC

chown -R gns3:gns3 /etc/gns3
chmod -R 700 /etc/gns3
# Keep the NAT bridge configuration files root-owned and private
# (same as the GNS3 VM, config/install.sh): the blanket chmod above
# would otherwise make them gns3:gns3 700
chown root:root /etc/gns3/gns3-bridge.conf /etc/gns3/gns3-dnsmasq.conf
chmod 600 /etc/gns3/gns3-bridge.conf /etc/gns3/gns3-dnsmasq.conf
chown -R gns3:gns3 /opt/gns3
step_end "OK"

##########################################
## GNS3 systemd service ##
##########################################

step_begin "GNS3 systemd service"
# Same service definition as on the GNS3 VM (config/gns3.service):
# the server runs from the virtual environment
cat <<'EOFI' > /lib/systemd/system/gns3.service
[Unit]
Description=GNS3 server
After=network-online.target
Wants=network-online.target
Conflicts=shutdown.target

[Service]
User=gns3
Group=gns3
AmbientCapabilities=CAP_NET_BIND_SERVICE
WorkingDirectory=/home/gns3
Environment="PATH=/home/gns3/.venv/gns3server-venv/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
ExecStartPre=+/bin/mkdir -p /var/log/gns3 /var/run/gns3
ExecStartPre=+/bin/chown -R gns3:gns3 /var/log/gns3 /var/run/gns3
ExecStart=/home/gns3/.venv/gns3server-venv/bin/gns3server --log /var/log/gns3/gns3.log --logcompression --config /etc/gns3/gns3_server.conf
MemoryKSM=yes
ExecReload=+/bin/kill -s HUP $MAINPID
Restart=on-failure
RestartSec=5
LimitNOFILE=16384

[Install]
WantedBy=multi-user.target
EOFI

chmod 755 /lib/systemd/system/gns3.service
chown root:root /lib/systemd/system/gns3.service
systemctl daemon-reload

log "Starting the GNS3 service"
systemctl enable gns3
systemctl start gns3
step_end "OK"

log "GNS3 server $SERVER_RELEASE has been installed with success"
log "Open the GNS3 web UI on http://<this server IP>:3080 (default login: admin/admin)"
log "Change the default admin password afterwards (e.g. via the web UI or PUT /v3/access/users/{user_id} on the API)"
log "The NAT node connects through the gns3br0 bridge (192.168.122.1/24, DHCP and masquerading included)"

if [ $USE_VPN == 1 ]
then
  step_begin "OpenVPN support"

  log "Changing the GNS3 server configuration to listen on VPN interface"
  sed -i 's/host = 0.0.0.0/host = 172.16.253.1/' /etc/gns3/gns3_server.conf

  log "Installing the OpenVPN packages"
  apt-get install -y openvpn uuid dnsutils nginx-light

  MY_IP_ADDR=$(dig @ns1.google.com -t txt o-o.myaddr.l.google.com +short -4 | sed 's/"//g')

  log "IP detected: $MY_IP_ADDR"

  UUID=$(uuid)

  HOSTNAME=$(hostname)

  log "Updating motd"

  cat <<EOFMOTD > /etc/update-motd.d/70-openvpn
#!/bin/sh
echo ""
echo "_______________________________________________________________________________________________"
echo "Download the VPN configuration here:"
echo "http://$MY_IP_ADDR:8003/$UUID/$HOSTNAME.ovpn"
echo ""
echo "And add it to your openvpn client."
echo ""
echo "apt remove nginx-light to disable the HTTP server."
echo "And remove this file with rm /etc/update-motd.d/70-openvpn"
EOFMOTD
  chmod 755 /etc/update-motd.d/70-openvpn

  mkdir -p /etc/openvpn/

  [ -d /dev/net ] || mkdir -p /dev/net
  [ -c /dev/net/tun ] || mknod /dev/net/tun c 10 200

  log "Creating OpenVPN keys"

  [ -f /etc/openvpn/dh.pem ] || openssl dhparam -out /etc/openvpn/dh.pem 2048
  [ -f /etc/openvpn/key.pem ] || openssl genrsa -out /etc/openvpn/key.pem 2048
  chmod 600 /etc/openvpn/key.pem
  [ -f /etc/openvpn/csr.pem ] || openssl req -new -key /etc/openvpn/key.pem -out /etc/openvpn/csr.pem -subj /CN=OpenVPN/
  [ -f /etc/openvpn/cert.pem ] || openssl x509 -req -in /etc/openvpn/csr.pem -out /etc/openvpn/cert.pem -signkey /etc/openvpn/key.pem -days 24855

  log "Creating OpenVPN client configuration"
  cat <<EOFCLIENT > /root/client.ovpn
client
nobind
comp-lzo
dev tun
<key>
$(cat /etc/openvpn/key.pem)
</key>
<cert>
$(cat /etc/openvpn/cert.pem)
</cert>
<ca>
$(cat /etc/openvpn/cert.pem)
</ca>
<dh>
$(cat /etc/openvpn/dh.pem)
</dh>
<connection>
remote $MY_IP_ADDR 1194 udp
</connection>
EOFCLIENT

  cat <<EOFUDP > /etc/openvpn/udp1194.conf
server 172.16.253.0 255.255.255.0
verb 3
duplicate-cn
comp-lzo
key key.pem
ca cert.pem
cert cert.pem
dh dh.pem
keepalive 10 60
persist-key
persist-tun
proto udp
port 1194
dev tun1194
status openvpn-status-1194.log
log-append /var/log/openvpn-udp1194.log
EOFUDP

  log "Setting up an HTTP server for serving client certificate"
  mkdir -p /usr/share/nginx/openvpn/$UUID
  cp /root/client.ovpn /usr/share/nginx/openvpn/$UUID/$HOSTNAME.ovpn
  touch /usr/share/nginx/openvpn/$UUID/index.html
  touch /usr/share/nginx/openvpn/index.html

  cat <<EOFNGINX > /etc/nginx/sites-available/openvpn
server {
    listen 8003;
    root /usr/share/nginx/openvpn;
}
EOFNGINX

  [ -f /etc/nginx/sites-enabled/openvpn ] || ln -s /etc/nginx/sites-available/openvpn /etc/nginx/sites-enabled/
  service nginx stop > /dev/null 2>&1 || true
  service nginx start

  log "Restarting OpenVPN and GNS3"

  set +e
  service openvpn stop
  service openvpn start
  service gns3 stop
  service gns3 start
  set -e

  log "Please download http://$MY_IP_ADDR:8003/$UUID/$HOSTNAME.ovpn to setup your OpenVPN client after rebooting the server"
  step_end "OK"
fi

if [ $USE_VPN == 0 ]
then
  step_skip "OpenVPN support"
fi

print_summary
