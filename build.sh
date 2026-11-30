#!/usr/bin/env bash
set -euo pipefail

# CachyOS Server Edition image & rootfs builder
# Usage:
#   ./build.sh [cloud|rootfs|cloud-rootfs|all] [x86_64|x86_64_v3|x86_64_v4|znver4] [--local-pkg-dir PATH]
#
# Examples:
#   ./build.sh cloud x86_64_v3
#   ./build.sh rootfs x86_64_v3
#   ./build.sh all znver4

CALLER_PWD="$PWD"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

POSITIONAL=()
LOCAL_PKG_DIR=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --local-pkg-dir)
            [[ $# -ge 2 ]] || { echo "Error: --local-pkg-dir requires a path" >&2; exit 1; }
            if [[ "$2" = /* ]]; then
                LOCAL_PKG_DIR="$2"
            else
                LOCAL_PKG_DIR="$CALLER_PWD/$2"
            fi
            shift 2
            ;;
        -h|--help)
            sed -n '3,12p' "$0"
            exit 0
            ;;
        -*)
            echo "Unknown option: $1" >&2
            exit 1
            ;;
        *)
            POSITIONAL+=("$1")
            shift
            ;;
    esac
done

TARGET="${POSITIONAL[0]:-all}"
ARCH_TIER="${POSITIONAL[1]:-x86_64_v3}"

case "$TARGET" in
    cloud|rootfs|cloud-rootfs|all) ;;
    *) echo "Invalid target '$TARGET' (expected: cloud, rootfs, cloud-rootfs, all)" >&2; exit 1 ;;
esac

case "$ARCH_TIER" in
    x86_64|x86_64_v3|x86_64_v4|znver4) ;;
    *) echo "Invalid arch tier '$ARCH_TIER' (expected: x86_64, x86_64_v3, x86_64_v4, znver4)" >&2; exit 1 ;;
esac

command -v mkosi >/dev/null || { echo "Error: mkosi is required (pacman -S mkosi)" >&2; exit 1; }

cd "$SCRIPT_DIR"

# Normalize overlay tree permissions so CI umask 0002 does not make /etc group-writable
chmod -R go-w mkosi.skeleton mkosi.extra mkosi.profiles/*/mkosi.extra

GNUPG_STAGE=""
cleanup() {
    [[ -n "$GNUPG_STAGE" && -d "$GNUPG_STAGE" ]] && rm -rf "$GNUPG_STAGE"
}
trap cleanup EXIT

MKOSI_EXTRA_ARGS=()
if [[ -f /etc/pacman.d/gnupg/pubring.gpg ]]; then
    # Copy keyring without gpg-agent/dirmngr UNIX sockets (S.*), which mkosi's cp rejects
    GNUPG_STAGE="$(mktemp -d)"
    find /etc/pacman.d/gnupg -maxdepth 1 ! -type s ! -path /etc/pacman.d/gnupg \
        -exec cp -a {} "$GNUPG_STAGE/" \;
    MKOSI_EXTRA_ARGS+=(--sandbox-tree="$GNUPG_STAGE:/etc/pacman.d/gnupg")
fi
if [[ -n "$LOCAL_PKG_DIR" ]]; then
    [[ -d "$LOCAL_PKG_DIR" ]] || { echo "Error: directory not found: $LOCAL_PKG_DIR" >&2; exit 1; }
    MKOSI_EXTRA_ARGS+=(--package-directory="$LOCAL_PKG_DIR")
fi

IMAGE_ID="cachyos-server-${ARCH_TIER//_/-}"
DIST_DIR="$SCRIPT_DIR/dist"
mkdir -p "$DIST_DIR"

build_cloud() {
    local work_out="$SCRIPT_DIR/mkosi.output/${ARCH_TIER}-cloud"
    mkdir -p "$work_out"

    echo "==> Building cloud VM image ($ARCH_TIER)..."
    mkosi --force \
        --profile="cloud,${ARCH_TIER}" \
        --output-directory="$work_out" \
        "${MKOSI_EXTRA_ARGS[@]}" \
        build

    local raw_img="$work_out/${IMAGE_ID}.raw"
    local qcow2_img="$DIST_DIR/${IMAGE_ID}.qcow2"
    local raw_zst="$DIST_DIR/${IMAGE_ID}.raw.zst"

    [[ -f "$raw_img" ]] || { echo "Error: expected raw image not found: $raw_img" >&2; exit 1; }

    # Strip mkosi's duplicate initrd/vmlinuz from the ESP and point both UEFI
    # and BIOS GRUB directly at mkinitcpio's kernel + initramfs so `pacman -Syu`
    # kernel upgrades work automatically and the final image shrinks by ~200 MiB.
    if command -v mcopy >/dev/null && command -v sfdisk >/dev/null; then
        local esp_offset
        esp_offset="$(sfdisk -J "$raw_img" | python3 -c '
import json, sys
for p in json.load(sys.stdin)["partitiontable"]["partitions"]:
    if p.get("type", "").upper() == "C12A7328-F81F-11D2-BA4B-00A0C93EC93B":
        print(p["start"] * 512)
        break
')"
        if [[ -n "$esp_offset" ]]; then
            echo "==> Cleaning duplicate mkosi initrd from ESP and writing mkinitcpio grub.cfg..."
            mdeltree -i "${raw_img}@@${esp_offset}" "::/${IMAGE_ID}" 2>/dev/null || true
            mdeltree -i "${raw_img}@@${esp_offset}" "::/loader" 2>/dev/null || true
            cat <<'EOF' | mcopy -o -i "${raw_img}@@${esp_offset}" - ::/grub/grub.cfg
set timeout=1
if [ "${grub_platform}" == "efi" -o "${grub_platform}" == "pc" ]; then
menuentry "CachyOS Server (linux-cachyos-server)" {
    linux /vmlinuz-linux-cachyos-server root=LABEL=root console=tty0 console=ttyS0,115200n8 rw quiet
    initrd /initramfs-linux-cachyos-server.img
}
fi
EOF
            # Zero freed FAT clusters on the ESP so qcow2/zstd compress them away
            local free_bytes
            free_bytes="$(mdir -i "${raw_img}@@${esp_offset}" :: | awk '/bytes free/{sub(/bytes free.*/,""); gsub(/[^0-9]/,""); print}')"
            if [[ -n "$free_bytes" && "$free_bytes" -gt 1048576 ]]; then
                local zero_mb=$(( (free_bytes - 1048576) / 1048576 ))
                dd if=/dev/zero bs=1M count="$zero_mb" status=none \
                    | mcopy -o -i "${raw_img}@@${esp_offset}" - ::/.zero.tmp 2>/dev/null || true
                mdel -i "${raw_img}@@${esp_offset}" ::/.zero.tmp 2>/dev/null || true
            fi
        fi
    fi

    if command -v qemu-img >/dev/null; then
        echo "==> Converting $raw_img -> $qcow2_img (zlib-compressed qcow2)..."
        qemu-img convert -f raw -O qcow2 -c "$raw_img" "$qcow2_img"
    fi
    if command -v zstd >/dev/null; then
        echo "==> Compressing $raw_img -> $raw_zst..."
        zstd -f -T0 -19 "$raw_img" -o "$raw_zst"
    fi
}

build_rootfs() {
    local variant="$1"
    local profiles="rootfs"
    if [[ "$variant" == cloud-rootfs ]]; then
        profiles+=",cloud-rootfs"
    fi

    local work_out="$SCRIPT_DIR/mkosi.output/${ARCH_TIER}-${variant}"
    mkdir -p "$work_out"

    echo "==> Building $variant tarball ($ARCH_TIER)..."
    mkosi --force \
        --profile="${profiles},${ARCH_TIER}" \
        --output-directory="$work_out" \
        "${MKOSI_EXTRA_ARGS[@]}" \
        build

    local tar_img="$work_out/${IMAGE_ID}.tar.zst"
    [[ -f "$tar_img" ]] || { echo "Error: expected rootfs tarball not found: $tar_img" >&2; exit 1; }
    cp -f "$tar_img" "$DIST_DIR/${IMAGE_ID}-${variant}.tar.zst"
}

case "$TARGET" in
    cloud)  build_cloud ;;
    rootfs|cloud-rootfs) build_rootfs "$TARGET" ;;
    all)
        build_cloud
        build_rootfs rootfs
        ;;
esac

echo "==> Generating SHA256SUMS..."
(
    cd "$DIST_DIR"
    shopt -s nullglob
    files=( *.qcow2 *.raw.zst *.tar.zst )
    if [[ ${#files[@]} -eq 0 ]]; then
        echo "Error: no build artifacts found in $DIST_DIR" >&2
        exit 1
    fi
    sha256sum "${files[@]}" > SHA256SUMS
)

echo "==> Done! Artifacts in $DIST_DIR:"
ls -lh "$DIST_DIR"
