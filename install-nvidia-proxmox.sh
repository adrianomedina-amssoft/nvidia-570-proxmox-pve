#!/usr/bin/env bash
# install-nvidia-proxmox.sh
# Installs NVIDIA 570.133.07 driver on Proxmox VE with kernel 6.17+
# Applies compatibility patches for: EXTRA_CFLAGS removal, del_timer_sync rename,
# DRM fb_create/mode_valid API changes, pfn_to_pfn_t removal, GPL symbol workaround.
#
# Tested on: Proxmox VE 8.x, kernel 6.17.13-2-pve, GTX 1080 (Pascal)
# Compatible with: any NVIDIA GPU supported by driver 570.x (Maxwell+)
#
# Usage:
#   git clone https://github.com/YOUR_USERNAME/nvidia-570-proxmox-pve.git
#   cd nvidia-570-proxmox-pve && bash install-nvidia-proxmox.sh

set -euo pipefail

DRIVER_VERSION="570.133.07"
DRIVER_SHA256="2d43e64c581be5ef554de9888b1aa90037ef6d45f54284d3d9dcedc08dc4dc26"
DRIVER_URL="https://us.download.nvidia.com/XFree86/Linux-x86_64/${DRIVER_VERSION}/NVIDIA-Linux-x86_64-${DRIVER_VERSION}.run"
WORK_DIR="/tmp/nvidia-install-${DRIVER_VERSION}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOG_FILE="${WORK_DIR}/build.log"

# Colors
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'

info()    { echo -e "${BLUE}[INFO]${NC} $*"; }
success() { echo -e "${GREEN}[OK]${NC} $*"; }
warn()    { echo -e "${YELLOW}[WARN]${NC} $*"; }
die()     { echo -e "${RED}[ERROR]${NC} $*" >&2; exit 1; }

# ──────────────────────────────────────────────
# FUNCTION DEFINITIONS (must come before calls)
# ──────────────────────────────────────────────

