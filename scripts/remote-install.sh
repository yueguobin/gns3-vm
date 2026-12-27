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
#   - support packages (dynamips, vpcs, ubridge, gns3-iou) come from the GNS3 PPA
#   - GNS3 >= 3.x: the server itself is installed with pip into
#     /home/gns3/.venv/gns3server-venv, exactly like on the GNS3 VM
#   - GNS3 2.2.x (--version 2.2): the server is installed as deb packages from
#     the v2 PPA, for users not ready to migrate to 3.x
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
  echo "--version <2.2|3>: Install GNS3 2.2.x from the v2 PPA (default: 3, installed with pip)" >&2
  echo "--server-version <x.y.z>: Install a specific gns3-server release from PyPI (GNS3 3.x only)" >&2
  echo "--with-openvpn: Install OpenVPN" >&2
  echo "--with-iou: Install IOU support" >&2
  echo "--with-i386-repository: Add the i386 repositories required by IOU i386 images. This is not needed for recent x86_64 IOU images." >&2
  echo "--without-kvm: Disable KVM, required if system do not support it (limitation in some hypervisors and cloud providers). Warning: only disable KVM if strictly necessary as this will degrade performance" >&2
  echo "--without-system-upgrade: Do not upgrade the system" >&2
  echo "--unstable: Use the GNS3 unstable repository" >&2
  echo "--custom-repository <repository>: Use a custom repository" >&2
  echo "--help: This help" >&2
}

function log {
  echo "=> $1" >&2
}

# Exit immediately if a command exits with a non-zero status.
set -e

# Default: install GNS3 3.x
GNS3_VERSION="3"

# Read the options
USE_VPN=0
USE_IOU=0
I386_REPO=0
DISABLE_KVM=0
NO_SYSTEM_UPGRADE=0
UNSTABLE=0
CUSTOM_REPOSITORY=""
SERVER_RELEASE=""

TEMP=`getopt -o h --long version:,server-version:,with-openvpn,with-iou,with-i386-repository,without-kvm,without-system-upgrade,unstable,custom-repository:,help -n 'remote-install.sh' -- "$@"`
if [ $? != 0 ]
then
  help
  exit 1
fi
eval set -- "$TEMP"

# extract options and their arguments into variables.
while true ; do
    case "$1" in
        --version)
          GNS3_VERSION="$2"
          shift 2
          ;;
        --server-version)
          SERVER_RELEASE="$2"
          shift 2
          ;;
        --with-openvpn)
          USE_VPN=1
          shift
          ;;
        --with-iou)
          USE_IOU=1
          shift
          ;;
        --with-i386-repository)
          I386_REPO=1
          shift
          ;;
        --without-kvm)
          DISABLE_KVM=1
          shift
          ;;
        --without-system-upgrade)
          NO_SYSTEM_UPGRADE=1
          shift
          ;;
        --unstable)
          UNSTABLE=1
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

if [ "$GNS3_VERSION" != "2.2" ] && [ "$GNS3_VERSION" != "3" ]
then
  echo "Unsupported GNS3 version: $GNS3_VERSION (supported: 2.2, 3)"
  exit 1
fi

if [ -n "$SERVER_RELEASE" ] && [ "$GNS3_VERSION" == "2.2" ]
then
  echo "--server-version can only be used with GNS3 3.x"
  exit 1
fi

export DEBIAN_FRONTEND="noninteractive"

log "Updating system packages, installing curl and ca-certificates"
apt-get update
apt-get install -y ca-certificates curl

if [ $NO_SYSTEM_UPGRADE == 0 ]
then
  log "Upgrading system packages"
  apt-get upgrade --yes -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold"
fi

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

if [ -n "$CUSTOM_REPOSITORY" ]
then
  GNS3_PPA_URI="$CUSTOM_REPOSITORY"
else
  if [ "$GNS3_VERSION" == "2.2" ]
  then
    if [ $UNSTABLE == 1 ]
    then
      GNS3_PPA_URI="https://ppa.launchpadcontent.net/gns3/unstable/ubuntu"
    else
      GNS3_PPA_URI="https://ppa.launchpadcontent.net/gns3/ppa/ubuntu"
    fi
  else
    if [ $UNSTABLE == 1 ]
    then
      GNS3_PPA_URI="https://ppa.launchpadcontent.net/gns3/unstable-v3/ubuntu"
    else
      GNS3_PPA_URI="https://ppa.launchpadcontent.net/gns3/ppa-v3/ubuntu"
    fi
  fi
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

############################
## Docker repository ##
############################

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

apt-get update

log "Creating user GNS3 with /opt/gns3 for GNS3 files"
if ! id gns3 > /dev/null 2>&1
then
  useradd -m -d /home/gns3 -s /bin/bash gns3
fi
mkdir -p /opt/gns3/images /opt/gns3/projects /opt/gns3/appliances /opt/gns3/configs

log "Installing the GNS3 server dependencies"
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
  mtools genisoimage e2fsprogs \
  tigervnc-standalone-server \
  tshark wireshark-common

