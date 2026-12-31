#!/bin/bash

# Exit on any error
set -e

# ==========================================
# Argument Parsing
# ==========================================
if [ -z "$1" ]; then
    echo "[!] Error: No device specified."
    echo "Usage: $0 <device_name> [ksu] [miui|aosp]"
    echo "Example: $0 lmi"
    echo "         $0 lmi ksu"
    echo "         $0 lmi ksu miui"
    echo "         $0 lmi aosp"
    exit 1
fi

DEVICE_NAME="$1"
export DEVICE_NAME
DEFCONFIG="${DEVICE_NAME}_defconfig"
DEFCONFIG_PATH="arch/arm64/configs/${DEFCONFIG}"

if [ ! -f "$DEFCONFIG_PATH" ]; then
    echo "[!] Error: Defconfig not found at $DEFCONFIG_PATH"
    echo "[!] Please verify the device name and try again."
    exit 1
fi

ENABLE_KSU=0
ENABLE_DROIDSPACES=0
ENABLE_GPUOC=0
ENABLE_GPUFLOOR=0
TARGET_OS="both"

shift
# Parse remaining arguments loosely
for arg in "$@"; do
    case "$arg" in
        ksu) ENABLE_KSU=1 ;;
        droidspaces) ENABLE_DROIDSPACES=1 ;;
        gpuoc) ENABLE_GPUOC=1 ;;
        gpufloor) ENABLE_GPUFLOOR=1 ;;
        miui) TARGET_OS="miui" ;;
        aosp) TARGET_OS="aosp" ;;
    esac
done

# ==========================================
# Configuration & Environment
# ==========================================
KERNEL_DIR="$(pwd)"
TOOLCHAIN_BIN="${TOOLCHAIN_BIN:-$HOME/clang/bin}"

export PATH="${TOOLCHAIN_BIN}:${PATH}"
export ARCH="arm64"
export SUBARCH="arm64"

# ccache Setup
export CCACHE_DIR="$HOME/.cache/ccache_mikernel"
export CCACHE_EXEC=$(command -v ccache)

if [ -z "$CCACHE_EXEC" ]; then
    echo "[!] ccache not found! Please install ccache first."
    exit 1
fi

export USE_CCACHE=1

# The setup scripts below are piped into bash, so a failed download is not an
# error for the shell. Stop instead of shipping a kernel without the component.
require_component() { # <name> <path that its setup creates>
    if [ ! -e "$2" ]; then
        echo "[!] Error: $1 setup failed ($2 is missing)."
        exit 1
    fi
}
# The toolchain is unpacked fresh on CI, so its mtime changes every run and
# ccache's default compiler check would treat it as a new compiler. Identify
# it by its version string instead.
export CCACHE_COMPILERCHECK="string:$(clang --version 2>/dev/null | head -1)"
export CCACHE_MAXSIZE="${CCACHE_MAXSIZE:-6G}"
export CROSS_COMPILE="aarch64-linux-gnu-"
export CROSS_COMPILE_ARM32="arm-linux-gnueabi-"

echo "[*] Checking Clang version..."
clang --version || { echo "[!] Clang not found at ${TOOLCHAIN_BIN}. Please check the path."; exit 1; }

echo "[*] Setting up ccache in $CCACHE_DIR..."
mkdir -p "$CCACHE_DIR"

# ==========================================
# KernelSU Setup
# ==========================================
BAKASU_PIN_SHA=177b01445693d697d8d0bfb03b9a07debbdd9053
if [ "$ENABLE_KSU" -eq 1 ]; then
    echo "==========================================="
    echo " [*] Initializing KernelSU (BakaSU) Setup"
    echo "==========================================="
    echo "[*] Downloading and running BakaSU remote setup script..."
    curl -LSs "https://raw.githubusercontent.com/Baka-SU/BakaSU/main/kernel/setup.sh" | bash
    require_component BakaSU drivers/kernelsu/Kconfig
    # setup.sh always takes the newest commit. Use the one that is known to work
    # here: with 35365 (e2a78aaa) a banking app reported root on cas, with this
    # one (35354) it did not. Before any change to the tree, as it is reset.
    echo " [i] Pinning BakaSU to $BAKASU_PIN_SHA"
    git -C KernelSU reset -q --hard "$BAKASU_PIN_SHA" || { echo "[!] Error: BakaSU commit not found."; exit 1; }
    echo "[+] KernelSU (BakaSU) setup finished."

    # Expose SUSFS getpriority UID filter (present in kernel code but missing
    # from BakaSU Kconfig -> default n -> feature off). Add the Kconfig entry
    # so CONFIG_KSU_SUSFS_PRIORITY_UID_FILTER can be enabled.
    if [ -f "KernelSU/kernel/Kconfig" ]; then
        if ! grep -q "KSU_SUSFS_PRIORITY_UID_FILTER" KernelSU/kernel/Kconfig; then
            python3 - <<'PYEOF'
