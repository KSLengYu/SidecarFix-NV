# SidecarFix-NV

User-space Sidecar (随航) 4:4:4 60fps fix for macOS Hackintosh setups running **NullMoth NVIDIA Metal Driver + NVENC (`mickys/nvenc`)**.

> **Not a kext**: `SidecarFix-NV` is a pure user-space `libnvencvt.dylib` wrapper + one `sysctl` `LaunchDaemon`. It does **not** touch OpenCore/EFI or kernel extensions.

---

## What It Fixes (问题与原理)

On macOS with NVIDIA GPUs (`NVMTLDriver.bundle` + `NVAccel.kext`), Sidecar originally suffers from three issues:
1. **AVConference / VideoProcessing rejection**: Apple's Sidecar pipeline skips third-party `libnvencvt` HEVC / 1-tile / `444f` capabilities, expects HEVC sync NAL type `20` (`IDR_N_LP`) + `HEVCSyncSampleNALUnitType=20`, and strips EOD markers unless `VideoProcessing` is patched.
2. **WindowServer 30fps ceiling**: Requesting `444f` directly from `CGDisplayStream` sends `WindowServer` through `CompositorMetal::ScaleTextureRectToTexture444` -> `nvmtl_vk_image_write_host` (synchronous fence waits + per-frame RM alloc), pinning capture around ~28–31 fps.
   - `SidecarFix-NV` captures native **`BGRA` (`0x42475241`)** at 60fps from `CGDisplayStream` and runs a multi-threaded **AVX2 BT.709 `BGRA -> 444f` converter** into a 12-slot `IOSurface` pool (~4.5 ms/frame), skipping both the `WindowServer` 30fps bottleneck and `VideoProcessing`'s Metal shader stall.
3. **100ms momentary freezes during rapid window dragging**: `NVAccel.kext` defaults to `debug.nvaccel_pageoff_unlocked_wait=0`, causing `IOSurfaceLock` page-off to hold the global accelerator lock while waiting on GPU completion and hit `nvSurfWaitReady`'s 100ms timeout (`debug.nvaccel_surface_gpu_timeouts`). Setting `debug.nvaccel_pageoff_unlocked_wait=1` eliminates the 100ms spikes.

---

## Verified Results (`MacBookPro16,4` macOS 26 `25G342` -> `iPad17,1`)

| Metric | Stock / Before 60fps & Lock Fix | `SidecarFix-NV` |
| :--- | :--- | :--- |
| Pixel Format | `420f` / stalled `444f` | **True `444f` (HEVC 4:4:4, 1-tile)** |
| `CGDisplayStream` Capture Rate | `24–32 fps` (`csc_max` spikes to `105.5 ms`) | **`47–60 fps`** (`csc_max <= 9.52 ms`) |
| `VCPEnc` Encode Rate | `25–39 fps` | **`55–61 fps`** (`drop_fps = 0.00`) |
| `VRTCP Jitter` | `3594–14279` | **`267–1355`** |
| iPad `VCPDec` Decode Rate | `25–34 fps` | **`57–61 fps`** (`Dec_time ~2.5 ms`) |
| `debug.nvaccel_surface_gpu_timeouts` | Increments under drag (`102 ms` wait) | **`0` timeouts** |

---

## Prerequisites (前置要求)

1. [NullMoth NVIDIA macOS Driver](https://github.com/nullmoth/nvidia-macos-driver) installed (`NVMTLDriver.bundle` + `NVAccel.kext`, `NVMTL_NVENCVT=1` in `/Library/GPUBundles/nvmtl/nvrm610.conf`).
2. [mickys/nvenc](https://github.com/mickys/nvenc) installed at `/Library/GPUBundles/NVMTLDriver.bundle/Contents/MacOS/libnvencvt.dylib`.
3. Intel `x86_64` CPU with **AVX2** support and Xcode Command Line Tools (`clang`).
4. Working AWDL/USB Sidecar pairing.

---

## Install / Uninstall (安装与卸载)

```bash
git clone https://github.com/<your-user>/SidecarFix-NV.git
cd SidecarFix-NV
sudo ./install.sh
```

What `install.sh` does:
1. Backs up your existing original `libnvencvt.dylib` to `libnvencvt_user.dylib` (if not already backed up).
2. Compiles `src/sidecar_nvenc_shim.m` into `/Library/GPUBundles/NVMTLDriver.bundle/Contents/MacOS/libnvencvt.dylib` (forwarding all standard `NVEncVT_*` / `NVDecVT_*` symbols to `libnvencvt_user.dylib`) and ad-hoc signs it.
3. Installs `/Library/LaunchDaemons/com.sidecarfix-nv.sysctl.plist` so `debug.nvaccel_pageoff_unlocked_wait=1` persists across reboots.
4. Restarts `avconferenced` and `SidecarDisplayAgent`.

To uninstall and restore everything cleanly:

```bash
sudo ./uninstall.sh
```

---

## Optional Environment Variables (可选环境变量)

Only active inside `avconferenced`, `SidecarDisplayAgent`, and `vcp*` processes:

- `SIDECARFIX_MODE=420` — Force HEVC `4:2:0` capture instead of `BGRA -> AVX2 444f`.
- `SIDECARFIX_DEBUG=1` — Enable per-second `CGDS_RATE` and `SetProp` `os_log` diagnostics.
- `SIDECARFIX_DISABLE=1` — Pass through all calls untouched.

---

## License

MIT — see [LICENSE](LICENSE).
