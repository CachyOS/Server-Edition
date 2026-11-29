#!/usr/bin/env bash
set -euo pipefail

# Automated QEMU smoke test for CachyOS Server Edition cloud images.
# Verifies both UEFI (OVMF + VirtIO) and Legacy BIOS (SeaBIOS + VirtIO-SCSI)
# boots, cloud-init provisioning, /boot ESP mount, disk resize, systemd health,
# expected package architecture, QGA guest-ping, and mkinitcpio -P.
#
# Usage:
#   ./tests/smoke-test.sh <qcow2-path> <arch-tier>

QCOW2="${1:?Usage: $0 <qcow2-path> <arch-tier>}"
ARCH_TIER="${2:?Usage: $0 <qcow2-path> <arch-tier>}"

case "$ARCH_TIER" in
    x86_64)       EXPECTED_ARCH="x86_64" ;;
    x86_64_v3)    EXPECTED_ARCH="x86_64_v3" ;;
    x86_64_v4|znver4) EXPECTED_ARCH="x86_64_v4" ;;
    *) echo "Unknown arch tier: $ARCH_TIER" >&2; exit 1 ;;
esac

[[ -f "$QCOW2" ]] || { echo "Image not found: $QCOW2" >&2; exit 1; }
[[ -r /dev/kvm && -w /dev/kvm ]] || { echo "Skipping QEMU smoke test: /dev/kvm not accessible"; exit 0; }

OVMF_CODE="/usr/share/edk2/x64/OVMF_CODE.4m.fd"
OVMF_VARS="/usr/share/edk2/x64/OVMF_VARS.4m.fd"
[[ -f "$OVMF_CODE" && -f "$OVMF_VARS" ]] || { echo "OVMF firmware not found (install edk2-ovmf)" >&2; exit 1; }

WORK="$(mktemp -d /tmp/cachyos-smoke.XXXXXX)"
QEMU_PID=""
cleanup() {
    [[ -n "$QEMU_PID" ]] && kill "$QEMU_PID" 2>/dev/null || true
    rm -rf "$WORK"
}
trap cleanup EXIT

ssh-keygen -t ed25519 -N "" -f "$WORK/key" -C "smoke-test" >/dev/null
PUBKEY="$(cat "$WORK/key.pub")"

mkdir -p "$WORK/seed"
cat > "$WORK/seed/meta-data" <<'EOF'
instance-id: cachyos-smoke-001
local-hostname: cachyos-smoke
EOF
cat > "$WORK/seed/user-data" <<EOF
#cloud-config
hostname: cachyos-smoke
ssh_authorized_keys:
  - ${PUBKEY}
runcmd:
  - echo "smoke-ok" > /var/tmp/smoke.marker
EOF

mkisofs -output "$WORK/seed.iso" -volid cidata -joliet -rock \
    "$WORK/seed/user-data" "$WORK/seed/meta-data" >/dev/null 2>&1

