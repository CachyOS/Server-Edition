# CachyOS Server Edition — Cloud Images & Rootfs

Declarative `mkosi`-based build pipeline for CachyOS Server Edition cloud VM images (`.qcow2`, `.raw.zst`) and rootfs tarballs (`-rootfs.tar.zst`).

## Artifacts

| Artifact | Format | Target Use Cases |
|---|---|---|
| `cachyos-server-<tier>.qcow2` | Compressed QCOW2 (UEFI GPT + `cloud-init`) | Proxmox VE, KVM/libvirt, OpenStack, Vultr, DigitalOcean |
| `cachyos-server-<tier>.raw.zst` | Compressed raw GPT disk | Hetzner Cloud (via Packer/hcloud-upload-image), AWS AMI, GCP, bare-metal `dd` |
| `cachyos-server-<tier>-rootfs.tar.zst` | Clean rootfs tarball | Hetzner `installimage`, OVH rescue, PXE/netboot, Proxmox LXC / Incus containers |

### Architecture Tiers
* **`x86_64_v3`** *(recommended default)* — AVX2/BMI2 optimized CachyOS repos; works on virtually all modern cloud vCPUs (EPYC/Xeon).
* **`x86_64`** — Generic baseline fallback for older hypervisors.
* **`x86_64_v4`** — AVX-512 optimized for bare-metal / dedicated hosts.
* **`znver4`** — AMD Zen 4 optimized (`cachyos-znver4` repos) for EPYC Genoa/Bergamo/Siena and Ryzen 7000/9000 servers.

## Cloud Image Defaults
* **Kernel:** `linux-cachyos-server` with VirtIO, NVMe, Xen, and Hyper-V initramfs modules.
* **Settings:** `cachyos-settings` (will switch to `cachyos-server-settings` once published in the CachyOS repositories).
* **Networking:** `systemd-networkd` + `systemd-resolved` (managed by `cloud-init`, with DHCP fallback in `20-ethernet.network`).
* **Access:** Default user `cachyos` (`wheel` + passwordless `sudo`), root login and SSH password auth disabled (`cloud-init` injects SSH keys from hoster metadata).
* **Auto-resize:** `growpart` + `resizefs` expand `/` automatically on first boot.
* **Guest integration:** `qemu-guest-agent` enabled; serial console (`ttyS0,115200n8`) + `tty0` configured.
* **First-boot hygiene:** Empty `/etc/machine-id`, no baked SSH host keys, fresh pacman local master key initialized via `cachyos-pacman-init.service`.

## Building Locally

Requires `mkosi`, `qemu-img`, and `zstd` on Arch/CachyOS:

```bash
sudo pacman -S mkosi qemu-img zstd
```

Build cloud image + rootfs for `x86_64_v3`:

```bash
./build.sh all x86_64_v3
```

If `cachyos-server-settings` is not yet published in the CachyOS repository, build and inject it from a local checkout:

```bash
./build.sh all x86_64_v3 --local-server-settings ../cachyos-server-settings
```

## Hoster Deployment Examples

### Proxmox VE (Cloud-Init VM)
```bash
qm create 9000 --name cachyos-server --memory 2048 --cores 2 --cpu host \
  --net0 virtio,bridge=vmbr0 --bios ovmf --machine q35 --agent enabled=1
qm importdisk 9000 cachyos-server-x86-64-v3.qcow2 local-lvm
qm set 9000 --scsihw virtio-scsi-pci --scsi0 local-lvm:vm-9000-disk-0
qm set 9000 --ide2 local-lvm:cloudinit --boot order=scsi0 --serial0 socket --vga serial0
qm set 9000 --ipconfig0 ip=dhcp --sshkeys ~/.ssh/id_ed25519.pub
qm template 9000
```

### Hetzner Dedicated (`installimage`)
Boot into the Hetzner Rescue System and pass the rootfs tarball URL to `installimage`:
```bash
installimage -a -i https://mirror.cachyos.org/server/cachyos-server-x86-64-v3-rootfs.tar.zst ...
```

### Local Test with QEMU + NoCloud
```bash
cloud-localds seed.iso user-data.yaml
qemu-system-x86_64 -enable-kvm -cpu host -m 2048 -smp 2 \
  -drive if=pflash,format=raw,readonly=on,file=/usr/share/edk2/x64/OVMF_CODE.4m.fd \
  -drive file=cachyos-server-x86-64-v3.qcow2,if=virtio \
  -drive file=seed.iso,format=raw,if=virtio \
  -netdev user,id=net0,hostfwd=tcp::2222-:22 -device virtio-net-pci,netdev=net0 \
  -nographic
```