_apply_inline_patches() {
    local SRC="$1"
    local K="${SRC}/kernel"

    # ── Patch 1: Kbuild — propagate EXTRA_CFLAGS to ccflags-y (removed in 6.17) ──
    info "  [1/6] Kbuild: EXTRA_CFLAGS → ccflags-y"
    # Insert ccflags-y += $(EXTRA_CFLAGS) just before the WARNINGS_AS_ERRORS block
    sed -i '/^WARNINGS_AS_ERRORS/i # Kernel 6.17+ removed automatic EXTRA_CFLAGS -> ccflags-y propagation\nccflags-y += $(EXTRA_CFLAGS)\n' \
        "${K}/Kbuild"

    # ── Patch 2: del_timer_sync → timer_delete_sync (renamed in kernel 6.15) ──
    info "  [2/6] del_timer_sync → timer_delete_sync"
    # \b word boundary: will NOT match nv_drm_del_timer_sync (preceded by _)
    for f in \
        "${K}/nvidia/nv.c" \
        "${K}/nvidia/nv-nano-timer.c" \
        "${K}/nvidia-modeset/nvidia-modeset-linux.c" \
        "${K}/nvidia-drm/nvidia-drm-os-interface.c"; do
        sed -i 's/\bdel_timer_sync\b/timer_delete_sync/g' "$f"
    done

    # ── Patch 3: DRM fb_create + drm_helper_mode_fill_fb_struct (changed in 6.15) ──
    info "  [3/6] DRM fb_create / drm_helper_mode_fill_fb_struct API"
    python3 - "${K}" << 'PYEOF'
import sys
kdir = sys.argv[1]

# nvidia-drm-fb.h — add version.h include + drm_format_info * param
with open(f"{kdir}/nvidia-drm/nvidia-drm-fb.h") as f: txt = f.read()
txt = txt.replace('#include "nvidia-drm-conftest.h"',
                  '#include "nvidia-drm-conftest.h"\n#include <linux/version.h>')
txt = txt.replace(
    'struct drm_framebuffer *nv_drm_internal_framebuffer_create(\n    struct drm_device *dev,\n    struct drm_file *file,\n    struct drm_mode_fb_cmd2 *cmd);',
    'struct drm_framebuffer *nv_drm_internal_framebuffer_create(\n    struct drm_device *dev,\n    struct drm_file *file,\n#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 15, 0)\n    const struct drm_format_info *info,\n#endif\n    struct drm_mode_fb_cmd2 *cmd);')
with open(f"{kdir}/nvidia-drm/nvidia-drm-fb.h", "w") as f: f.write(txt)

# nvidia-drm-fb.c — add version.h, update function sig, update drm_helper call
with open(f"{kdir}/nvidia-drm/nvidia-drm-fb.c") as f: txt = f.read()
txt = txt.replace('#include "nvidia-drm-conftest.h" /* NV_DRM_ATOMIC_MODESET_AVAILABLE */',
                  '#include "nvidia-drm-conftest.h" /* NV_DRM_ATOMIC_MODESET_AVAILABLE */\n#include <linux/version.h>')
txt = txt.replace(
    'struct drm_framebuffer *nv_drm_internal_framebuffer_create(\n    struct drm_device *dev,\n    struct drm_file *file,\n    struct drm_mode_fb_cmd2 *cmd)',
    'struct drm_framebuffer *nv_drm_internal_framebuffer_create(\n    struct drm_device *dev,\n    struct drm_file *file,\n#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 15, 0)\n    const struct drm_format_info *info,\n#endif\n    struct drm_mode_fb_cmd2 *cmd)')
txt = txt.replace(
    '    drm_helper_mode_fill_fb_struct(\n        #if defined(NV_DRM_HELPER_MODE_FILL_FB_STRUCT_HAS_DEV_ARG)\n        dev,\n        #endif\n        &nv_fb->base,\n        cmd);',
    '    drm_helper_mode_fill_fb_struct(\n        #if defined(NV_DRM_HELPER_MODE_FILL_FB_STRUCT_HAS_DEV_ARG)\n        dev,\n        #endif\n        &nv_fb->base,\n        #if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 15, 0)\n        info,\n        #endif\n        cmd);')
with open(f"{kdir}/nvidia-drm/nvidia-drm-fb.c", "w") as f: f.write(txt)

# nvidia-drm-drv.c — update nv_drm_framebuffer_create signature
with open(f"{kdir}/nvidia-drm/nvidia-drm-drv.c") as f: txt = f.read()
txt = txt.replace('#include "nvidia-drm-conftest.h" /* NV_DRM_AVAILABLE and NV_DRM_DRM_GEM_H_PRESENT */',
                  '#include "nvidia-drm-conftest.h" /* NV_DRM_AVAILABLE and NV_DRM_DRM_GEM_H_PRESENT */\n#include <linux/version.h>')
old_sig = ('static struct drm_framebuffer *nv_drm_framebuffer_create(\n'
           '    struct drm_device *dev,\n'
           '    struct drm_file *file,\n'
           '    #if defined(NV_DRM_HELPER_MODE_FILL_FB_STRUCT_HAS_CONST_MODE_CMD_ARG)\n'
           '    const struct drm_mode_fb_cmd2 *cmd\n'
           '    #else\n'
           '    struct drm_mode_fb_cmd2 *cmd\n'
           '    #endif\n'
           ')\n'
           '{\n'
           '    struct drm_mode_fb_cmd2 local_cmd;\n'
           '    struct drm_framebuffer *fb;\n'
           '\n'
           '    local_cmd = *cmd;\n'
           '\n'
           '    fb = nv_drm_internal_framebuffer_create(\n'
           '            dev,\n'
           '            file,\n'
           '            &local_cmd);\n'
           '\n'
           '    #if !defined(NV_DRM_HELPER_MODE_FILL_FB_STRUCT_HAS_CONST_MODE_CMD_ARG)\n'
           '    *cmd = local_cmd;\n'
           '    #endif\n'
           '\n'
           '    return fb;\n'
           '}')
new_sig = ('static struct drm_framebuffer *nv_drm_framebuffer_create(\n'
           '    struct drm_device *dev,\n'
           '    struct drm_file *file,\n'
           '    #if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 15, 0)\n'
           '    const struct drm_format_info *info,\n'
           '    const struct drm_mode_fb_cmd2 *cmd\n'
           '    #elif defined(NV_DRM_HELPER_MODE_FILL_FB_STRUCT_HAS_CONST_MODE_CMD_ARG)\n'
           '    const struct drm_mode_fb_cmd2 *cmd\n'
           '    #else\n'
           '    struct drm_mode_fb_cmd2 *cmd\n'
           '    #endif\n'
           ')\n'
           '{\n'
           '    struct drm_mode_fb_cmd2 local_cmd;\n'
           '    struct drm_framebuffer *fb;\n'
           '\n'
           '    local_cmd = *cmd;\n'
           '\n'
           '    fb = nv_drm_internal_framebuffer_create(\n'
           '            dev,\n'
           '            file,\n'
           '            #if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 15, 0)\n'
           '            info,\n'
           '            #endif\n'
           '            &local_cmd);\n'
           '\n'
           '    #if !defined(NV_DRM_HELPER_MODE_FILL_FB_STRUCT_HAS_CONST_MODE_CMD_ARG) && \\\n'
           '        LINUX_VERSION_CODE < KERNEL_VERSION(6, 15, 0)\n'
           '    *cmd = local_cmd;\n'
           '    #endif\n'
           '\n'
           '    return fb;\n'
           '}')
if old_sig not in txt:
    raise RuntimeError("Could not find nv_drm_framebuffer_create in nvidia-drm-drv.c — source may have changed")
txt = txt.replace(old_sig, new_sig)
with open(f"{kdir}/nvidia-drm/nvidia-drm-drv.c", "w") as f: f.write(txt)
PYEOF

    # ── Patch 4: mode_valid signature change (6.15: returns enum drm_mode_status + const mode) ──
    info "  [4/6] mode_valid: int → enum drm_mode_status + const"
    sed -i 's|^#include "nvidia-drm-conftest.h" /\* NV_DRM_ATOMIC_MODESET_AVAILABLE \*/|#include "nvidia-drm-conftest.h" /* NV_DRM_ATOMIC_MODESET_AVAILABLE */\n#include <linux/version.h>|' \
        "${K}/nvidia-drm/nvidia-drm-connector.c"
    python3 - "${K}/nvidia-drm/nvidia-drm-connector.c" << 'PYEOF'
import sys
with open(sys.argv[1]) as f: txt = f.read()
old = ('static int nv_drm_connector_mode_valid(struct drm_connector    *connector,\n'
       '                                       struct drm_display_mode *mode)')
new = ('#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 15, 0)\n'
       'static enum drm_mode_status nv_drm_connector_mode_valid(struct drm_connector    *connector,\n'
       '                                       const struct drm_display_mode *mode)\n'
       '#else\n'
       'static int nv_drm_connector_mode_valid(struct drm_connector    *connector,\n'
       '                                       struct drm_display_mode *mode)\n'
       '#endif')
if old not in txt:
    raise RuntimeError("Could not find nv_drm_connector_mode_valid — source may have changed")
with open(sys.argv[1], "w") as f: f.write(txt.replace(old, new))
PYEOF

    # ── Patch 5: pfn_to_pfn_t removed; vmf_insert_mixed now takes unsigned long ──
    info "  [5/6] vmf_insert_mixed: pfn_to_pfn_t(pfn) → pfn"
    sed -i 's/vmf_insert_mixed(vma, address, pfn_to_pfn_t(pfn))/vmf_insert_mixed(vma, address, pfn)/' \
        "${K}/nvidia-drm/nvidia-drm-gem-user-memory.c"

    # ── Patch 6: nv-mm.h — bypass GPL-only __vma_start_write via ACCESS_PRIVATE ──
    info "  [6/6] nv-mm.h: vm_flags_set/clear → ACCESS_PRIVATE"
    python3 - "${K}/common/inc/nv-mm.h" << 'PYEOF'
import sys
with open(sys.argv[1]) as f: txt = f.read()
txt = txt.replace(
    '#if defined(NV_VM_AREA_STRUCT_HAS_CONST_VM_FLAGS)\n    vm_flags_set(vma, flags);\n#else',
    '#if defined(NV_VM_AREA_STRUCT_HAS_CONST_VM_FLAGS)\n    /* Use ACCESS_PRIVATE to avoid calling vma_start_write (GPL-only __vma_start_write).\n     * Safe: NVIDIA mmap ops are called with mm write lock already held. */\n    ACCESS_PRIVATE(vma, __vm_flags) |= flags;\n#else')
txt = txt.replace(
    '#if defined(NV_VM_AREA_STRUCT_HAS_CONST_VM_FLAGS)\n    vm_flags_clear(vma, flags);\n#else',
    '#if defined(NV_VM_AREA_STRUCT_HAS_CONST_VM_FLAGS)\n    /* Use ACCESS_PRIVATE to avoid calling vma_start_write (GPL-only __vma_start_write). */\n    ACCESS_PRIVATE(vma, __vm_flags) &= ~flags;\n#else')
with open(sys.argv[1], "w") as f: f.write(txt)
PYEOF
}

