# SidecarFix-NV

<p align="center">
  <strong>True 4:4:4 · 60 FPS · Low-Latency Apple Sidecar over NVENC</strong><br>
  <strong>面向黑苹果 NVIDIA 驱动的随航（Sidecar）真 4:4:4 60fps 低延迟硬编套件</strong>
</p>

<p align="center">
  <img src="https://img.shields.io/badge/Platform-macOS%20x86__64%20(AVX2)-blue" alt="Platform">
  <img src="https://img.shields.io/badge/Stream-HEVC%204%3A4%3A4%2060fps-brightgreen" alt="Stream">
  <img src="https://img.shields.io/badge/Type-User--Space%20Shim%20(Not%20a%20Kext)-orange" alt="Type">
  <img src="https://img.shields.io/badge/License-Apache%202.0-blue" alt="License">
</p>

<p align="center">
  <a href="#english">English</a> · <a href="#简体中文">简体中文</a>
</p>

---

<a id="english"></a>

## English

**SidecarFix-NV** enables **Apple Sidecar** on macOS systems powered by [NullMoth's NVIDIA Metal Driver](https://github.com/nullmoth/nvidia-macos-driver) and [`mickys/nvenc`](https://github.com/mickys/nvenc), delivering crisp **1-tile HEVC `4:4:4` (`444f`)** streaming at **60 fps** with low frame jitter.

> **Pure user-space integration (not a kext):**  
> `SidecarFix-NV` works as a lightweight `libnvencvt.dylib` wrapper + boot-time `sysctl` `LaunchDaemon`. It does **not** touch OpenCore/EFI or kernel extensions, leaving zero kernel panic risk and clean one-command rollback.

### Key Features

- **True `4:4:4` (`444f`) Text Sharpness**: Keeps full chroma resolution for crisp UI text, code, and IDE rendering on iPad.
- **Sustained `60 fps` Pipeline**: Captures native `BGRA` frames via `CGDisplayStream` and runs a 16-band multi-threaded **AVX2 BT.709** converter into a 12-slot `444f` `IOSurface` ring pool.
- **1-Tile Low-Latency NVENC Tuning**: Configures `AVConference` / `VideoToolbox` for single-tile real-time HEVC (`EnableLowLatencyRateControl`, `RealTime=1`, `AllowFrameReordering=0`, `refs=1`, `depth=1`) and Sidecar-compatible sync frames (`NAL 20` / `IDR_N_LP` + `HEVCSyncSampleNALUnitType=20`).
- **Dynamic Signature Scanning**: Locates `VideoProcessing` hooks dynamically via masked byte-pattern matching inside `__TEXT,__text` and `VCPCompressionSessionCreate`.
- **Smooth Frame Pacing**: Installs a `LaunchDaemon` setting `debug.nvaccel_pageoff_unlocked_wait=1` so VRAM-to-RAM `IOSurfaceLock` transfers complete without blocking the global accelerator lock.

### Architecture

```mermaid
flowchart LR
    WS["WindowServer<br/>CGDisplayStream (BGRA 60fps)"] -->|"IOSurfaceLock<br/>(unlocked GPU pageoff)"| AVX2["SidecarFix-NV<br/>16-Band AVX2 BT.709<br/>12-Slot 444f IOSurface Pool"]
    AVX2 -->|"444f (2420x1668)"| VCP["AVConference + VideoProcessing<br/>Signature-Scanned Hooks + 1-Tile"]
    VCP -->|"VTCompressionSession<br/>refs=1, depth=1, low-latency"| NVENC["mickys/nvenc<br/>(libnvencvt_user.dylib)"]
    NVENC -->|"NAL 20 (IDR_N_LP)"| IPAD["iPad Sidecar<br/>VCPDec 444f @ ~60fps"]
```

### Measured Performance

Tested on **`MacBookPro16,4`** (Intel Core Ultra 7 255HX, macOS 26.7.3 build `25G342`) → **`iPad17,1`** (`2420 × 1668` Sidecar display) during continuous `60 Hz` full-window dragging:

| Metric | Measured Result |
| :--- | :--- |
| **Color Format & Tiles** | True **`444f`** (HEVC `4:4:4`, 1-tile, `refs=1`, `depth=1`) |
| **`CGDisplayStream` Capture Rate** | **`47–60 fps`** |
| **Lock + AVX2 Conversion Latency** | **`4.22–4.68 ms`** avg (`<= 9.52 ms` max) |
| **Host `VCPEnc` Encode Rate** | **`57.56–60.67 fps`** (`Enc_time = 4.27–5.27 ms`, `drop_fps = 0.00`, `Delay Warning = 0`) |
| **`VRTCP Jitter` (Steady Drag)** | **`411–931`** |
| **iPad `VCPDec` Decode Rate** | **`59.52–60.51 fps`** (`444f`, `Dec_time = 2.47–2.51 ms`, `0` decoder errors) |
| **CPU Usage (Idle / Static Screen)** | `~0%` (`WindowServer ~0.2%`, `97.34%` system idle) |
| **CPU Usage (60 Hz Window Drag)** | `avconferenced`: `40.2%–59.2%` of 1 core (~**2%–3%** of 20-core system; `86.4%–91.6%` idle) |

### Prerequisites

1. [NullMoth NVIDIA macOS Driver](https://github.com/nullmoth/nvidia-macos-driver) (`NVMTLDriver.bundle` + `NVAccel.kext`, with `NVMTL_NVENCVT=1` enabled in `/Library/GPUBundles/nvmtl/nvrm610.conf`).
2. [`mickys/nvenc`](https://github.com/mickys/nvenc) installed at `/Library/GPUBundles/NVMTLDriver.bundle/Contents/MacOS/libnvencvt.dylib`.
3. Intel `x86_64` CPU with **AVX2** support and Xcode Command Line Tools (`clang`).
4. Working Sidecar pairing (AWDL or USB).

### Installation & Uninstallation

```bash
git clone https://github.com/KSLengYu/SidecarFix-NV.git
cd SidecarFix-NV
sudo ./install.sh
```

What `install.sh` does:
1. Verifies `x86_64` architecture, `hw.optional.avx2_0 == 1`, and `NVMTLDriver.bundle`.
2. Safely backs up the original `libnvencvt.dylib` to `libnvencvt_user.dylib` (never overwrites an existing backup).
3. Compiles [`src/sidecar_nvenc_shim.m`](src/sidecar_nvenc_shim.m) (`-O3 -mavx2 -arch x86_64 -fobjc-arc -Wall -Wextra`), ad-hoc signs it, and runs a `dlopen` check before installing.
4. Installs `/Library/LaunchDaemons/com.sidecarfix-nv.sysctl.plist` so `debug.nvaccel_pageoff_unlocked_wait=1` applies automatically at boot.
5. Restarts `avconferenced` and `SidecarDisplayAgent`.

To uninstall cleanly and restore the original `libnvencvt.dylib`:

```bash
sudo ./uninstall.sh
```

### Verification Commands

While Sidecar is connected, confirm all hooks, signature-scanned patches, and the kernel setting are active:

```bash
log show --last 2m --style compact --predicate 'process == "avconferenced" AND eventMessage CONTAINS "SidecarFix-NV"'
sysctl debug.nvaccel_pageoff_unlocked_wait
```

Expected output includes:
- `SidecarFix-NV: hooked VTCompressionSessionCreateWithOptions`
- `SidecarFix-NV: hooked VTSessionSetProperty`
- `SidecarFix-NV: hooked CGDisplayStreamCreateWithDispatchQueue`
- `SidecarFix-NV: VCP gate patch ... ok=1`, `VCP ftvp patch ... ok=1`, `VCP EOD patch ... ok=1`
- `HEVC session ... 444=1` and `CGDisplayStream ... fmt=0x42475241 cpu444=1`
- `debug.nvaccel_pageoff_unlocked_wait: 1`

### Optional Environment Variables

Only evaluated inside `avconferenced`, `SidecarDisplayAgent`, and `vcp*`:

| Variable | Effect |
| :--- | :--- |
| `SIDECARFIX_MODE=420` | Use standard HEVC `4:2:0` capture instead of `BGRA -> AVX2 444f` |
| `SIDECARFIX_DEBUG=1` | Log per-second `CGDS_RATE` metrics and `SetProp` calls via `os_log` |
| `SIDECARFIX_DISABLE=1` | Pass through all calls untouched |

### FAQ

- **Can this be packaged as an OpenCore `.kext`?**  
  Sidecar's video pipeline (`ObjC`, `VideoToolbox`, `CGDisplayStream`, `IOSurface`, GCD, and 256-bit AVX2 user-space conversion) runs in user space rather than the XNU kernel. Attaching directly at `NVMTLDriver`'s `libnvencvt.dylib` plugin entry point avoids `Lilu UserPatcher` complexity and carries zero kernel panic risk.
- **How resilient is it to minor macOS updates?**  
  All `VideoProcessing` hooks locate their targets via masked byte signatures rather than hardcoded offsets and only patch when a unique single match is verified.

---

<a id="简体中文"></a>

## 简体中文

**SidecarFix-NV** 面向搭载 [NullMoth NVIDIA Metal 驱动](https://github.com/nullmoth/nvidia-macos-driver) 与 [`mickys/nvenc`](https://github.com/mickys/nvenc) 的黑苹果 macOS，提供 **HEVC 单分块（1-tile）真 `4:4:4`（`444f`）满帧 `60 fps` 随航（Sidecar）硬编方案**。

> **纯用户态组件（非 kext 内核驱动）：**  
> 本项目由用户态 `libnvencvt.dylib` 包装层和一条开机 `sysctl` 守护项（`LaunchDaemon`）组成，**不修改 OpenCore / EFI，也不进内核态**，无内核崩溃风险，一条命令即可完整装卸还原。

### 核心特性

- **真 `4:4:4`（`444f`）高锐度色彩**：保留完整色度采样，iPad 端显示系统字体、代码编辑器与高对比界面清晰锐利、不糊边。
- **稳定 `60 fps` 采集与转换链路**：`CGDisplayStream` 以原生 `BGRA`（`0x42475241`）采集画面，再通过 **16 分带多线程 AVX2 BT.709** 实时转换写入 12 槽 `444f` `IOSurface` 环形缓冲池。
- **单分块低延迟 NVENC 会话调优**：启用 `EnableLowLatencyRateControl`、`RealTime=1`、`AllowFrameReordering=0`、`refs=1`、`depth=1`，并将关键帧兼容为 iPad 随航所需的 `NAL 20`（`IDR_N_LP`）与 `HEVCSyncSampleNALUnitType=20`。
- **动态特征码扫描**：在 `VideoProcessing` 的 `__TEXT,__text` 与 `VCPCompressionSessionCreate` 范围内进行掩码字节特征扫描，校验唯一命中后再应用补丁。
- **平滑帧调度**：通过 `LaunchDaemon` 启用 `debug.nvaccel_pageoff_unlocked_wait=1`，使显存面拷贝时的 `IOSurfaceLock` 采用无锁等待模式，保持拖窗帧间平滑。

### 工作架构

```mermaid
flowchart LR
    WS["WindowServer<br/>CGDisplayStream (BGRA 60fps)"] -->|"IOSurfaceLock<br/>(无锁等待显存拷回)"| AVX2["SidecarFix-NV<br/>16 分带 AVX2 BT.709<br/>12 槽 444f 环形缓冲池"]
    AVX2 -->|"444f (2420x1668)"| VCP["AVConference + VideoProcessing<br/>特征码补丁 + 1-Tile"]
    VCP -->|"VTCompressionSession<br/>refs=1, depth=1, 低延迟"| NVENC["mickys/nvenc<br/>(libnvencvt_user.dylib)"]
    NVENC -->|"NAL 20 (IDR_N_LP)"| IPAD["iPad 随航解码<br/>VCPDec 444f @ ~60fps"]
```

### 实测性能

测试环境：**`MacBookPro16,4`**（Intel Core Ultra 7 255HX，macOS 26.7.3 `25G342`） → **`iPad17,1`**（`2420 × 1668` 随航副屏），60Hz 全屏高对比窗口连续拖动：

| 指标 | 实测结果 |
| :--- | :--- |
| **色彩格式与分块模式** | 真 **`444f`**（HEVC `4:4:4`，1-tile，`refs=1`，`depth=1`） |
| **`CGDisplayStream` 采集帧率** | **`47–60 fps`** |
| **锁帧 + AVX2 转换耗时** | 平均 **`4.22–4.68 ms`**（峰值 `<= 9.52 ms`） |
| **Mac 端 `VCPEnc` 编码帧率** | **`57.56–60.67 fps`**（`Enc_time = 4.27–5.27 ms`，`drop_fps = 0.00`，`Delay Warning = 0`） |
| **`VRTCP Jitter`（连续拖动期）** | **`411–931`** |
| **iPad 端 `VCPDec` 解码帧率** | **`59.52–60.51 fps`**（`444f`，`Dec_time = 2.47–2.51 ms`，零解码报错） |
| **CPU 占用（静止不动）** | `~0%`（`WindowServer ~0.2%`，整机 `97.34%` 空闲） |
| **CPU 占用（60Hz 连续拖大窗）** | `avconferenced` 占单核 `40.2%–59.2%`（约占 20 核整机算力 **2%–3%**，整机 `86.4%–91.6%` 空闲） |

### 前置条件

1. 已安装 [NullMoth NVIDIA macOS 驱动](https://github.com/nullmoth/nvidia-macos-driver)（`NVMTLDriver.bundle` + `NVAccel.kext`，且 `/Library/GPUBundles/nvmtl/nvrm610.conf` 中已设置 `NVMTL_NVENCVT=1`）。
2. 已安装 [`mickys/nvenc`](https://github.com/mickys/nvenc) 至 `/Library/GPUBundles/NVMTLDriver.bundle/Contents/MacOS/libnvencvt.dylib`。
3. 支持 **AVX2** 指令集的 `x86_64` Intel CPU，并已安装 Xcode 命令行工具（`clang`）。
4. 随航配对可正常连接（AWDL 无线或 USB）。

### 安装与卸载

```bash
git clone https://github.com/KSLengYu/SidecarFix-NV.git
cd SidecarFix-NV
sudo ./install.sh
```

`install.sh` 执行流程：
1. 检查 `x86_64` 架构、`hw.optional.avx2_0 == 1` 与 `NVMTLDriver.bundle` 目录。
2. 将原版 `libnvencvt.dylib` 安全备份为 `libnvencvt_user.dylib`（已存在原版备份时绝不覆盖）。
3. 编译 [`src/sidecar_nvenc_shim.m`](src/sidecar_nvenc_shim.m)（`-O3 -mavx2 -arch x86_64 -fobjc-arc -Wall -Wextra`）、完成临时签名与 `dlopen` 自检后替换安装。
4. 安装 `/Library/LaunchDaemons/com.sidecarfix-nv.sysctl.plist`，实现开机自动设置 `debug.nvaccel_pageoff_unlocked_wait=1`。
5. 重启 `avconferenced` 与 `SidecarDisplayAgent` 立即生效。

如需卸载并还原原版驱动库：

```bash
sudo ./uninstall.sh
```

### 状态自检

连接随航后，可通过以下两条命令查看 Hook、特征码匹配状态与内核参数：

```bash
log show --last 2m --style compact --predicate 'process == "avconferenced" AND eventMessage CONTAINS "SidecarFix-NV"'
sysctl debug.nvaccel_pageoff_unlocked_wait
```

正常输出应包含：
- `SidecarFix-NV: hooked VTCompressionSessionCreateWithOptions`
- `SidecarFix-NV: hooked VTSessionSetProperty`
- `SidecarFix-NV: hooked CGDisplayStreamCreateWithDispatchQueue`
- `SidecarFix-NV: VCP gate patch ... ok=1`、`VCP ftvp patch ... ok=1`、`VCP EOD patch ... ok=1`
- `HEVC session ... 444=1` 与 `CGDisplayStream ... fmt=0x42475241 cpu444=1`
- `debug.nvaccel_pageoff_unlocked_wait: 1`

### 可选环境变量（仅作用于 `avconferenced` / `SidecarDisplayAgent` / `vcp*`）

| 环境变量 | 作用 |
| :--- | :--- |
| `SIDECARFIX_MODE=420` | 使用标准 HEVC `4:2:0`（不启用 AVX2 `444f` 转换） |
| `SIDECARFIX_DEBUG=1` | 在系统日志打印每秒 `CGDS_RATE` 指标与 `SetProp` 详情 |
| `SIDECARFIX_DISABLE=1` | 临时直通，跳过全部回调与补丁 |

### 常见问题

- **为什么做成用户态 dylib 而不是 OpenCore `.kext`？**  
  `ObjC` 方法桥接、`VideoToolbox`、`CGDisplayStream`、`IOSurface`、GCD 与 256-bit AVX2 转换全都在用户态运行；直接复用 `NVMTLDriver.bundle` 的 `libnvencvt.dylib` 入口最稳妥，无需 `Lilu UserPatcher` 注入，也没有内核崩溃风险。
- **macOS 小版本更新后会失效吗？**  
  `VideoProcessing` 补丁采用掩码特征码扫描并校验唯一命中，不依赖死偏移，具备较好的小版本适应性。

---

## Credits & License

- Built on top of [NullMoth NVIDIA macOS Driver](https://github.com/nullmoth/nvidia-macos-driver) and [`mickys/nvenc`](https://github.com/mickys/nvenc).
- Released under the [Apache License 2.0](LICENSE) (Copyright 2026 LEENTTC (KSLengYu); see [NOTICE](NOTICE)).
