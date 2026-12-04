# SidecarFix-NV

<p align="center">
  <strong>True 4:4:4 · 60 FPS · Zero-Stutter Sidecar over NVENC on macOS Hackintosh</strong><br>
  <strong>适用于黑苹果 NVIDIA 驱动的随航（Sidecar）真 4:4:4 60fps 零卡顿全链路修复</strong>
</p>

<p align="center">
  <img src="https://img.shields.io/badge/Platform-macOS%20x86__64%20(AVX2)-blue" alt="Platform">
  <img src="https://img.shields.io/badge/Output-HEVC%204%3A4%3A4%2060fps-brightgreen" alt="Output">
  <img src="https://img.shields.io/badge/Type-User--Space%20Shim%20(Not%20a%20Kext)-orange" alt="Type">
  <img src="https://img.shields.io/badge/License-MIT-lightgrey" alt="License">
</p>

<p align="center">
  <a href="#english">English</a> · <a href="#简体中文">简体中文</a>
</p>

---

<a id="english"></a>

## English

**SidecarFix-NV** enables crisp, full-resolution **HEVC 1-tile `4:4:4` (`444f`) at ~60 fps** on Apple **Sidecar** for macOS systems running [NullMoth's NVIDIA Metal Driver](https://github.com/nullmoth/nvidia-macos-driver) + [`mickys/nvenc`](https://github.com/mickys/nvenc).

> **Important: Not a kext.**  
> `SidecarFix-NV` is a pure **user-space `libnvencvt.dylib` wrapper shim** combined with a lightweight boot-time `sysctl` `LaunchDaemon`. It never modifies OpenCore/EFI or kernel extensions and carries **zero kernel panic risk**.

### Why Sidecar Fails or Stutters Without It

Running Apple's stock Sidecar pipeline on NVIDIA Hackintoshes hits three independent bottlenecks:

1. **AVConference & VideoProcessing Capability Rejection**
   - `VCHardwareSettings` / `VCModeSpecificHardwareSettings` reject third-party NVENC HEVC & `444f` pixel formats, and `VideoProcessing` (`VCPCompressionSessionCreate`) enforces internal codec gates, overrides pixel formats, and strips end-of-data markers.
   - Sidecar's iPad decoder expects HEVC sync NAL type `20` (`IDR_N_LP`) and `HEVCSyncSampleNALUnitType = 20`, whereas NVENC outputs type `19` (`IDR_W_RADL`).
2. **WindowServer `~30 fps` Hidden Bottleneck**
   - Sampling `WindowServer` during active window dragging reveals `ws_main_thread` spends ~33% of its time inside `DisplayStreamStateMetal::CopyFrame` → `CompositorMetal::ScaleTextureRectToTexture444` → `nvmtl_vk_image_write_host` (synchronous fence waits and per-frame RM memory allocations), capping capture at `25–32 fps`.
   - Switching `CGDisplayStream` to raw **`BGRA` (`0x42475241`)** unlocks `WindowServer` to `47–61 fps`, while passing `BGRA` directly into `VideoProcessing` triggers a `~2.9 s` Metal shader compile stall on frame 0. `SidecarFix-NV` resolves both by converting `BGRA` on the CPU via **16-band multi-threaded AVX2 BT.709** into a 12-slot `444f` `IOSurface` ring pool (`~4.2–4.7 ms/frame`).
3. **Momentary `100 ms` Freezes on Rapid Window Dragging**
   - `NVAccel.kext` defaults to `debug.nvaccel_pageoff_unlocked_wait = 0`. When `avconferenced` calls `IOSurfaceLock` to page off captured `BGRA` frames from VRAM, `NVResource::pageoff` holds the global accelerator lock (`nvFamLock`) while waiting on `nvSurfWaitReady` (`100 ms` deadline), triggering `debug.nvaccel_surface_gpu_timeouts` spikes (`104–106 ms` per stall).
   - Setting `debug.nvaccel_pageoff_unlocked_wait = 1` releases the accelerator lock during GPU wait, dropping max lock/conversion time below `10 ms` with zero timeouts.

### Architecture

```mermaid
flowchart LR
    WS["WindowServer<br/>CGDisplayStream (BGRA 60fps)"] -->|"IOSurfaceLock<br/>(unlocked GPU pageoff)"| AVX2["SidecarFix-NV<br/>16-Band AVX2 BT.709<br/>12-Slot 444f IOSurface Pool"]
    AVX2 -->|"444f (2420x1668)"| VCP["AVConference + VideoProcessing<br/>Pattern-Scanned Patches + 1-Tile"]
    VCP -->|"VTCompressionSession<br/>refs=1, depth=1, low-latency"| NVENC["mickys/nvenc<br/>(libnvencvt_user.dylib)"]
    NVENC -->|"NAL 19 -> 20 + sync tag"| IPAD["iPad Sidecar<br/>VCPDec 444f @ ~60fps"]
```

### Verified Benchmarks

Measured on **`MacBookPro16,4`** (Intel Core Ultra 7 255HX, macOS 26 build `25G342`) → **`iPad17,1`** under `60 Hz` continuous full-window dragging (`sidecar_drag_bench`):

| Metric | Before (`444f` default / `pageoff=0`) | With `SidecarFix-NV` (Zero `/tmp` flags) |
| :--- | :--- | :--- |
| **Pixel Format / Tiles** | `444f` (`refs=3`, stalled capture) | **True `444f` (`HEVC` 4:4:4, 1-tile, `refs=1`, `depth=1`)** |
| **`CGDisplayStream` Rate** | `24–32 fps` | **`47–60 fps`** |
| **Capture + CSC Max Latency** | `104.19–105.50 ms` spikes | **`5.44–9.52 ms`** (avg `4.22–4.68 ms`) |
| **Host `VCPEnc` Encode Rate** | `25–39 fps` | **`57.56–60.67 fps`** (`Enc_time = 4.27–5.27 ms`, `drop_fps = 0.00`) |
| **`VRTCP Jitter`** | `3594–14279` | **`411–931`** during steady drag (`267–1355` across runs) |
| **iPad `VCPDec` Decode Rate** | `25–34 fps` | **`59.52–60.51 fps`** (`444f`, `Dec_time = 2.47–2.51 ms`, `0` errors) |
| **`debug.nvaccel_surface_gpu_timeouts`** | Increments (`102.1 ms` max wait) | **`0` new timeouts** |

**CPU Overhead (20-core Ultra 7 255HX):**
- **Idle (static screen)**: `~0%` (`WindowServer ~0.2%`, system `97.34%` idle) — conversion runs only on dirty frames.
- **60 Hz continuous window drag**: `avconferenced` uses `40.2%–59.2%` of one core (~**2%–3%** of total 20-core CPU; system remains `86.4%–91.6%` idle).

### Prerequisites

1. [NullMoth NVIDIA macOS Driver](https://github.com/nullmoth/nvidia-macos-driver) (`NVMTLDriver.bundle` + `NVAccel.kext`, with `NVMTL_NVENCVT=1` in `/Library/GPUBundles/nvmtl/nvrm610.conf`).
2. [`mickys/nvenc`](https://github.com/mickys/nvenc) installed at `/Library/GPUBundles/NVMTLDriver.bundle/Contents/MacOS/libnvencvt.dylib`.
3. Intel `x86_64` CPU with **AVX2** support and Xcode Command Line Tools (`clang`).
4. Working Sidecar pairing (AWDL or USB).

### Installation & Uninstallation

```bash
git clone https://github.com/KSLengYu/SidecarFix-NV.git
cd SidecarFix-NV
sudo ./install.sh
```

What `install.sh` does safely and idempotently:
1. Checks `x86_64` + `hw.optional.avx2_0 == 1` and verifies `NVMTLDriver.bundle` exists.
2. Preserves your untouched original `libnvencvt.dylib` as `libnvencvt_user.dylib` (never overwrites an existing backup, and verifies the library does not already carry the `SidecarFix-NV` marker).
3. Compiles [`src/sidecar_nvenc_shim.m`](src/sidecar_nvenc_shim.m) with `-O3 -mavx2 -arch x86_64 -fobjc-arc -Wall -Wextra`, runs ad-hoc `codesign`, and verifies `dlopen` loading.
4. Installs `/Library/LaunchDaemons/com.sidecarfix-nv.sysctl.plist` so `debug.nvaccel_pageoff_unlocked_wait=1` persists across reboots.
5. Restarts `avconferenced` and `SidecarDisplayAgent`.

To remove and restore everything cleanly:

```bash
sudo ./uninstall.sh
```

### Verification Commands

Confirm startup hooks and all 3 signature-scanned `VideoProcessing` patches matched cleanly:

```bash
log show --last 2m --style compact --predicate 'process == "avconferenced" AND eventMessage CONTAINS "SidecarFix-NV"'
sysctl debug.nvaccel_pageoff_unlocked_wait
```

Expected output lines include:
- `SidecarFix-NV: hooked VTCompressionSessionCreateWithOptions`
- `SidecarFix-NV: hooked VTSessionSetProperty`
- `SidecarFix-NV: hooked CGDisplayStreamCreateWithDispatchQueue`
- `SidecarFix-NV: VCP gate patch ... ok=1` / `VCP ftvp patch ... ok=1` / `VCP EOD patch ... ok=1`
- `SidecarFix-NV: HEVC session ... 444=1` and `CGDisplayStream ... fmt=0x42475241 cpu444=1`
- `debug.nvaccel_pageoff_unlocked_wait: 1`

### Optional Environment Variables

Only evaluated inside `avconferenced`, `SidecarDisplayAgent`, and `vcp*`:

| Variable | Effect |
| :--- | :--- |
| `SIDECARFIX_MODE=420` | Use standard HEVC `4:2:0` capture instead of `BGRA -> AVX2 444f` |
| `SIDECARFIX_DEBUG=1` | Enable per-second `CGDS_RATE` timing and `SetProp` diagnostics in `os_log` |
| `SIDECARFIX_DISABLE=1` | Bypass all Sidecar hooks and pass through directly |

### FAQ

- **Why is this not an OpenCore kext?**  
  ObjC method swizzling, `VideoToolbox`, `CGDisplayStream`, `IOSurface`, GCD, and 256-bit AVX2 user-space conversion all execute in user-space frameworks. Wrapping `libnvencvt.dylib` hooks cleanly at NullMoth's existing plugin entry point without touching dyld shared cache injection or risking kernel panics.
- **Will minor macOS updates break the binary patches?**  
  The three `VideoProcessing` patches scan dynamically via masked byte signatures (`getsectiondata` on `__TEXT,__text` and bounded scan inside `VCPCompressionSessionCreate`) and only apply when a unique single match is found.

---

<a id="简体中文"></a>

## 简体中文

**SidecarFix-NV** 专为搭载 **NullMoth NVIDIA Metal 驱动 + `mickys/nvenc`** 的黑苹果 macOS 打造，打通 **随航（Sidecar）HEVC 1-tile 真 `4:4:4`（`444f`）满帧 `60 fps` 链路**，并消除快速拖窗时的 `100 ms` 内核卡顿。

> **重要说明：这不是 kext 内核驱动。**  
> 本项目是一个**纯用户态 `.dylib` 包装层（`libnvencvt.dylib`）+ 一条开机 `sysctl` 守护项（`LaunchDaemon`）**。不改动 OpenCore / EFI，不进内核态，**不存在内核崩溃（五国）风险**，安装与卸载均可一条脚本秒级还原。

### 解决的三大核心问题

1. **绕过 `AVConference` / `VideoProcessing` 拦截与格式不兼容**
   - 自动开启第三方 `NVENC` HEVC、1-tile 与真 `4:4:4`（`444f`）支持，通过特征码扫描补丁跳过 `VideoProcessing` 的校验/覆盖/`EOD` 剥离逻辑。
   - 自动将 NVENC 输出的 HEVC 关键帧 `NAL 19`（`IDR_W_RADL`）与附件兼容为 iPad 随航所需的 `NAL 20`（`IDR_N_LP`）+ `HEVCSyncSampleNALUnitType=20`。
   - 强制低延迟会话参数（`RealTime=1`、`AllowFrameReordering=0`、`refs=1`、`depth=1`）。
2. **打破 `WindowServer` ~30 fps 隐性锁帧**
   - 通过实时采样定位到：`WindowServer` 直接输出 `444f` 时会走 `CompositorMetal::ScaleTextureRectToTexture444` → `nvmtl_vk_image_write_host` 同步阻塞（约 33% 主线程时间消耗），采集被死死压在 `25–32 fps`。
   - `SidecarFix-NV` 让 `WindowServer` 改用原生 **`BGRA`（`0x42475241`）** 跑满 `47–61 fps` 采集，并在用户态以 **16 分带多线程 AVX2 BT.709** 实时转换进 12 槽 `444f` `IOSurface` 环形池（平均仅 `4.22–4.68 ms`），同时避免 `VideoProcessing` Metal 着色器首帧近 2.9 秒编译卡顿。
3. **根治快速拖窗时的“偶发顿一下”（精确 `100 ms` 超时）**
   - `NVAccel.kext` 默认关闭无锁等待（`debug.nvaccel_pageoff_unlocked_wait = 0`），`IOSurfaceLock` 将显存画面拷回内存时会持全局加速器锁调用 `nvSurfWaitReady`（`100 ms` 死线），与 `WindowServer` 互相顶锁触发 `debug.nvaccel_surface_gpu_timeouts`（表现为瞬间卡顿 `104–106 ms`）。
   - 开启 `debug.nvaccel_pageoff_unlocked_wait = 1` 后先解锁再等 GPU，最大等待/转换耗时从 `105 ms` 压低至 `10 ms` 以内，彻底消除甩窗微卡顿。

### 全链路流程

```mermaid
flowchart LR
    WS["WindowServer<br/>CGDisplayStream (BGRA 60fps)"] -->|"IOSurfaceLock<br/>(无锁等待显存拷回)"| AVX2["SidecarFix-NV<br/>16 分带 AVX2 BT.709<br/>12 槽 444f 环形缓冲池"]
    AVX2 -->|"444f (2420x1668)"| VCP["AVConference + VideoProcessing<br/>特征码补丁 + 1-Tile"]
    VCP -->|"VTCompressionSession<br/>refs=1, depth=1, 低延迟"| NVENC["mickys/nvenc<br/>(libnvencvt_user.dylib)"]
    NVENC -->|"NAL 19 -> 20 + 同步标签"| IPAD["iPad 随航解码<br/>VCPDec 444f @ ~60fps"]
```

### 实测数据对比

测试环境：**`MacBookPro16,4`**（Intel Core Ultra 7 255HX，macOS 26 `25G342`） → **`iPad17,1`**，60Hz 全屏高对比窗口连续快速拖动（`sidecar_drag_bench`）：

| 指标 | 修复前（`444f` 默认 / `pageoff=0`） | 使用 `SidecarFix-NV`（零 `/tmp` 开关实测） |
| :--- | :--- | :--- |
| **色彩格式 / 分块** | `444f`（`refs=3`，采集阻塞） | **真 `4:4:4`（`444f`, HEVC 1-tile, `refs=1`, `depth=1`）** |
| **`CGDisplayStream` 采集帧率** | `24–32 fps` | **`47–60 fps`** |
| **锁帧 + 色彩转换峰值耗时** | `104.19–105.50 ms`（百毫秒毛刺） | **`5.44–9.52 ms`**（平均 `4.22–4.68 ms`） |
| **Mac 端 `VCPEnc` 编码帧率** | `25–39 fps` | **`57.56–60.67 fps`**（`Enc_time = 4.27–5.27 ms`，零丢帧） |
| **`VRTCP Jitter`（抖动）** | `3594–14279` | **稳定拖动期 `411–931`**（全阶段 `267–1355`） |
| **iPad 端 `VCPDec` 解码帧率** | `25–34 fps` | **`59.52–60.51 fps`**（`444f`，`Dec_time = 2.47–2.51 ms`，0 错误） |
| **`debug.nvaccel_surface_gpu_timeouts`** | 拖动期触发超时增加（最大 `102.1 ms`） | **新增 `0` 次** |

**CPU 性能开销（20 核 Ultra 7 255HX）：**
- **静止不动**：`~0%`（`WindowServer ~0.2%`，整机 `97.34%` 空闲），画面不变时不跑任何 AVX2 转换。
- **60Hz 满帧连续拖大窗**：`avconferenced` 仅占单核 `40.2%–59.2%`（约占 20 核整机算力的 **2%–3%**，整机仍有 `86.4%–91.6%` 空闲）。

### 前置条件

1. 已安装 [NullMoth NVIDIA macOS 驱动](https://github.com/nullmoth/nvidia-macos-driver)（`NVMTLDriver.bundle` + `NVAccel.kext`，且 `/Library/GPUBundles/nvmtl/nvrm610.conf` 中已启用 `NVMTL_NVENCVT=1`）。
2. 已安装 [`mickys/nvenc`](https://github.com/mickys/nvenc) 至 `/Library/GPUBundles/NVMTLDriver.bundle/Contents/MacOS/libnvencvt.dylib`。
3. 支持 **AVX2** 指令集的 `x86_64` Intel CPU，并已安装 Xcode 命令行工具（`clang`）。
4. 随航配对正常可用（无线 AWDL 或 USB）。

### 安装与卸载

```bash
git clone https://github.com/KSLengYu/SidecarFix-NV.git
cd SidecarFix-NV
sudo ./install.sh
```

`install.sh` 会自动完成以下安全操作：
1. 检查 `x86_64` 架构与 CPU `AVX2` 支持，确认驱动目录存在。
2. 将原版 `libnvencvt.dylib` 安全备份为 `libnvencvt_user.dylib`（若已有原版备份则绝不覆盖，并校验不会把 shim 自身当成原库备份）。
3. 本地编译 [`src/sidecar_nvenc_shim.m`](src/sidecar_nvenc_shim.m)（`-O3 -mavx2 -arch x86_64 -fobjc-arc -Wall -Wextra`）、完成临时签名与 `dlopen` 加载校验后替换安装。
4. 安装 `/Library/LaunchDaemons/com.sidecarfix-nv.sysctl.plist`，确保每次开机自动生效 `debug.nvaccel_pageoff_unlocked_wait=1`。
5. 重启 `avconferenced` 与 `SidecarDisplayAgent` 立即生效。

如需一键完整卸载并恢复原版驱动：

```bash
sudo ./uninstall.sh
```

### 状态自检命令

连接随航后，可执行以下命令确认 Hook、三处特征码补丁与内核参数已全部生效：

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
| `SIDECARFIX_MODE=420` | 切换回普通 HEVC `4:2:0`（不启用 AVX2 `444f` 转换） |
| `SIDECARFIX_DEBUG=1` | 在系统日志打印每秒 `CGDS_RATE` 帧率/转换耗时与 `SetProp` 详情 |
| `SIDECARFIX_DISABLE=1` | 临时直通，跳过所有 Sidecar 补丁与 Hook |

### 常见问题

- **能做成直接放进 `EFI/OC/Kexts` 的 `.kext` 吗？**  
  核心能力（ObjC 方法替换、`VideoToolbox`、`CGDisplayStream`、`IOSurface`、GCD、用户态 256-bit AVX2 转换）全部依赖 macOS 用户态框架，内核态无法直接运行；即使强行借 `Lilu UserPatcher` 打包成 kext，本质仍是在用户态打补丁/注入 dylib。利用 `NVMTLDriver.bundle` 原生加载的 `libnvencvt.dylib` 入口最干净，也没有五国风险。
- **macOS 小版本升级后会失效吗？**  
  `VideoProcessing` 的三处二进制补丁均已改为基于 `__TEXT,__text` 与 `VCPCompressionSessionCreate` 内的**掩码特征码唯一匹配**，不依赖单个写死偏移。

---

## Credits & License

- Built on top of [NullMoth NVIDIA macOS Driver](https://github.com/nullmoth/nvidia-macos-driver) and [`mickys/nvenc`](https://github.com/mickys/nvenc).
- Released under the [MIT License](LICENSE).