# ──────────────────────────────────────────────
# 1. Pre-flight checks
# ──────────────────────────────────────────────
[[ $EUID -eq 0 ]] || die "Run as root: sudo bash $0"

info "Checking for NVIDIA GPU..."
lspci | grep -i nvidia || die "No NVIDIA GPU detected. Aborting."

KERNEL=$(uname -r)
info "Kernel: ${KERNEL}"
# Accept 6.15+ and 7.x+; warn for anything else (too old or unexpected)
if [[ ! "${KERNEL}" =~ ^6\.1[5-9] ]] && \
   [[ ! "${KERNEL}" =~ ^6\.[2-9][0-9]* ]] && \
   [[ ! "${KERNEL}" =~ ^[7-9]\. ]]; then
    warn "This script was tested on kernel 6.17.x-pve."
    warn "Your kernel ${KERNEL} may not need all patches or may need additional ones."
    read -r -p "Continue anyway? [y/N] " resp
    [[ "${resp,,}" == "y" ]] || exit 0
fi

mkdir -p "${WORK_DIR}"

# ──────────────────────────────────────────────
# 2. Install dependencies
# ──────────────────────────────────────────────
info "Installing build dependencies..."
apt-get update -qq
apt-get install -y gcc make libc6-dev wget "proxmox-headers-${KERNEL}"
success "Dependencies installed."

