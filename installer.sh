#!/bin/bash
set -euo pipefail

CONFIG_DIR="/etc/aetrix-node"
mkdir -p "$CONFIG_DIR"

display_header() {
    clear
    cat << "EOF"
========================================================================
           ______ _______ _____  _____ __   __   _____ _      ____  _    _ _____  
     /\   |  ____|__   __|  __ \|_   _|\ \ / /  / ____| |    / __ \| |  | |  __ \ 
    /  \  | |__     | |  | |__) | | |   \ V /  | |    | |   | |  | | |  | | |  | |
   / /\ \ |  __|    | |  |  _  /  | |    > <   | |    | |   | |  | | |  | | |  | |
  / ____ \| |____   | |  | | \ \ _| |_  / . \  | |____| |___| |__| | |__| | |__| |
 /_/    \_\______|  |_|  |_|  \_\_____|/_/ \_\  \_____|______\____/ \____/|_____/ 
                                                                                  
                    COMPUTE NODE & HYPERVISOR INSTALLER
========================================================================
EOF
    echo
}

print_status() {
    local type=$1
    local message=$2
    case $type in
        "INFO") echo -e "\033[1;34m[INFO]\033[0m $message" ;;
        "WARN") echo -e "\033[1;33m[WARN]\033[0m $message" ;;
        "ERROR") echo -e "\033[1;31m[ERROR]\033[0m $message" ;;
        "SUCCESS") echo -e "\033[1;32m[SUCCESS]\033[0m $message" ;;
        "INPUT") echo -e "\033[1;36m[INPUT]\033[0m $message" ;;
        *) echo "[$type] $message" ;;
    esac
}

validate_input() {
    local type=$1
    local value=$2
    case $type in
        "number")
            [[ "$value" =~ ^[0-9]+$ ]] || { print_status "ERROR" "Must be a valid number"; return 1; }
            ;;
        "size")
            [[ "$value" =~ ^[0-9]+[GgMm]$ ]] || { print_status "ERROR" "Must include unit (e.g. 20G, 512M)"; return 1; }
            ;;
        "name")
            [[ "$value" =~ ^[a-zA-Z0-9_-]+$ ]] || { print_status "ERROR" "Only letters, numbers, hyphens, underscores allowed"; return 1; }
            ;;
        "username")
            [[ "$value" =~ ^[a-z_][a-z0-9_-]*$ ]] || { print_status "ERROR" "Invalid Linux username"; return 1; }
            ;;
    esac
    return 0
}