import sys
p = "KernelSU/kernel/Kconfig"
s = open(p).read()
block = '''
config KSU_SUSFS_PRIORITY_UID_FILTER
    bool "Enable getpriority/setpriority/ioprio UID filter"
    depends on KSU_SUSFS
    default y
    help
        - Hide UIDs (10000-19999) from getpriority/setpriority/ioprio_set
          syscalls, preventing apps from enumerating existing UIDs.
'''
# place before the final endmenu (SUSFS menu close)
idx = s.rfind("\nendmenu\n")
if idx == -1:
    sys.exit("endmenu not found")
s = s[:idx] + "\n" + block + s[idx:]
open(p, "w").write(s)
PYEOF
            echo "  [i] Added KSU_SUSFS_PRIORITY_UID_FILTER to BakaSU Kconfig"
        else
            echo "  [i] KSU_SUSFS_PRIORITY_UID_FILTER already in BakaSU Kconfig"
        fi
    else
        echo "  [!] KernelSU/kernel/Kconfig not found; cannot add PRIORITY_UID_FILTER"
    fi

    echo "==========================================="
    echo " [*] Initializing NoMount Setup"
    echo "==========================================="
    echo "[*] Downloading and running NoMount remote setup script..."
    # Use NoMount master: the dev branch follows the VFS renames of mainline
    # 6.16+ (struct qstr name_snapshot) and may not build on this 4.19 tree.
    curl -LSs "https://raw.githubusercontent.com/maxsteeel/nomount/refs/heads/dev/kernel/setup.sh" | bash -s master
    require_component NoMount fs/nomount/Kconfig
    echo "[+] NoMount setup finished."

    # Capture BakaSU version for display in CI logs/artifacts
    if [ -d "KernelSU/.git" ]; then
        KSU_LOCAL_VERSION=$(git -C KernelSU rev-list --count HEAD 2>/dev/null || echo "0")
        BAKASU_VERSION_CODE=$((30000 + KSU_LOCAL_VERSION + 700))
        BAKASU_TAG_NAME=$(git -C KernelSU describe --abbrev=0 --tags 2>/dev/null || echo "v4.1.0")
        BAKASU_COMMIT_SHA=$(git -C KernelSU rev-parse --short=8 HEAD 2>/dev/null || echo "unknown")
        BAKASU_VERSION="${BAKASU_TAG_NAME}-${BAKASU_COMMIT_SHA}"
        echo "$BAKASU_VERSION" > .bakasu_version
        echo "$BAKASU_VERSION_CODE" > .bakasu_version_code
        echo "==========================================="
        echo " [i] BakaSU version code: $BAKASU_VERSION_CODE"
        echo " [i] BakaSU version name: $BAKASU_VERSION"
        echo "==========================================="
    else
        echo "[!] KernelSU git dir not found, cannot capture BakaSU version"
    fi
fi

# ==========================================
# Baseband-guard Setup
# ==========================================
echo "==========================================="
echo " [*] Initializing Baseband-guard Setup"
echo "==========================================="
echo "[*] Downloading and running Baseband-guard remote setup script..."
curl -LSs "https://raw.githubusercontent.com/vc-teahouse/Baseband-guard/main/setup.sh" | bash
require_component Baseband-guard security/baseband-guard/Kconfig

echo "[*] Patching security/Kconfig for baseband_guard..."
sed -i '/^config LSM$/,/^help$/{ /^[[:space:]]*default/ { /baseband_guard/! s/selinux/selinux,baseband_guard/ } }' security/Kconfig
echo "[+] Baseband-guard setup finished."