# ──────────────────────────────────────────────
# 3. Remove conflicting Debian NVIDIA packages
# ──────────────────────────────────────────────
NVIDIA_PKGS=$(dpkg -l | awk '/^ii.*nvidia/{print $2}' | tr '\n' ' ')
if [[ -n "${NVIDIA_PKGS}" ]]; then
    info "Removing Debian NVIDIA packages: ${NVIDIA_PKGS}"
    # shellcheck disable=SC2086
    apt-get purge -y ${NVIDIA_PKGS}
    success "Debian NVIDIA packages removed."
else
    info "No Debian NVIDIA packages found."
fi

# ──────────────────────────────────────────────
# 4. Download driver and verify integrity
# ──────────────────────────────────────────────
RUNFILE="${WORK_DIR}/NVIDIA-Linux-x86_64-${DRIVER_VERSION}.run"

if [[ -f "${RUNFILE}" ]]; then
    info "Verifying existing download..."
    echo "${DRIVER_SHA256}  ${RUNFILE}" | sha256sum --check --quiet \
        || { warn "Checksum mismatch on cached file, re-downloading..."; rm -f "${RUNFILE}"; }
fi

if [[ ! -f "${RUNFILE}" ]]; then
    info "Downloading NVIDIA ${DRIVER_VERSION}..."
    wget --https-only -q --show-progress "${DRIVER_URL}" -O "${RUNFILE}"
    info "Verifying download integrity..."
    echo "${DRIVER_SHA256}  ${RUNFILE}" | sha256sum --check --quiet \
        || die "SHA256 checksum mismatch! Download may be corrupted. Aborting."
    success "Download verified."
fi

chmod +x "${RUNFILE}"

# ──────────────────────────────────────────────
# 5. Extract driver source
# ──────────────────────────────────────────────
SRC_DIR="${WORK_DIR}/src"
if [[ -d "${SRC_DIR}" ]]; then
    info "Source already extracted at ${SRC_DIR}, skipping."
else
    info "Extracting driver source..."
    bash "${RUNFILE}" --extract-only --target "${SRC_DIR}"
    success "Extraction complete."
fi

# ──────────────────────────────────────────────
# 6. Apply kernel 6.15+ compatibility patches
# ──────────────────────────────────────────────
info "Applying compatibility patches for kernel 6.15+..."

PATCH_FILE="${SCRIPT_DIR}/patches/nvidia-570-kernel617.patch"
if [[ -f "${PATCH_FILE}" ]]; then
    info "Applying patch from ${PATCH_FILE}..."
    # -p3 strips /tmp/nv-orig/ leaving kernel/... which matches inside SRC_DIR
    patch -p3 -d "${SRC_DIR}" < "${PATCH_FILE}"
    success "Patch applied via patch file."
else
    warn "Patch file not found, applying patches inline..."
    _apply_inline_patches "${SRC_DIR}"
    success "All patches applied."
fi

# ──────────────────────────────────────────────
# 7. Build kernel modules
# ──────────────────────────────────────────────
info "Building kernel modules (this may take a few minutes)..."
info "Full build log: ${LOG_FILE}"
if ! make -j"$(nproc)" -C "${SRC_DIR}/kernel" KERNEL_UNAME="${KERNEL}" modules \
        > "${LOG_FILE}" 2>&1; then
    echo ""
    warn "Build failed. Last 30 lines of log:"
    tail -30 "${LOG_FILE}"
    die "Build failed. Full log at ${LOG_FILE}"
fi
success "Kernel modules built."

# ──────────────────────────────────────────────
# 8. Install kernel modules
# ──────────────────────────────────────────────
info "Installing kernel modules..."
make -C "${SRC_DIR}/kernel" KERNEL_UNAME="${KERNEL}" modules_install >> "${LOG_FILE}" 2>&1
depmod -a "${KERNEL}"
success "Kernel modules installed."

# ──────────────────────────────────────────────
# 9. Install NVIDIA userspace (libraries, nvidia-smi, etc.)
# ──────────────────────────────────────────────
info "Installing NVIDIA userspace components..."
bash "${RUNFILE}" \
    --no-questions --ui=none --no-x-check \
    --no-kernel-modules \
    --no-check-for-alternate-installs \
    >> "${LOG_FILE}" 2>&1
success "Userspace installed."

# ──────────────────────────────────────────────
# 10. Load module and verify
# ──────────────────────────────────────────────
info "Loading nvidia module..."
modprobe nvidia

echo ""
success "Installation complete! Driver version: ${DRIVER_VERSION}"
echo ""
nvidia-smi