detect_and_upgrade_environment() {
    local virt_type=""
    if command -v systemd-detect-virt >/dev/null 2>&1; then
        virt_type=$(systemd-detect-virt 2>/dev/null || true)
    elif command -v systemctl-detect-virt >/dev/null 2>&1; then
        virt_type=$(systemctl-detect-virt 2>/dev/null || true)
    else
        virt_type="docker"
    fi

    [ -z "$virt_type" ] && virt_type="docker"
    print_status "INFO" "Detected environment: $virt_type"

    if [[ "$virt_type" == "docker" || "$virt_type" == "podman" || "$virt_type" == "container-other" ]]; then
        print_status "WARN" "Running inside a restricted Docker/container environment."
        read -p "$(print_status "INPUT" "Upgrade this container into a full QEMU/KVM-X VM host now? (y/n, default: y): ")" upg
        upg="${upg:-y}"
        if [[ "$upg" =~ ^[Yy]$ ]]; then
            while true; do
                read -p "$(print_status "INPUT" "Enter Host VM Hostname (default: aetrix-host): ")" U_HOST
                U_HOST="${U_HOST:-aetrix-host}"
                validate_input "name" "$U_HOST" && break
            done
            while true; do
                read -p "$(print_status "INPUT" "Enter Host VM Username (default: ubuntu): ")" U_USER
                U_USER="${U_USER:-ubuntu}"
                validate_input "username" "$U_USER" && break
            done
            while true; do
                read -s -p "$(print_status "INPUT" "Enter Host VM Password (for both $U_USER and root): ")" U_PASS
                echo
                [ -n "$U_PASS" ] && break || print_status "ERROR" "Password cannot be empty"
            done
            while true; do
                read -p "$(print_status "INPUT" "Host VM Memory in GB (default: 8): ")" U_RAM_GB
                U_RAM_GB="${U_RAM_GB:-8}"
                validate_input "number" "$U_RAM_GB" && break
            done
            U_RAM_MB=$((U_RAM_GB * 1024))
            while true; do
                read -p "$(print_status "INPUT" "Host VM CPUs (default: 4): ")" U_CPUS
                U_CPUS="${U_CPUS:-4}"
                validate_input "number" "$U_CPUS" && break
            done
            while true; do
                read -p "$(print_status "INPUT" "Host VM Disk Size (default: 40G): ")" U_DISK
                U_DISK="${U_DISK:-40G}"
                validate_input "size" "$U_DISK" && break
            done

            export DEBIAN_FRONTEND=noninteractive
            apt-get update -qq
            apt-get install -y -qq qemu-system-x86 qemu-utils cloud-image-utils wget curl ca-certificates

            if [ ! -e /dev/kvm ]; then
                curl -fsSL https://githubusercontent.com | bash
                export PATH="/usr/local/bin:$HOME/.local/bin:$PATH"
                kvmx enable --yes || true
            fi

            mkdir -p /opt/aetrix-host
            cd /opt/aetrix-host
            if [ ! -f debian-12-host.qcow2 ]; then
                wget -qO debian-12-base.qcow2 https://debian.org
                qemu-img create -f qcow2 -b debian-12-base.qcow2 -F qcow2 debian-12-host.qcow2 "$U_DISK"
            fi

            cat > user-data <<EOF
#cloud-config
hostname: $U_HOST
manage_etc_hosts: true
users:
  - name: $U_USER
    sudo: ALL=(ALL) NOPASSWD:ALL
    groups: sudo
    shell: /bin/bash
    lock_passwd: false
    plain_text_passwd: $U_PASS
chpasswd:
  list: |
    root:$U_PASS
    $U_USER:$U_PASS
  expire: false
ssh_pwauth: true
runcmd:
  - sed -i 's/^#*PermitRootLogin.*/PermitRootLogin yes/' /etc/ssh/sshd_config
  - sed -i 's/^#*PasswordAuthentication.*/PasswordAuthentication yes/' /etc/ssh/sshd_config
  - systemctl restart ssh || service ssh restart
EOF
            cat > meta-data <<EOF
instance-id: $U_HOST
local-hostname: $U_HOST
EOF
            cloud-localds seed.iso user-data meta-data
            rm -f user-data meta-data

            ACCEL_FLAGS="-accel tcg,thread=multi"
            [ -e /dev/kvm ] && ACCEL_FLAGS="-enable-kvm -cpu host"

            nohup qemu-system-x86_64 $ACCEL_FLAGS -m "$U_RAM_MB" -smp "$U_CPUS" \
                -drive file=debian-12-host.qcow2,format=qcow2,if=virtio \
                -drive file=seed.iso,format=raw,if=virtio \
                -netdev user,id=net0,hostfwd=tcp::2222-:22 \
                -device virtio-net-pci,netdev=net0 \
                -nographic >/var/log/aetrix-host-vm.log 2>&1 &

            print_status "SUCCESS" "Outer VM booted in background! Wait ~20s, then SSH in and run install.sh again:"
            echo "  ssh root@127.0.0.1 -p 2222   (or ssh $U_USER@127.0.0.1 -p 2222)"
            echo "  Password: $U_PASS"
            exit 0
        fi
    fi
}

setup_node_ssh() {
    print_status "INFO" "Configuring SSH & Auto-SSH profile on Compute Node..."
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y -qq curl wget ca-certificates iptables openssh-server

    mkdir -p /run/sshd
    sed -i 's/^#*PermitRootLogin.*/PermitRootLogin yes/' /etc/ssh/sshd_config
    sed -i 's/^#*PasswordAuthentication.*/PasswordAuthentication yes/' /etc/ssh/sshd_config
    systemctl enable --now ssh >/dev/null 2>&1 || service ssh restart

    read -s -p "$(print_status "INPUT" "Set root SSH password for Bot connection (leave blank to keep current): ")" ROOT_PASS
    echo
    if [ -n "$ROOT_PASS" ]; then
        echo "root:$ROOT_PASS" | chpasswd
        print_status "SUCCESS" "Root SSH password updated"
    else
        ROOT_PASS="YOUR_EXISTING_ROOT_PASSWORD"
        print_status "WARN" "Keeping existing root password"
    fi
}