# ==========================================
# Component versions (KernelSU, NoMount and Baseband-guard follow upstream, so
# they are only known now; BakaSU is pinned above). Packed into the zip; the ROM port shows them.
# ==========================================
git_version() { # <dir>
    git -C "$1" log -1 --date=short --format='%h %cd' 2>/dev/null || echo "?"
}
{
    echo "kernel=$(make -s kernelversion 2>/dev/null)$(cat localversion-cip localversion-st 2>/dev/null | tr -d '\n')"
    echo "commit=$(git log -1 --date=short --format='%h %cd' 2>/dev/null)"
    if [ "$ENABLE_KSU" -eq 1 ]; then
        echo "bakasu=${BAKASU_VERSION:-?} (${BAKASU_VERSION_CODE:-?})"
        echo "susfs=$(sed -n 's/^#define SUSFS_VERSION "\(.*\)"/\1/p' include/linux/susfs.h)"
        echo "nomount=$(git -C NoMount describe --tags 2>/dev/null || git_version NoMount)"
    fi
    echo "baseband-guard=$(git_version Baseband-guard)"
    echo "vpnhide=$(sed -n 's/^#define VPNHIDE_VERSION_CODE //p' security/vpnhide/vpnhide_uapi.h)"
    echo "lz4kdr=$(sed -n 's/^#define LZ4KDR_VERSION[[:space:]]*"\(.*\)"/\1/p' lib/lz4kdr/version.h)"
} > .streak_versions
cat .streak_versions
echo "==========================================="

# ==========================================
# AnyKernel3 Setup
# ==========================================
echo "==========================================="
echo " [*] Initializing AnyKernel3 Workspace"
echo "==========================================="
rm -rf anykernel
echo "[*] Cloning AnyKernel3..."
git clone https://github.com/osm0sis/AnyKernel3 -b master --single-branch --depth=1 anykernel
echo "[+] AnyKernel3 cloned successfully."
cp .streak_versions anykernel/streak_versions.txt

# Replace the osm0sis default boot-install flow (dump_boot/write_boot) with an
# AstideLabs-style flow that moves kernels/$os/Image into $AKHOME/Image and
# uses split_boot + flash_boot + flash_generic dtbo. The osm0sis default never
# moves Image into $AKHOME/Image, so it repacks the OLD dumped kernel and the
# new kernel is silently ignored (flash reports success but version unchanged).
bash "$(dirname "$0")/patch_ak3.sh" "anykernel/anykernel.sh"
echo "==========================================="

# ==========================================
# Optional GPU table changes:
#   gpuoc    -> 820 MHz (NOM_L3) + 670 MHz
#   gpufloor -> 257 MHz (MIN_SVS) low-power floor level
# ==========================================
GPU_DTSI="arch/arm64/boot/dts/vendor/qcom/kona-v2-gpu.dtsi"
GPU_PATCH_ARGS=()
[ "$ENABLE_GPUOC" -eq 1 ] && GPU_PATCH_ARGS+=(--oc)
[ "$ENABLE_GPUFLOOR" -eq 1 ] && GPU_PATCH_ARGS+=(--floor)
if [ "${#GPU_PATCH_ARGS[@]}" -gt 0 ]; then
    echo "==========================================="
    echo " [*] Patching GPU frequency table: ${GPU_PATCH_ARGS[*]}"
    echo "==========================================="
    cp -a "$GPU_DTSI" "${GPU_DTSI}.orig"
    # Restore the stock GPU table when the script exits, even on failure
    trap 'if [ -f "${GPU_DTSI}.orig" ]; then mv -f "${GPU_DTSI}.orig" "$GPU_DTSI"; fi' EXIT
    python3 "$(dirname "$0")/patch_gpu_oc.py" "${GPU_PATCH_ARGS[@]}" "$GPU_DTSI"
fi

