<div align="center">

  # notproton-fpslimit

  **Hardware-Paced Metal Frame Rate Limiter for NotProton & macOS Wine**

  [![Language](https://img.shields.io/badge/Language-Objective--C%20%7C%20C17-orange.svg?style=flat-square)](https://developer.apple.com/metal/)
  [![Platform](https://img.shields.io/badge/Platform-macOS%2015.0%2B%20(Sequoia%2B)-lightgrey.svg?style=flat-square)](https://www.apple.com/macos/)
  [![Architecture](https://img.shields.io/badge/Architecture-Apple%20Silicon%20%26%20Intel-blue.svg?style=flat-square)](https://www.apple.com/mac/)
  [![Compatibility](https://img.shields.io/badge/Compatibility-NotProton%201.3%2B-purple.svg?style=flat-square)](https://github.com/NotProtonNot/NotProton)
  [![License](https://img.shields.io/badge/License-MIT-green.svg?style=flat-square)](LICENSE)
  [![Release](https://img.shields.io/github/v/release/Ghostkwebb/notproton-fpslimit?style=flat-square)](https://github.com/Ghostkwebb/notproton-fpslimit/releases/latest)

  <p>
    A lightweight, universal frame pacing plugin for <b>NotProton</b>.
    <br>
    Eliminates micro-stutter and delivers flat frametimes in DirectX & Vulkan games running on macOS via <b>D3DMetal</b>, <b>DXMT</b>, and <b>DXVK</b>.
  </p>

  <a href="https://github.com/Ghostkwebb/notproton-fpslimit/releases/latest/download/notproton-fpslimit.zip">
    <img src="https://img.shields.io/badge/Download-notproton--fpslimit.zip-blue?style=for-the-badge&logo=apple&logoColor=white" alt="Download notproton-fpslimit" />
  </a>

</div>

<br />

<div align="center">
  <img src="docs/screenshots/deadlock_flat_frametimes.jpg" alt="Deadlock running with flat frametimes on Apple Silicon Metal HUD" width="95%" style="border-radius: 12px; box-shadow: 0 8px 30px rgba(0,0,0,0.5);" />
  <p><i>Deadlock (DirectX 11 via D3DMetal) locked at 30 FPS on a 120Hz ProMotion display — flat 33.75ms frametime line on the Metal HUD.</i></p>
</div>

<br />

> [!IMPORTANT]
> **Compatibility**: Requires **macOS 15.0+ (Sequoia+)** and [NotProton 1.3+](https://github.com/NotProtonNot/NotProton). Built as a native universal fat binary supporting **Rosetta**, **ARM64/FEX**, and **native macOS** games on Apple Silicon and Intel Macs.

---

## Features

* **Flat Frametime Delivery**: Schedules Metal presentation directly on the display clock (`presentAtTime:`), phase-locked to real hardware vblanks (`presentedTime - 2.5 ms`) with slow sub-vblank drift tracking for 59.94 / 119.88 Hz displays, plus pre-acquire pacing that holds the swapchain ~1.75 frames ahead instead of filling all 3 drawables (~29 ms vs ~48–50 ms queue latency at 60 FPS).
* **VSync-Off CPU Pacing**: When **Disable VSync** is enabled, sets `CAMetalLayer.displaySyncEnabled = NO` and switches to pre-acquire work-compensated CPU pacing (`mach_wait_until` + 1.5 ms `CPU_YIELD` spin tail on `QOS_CLASS_USER_INTERACTIVE`, Bresenham remainder tracking, zero debt carryover).
* **Metal 3 & Metal 4 Support**: Hooks `MTLCommandBuffer presentDrawable:` and `CAMetalDrawable present`, deferring to NotProton's `overlay-shim.dylib` when present on Metal 4 so the Steam Overlay continues to composite properly.
* **NotProton 1.3.2 Plugin Integration**: Provides an **Enable FPS Limiter** toggle (compatible with NotProton 1.3.2 global plugin defaults and NotProton.app's **Plugins** tab uninstall), a **Frame Rate Limit** slider (`Off`, `30`, `40`, `60`, `120`, `144` FPS), and an optional **Disable VSync** toggle usable with or without an FPS cap.
* **Cross-Runtime Support**: Works on Rosetta, ARM64/FEX Wine (via `npload.so`), and native macOS Steam games (`compatible_with = *`).
* **Zero Dependencies**: Pure C and Objective-C linking directly against system Metal and QuartzCore frameworks.

---

## Why This Is Needed

When running Windows games on macOS through translation layers (such as D3DMetal or DXMT), games often exhibit micro-stutter even when the game's internal frame counter reports a steady 60 or 30 FPS:

```text
Unpaced Frame Delivery (Judder & Micro-stutter):
Frame 1: |-- 33.3ms --|
Frame 2: |-- 33.5ms (slipped past vblank by 0.2ms!) ------> held to 41.7ms (5 vblanks)
Frame 3: |-- 25.0ms (catchup) --|

With notproton-fpslimit (Flat Cadence):
Frame 1: [33.3ms - 4 vblanks]
Frame 2: [33.3ms - 4 vblanks]
Frame 3: [33.3ms - 4 vblanks]
```

Without presentation duration awareness, if a frame finishes rendering even 0.1ms past a vertical refresh boundary on a 60Hz or 120Hz ProMotion display, macOS CoreAnimation holds that frame for an entire extra vblank. The result is irregular 3:2 or 5:3 pacing spikes.

**notproton-fpslimit** solves this by:
1. Scheduling frame presentation with `presentAtTime:` phase-locked to real hardware `presentedTime` vblanks (`-2.5 ms` lead) so CoreAnimation presents on an exact, flat cadence with slow sub-vblank drift tracking, while pre-acquire pacing prevents swapchain drawable pileup to keep input latency low.
2. Falling back to pre-acquire work-compensated CPU pacing (with zero debt carryover) when **Disable VSync** is enabled.

---

## Installation

### Option A: One-Line Install (Recommended)

Run this command in Terminal:

```bash
curl -fsSL https://raw.githubusercontent.com/Ghostkwebb/notproton-fpslimit/main/install.sh | bash
```

### Option B: Manual Install

1. Download **`notproton-fpslimit.zip`** from [Releases](https://github.com/Ghostkwebb/notproton-fpslimit/releases/latest).
2. Open NotProton.app $\to$ **Plugins** $\to$ **Open Plugins Folder** (`~/Library/Application Support/notproton/plugins/`).
3. Unzip the archive and place both items inside `plugins/`:
   - `fpslimit.conf` $\to$ `~/Library/Application Support/notproton/plugins/fpslimit.conf`
   - `fpslimit/libfpslimit.dylib` $\to$ `~/Library/Application Support/notproton/plugins/fpslimit/libfpslimit.dylib`
4. Restart Steam.

---

## Steam Configuration

1. Open **Steam**.
2. Right-click any game running via NotProton (or a native macOS game) $\to$ **Properties** $\to$ **Compatibility**.
3. Under the **FPS Limiter** section:
   - Turn on **Enable FPS Limiter** (injects `libfpslimit.dylib`).
   - Adjust **Frame Rate Limit**:
     - `Off`: Unconstrained frame rate (default)
     - `30 FPS`: Locked 4 vblanks on 120Hz ProMotion / 2 vblanks on 60Hz
     - `40 FPS`: Locked 3 vblanks on 120Hz ProMotion (ideal handheld / battery sweet spot)
     - `60 FPS`: Locked 2 vblanks on 120Hz ProMotion / 1 vblank on 60Hz
     - `120 FPS` / `144 FPS`: High refresh rate caps
   - Optionally turn on **Disable VSync** to set `CAMetalLayer.displaySyncEnabled = NO` (works with or without an FPS cap).
4. Launch your game.

*(Optional)* You can also set a custom FPS limit via Steam launch options:
```text
FPS_LIMIT=45 %command%
```
`NOTPROTON_FPS_LIMIT=45 %command%` is also accepted for compatibility.

---

## Building from Source

### Prerequisites
* macOS 15.0+ (Sequoia+)
* Xcode Command Line Tools (`xcode-select --install`)

### Build Universal Binary
```bash
git clone https://github.com/Ghostkwebb/notproton-fpslimit.git
cd notproton-fpslimit
make
```

### Install Directly
```bash
make install
```

### Uninstall
```bash
make uninstall
```

---

## Technical Architecture

* **Display-Paced Presentation (Default)**: Hooks `MTLCommandBuffer presentDrawable:` (Metal 3) and `CAMetalDrawable present` (Metal 4) to schedule `presentAtTime:` locked to real hardware `presentedTime` vblanks (`2.5 ms` lead, capped at 25% of the frame interval), with one-shot initial snap and gentle sub-vblank drift tracking (`0.5–3.0 ms` window) that ignores multi-vblank jumps. Before `orig_nextDrawable`, `pace_before_acquire_for_present` sleeps (using `QOS_CLASS_USER_INTERACTIVE`, `mach_wait_until` + 1.5 ms `CPU_YIELD` spin tail) until `last_target - 0.75 * interval` (~1.75 intervals ahead of the next present) so the 3-drawable swapchain does not saturate.
* **Overlay Shim Safety**: Detects NotProton's `overlay-shim.dylib` via `dladdr` and skips direct `CAMetalDrawable present` swizzling when `overlay-shim` owns it, letting Metal 4 frames pace through `overlay-shim`'s Metal 3 command buffer bridge.
* **VSync-Off Fallback (CPU Pacing)**: When **Disable VSync** is enabled, sets `CAMetalLayer.displaySyncEnabled = NO` and paces CPU frame requests *before* `orig_nextDrawable` using `QOS_CLASS_USER_INTERACTIVE`, `mach_wait_until` + 1.5 ms `CPU_YIELD` (`__builtin_arm_yield()` / `_mm_pause()`) spin tail, and Bresenham remainder tracking with zero debt carryover.
* **Low-Overhead Sampling**: After initial vblank lock, samples `addPresentedHandler:` every 30th frame instead of allocating a handler block every frame.
* **Per-Layer Thread Safety**: Stores pacing state in an associated object (`OBJC_ASSOCIATION_RETAIN`) guarded by `os_unfair_lock`.
* **Safe Env Parsing & Diagnostics**: Validates numeric FPS values with `strtod` + `isfinite`, clamps to `2–1000` FPS, allows VSync disabling even when uncapped, and supports optional `FPS_DEBUG=1` per-frame spike tracing to `notproton-wine.log`.

---

## License

Distributed under the **MIT License**. See [`LICENSE`](LICENSE) for more information.

---

<div align="center">
  <p>Crafted natively for macOS Gaming</p>
</div>
