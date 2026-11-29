# CachyOS Server Edition — Cloud Images & Container Rootfs

Declarative `mkosi`-based build pipeline for CachyOS Server Edition cloud VM images (`.qcow2`, `.raw.zst`) and container rootfs tarballs (`-rootfs.tar.zst`).

## Artifacts

| Artifact | Format | Target Use Cases |
|---|---|---|
| `cachyos-server-<tier>.qcow2` | Compressed QCOW2 (Hybrid BIOS + UEFI GPT + `cloud-init`) | Proxmox VE, KVM/libvirt, OpenStack, Vultr, DigitalOcean |
| `cachyos-server-<tier>.raw.zst` | Compressed raw GPT disk | Hetzner Cloud (via Packer/hcloud-upload-image), AWS AMI, GCP |
| `cachyos-server-<tier>-rootfs.tar.zst` | Clean container rootfs tarball (no kernel) | Proxmox LXC, Incus/LXC, chroot/container bases |

### Architecture Tiers
* **`x86_64`** — Generic baseline; recommended default for shared-vCPU cloud fleets where older/masked vCPU models may lack AVX2.
* **`x86_64_v3`** — AVX2/BMI2 optimized CachyOS repos; recommended for modern cloud/KVM/Proxmox VMs.
* **`x86_64_v4`** — AVX-512 optimized for bare-metal / dedicated hosts.
* **`znver4`** — AMD Zen 4 optimized (`cachyos-znver4` repos) for EPYC Genoa/Bergamo/Siena and Ryzen 7000/9000 servers.

## Cloud Image Defaults
* **Kernel & Boot:** `linux-cachyos-server` with **hybrid BIOS + UEFI GRUB** (`bios-boot` + ESP partitions), booting out-of-the-box on both legacy BIOS (Hetzner, DigitalOcean, SeaBIOS) and UEFI (OVMF, AWS Nitro, modern bare metal) hosts.
* **Settings:** `cachyos-server-settings` (BBR + `fq`, THP tuning, server I/O schedulers, journald/coredump/timesyncd defaults, opt-in SSH/nftables templates).
* **Networking:** `systemd-networkd` + `systemd-resolved` (managed by `cloud-init`, with non-blocking DHCP fallback in `20-ethernet.network`).
* **Access:** Default user `cachyos` (`wheel` + passwordless `sudo`), locked root (`RootPassword=hashed:!`), and SSH password auth disabled (`cloud-init` injects SSH keys from hoster metadata).
* **Auto-resize:** `growpart` + `resizefs` expand `/` automatically on first boot.
* **Guest integration:** `qemu-guest-agent` enabled; serial console (`ttyS0,115200n8`) + `tty0` configured.
* **First-boot hygiene:** `mkosi` resets `/etc/machine-id`, SSH host keys are removed, and `cachyos-pacman-init.service` initializes a fresh local pacman keyring on first boot before `cloud-init-network`.

## Building Locally

Requires `mkosi`, `grub`, `qemu-img`, `zstd`, `dosfstools`, `mtools`, `e2fsprogs`, `cpio`, and `systemd-ukify` on Arch/CachyOS:

```bash
sudo pacman -S mkosi grub qemu-img zstd dosfstools mtools e2fsprogs cpio systemd-ukify
```

Build cloud image + container rootfs for `x86_64_v3` (artifacts are written to `dist/`):

```bash
./build.sh all x86_64_v3
```

## Hoster Deployment Examples

### Proxmox VE (Cloud-Init VM)
```bash
qm create 9000 --name cachyos-server --memory 2048 --cores 2 --cpu host \
  --net0 virtio,bridge=vmbr0 --bios ovmf --machine q35 --agent enabled=1
qm importdisk 9000 dist/cachyos-server-x86-64-v3.qcow2 local-lvm
qm set 9000 --scsihw virtio-scsi-pci --scsi0 local-lvm:vm-9000-disk-0
qm set 9000 --ide2 local-lvm:cloudinit --boot order=scsi0 --serial0 socket --vga serial0
qm set 9000 --ipconfig0 ip=dhcp --sshkeys ~/.ssh/id_ed25519.pub
qm template 9000
```

### Local Test with QEMU + NoCloud
```bash
cloud-localds seed.iso user-data.yaml
qemu-system-x86_64 -enable-kvm -cpu host -m 2048 -smp 2 \
  -drive if=pflash,format=raw,readonly=on,file=/usr/share/edk2/x64/OVMF_CODE.4m.fd \
  -drive file=dist/cachyos-server-x86-64-v3.qcow2,if=virtio \
  -drive file=seed.iso,format=raw,if=virtio \
  -netdev user,id=net0,hostfwd=tcp::2222-:22 -device virtio-net-pci,netdev=net0 \
  -nographic
```

## Signing & Publishing a Release

Trigger the **Build CachyOS Server Images** workflow with `publish: true` to create a draft GitHub Release containing all artifacts and a combined `SHA256SUMS`, then sign locally with the offline CachyOS release key:

```bash
TAG="2026.11.29"
gh release download "$TAG" -R CachyOS/Server-Edition -p SHA256SUMS
gpg --detach-sign SHA256SUMS
gh release upload "$TAG" -R CachyOS/Server-Edition SHA256SUMS.sig
gh release edit "$TAG" -R CachyOS/Server-Edition --draft=false
```