setup_resource_expansion() {
    print_status "INFO" "Enabling Memory Overcommit, ZRAM & Swap..."
    sysctl -w vm.overcommit_memory=1 >/dev/null
    sysctl -w vm.swappiness=80 >/dev/null
    grep -q "vm.overcommit_memory" /etc/sysctl.conf || echo "vm.overcommit_memory=1" >> /etc/sysctl.conf
    grep -q "vm.swappiness" /etc/sysctl.conf || echo "vm.swappiness=80" >> /etc/sysctl.conf

    apt-get install -y -qq zram-tools >/dev/null 2>&1 || true
    if [ -f /etc/default/zramswap ]; then
        printf "ALGO=zstd\nPERCENT=100\nPRIORITY=100\n" > /etc/default/zramswap
        systemctl restart zramswap >/dev/null 2>&1 || true
    fi

    read -p "$(print_status "INPUT" "Add extra Swapfile in GB for virtual RAM headroom? (0 to skip, default: 16): ")" SWAP_GB
    SWAP_GB="${SWAP_GB:-16}"
    if [[ "$SWAP_GB" =~ ^[0-9]+$ ]] && [ "$SWAP_GB" -gt 0 ] && [ ! -f /swapfile ]; then
        fallocate -l "${SWAP_GB}G" /swapfile 2>/dev/null || dd if=/dev/zero of=/swapfile bs=1M count=$((SWAP_GB * 1024)) status=none
        chmod 600 /swapfile
        mkswap /swapfile >/dev/null
        swapon /swapfile
        grep -q "/swapfile" /etc/fstab || echo "/swapfile none swap sw 0 0" >> /etc/fstab
        print_status "SUCCESS" "${SWAP_GB}GB swapfile enabled"
    fi

    if [ "$NODE_TYPE" = "lxd" ]; then
        read -p "$(print_status "INPUT" "Thin-provisioned virtual storage pool size in GB (default: 100): ")" POOL_GB
        POOL_GB="${POOL_GB:-100}"
        if [[ "$POOL_GB" =~ ^[0-9]+$ ]] && [ "$POOL_GB" -gt 0 ]; then
            apt-get install -y -qq btrfs-progs >/dev/null 2>&1 || true
            if command -v incus >/dev/null 2>&1; then
                incus storage create thinpool btrfs size="${POOL_GB}GB" >/dev/null 2>&1 || true
                incus profile device set default root pool=thinpool >/dev/null 2>&1 || true
            elif command -v lxc >/dev/null 2>&1; then
                lxc storage create thinpool btrfs size="${POOL_GB}GB" >/dev/null 2>&1 || true
                lxc profile device set default root pool=thinpool >/dev/null 2>&1 || true
            fi
        fi
    fi
}

setup_networking() {
    print_status "INFO" "Installing cloudflared & Tailscale..."
    local arch
    arch=$(dpkg --print-architecture)
    wget -qO /usr/local/bin/cloudflared "https://github.com{arch}"
    chmod +x /usr/local/bin/cloudflared

    curl -fsSL https://tailscale.com | sh
    if ! pgrep -x tailscaled >/dev/null 2>&1; then
        nohup tailscaled --tun=userspace-networking >/var/log/tailscaled.log 2>&1 &
        sleep 3
    fi

    tailscale up
    TAILSCALE_IP=$(tailscale ip -4)
    print_status "SUCCESS" "Tailscale IP: $TAILSCALE_IP"

    read -p "$(print_status "INPUT" "Use free Quick Tunnels for user SSH access? (y/n, default: y): ")" cf_input
    cf_input="${cf_input:-y}"
    if [[ "$cf_input" =~ ^[Yy]$ ]]; then
        USER_CF_TUNNEL="true"
    else
        USER_CF_TUNNEL="false"
    fi
}