if [ "$ARCH" == "arm64" ]
then
  # Qemu user emulation with binfmt_misc for IOU support on arm64
  apt-get install -y binfmt-support qemu-user qemu-user-binfmt
  apt-get install -y libc6:amd64
fi

####################
## Docker support ##
####################

log "Installing Docker"
apt-get install -y docker-ce docker-ce-cli containerd.io
usermod -aG docker gns3

##################
## Qemu support ##
##################

# Add GNS3 to the kvm group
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

########################################
## XRd (containerized IOS XR) support ##
########################################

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
net.ipv4.udp_mem = "186564 248755 373128"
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

#################
## IOU support ##
#################

if [ $USE_IOU == 1 ]
then
  log "Setting up IOU support"
  if [ $I386_REPO == 1 ]
  then
    log "Enabling i386 architecture for IOU support"
    dpkg --add-architecture i386
    apt-get update
  fi

  apt-get install -y gns3-iou

  # Force the host name to gns3vm (must match the hostname in the iourc license file)
  echo gns3vm > /etc/hostname
  hostname gns3vm

  # Force hostid for IOU
  dd if=/dev/zero bs=4 count=1 of=/etc/hostid
fi

# System tuning for IOU support (same as the GNS3 VM)
cat <<'EOF' > /etc/sysctl.d/50-qlen_gns3.conf
# /etc/sysctl.d/50-qlen_gns3.conf - Fix for IOU AMDP2_FE-6-EXCESSCOLL
# https://github.com/GNS3/gns3-gui/issues/1747
net.unix.max_dgram_qlen=200000
EOF
chmod 644 /etc/sysctl.d/50-qlen_gns3.conf
chown root:root /etc/sysctl.d/50-qlen_gns3.conf
sysctl -p /etc/sysctl.d/50-qlen_gns3.conf > /dev/null || true

# Add GNS3 to the ubridge group
usermod -aG ubridge gns3

####################################
## GNS3 server installation ##
####################################

if [ "$GNS3_VERSION" == "3" ]
then
  log "Installing GNS3 server ${GNS3_SERIES} with pip (GNS3 VM mechanism)"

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

  # Install websocat (not packaged in Ubuntu): use the upstream static musl
  # binary from GitHub releases (same as the GNS3 VM)
  WEBSOCAT_VERSION="1.14.1"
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
  WEBSOCAT_URL="https://github.com/vi/websocat/releases/download/v${WEBSOCAT_VERSION}/websocat.${WEBSOCAT_TARGET}"
  WEBSOCAT_TMP="$(mktemp)"
  trap 'rm -f "${WEBSOCAT_TMP}"' EXIT
  curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 30 "${WEBSOCAT_URL}" -o "${WEBSOCAT_TMP}"
  echo "${WEBSOCAT_SHA256}  ${WEBSOCAT_TMP}" | sha256sum -c -
  install -m 0755 -o root -g root "${WEBSOCAT_TMP}" /usr/local/bin/websocat
  rm -f "${WEBSOCAT_TMP}"
  trap - EXIT
else
  log "Installing GNS3 2.2 from the v2 PPA"
  apt-get install -y gns3-server
fi

##########################################
## GNS3 server configuration ##
##########################################

log "Setting up the GNS3 server configuration"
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

[Qemu]
enable_hardware_acceleration = True
require_hardware_acceleration = True
EOFC

if [ $DISABLE_KVM == 1 ]
then
  log "Disabling KVM support"
  sed -i 's/hardware_acceleration = True/hardware_acceleration = False/g' /etc/gns3/gns3_server.conf
fi

chown -R gns3:gns3 /etc/gns3
chmod -R 700 /etc/gns3
chown -R gns3:gns3 /opt/gns3

##########################################
## GNS3 systemd service ##
##########################################

log "Installing the GNS3 systemd service"
if [ "$GNS3_VERSION" == "3" ]
then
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
else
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
ExecStartPre=+/bin/mkdir -p /var/log/gns3 /var/run/gns3
ExecStartPre=+/bin/chown -R gns3:gns3 /var/log/gns3 /var/run/gns3
ExecStart=/usr/bin/gns3server --log /var/log/gns3/gns3.log --config /etc/gns3/gns3_server.conf
ExecReload=+/bin/kill -s HUP $MAINPID
Restart=on-failure
RestartSec=5
LimitNOFILE=16384

[Install]
WantedBy=multi-user.target
EOFI
fi

chmod 755 /lib/systemd/system/gns3.service
chown root:root /lib/systemd/system/gns3.service
systemctl daemon-reload

log "Starting the GNS3 service"
systemctl enable gns3
systemctl start gns3

log "GNS3 $GNS3_VERSION has been installed with success"
if [ "$GNS3_VERSION" == "3" ]
then
  log "Open the GNS3 web UI on http://<this server IP>:3080 (default login: admin/admin)"
  log "Change the default credentials with default_admin_username / default_admin_password in the [Controller] section of /etc/gns3/gns3_server.conf"
else
  log "GNS3 2.2 has no built-in web UI: use the REST API on http://<this server IP>:3080/v2"
fi

if [ $USE_VPN == 1 ]
then
  log "Setting up OpenVPN"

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
fi
