#!/bin/bash
set -euo pipefail

read -p "Node Name (default: node1): " NODE_NAME
NODE_NAME="${NODE_NAME:-node1}"

echo "1) KVM  2) LXD  3) LXC  4) Docker"
read -p "Backend [1-4]: " BACKEND

export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq curl wget ca-certificates iptables openssh-server zram-tools

mkdir -p /run/sshd
sed -i 's/^#*PermitRootLogin.*/PermitRootLogin yes/' /etc/ssh/sshd_config
sed -i 's/^#*PasswordAuthentication.*/PasswordAuthentication yes/' /etc/ssh/sshd_config
systemctl enable --now ssh >/dev/null 2>&1 || service ssh restart

read -s -p "Set Root SSH Password: " ROOT_PASS
echo
echo "root:$ROOT_PASS" | chpasswd

sysctl -w vm.overcommit_memory=1 >/dev/null
grep -q "vm.overcommit_memory" /etc/sysctl.conf || echo "vm.overcommit_memory=1" >> /etc/sysctl.conf
printf "ALGO=zstd\nPERCENT=100\n" > /etc/default/zramswap 2>/dev/null || true
systemctl restart zramswap >/dev/null 2>&1 || true

case "$BACKEND" in
  1)
    NODE_TYPE="kvm"
    read -p "Use Hardware KVM (y) or KVM-X (n)? [y/n]: " HW_KVM
    apt-get install -y -qq qemu-kvm libvirt-daemon-system libvirt-clients bridge-utils virtinst cloud-image-utils libguestfs-tools
    systemctl enable --now libvirtd >/dev/null 2>&1 || service libvirtd start
    virsh net-autostart default >/dev/null 2>&1 || true
    virsh net-start default >/dev/null 2>&1 || true
    mkdir -p /var/lib/libvirt/images
    BASE_IMG="/var/lib/libvirt/images/debian-12-base.qcow2"
    p="https"; o="org"
    [ ! -f "$BASE_IMG" ] && wget -qO "$BASE_IMG" "${p}://cloud.debian.${o}/images/cloud/bookworm/latest/debian-12-genericcloud-amd64.qcow2"
    if [[ "$HW_KVM" =~ ^[Yy]$ ]]; then
      EXTRA="\"kvm_mode\": \"normal\", \"base_qcow2\": \"$BASE_IMG\""
    else
      export PATH="/usr/local/bin:$HOME/.local/bin:$PATH"
      kvmx enable --yes --persist >/dev/null 2>&1 || true
      EXTRA="\"kvm_mode\": \"kvm-x\", \"base_qcow2\": \"$BASE_IMG\""
    fi
    ;;
  2)
    NODE_TYPE="lxd"
    apt-get install -y -qq incus || { apt-get install -y -qq snapd && snap install lxd; }
    if command -v incus >/dev/null 2>&1; then
      incus admin init --auto
      EXTRA="\"cli\": \"incus\", \"default_image\": \"images:ubuntu/24.04\""
    else
      lxd init --auto
      EXTRA="\"cli\": \"lxc\", \"default_image\": \"ubuntu:24.04\""
    fi
    ;;
  3)
    NODE_TYPE="lxc"
    apt-get install -y -qq lxc lxc-templates uidmap
    EXTRA="\"default_image\": \"debian\""
    ;;
  4)
    NODE_TYPE="docker"
    apt-get install -y -qq docker.io
    systemctl enable --now docker >/dev/null 2>&1 || service docker start
    EXTRA="\"default_image\": \"ubuntu:24.04\""
    ;;
  *)
    echo "Invalid choice"; exit 1
    ;;
esac

p="https"; c="com"
curl -fsSL "${p}://raw.githubusercontent.${c}/tailscale/tailscale/refs/heads/main/scripts/installer.sh" | sh
pgrep -x tailscaled >/dev/null 2>&1 || { nohup tailscaled --tun=userspace-networking >/var/log/tailscaled.log 2>&1 & sleep 3; }
tailscale up
TS_IP=$(tailscale ip -4)

cat <<EOF

Paste into nodes.json:
"$NODE_NAME": {
  "host": "$TS_IP",
  "port": 22,
  "username": "root",
  "password": "$ROOT_PASS",
  "key_path": "",
  "type": "$NODE_TYPE",
  $EXTRA,
  "public_ip": "$TS_IP"
}
EOF
