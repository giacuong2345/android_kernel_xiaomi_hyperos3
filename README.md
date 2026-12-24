# Xiaomi SM8250 Kernel

## Warning

The kernel source code is still under development and may cause some unpredictable problems. Please use it with caution.

## Table of Contents

- [Introduction](#introduction)
- [Features](#features)
- [Supported Devices](#supported-devices)
- [Build Instructions](#build-instructions)
  - [Quick Build](#quick-build)
  - [Manual Build](#manual-build)

---

## Introduction

This repository is based on [LineageOS/android_kernel_qcom_sm8250](https://github.com/LineageOS/android_kernel_qcom_sm8250), incorporating [Strawing's repository](https://github.com/liyafe1997/kernel_xiaomi_sm8250_mod) and [UtsavBalar1231's repository](https://github.com/UtsavBalar1231/kernel_xiaomi_sm8250), as well as the original [LineageOS/android_kernel_xiaomi_sm8250](https://github.com/LineageOS/android_kernel_xiaomi_sm8250). Some commits also originate from other developers in the open-source community.

---

## Features

This kernel supports [BakaSU](https://github.com/Baka-SU/BakaSU) & [SuSFS](https://gitlab.com/simonpunk/susfs4ksu) & [NoMount](https://github.com/maxsteeel/nomount) & [BORE](https://github.com/firelzrd/bore-scheduler) (Burst-Oriented Response Enhancer) scheduler & [ADIOS](https://github.com/firelzrd/adios) (Adaptive Deadline I/O Scheduler).  
Please install the BakaSU Manager by yourself.  
The NoKernelSU version supports Magisk and APatch (and their forks).  
Droidspaces (LXC/Docker container support) can be enabled as an optional build flag.  
BORE is always enabled (`CONFIG_SCHED_BORE=y`) to improve UI responsiveness under heavy background load.
NTSYNC (emulation of Windows NT synchronization primitives, e.g. for Wine/Proton) is built-in (`CONFIG_NTSYNC=y`), and BBRv3 is the default TCP congestion control (`CONFIG_DEFAULT_TCP_CONG="bbr3"`). The [POC](https://github.com/firelzrd/poc-selector) (Piece-Of-Cake) fast idle-CPU selector is enabled (`CONFIG_SCHED_POC_SELECTOR=y`), the [reflex](https://github.com/firelzrd/reflex) cpufreq governor is built-in as an available option, not the default (`CONFIG_CPU_FREQ_GOV_REFLEX=y`); the default CPU governor remains stock schedutil (`CONFIG_CPU_FREQ_DEFAULT_GOV_SCHEDUTIL=y`), and [ADIOS](https://github.com/firelzrd/adios) is the default MQ I/O scheduler (`CONFIG_MQ_IOSCHED_DEFAULT_ADIOS=y`).

The prebuilt kernel in the **Release** section is compiled from the `android17-aptusitu` branch, and should work on stock MIUI/HyperOS as well as third-party AOSP-based ROMs for Android 11–17.  
Feedback is welcome (via Issues or Pull Requests)! Coolapk users can join the discussion in [this post](https://www.coolapk.com/feed/69700122), you can also join my QQ group, or send me private feedback.

Below are some of the key features:

1. F2FS with realtime discard enabled for improved flash TRIM behavior
2. EROFS backported from Linux 6.6 (see [EROFS 6.6 backport](#erofs-66-backport) below)
3. zRAM with support for multiple compression algorithms, including LZO, LZ4, LZ4HC, LZ4KDR, and ZSTD, enabled ZRAM_WRITEBACK, upgraded LZ4 and ZSTD; multi-comp recompression backported from Linux 6.2 (`CONFIG_ZRAM_MULTI_COMP`, zstd as secondary algorithm), see [zRAM recompression](#zram-recompression)
4. Backported BPF from Linux 5.15 and clone3 (Android 16/17 compatible)
5. Introduced [LE9EC](https://github.com/hakavlad/le9-patch) to optimize memory
6. Backported Binder from 5.10; MIUI builds incorporate millet from xaga, while AOSP builds incorporate [Re:Kernel](https://github.com/Sakion-Team/Re-Kernel)
7. Fixes [the issue where the battery percentage gets stuck at 1%](https://github.com/liyafe1997/Xiaomi-fix-battery-one-percent), and supports recognizing higher-capacity replacement batteries
8. Integrate [BBG(Baseband-guard)](https://github.com/vc-teahouse/Baseband-guard)
9. [BORE](https://github.com/firelzrd/bore-scheduler) scheduler for burst-based task prioritization
10. NTSYNC: emulation of Windows NT synchronization primitives (e.g. for Wine/Proton), built-in (`CONFIG_NTSYNC=y`)
11. BBRv3 TCP congestion control, set as the default (`CONFIG_DEFAULT_TCP_CONG="bbr3"`)
12. [POC](https://github.com/firelzrd/poc-selector) (Piece-Of-Cake) fast idle-CPU selector, all static keys enabled by default
13. [reflex](https://github.com/firelzrd/reflex) cpufreq governor (v0.4.0), built-in as an available option, not default (`CONFIG_CPU_FREQ_GOV_REFLEX=y`); default governor is stock schedutil (`CONFIG_CPU_FREQ_DEFAULT_GOV_SCHEDUTIL=y`)
14. [ADIOS](https://github.com/firelzrd/adios) (Adaptive Deadline I/O Scheduler, v3.3.0), set as the default MQ I/O scheduler (`CONFIG_MQ_IOSCHED_DEFAULT_ADIOS=y`)
15. [LZ4KDR](https://github.com/firelzrd/zram-ir) (speed-tuned LZ4KD derivative, v1.5) compression for zRAM, available via crypto API (`CONFIG_CRYPTO_LZ4KDR=y`); default zRAM compressor in MIUI/HyperOS builds, LZ4 in AOSP builds
16. [VPNHide Next](https://github.com/soranerai/vpnhide_next_backend) in-tree driver, hides defined interfaces from the network stack (socket, netlink, route, fib, bpf hooks), enabling VPN/connection-drop protection — enabled (`CONFIG_VPNHIDE=y`) for both AOSP and MIUI builds
17. MGLRU (multi-generational LRU), enabled in MIUI/HyperOS builds (`CONFIG_LRU_GEN_ENABLED=y`). Task boosting uses schedtune (`/dev/stune`) with WALT, as in Xiaomi's own kernel; uclamp is left off because it disables schedtune
18. Balanced for performance and battery: 250 Hz timer, power-efficient workqueues in MIUI/HyperOS builds, stock schedutil governor
19. Security hardening kept on: `init_on_alloc` by default (`CONFIG_INIT_ON_ALLOC_DEFAULT_ON=y`), KFENCE memory-error detection (`CONFIG_KFENCE=y`); Clang CFI in AOSP builds
20. Clang ThinLTO build with a persistent ThinLTO cache and ccache, both cached in GitHub Actions for faster rebuilds
21. Security and stability fixes from the CIP 4.19 tree (`linux-4.19.y-cip`, plus the fixes queued in `linux-4.19.y-st-rc` up to 2026-12-10 that touch code built for these devices)
22. CH340/CH341 USB serial driver (`CONFIG_USB_SERIAL_CH341=y`) for cheap Arduino/ESP32 boards over OTG; CP210x and FTDI were already built in

### zRAM recompression

New pages are still compressed with the fast primary algorithm (LZ4KDR on MIUI/HyperOS builds). Pages that are idle or that the primary algorithm could not shrink can then be recompressed with zstd, which is kept only when it actually saves memory:

```
echo "type=huge_idle max_pages=65536" > /sys/block/zram0/recompress
cat /sys/block/zram0/recomp_stat   # pages recompressed so far
```

`extras/zram_recompress` is a Magisk/KernelSU module that runs this every 30 minutes at low CPU priority (zip the folder's contents to install it). In QEMU tests on mixed data the compressed size dropped to about 69% of the LZ4 size, with every page reading back intact, including while another process kept reading the device.

### EROFS 6.6 backport

The in-tree EROFS driver is replaced with the one from Linux 6.6.166, adapted to the 4.19 VFS (readpage/readpages instead of folios, old fs_context API). Compared with the stock 5.x-level driver it adds:

- Compression: LZ4 and LZ4HC including big pclusters, DEFLATE (`CONFIG_EROFS_FS_ZIP_DEFLATE=y`) and MicroLZMA (`CONFIG_EROFS_FS_ZIP_LZMA=y`, `lib/xz` updated to 6.6)
- Space saving layouts: ztailpacking, fragments (packed inode), global deduplication, chunk-based files
- Long xattr name prefixes, POSIX ACLs and security labels
- `O_DIRECT` reads of uncompressed files
- Block sizes from 512 bytes to 4 KiB for uncompressed images (compressed images need 4 KiB blocks, as in upstream 6.6)

Not ported, as they have no use on a phone: fscache/on-demand loading (needs cachefiles on-demand from 5.19) and DAX (needs persistent memory).

Tested in QEMU (arm64, `cas` config) with 13 images covering all the formats above: sequential, reverse per-page, mmap, `O_DIRECT` and warm-cache reads all match the source data byte for byte, with no kernel warnings.

---

## Supported Devices

| Codename | Device Name |
|----------|-------------|
| psyche   | Xiaomi 12X |
| thyme    | Xiaomi 10S |
| umi     | Xiaomi 10 |
| munch   | Redmi K40S / POCO F4 |
| lmi     | Redmi K30 Pro / POCO F2 Pro |
| cmi     | Xiaomi 10 Pro |
| cas     | Xiaomi 10 Ultra |
| apollo  | Xiaomi 10T / Redmi K30S Ultra |
| alioth  | Xiaomi 11X / POCO F3 / Redmi K40 |
| elish   | Xiaomi Pad 5 Pro |
| enuma   | Xiaomi Pad 5 Pro 5G |
| dagu    | Xiaomi Pad 5 Pro 12.4 |
| pipa    | Xiaomi Pad 6 |

---

## Build Instructions

### Quick Build

1. Fork this repo (don’t forget to leave a Star~)
2. Go to **Actions**
3. If you want to compile the kernel for all supported devices, find `Build All Devices Kernel (Matrix Parallel + Release)` and click `Run workflow`
4. If you want to compile the kernel for a single device, find `Build Kernel`, click `Run workflow`, and select the necessary options

---

### Manual Build

1. Prepare the build environment.
   You need `git`, `make`, `curl`, `bison`, `flex`, `zip`, etc.
   - On Debian/Ubuntu:
   ```
   sudo apt install build-essential git curl wget bison flex zip bc cpio libssl-dev ccache tar
   ```
   You also need `python` (not just `python3`):
   ```
   sudo apt install python-is-python3
   ```

   - On RHEL/RPM-based OS:
   ```
   sudo yum groupinstall 'Development Tools'
   sudo yum install wget bc openssl-devel ccache tar
   ```

   Note: `ccache` is enabled in `build_kernel.sh` (`$HOME/.cache/ccache_mikernel`). You may remove/modify it.

2. Download the AOSP Clang 20 toolchain (clang-r547379), the same one GitHub Actions uses, into `~/clang`:
   ```
   mkdir -p ~/clang && cd ~/clang
   wget -O clang.tar.gz "https://android.googlesource.com/platform/prebuilts/clang/host/linux-x86/+archive/70a12c4fe88940ab2b0e6d763492dffa2f07e15a/clang-r547379.tar.gz"
   tar -xzf clang.tar.gz && rm clang.tar.gz
   ```
   `TOOLCHAIN_BIN` selects another toolchain (default `$HOME/clang/bin`).

3. Build:
   - Without KernelSU:
     ```
     bash build_kernel.sh TARGET_DEVICE TARGET_OS(omit to build for all)
     ```
   - With KernelSU (BakaSU + SuSFS + NoMount):
     ```
     bash build_kernel.sh TARGET_DEVICE ksu TARGET_OS(omit to build for all)
     ```
   - With Droidspaces (LXC/Docker support):
     Requires `coccinelle` (spatch) to be installed.
     ```
     bash build_kernel.sh TARGET_DEVICE droidspaces TARGET_OS(omit to build for all)
     ```

   Example:
   - lmi (Redmi K30 Pro/POCO F2 Pro) without KernelSU, compile for MIUI:
     ```
     bash build_kernel.sh lmi miui
     ```
   - cmi (Xiaomi 10 Pro) with KernelSU, compile for MIUI:
     ```
     bash build_kernel.sh cmi ksu miui
     ```
   - umi (Xiaomi 10) with KernelSU, compile for AOSP and MIUI:
     ```
     bash build_kernel.sh umi ksu
     ```

   Additionally, `buildall.sh` can build for all supported devices at once.