run_vm_test() {
    local mode="$1"
    local port="$2"
    local overlay="$WORK/${mode}.qcow2"
    local console="$WORK/${mode}-console.log"
    local qga="$WORK/${mode}-qga.sock"

    echo "==> Running ${mode^^} smoke test ($ARCH_TIER)..."
    qemu-img create -f qcow2 -b "$(realpath "$QCOW2")" -F qcow2 "$overlay" 10G >/dev/null

    local qemu_args=(
        -enable-kvm -cpu host -m 2048 -smp 2 -machine q35
        -drive "file=${WORK}/seed.iso,format=raw,readonly=on,if=virtio"
        -device virtio-serial-pci
        -chardev "socket,path=${qga},server=on,wait=off,id=qga0"
        -device "virtserialport,chardev=qga0,name=org.qemu.guest_agent.0"
        -netdev "user,id=net0,hostfwd=tcp:127.0.0.1:${port}-:22"
        -device virtio-net-pci,netdev=net0
        -display none -serial "file:${console}" -monitor none
    )

    if [[ "$mode" == "uefi" ]]; then
        cp "$OVMF_VARS" "$WORK/OVMF_VARS.fd"
        qemu_args+=(
            -drive "if=pflash,format=raw,readonly=on,file=${OVMF_CODE}"
            -drive "if=pflash,format=raw,file=${WORK}/OVMF_VARS.fd"
            -drive "file=${overlay},if=virtio"
        )
    else
        qemu_args+=(
            -device virtio-scsi-pci,id=scsi0
            -drive "file=${overlay},if=none,id=hd0"
            -device scsi-hd,bus=scsi0.0,drive=hd0
        )
    fi

    qemu-system-x86_64 "${qemu_args[@]}" &
    QEMU_PID=$!

    local ready=0
    for _ in $(seq 1 60); do
        if ssh -F /dev/null -i "$WORK/key" \
            -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
            -o ConnectTimeout=2 -o BatchMode=yes \
            -p "$port" cachyos@127.0.0.1 true 2>/dev/null; then
            ready=1
            break
        fi
        sleep 2
    done

    if [[ "$ready" -ne 1 ]]; then
        echo "FAIL (${mode}): SSH did not become ready within 120s" >&2
        tail -n 60 "$console" >&2 || true
        kill "$QEMU_PID" 2>/dev/null || true
        QEMU_PID=""
        exit 1
    fi

    ssh -F /dev/null -i "$WORK/key" \
        -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
        -p "$port" cachyos@127.0.0.1 \
        "EXPECTED_MODE=${mode} EXPECTED_ARCH=${EXPECTED_ARCH} bash -s" <<'REMOTE'
set -euo pipefail

# 1. Firmware mode check
if [[ "$EXPECTED_MODE" == "uefi" ]]; then
    [[ -d /sys/firmware/efi ]] || { echo "Expected UEFI boot"; exit 1; }
else
    [[ ! -d /sys/firmware/efi ]] || { echo "Expected BIOS boot"; exit 1; }
fi

# 2. cloud-init & hostname & runcmd
cloud-init status --wait
[[ "$(hostnamectl --static)" == "cachyos-smoke" ]]
[[ "$(cat /var/tmp/smoke.marker)" == "smoke-ok" ]]

# 3. Root resized (> 7 GiB) and /boot ESP mounted
root_gb="$(df -BG --output=size / | tail -n 1 | tr -dc '0-9')"
(( root_gb >= 7 )) || { echo "Root partition did not grow: ${root_gb}G"; exit 1; }
mountpoint -q /boot || { echo "/boot ESP is not mounted"; exit 1; }

# 4. Zero failed systemd units
failed="$(systemctl --failed --no-legend | wc -l)"
if [[ "$failed" -ne 0 ]]; then
    systemctl --failed --no-pager
    exit 1
fi

# 5. Root locked, machine-id populated, pacman keyring initialized, /etc mode & target
sudo passwd -S root | grep -q '^root L '
[[ -s /etc/machine-id ]]
sudo test -s /etc/pacman.d/gnupg/trustdb.gpg
[[ "$(stat -c %a /etc)" == "755" ]] || { echo "Expected /etc mode 755, got $(stat -c %a /etc)"; exit 1; }
[[ "$(systemctl get-default)" == "multi-user.target" ]] || { echo "Expected multi-user.target, got $(systemctl get-default)"; exit 1; }

# 6. Expected package architecture tier
glibc_arch="$(pacman -Qi glibc | awk '/^Architecture/{print $3}')"
[[ "$glibc_arch" == "$EXPECTED_ARCH" ]] || { echo "glibc arch=$glibc_arch != $EXPECTED_ARCH"; exit 1; }

# 7. cachyos-server-settings active (BBRv3 + fq)
cc="$(sysctl -n net.ipv4.tcp_congestion_control)"
[[ "$cc" == "bbr3" ]] || { echo "Expected tcp_congestion_control=bbr3, got: $cc"; exit 1; }
[[ "$(sysctl -n net.core.default_qdisc)" == "fq" ]]

# 8. GRUB boots mkinitcpio kernel/initramfs directly and mkinitcpio -P succeeds
sudo grep -q '/vmlinuz-linux-cachyos-server' /boot/grub/grub.cfg
sudo mkinitcpio -P >/dev/null
REMOTE

    # 8. QEMU Guest Agent ping
    python3 -c '
import socket, json, sys
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(5)
s.connect(sys.argv[1])
s.sendall(b"{\"execute\":\"guest-ping\"}\n")
resp = json.loads(s.recv(4096).decode())
assert resp == {"return": {}}, f"Unexpected QGA response: {resp}"
' "$qga"

    kill "$QEMU_PID" 2>/dev/null || true
    wait "$QEMU_PID" 2>/dev/null || true
    QEMU_PID=""
    echo "==> ${mode^^} smoke test PASSED"
}

run_vm_test uefi 2231
run_vm_test bios 2232
echo "==> All smoke tests PASSED for $ARCH_TIER"
