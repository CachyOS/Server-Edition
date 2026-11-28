#!/usr/bin/env bash
set -euo pipefail

# CachyOS Server Edition image & rootfs builder
# Usage:
#   ./build.sh [cloud|rootfs|all] [x86_64|x86_64_v3|x86_64_v4|znver4] [--local-server-settings [PATH]]
#
# Examples:
#   ./build.sh cloud x86_64_v3
#   ./build.sh rootfs x86_64_v3
#   ./build.sh all x86_64_v3 --local-server-settings ../cachyos-server-settings

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

TARGET="${1:-all}"
ARCH_TIER="${2:-x86_64_v3}"
LOCAL_SETTINGS_DIR=""

shift $(( $# >= 2 ? 2 : $# )) || true
while [[ $# -gt 0 ]]; do
    case "$1" in
        --local-server-settings)
            LOCAL_SETTINGS_DIR="${2:-../cachyos-server-settings}"
            shift $(( $# >= 2 ? 2 : 1 ))
            ;;
        -h|--help)
            sed -n '3,12p' "$0"
            exit 0
            ;;
        *)
            echo "Unknown argument: $1" >&2
            exit 1
            ;;
    esac
done

case "$TARGET" in
    cloud|rootfs|all) ;;
    *) echo "Invalid target '$TARGET' (expected: cloud, rootfs, all)" >&2; exit 1 ;;
esac

case "$ARCH_TIER" in
    x86_64|x86_64_v3|x86_64_v4|znver4) ;;
    *) echo "Invalid arch tier '$ARCH_TIER' (expected: x86_64, x86_64_v3, x86_64_v4, znver4)" >&2; exit 1 ;;
esac

command -v mkosi >/dev/null || { echo "Error: mkosi is required (pacman -S mkosi)" >&2; exit 1; }

MKOSI_EXTRA_ARGS=()
if [[ -n "$LOCAL_SETTINGS_DIR" ]]; then
    echo "==> Building local cachyos-server-settings package from $LOCAL_SETTINGS_DIR"
    mkdir -p "$SCRIPT_DIR/mkosi.packages"
    (
        cd "$LOCAL_SETTINGS_DIR"
        PKGDEST="$SCRIPT_DIR/mkosi.packages" makepkg -f --noconfirm
    )
    MKOSI_EXTRA_ARGS+=(--package-directory="$SCRIPT_DIR/mkosi.packages")
fi

IMAGE_ID="cachyos-server-${ARCH_TIER//_/-}"
OUT_DIR="$SCRIPT_DIR/mkosi.output"
mkdir -p "$OUT_DIR"

build_cloud() {
    echo "==> Building cloud VM image ($ARCH_TIER)..."
    mkosi --force --profile="cloud,${ARCH_TIER}" "${MKOSI_EXTRA_ARGS[@]}" build

    local raw_img="$OUT_DIR/${IMAGE_ID}.raw"
    local qcow2_img="$OUT_DIR/${IMAGE_ID}.qcow2"
    local raw_zst="$OUT_DIR/${IMAGE_ID}.raw.zst"

    if [[ -f "$raw_img" ]]; then
        if command -v qemu-img >/dev/null; then
            echo "==> Converting $raw_img -> $qcow2_img (zstd-compressed qcow2)..."
            qemu-img convert -f raw -O qcow2 -c -o compression_type=zstd "$raw_img" "$qcow2_img"
        fi
        if command -v zstd >/dev/null; then
            echo "==> Compressing $raw_img -> $raw_zst..."
            zstd -f -T0 -19 "$raw_img" -o "$raw_zst"
        fi
    fi
}

build_rootfs() {
    echo "==> Building rootfs tarball ($ARCH_TIER)..."
    mkosi --force --profile="rootfs,${ARCH_TIER}" "${MKOSI_EXTRA_ARGS[@]}" build
    if [[ -f "$OUT_DIR/${IMAGE_ID}.tar.zst" ]]; then
        mv -f "$OUT_DIR/${IMAGE_ID}.tar.zst" "$OUT_DIR/${IMAGE_ID}-rootfs.tar.zst"
    fi
}

case "$TARGET" in
    cloud)  build_cloud ;;
    rootfs) build_rootfs ;;
    all)
        build_cloud
        build_rootfs
        ;;
esac

echo "==> Generating SHA256SUMS..."
(
    cd "$OUT_DIR"
    rm -f SHA256SUMS
    sha256sum *.qcow2 *.raw.zst *.tar.zst 2>/dev/null > SHA256SUMS || true
)

echo "==> Done! Artifacts in $OUT_DIR:"
ls -lh "$OUT_DIR"
