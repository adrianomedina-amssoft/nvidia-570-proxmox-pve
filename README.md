# drive-nvidia-gtx1080-570-proxmox9-pve

> **Aviso / Disclaimer**
>
> Este projeto **não tem nenhum vínculo com a NVIDIA Corporation**.
> Esta é uma compilação e adaptação independente do driver para a GTX 1080, criada internamente por nós para resolver um problema real de compatibilidade com o Proxmox VE 9 (kernel 6.17+).
> Estamos compartilhando aqui para ajudar outros usuários com o mesmo problema e para que a comunidade possa contribuir com melhorias e suporte a versões futuras do Proxmox.
>
> NVIDIA, GeForce e GTX são marcas registradas da NVIDIA Corporation.

---

Script to install **NVIDIA driver 570.133.07** on **Proxmox VE** with **kernel 6.17+**, including all necessary compatibility patches.

## Why this exists

The official Debian/Proxmox NVIDIA packages (550.x) do not compile on kernel 6.17+ due to several breaking kernel API changes. This script patches the NVIDIA 570.133.07 sources and compiles them from scratch.

**Tested on:**
- Proxmox VE 9.x
- Kernel `6.17.13-2-pve`
- NVIDIA GeForce GTX 1080 (Pascal / GP104)

**Compatible GPUs:** Any NVIDIA GPU supported by driver 570.x (Maxwell architecture and newer — GTX 900+, RTX series, etc.)

---

## Quick Start

```bash
# Option 1: Clone and run
git clone https://github.com/adrianomedina-amssoft/nvidia-570-proxmox-pve
cd nvidia-570-proxmox-pve
bash install-nvidia-proxmox.sh
```

After installation, verify:
```
+-----------------------------------------------------------------------------------------+
| NVIDIA-SMI 570.133.07   Driver Version: 570.133.07    CUDA Version: 12.8               |
|-----------------------------------------+------------------------+----------------------+
|   0  NVIDIA GeForce GTX 1080        Off |   00000000:01:00.0 Off |                  N/A |
| 41%   48C    P0             36W / 180W  |       0MiB /   8192MiB |      0%      Default |
```

---

## What the script does

1. **Checks prerequisites** — detects NVIDIA GPU, verifies kernel version
2. **Installs dependencies** — `proxmox-headers-$(uname -r)`, `gcc`, `make`, `libc6-dev`
3. **Removes Debian NVIDIA packages** — avoids conflicts with the `.run` installer
4. **Downloads** `NVIDIA-Linux-x86_64-570.133.07.run` from NVIDIA servers
5. **Extracts** the source tree
6. **Applies 6 compatibility patches** (see below)
7. **Compiles** kernel modules with `make -j$(nproc)`
8. **Installs** kernel modules and userspace tools
9. **Loads** the module and runs `nvidia-smi`

---

## Compatibility Patches Explained

### Patch 1 — `Kbuild`: `EXTRA_CFLAGS` → `ccflags-y`
**Kernel version:** 6.17+  
`EXTRA_CFLAGS` is no longer automatically propagated to `ccflags-y` by the kernel build system. Without this fix, all NVIDIA include paths are missing, causing hundreds of "file not found" errors.

### Patch 2 — `del_timer_sync` → `timer_delete_sync`
**Kernel version:** 6.15+  
The kernel timer API function was renamed. Affects:
- `nvidia/nv.c`
- `nvidia/nv-nano-timer.c`
- `nvidia-modeset/nvidia-modeset-linux.c`
- `nvidia-drm/nvidia-drm-os-interface.c` (only the kernel call, not NVIDIA's own `nv_drm_del_timer_sync`)

### Patch 3 — DRM `fb_create` / `drm_helper_mode_fill_fb_struct` API
**Kernel version:** 6.15+  
Both functions gained a new `const struct drm_format_info *info` parameter. The `fb_create` callback in `drm_mode_config_funcs` must match exactly or the module won't link.  
Affects: `nvidia-drm/nvidia-drm-drv.c`, `nvidia-drm/nvidia-drm-fb.c`, `nvidia-drm/nvidia-drm-fb.h`

### Patch 4 — `mode_valid` return type and `const` mode
**Kernel version:** 6.15+  
The `drm_connector_helper_funcs.mode_valid` callback now returns `enum drm_mode_status` (was `int`) and receives `const struct drm_display_mode *`.  
Affects: `nvidia-drm/nvidia-drm-connector.c`

### Patch 5 — `pfn_to_pfn_t` removed from `vmf_insert_mixed`
**Kernel version:** 6.17+  
`vmf_insert_mixed()` now takes a plain `unsigned long pfn` directly; `pfn_to_pfn_t()` no longer exists.  
Affects: `nvidia-drm/nvidia-drm-gem-user-memory.c`

### Patch 6 — `__vma_start_write` GPL symbol workaround
**Kernel version:** 6.3+  
`vm_flags_set()` and `vm_flags_clear()` now call `vma_start_write()` → `__vma_start_write()`, which is `EXPORT_SYMBOL_GPL`. Proprietary modules cannot use it.  
**Fix:** Use `ACCESS_PRIVATE(vma, __vm_flags)` directly (just a compiler cast, not GPL-restricted). This is safe because NVIDIA's mmap operations are always called with the mm write lock already held.  
Affects: `kernel/common/inc/nv-mm.h`

---

## Requirements

| Requirement | Version |
|---|---|
| Proxmox VE | 9.x |
| Kernel | 6.15+ (tested on 6.17.13-2-pve) |
| NVIDIA GPU | Maxwell+ (GTX 900 series or newer) |
| Disk space | ~1 GB (sources + build) |
| Internet | Required to download driver |

---

## Troubleshooting

**`nvidia-smi` shows "driver not loaded" after reboot**  
Check if Secure Boot is enabled: `mokutil --sb-state`. If so, you need to sign the modules or disable Secure Boot in BIOS.

**Build fails with new errors on a different kernel version**  
Open an issue with your kernel version and the build log. The patches may need adjustments for kernels beyond 6.17.

**`ERROR: Unable to load the 'nvidia-drm' kernel module`**  
Make sure `nouveau` is blacklisted:
```bash
echo "blacklist nouveau" > /etc/modprobe.d/blacklist-nouveau.conf
update-initramfs -u
reboot
```

**Want to uninstall?**
```bash
/usr/bin/nvidia-uninstall
```

---

## How the patch file was generated

```bash
# Extract original source
bash NVIDIA-Linux-x86_64-570.133.07.run --extract-only --target /tmp/nv-orig

# Apply patches manually (as described above)
# ...

# Generate unified diff
diff -ru --exclude="*.o" --exclude="*.ko" --exclude="*.mod" \
  --exclude="*.cmd" --exclude="*.d" \
  /tmp/nv-orig/kernel /tmp/nv-patched/kernel \
  > patches/nvidia-570-kernel617.patch
```

---

## License

The patches in this repository are released under the MIT License.  
NVIDIA driver source code is © NVIDIA Corporation and subject to its own license terms.