# ==========================================
# Modular Build Function
# ==========================================
build_target() {
    local OS_TYPE=$1
    echo "==========================================="
    echo " Starting Kernel Compilation for ${DEVICE_NAME} (Target: $OS_TYPE)"
    echo "==========================================="
    
    local OUT_DIR="${KERNEL_DIR}/out_${OS_TYPE}"
    
    local MAKE_OPTS=(
        -j"$(nproc)"
        O="${OUT_DIR}"
        ARCH="${ARCH}"
        SUBARCH="${SUBARCH}"
        LLVM=1
        LLVM_IAS=1
        CC="ccache clang"
        HOSTCC="ccache clang"
        CROSS_COMPILE="${CROSS_COMPILE}"
        CROSS_COMPILE_ARM32="${CROSS_COMPILE_ARM32}"
        # ThinLTO cache lives outside OUT_DIR (which is wiped below) so CI
        # can keep it between runs together with ccache.
        THINLTO_CACHE_DIR="${THINLTO_CACHE_BASE:-$HOME/.cache/thinlto_mikernel}/${OS_TYPE}"
    )

    # MIUI only: tune code generation for the SM8250 CPUs.
    # Cortex-A55 (little) and Cortex-A77 (big) are both ARMv8.2, so
    # -mcpu=cortex-a55 is safe on every core; -mtune=cortex-a77 schedules
    # instructions for the big cores.
    if [ "$OS_TYPE" == "miui" ]; then
        MAKE_OPTS+=(KCFLAGS="-mcpu=cortex-a55 -mtune=cortex-a77")
    fi

    echo "[*] Cleaning ${OUT_DIR}..."
    rm -rf "${OUT_DIR}"
    mkdir -p "${OUT_DIR}"

    local DTS_SOURCE="arch/arm64/boot/dts/vendor/qcom"
    local DTS_BACKUP=".dts.bak.${OS_TYPE}"

    if [ "$OS_TYPE" == "miui" ]; then
        echo "[*] Applying MIUI DTS patches..."
        cp -a "${DTS_SOURCE}" "${DTS_BACKUP}"
        
        # Apply MIUI specific sed patches to dts
        sed -i 's/<154>/<1537>/g' ${DTS_SOURCE}/dsi-panel-j1s* || true
        sed -i 's/<154>/<1537>/g' ${DTS_SOURCE}/dsi-panel-j2* || true
        sed -i 's/<155>/<1544>/g' ${DTS_SOURCE}/dsi-panel-j3s-37-02-0a-dsc-video.dtsi || true
        sed -i 's/<155>/<1545>/g' ${DTS_SOURCE}/dsi-panel-j11-38-08-0a-fhd-cmd.dtsi || true
        sed -i 's/<155>/<1546>/g' ${DTS_SOURCE}/dsi-panel-k11a-38-08-0a-dsc-cmd.dtsi || true
        sed -i 's/<155>/<1546>/g' ${DTS_SOURCE}/dsi-panel-l11r-38-08-0a-dsc-cmd.dtsi || true
        sed -i 's/<70>/<695>/g' ${DTS_SOURCE}/dsi-panel-j11-38-08-0a-fhd-cmd.dtsi || true
        sed -i 's/<70>/<695>/g' ${DTS_SOURCE}/dsi-panel-j3s-37-02-0a-dsc-video.dtsi || true
        sed -i 's/<70>/<695>/g' ${DTS_SOURCE}/dsi-panel-k11a-38-08-0a-dsc-cmd.dtsi || true
        sed -i 's/<70>/<695>/g' ${DTS_SOURCE}/dsi-panel-l11r-38-08-0a-dsc-cmd.dtsi || true
        sed -i 's/<71>/<710>/g' ${DTS_SOURCE}/dsi-panel-j1s* || true
        sed -i 's/<71>/<710>/g' ${DTS_SOURCE}/dsi-panel-j2* || true

        sed -i 's/\/\/ mi,mdss-dsi-pan-enable-smart-fps/mi,mdss-dsi-pan-enable-smart-fps/g' ${DTS_SOURCE}/dsi-panel* || true
        sed -i 's/\/\/ mi,mdss-dsi-smart-fps-max_framerate/mi,mdss-dsi-smart-fps-max_framerate/g' ${DTS_SOURCE}/dsi-panel* || true
        sed -i 's/\/\/ qcom,mdss-dsi-pan-enable-smart-fps/qcom,mdss-dsi-pan-enable-smart-fps/g' ${DTS_SOURCE}/dsi-panel* || true
        sed -i 's/qcom,mdss-dsi-qsync-min-refresh-rate/\/\/qcom,mdss-dsi-qsync-min-refresh-rate/g' ${DTS_SOURCE}/dsi-panel* || true

        sed -i 's/120 90 60/120 90 60 50 30/g' ${DTS_SOURCE}/dsi-panel-g7a-36-02-0c-dsc-video.dtsi || true
        sed -i 's/120 90 60/120 90 60 50 30/g' ${DTS_SOURCE}/dsi-panel-g7a-37-02-0a-dsc-video.dtsi || true
        sed -i 's/120 90 60/120 90 60 50 30/g' ${DTS_SOURCE}/dsi-panel-g7a-37-02-0b-dsc-video.dtsi || true
        sed -i 's/144 120 90 60/144 120 90 60 50 48 30/g' ${DTS_SOURCE}/dsi-panel-j3s-37-02-0a-dsc-video.dtsi || true

        sed -i 's/\/\/39 00 00 00 00 00 03 51 03 FF/39 00 00 00 00 00 03 51 03 FF/g' ${DTS_SOURCE}/dsi-panel-j9-38-0a-0a-fhd-video.dtsi || true
        sed -i 's/\/\/39 00 00 00 00 00 03 51 0D FF/39 00 00 00 00 00 03 51 0D FF/g' ${DTS_SOURCE}/dsi-panel-j2-p2-1-38-0c-0a-dsc-cmd.dtsi || true
        sed -i 's/\/\/39 00 00 00 00 00 05 51 0F 8F 00 00/39 00 00 00 00 00 05 51 0F 8F 00 00/g' ${DTS_SOURCE}/dsi-panel-j1s-42-02-0a-dsc-cmd.dtsi || true
        sed -i 's/\/\/39 00 00 00 00 00 05 51 0F 8F 00 00/39 00 00 00 00 00 05 51 0F 8F 00 00/g' ${DTS_SOURCE}/dsi-panel-j1s-42-02-0a-mp-dsc-cmd.dtsi || true
        sed -i 's/\/\/39 00 00 00 00 00 05 51 0F 8F 00 00/39 00 00 00 00 00 05 51 0F 8F 00 00/g' ${DTS_SOURCE}/dsi-panel-j2-mp-42-02-0b-dsc-cmd.dtsi || true
        sed -i 's/\/\/39 00 00 00 00 00 05 51 0F 8F 00 00/39 00 00 00 00 00 05 51 0F 8F 00 00/g' ${DTS_SOURCE}/dsi-panel-j2-p2-1-42-02-0b-dsc-cmd.dtsi || true
        sed -i 's/\/\/39 00 00 00 00 00 05 51 0F 8F 00 00/39 00 00 00 00 00 05 51 0F 8F 00 00/g' ${DTS_SOURCE}/dsi-panel-j2s-mp-42-02-0a-dsc-cmd.dtsi || true
        sed -i 's/\/\/39 01 00 00 00 00 03 51 00 00/39 01 00 00 00 00 03 51 00 00/g' ${DTS_SOURCE}/dsi-panel-j2-38-0c-0a-dsc-cmd.dtsi || true
        sed -i 's/\/\/39 01 00 00 00 00 03 51 03 FF/39 01 00 00 00 00 03 51 03 FF/g' ${DTS_SOURCE}/dsi-panel-j11-38-08-0a-fhd-cmd.dtsi || true
        sed -i 's/\/\/39 01 00 00 00 00 03 51 03 FF/39 01 00 00 00 00 03 51 03 FF/g' ${DTS_SOURCE}/dsi-panel-j9-38-0a-0a-fhd-video.dtsi || true
        sed -i 's/\/\/39 01 00 00 00 00 03 51 07 FF/39 01 00 00 00 00 03 51 07 FF/g' ${DTS_SOURCE}/dsi-panel-j1u-42-02-0b-dsc-cmd.dtsi || true
        sed -i 's/\/\/39 01 00 00 00 00 03 51 07 FF/39 01 00 00 00 00 03 51 07 FF/g' ${DTS_SOURCE}/dsi-panel-j2-42-02-0b-dsc-cmd.dtsi || true
        sed -i 's/\/\/39 01 00 00 00 00 03 51 07 FF/39 01 00 00 00 00 03 51 07 FF/g' ${DTS_SOURCE}/dsi-panel-j2-p1-42-02-0b-dsc-cmd.dtsi || true
        sed -i 's/\/\/39 01 00 00 00 00 03 51 0F FF/39 01 00 00 00 00 03 51 0F FF/g' ${DTS_SOURCE}/dsi-panel-j1u-42-02-0b-dsc-cmd.dtsi || true
        sed -i 's/\/\/39 01 00 00 00 00 03 51 0F FF/39 01 00 00 00 00 03 51 0F FF/g' ${DTS_SOURCE}/dsi-panel-j2-42-02-0b-dsc-cmd.dtsi || true
        sed -i 's/\/\/39 01 00 00 00 00 03 51 0F FF/39 01 00 00 00 00 03 51 0F FF/g' ${DTS_SOURCE}/dsi-panel-j2-p1-42-02-0b-dsc-cmd.dtsi || true
        sed -i 's/\/\/39 01 00 00 00 00 05 51 07 FF 00 00/39 01 00 00 00 00 05 51 07 FF 00 00/g' ${DTS_SOURCE}/dsi-panel-j1s-42-02-0a-dsc-cmd.dtsi || true
        sed -i 's/\/\/39 01 00 00 00 00 05 51 07 FF 00 00/39 01 00 00 00 00 05 51 07 FF 00 00/g' ${DTS_SOURCE}/dsi-panel-j1s-42-02-0a-mp-dsc-cmd.dtsi || true
        sed -i 's/\/\/39 01 00 00 00 00 05 51 07 FF 00 00/39 01 00 00 00 00 05 51 07 FF 00 00/g' ${DTS_SOURCE}/dsi-panel-j2-mp-42-02-0b-dsc-cmd.dtsi || true
        sed -i 's/\/\/39 01 00 00 00 00 05 51 07 FF 00 00/39 01 00 00 00 00 05 51 07 FF 00 00/g' ${DTS_SOURCE}/dsi-panel-j2-p2-1-42-02-0b-dsc-cmd.dtsi || true
        sed -i 's/\/\/39 01 00 00 00 00 05 51 07 FF 00 00/39 01 00 00 00 00 05 51 07 FF 00 00/g' ${DTS_SOURCE}/dsi-panel-j2s-mp-42-02-0a-dsc-cmd.dtsi || true
        sed -i 's/\/\/39 01 00 00 01 00 03 51 03 FF/39 01 00 00 01 00 03 51 03 FF/g' ${DTS_SOURCE}/dsi-panel-j11-38-08-0a-fhd-cmd.dtsi || true
        sed -i 's/\/\/39 01 00 00 11 00 03 51 03 FF/39 01 00 00 11 00 03 51 03 FF/g' ${DTS_SOURCE}/dsi-panel-j2-p2-1-38-0c-0a-dsc-cmd.dtsi || true
    fi

    echo "[*] Making defconfig: ${DEFCONFIG}..."
    make "${MAKE_OPTS[@]}" "${DEFCONFIG}"

    # BBRv3 TCP congestion control (default)
    echo "[*] Injecting BBRv3 TCP configuration..."
    scripts/config --file "${OUT_DIR}/.config" \
        -e TCP_CONG_ADVANCED \
        -e TCP_CONG_BBR3 \
        --set-str DEFAULT_TCP_CONG bbr3

    # ----------------------------------------------------
    # Configuration tweaks
    # ----------------------------------------------------
    
    # 1. Baseband-guard configuration (Always applied)
    echo "[*] Injecting Baseband-guard configuration..."
    scripts/config --file "${OUT_DIR}/.config" -e BBG

    # zram recompression (multi-comp, from Linux 6.2) with zstd as the
    # secondary algorithm, and CH341/CH340 USB serial (Arduino/ESP32 boards)
    echo "[*] Injecting zram multi-comp and CH341 configuration..."
    scripts/config --file "${OUT_DIR}/.config" \
        -e ZRAM_MULTI_COMP \
        --set-str ZRAM_DEF_RECOMP zstd \
        -e USB_SERIAL_CH341

    # 2. KernelSU configurations
    if [ "$ENABLE_KSU" -eq 1 ]; then
        echo "[*] Injecting KernelSU & SUSFS & NoMount configurations..."
        scripts/config --file "${OUT_DIR}/.config" \
            -e KSU \
            -e THREAD_INFO_IN_TASK \
            -e KSU_SUSFS \
            -e KSU_SUSFS_PRIORITY_UID_FILTER \
            -e NOMOUNT
    fi

    # 3. MIUI configurations
    if [ "$OS_TYPE" == "miui" ]; then
        echo "[*] Injecting MIUI specific configurations..."
        scripts/config --file "${OUT_DIR}/.config" \
            --set-str STATIC_USERMODEHELPER_PATH /system/bin/micd \
            -e PERF_CRITICAL_RT_TASK \
            -e SF_BINDER \
            -e OVERLAY_FS \
            -e MIGT \
            -e MIGT_ENERGY_MODEL \
            -e MIHW \
            -e PACKAGE_RUNTIME_INFO \
            -e BINDER_OPT \
            -e PERF_HUMANTASK \
            -d LTO_NONE \
            -e LTO_CLANG \
            -e THINLTO \
            -d CFI_CLANG \
            -d SHADOW_CALL_STACK \
            -e XIAOMI_MIUI \
            -d MI_MEMORY_SYSFS \
            -e TASK_DELAY_ACCT \
            -e MIUI_ZRAM_MEMORY_TRACKING \
            -e PERF_HELPER \
            -e BOOTUP_RECLAIM \
            -e MI_RECLAIM \
            -e RTMM \
            -e MILLET_CGROUP \
            -e MILLET_SIG \
            -e MILLET_BINDER \
            -e MILLET_PKG \
            -e MILLET_BINDER_GKI \
            -e MILLET_CORE \
            -e MILLET_HS \
            -e BINDER_PRIO \
            -d REKERNEL \
            -d REKERNEL_NETWORK \
            -e VPNHIDE \
            -d ZRAM_DEF_COMP_LZ4 \
            -e ZRAM_DEF_COMP_LZ4KDR \
            -e WQ_POWER_EFFICIENT_DEFAULT \
            -e LRU_GEN \
            -e LRU_GEN_ENABLED \
            -e SPECULATIVE_PAGE_FAULT \
            -e MEMCG_XIAOMI_COMPAT

        # Drop debug-only options that cost CPU time at runtime
        # (list/sched statistics checks, Qualcomm IPC logging, extra
        # driver logging) and DEBUG_INFO, which only slows the build.
        scripts/config --file "${OUT_DIR}/.config" \
            -d DEBUG_INFO \
            -d BUG_ON_DATA_CORRUPTION \
            -d DEBUG_LIST \
            -d SCHEDSTATS \
            -d SCHED_STACK_END_CHECK \
            -d IPC_LOGGING \
            -d SPMI_MSM_PMIC_ARB_DEBUG \
            -d SCSI_LOGGING \
            -d SECURITY_SELINUX_AVC_STATS \
            -d VSERVICES_LOCK_DEBUG

        # RCU: keep expedited grace periods during boot (rcu_expedited=1
        # from the DT), then switch to normal grace periods so idle CPUs
        # are not woken by IPIs. CONFIG_CMDLINE_EXTEND appends this to the
        # bootloader command line.
        local MIUI_CMDLINE
        MIUI_CMDLINE="$(scripts/config --file "${OUT_DIR}/.config" -s CMDLINE)"
        if [[ "$MIUI_CMDLINE" != *rcu_normal_after_boot* ]]; then
            scripts/config --file "${OUT_DIR}/.config" \
                --set-str CMDLINE "${MIUI_CMDLINE:+$MIUI_CMDLINE }rcupdate.rcu_normal_after_boot=1"
        fi
    fi

    # 4. AOSP configurations
    if [ "$OS_TYPE" == "aosp" ]; then
        echo "[*] Injecting AOSP specific configurations..."
        scripts/config --file "${OUT_DIR}/.config" \
            -e REKERNEL \
            -e REKERNEL_NETWORK \
            -e VPNHIDE
    fi

    # 5. Droidspaces configurations
    if [ "$ENABLE_DROIDSPACES" -eq 1 ]; then
        echo "[*] Injecting Droidspaces specific configurations..."
        DROIDSPACES_CONFIG="${KERNEL_DIR}/.droidspaces.config"
        # Always fetch the latest upstream config (auto-sync, no manual update)
        curl -LSs "https://raw.githubusercontent.com/JackA1ltman/NonGKI_Kernel_Build_2nd/mainline/Patches/Droidspaces/droidspaces.config" -o "$DROIDSPACES_CONFIG"
        cat "$DROIDSPACES_CONFIG" >> "${OUT_DIR}/.config"
    fi

    # We always need to re-evaluate dependencies because BBG is injected unconditionally
    echo "[*] Updating config (make olddefconfig)..."
    make "${MAKE_OPTS[@]}" olddefconfig

    # HyperOS on this kernel expects schedtune (/dev/stune) with WALT, as
    # in Xiaomi's own build. UCLAMP_TASK turns SCHED_TUNE off.
    if grep -q '^CONFIG_SCHED_WALT=y' "${OUT_DIR}/.config" && \
       ! grep -q '^CONFIG_SCHED_TUNE=y' "${OUT_DIR}/.config"; then
        echo "[!] WARNING: SCHED_TUNE is off (UCLAMP_TASK enabled?); HyperOS's /dev/stune boosts will not work"
    fi

    # ----------------------------------------------------
    # Compilation
    # ----------------------------------------------------
    echo "[*] Compilation"
    if [ -f "$DEFCONFIG_PATH" ]; then
        # Guarantee the arch UAPI wrappers exist in the build dir regardless of
        # whether 'make uapi-asm-generic' actually emits them (in a two-pass
        # AOSP+MIUI run the second pass can silently skip the WRAP step and
        # scripts/mod/devicetable-offsets.c then fails with
        # 'asm/types.h file not found'). We generate them deterministically
        # from the arch Kbuild generic-y list.
        local UAPI_KBUILD="arch/${ARCH}/include/uapi/asm/Kbuild"
        local UAPI_OUT="${OUT_DIR}/arch/${ARCH}/include/generated/uapi/asm"
        if [ -f "$UAPI_KBUILD" ] && grep -q generic-y "$UAPI_KBUILD"; then
            mkdir -p "$UAPI_OUT"
            # shellcheck disable=SC2013
            for H in $(grep -oP '(?<=generic-y \+= )\S+(?=\.h)' "$UAPI_KBUILD"); do
                echo "#include <asm-generic/${H}.h>" > "$UAPI_OUT/${H}.h"
            done
        fi
    fi

    echo "[*] Building kernel..."
    make "${MAKE_OPTS[@]}" 

    # Restore DTS backup for MIUI
    if [ "$OS_TYPE" == "miui" ]; then
        echo "[*] Restoring DTS backups..."
        rm -rf "${DTS_SOURCE}"
        mv "${DTS_BACKUP}" "${DTS_SOURCE}"
    fi

    echo "==========================================="
    if [ -f "${OUT_DIR}/arch/arm64/boot/Image" ]; then
        echo "[+] $OS_TYPE Build Successful!"
        echo "[+] Kernel Image path: ${OUT_DIR}/arch/arm64/boot/Image"

        echo "[*] Packaging to AnyKernel3 ($OS_TYPE)..."
        # ensure standalone packaging: clear existing kernels dir
        rm -rf anykernel/kernels/*
        mkdir -p "anykernel/kernels/${OS_TYPE}/"
        
        cp "${OUT_DIR}/arch/arm64/boot/Image" "anykernel/kernels/${OS_TYPE}/"
        cp "${OUT_DIR}/arch/arm64/boot/dtb" "anykernel/kernels/${OS_TYPE}/"
        
        if [ -f "${OUT_DIR}/arch/arm64/boot/dtbo.img" ]; then
            cp "${OUT_DIR}/arch/arm64/boot/dtbo.img" "anykernel/kernels/${OS_TYPE}/"
        fi
        
        # determine ZIP filename
        local KSU_ZIP_STR="NoKernelSU"
        if [ "$ENABLE_KSU" -eq 1 ]; then
            KSU_ZIP_STR="BakaSU-SuSFS-NoMount"
        fi
        if [ "$ENABLE_GPUOC" -eq 1 ]; then
            KSU_ZIP_STR="${KSU_ZIP_STR}_GPUOC"
        fi
        if [ "$ENABLE_GPUFLOOR" -eq 1 ]; then
            KSU_ZIP_STR="${KSU_ZIP_STR}_GPULOW"
        fi
        local GIT_COMMIT_ID=$(git rev-parse --short=8 HEAD 2>/dev/null || echo "unknown")
        local OS_UPPER=$(echo "$OS_TYPE" | tr '[:lower:]' '[:upper:]')
        local ZIP_FILENAME="Streak_${OS_UPPER}_${DEVICE_NAME}_${KSU_ZIP_STR}_$(date +'%Y%m%d_%H%M%S')_anykernel3_${GIT_COMMIT_ID}.zip"
        
        echo "[*] Zipping $ZIP_FILENAME ..."
        pushd anykernel > /dev/null
        zip -r9 "$ZIP_FILENAME" ./* -x .git .gitignore out/ ./*.zip > /dev/null
        mv "$ZIP_FILENAME" ../
        popd > /dev/null
        
        echo "[+] $OS_TYPE kernel binaries successfully packed into: $ZIP_FILENAME"
    else
        echo "[-] $OS_TYPE Build Failed. Kernel Image not found."
        exit 1
    fi
}

# ==========================================
# Execute builds based on target OS
# ==========================================
if [ "$TARGET_OS" == "aosp" ] || [ "$TARGET_OS" == "both" ]; then
    build_target "aosp"
fi

if [ "$TARGET_OS" == "miui" ] || [ "$TARGET_OS" == "both" ]; then
    build_target "miui"
fi

echo "==========================================="
echo "[*] ccache stats:"
ccache -s
echo "[+] All requested builds completed!"
