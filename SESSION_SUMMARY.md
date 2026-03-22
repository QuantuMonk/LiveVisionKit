# LiveVisionKit Apple Silicon Port — Session Summary

## Branch: `apple-silicon-support`

All changes are **uncommitted** on this branch. 21 files modified, 6 new files created. No commits have been made for the Apple Silicon work.

---

## Performance Results (Mac Mini M1, 4K input, 120fps OBS output target)

| Configuration | FPS | CPU | Notes |
|---|---|---|---|
| Filter off | 90-110 | ~5% | Baseline |
| OpenCL only (original) | ~32 | ~16% | OpenCL-to-Metal translation layer overhead |
| OpenCL disabled, CPU only | ~22 | ~45% | GPU was helping despite translation |
| Metal tracking + OpenCL for 4K ops | **~35** | ~20% | **Current best — shipping config** |
| OBS experimental Metal renderer | ~20-51 | chaotic | Triple command queue contention, not usable |

**Conclusion**: 60fps at 4K is not achievable within the OBS plugin architecture on M1 due to CPU staging overhead (OBS texture to/from OpenCV). Downsampling to 2K (1080p) should comfortably hit 60fps.

---

## Build & Install Workflow

### First-time setup

Builds OpenCV 4.8, Eigen 3.4, OBS 28 from source for arm64:

```bash
cd /Users/monk/Repos/LiveVisionKit
bash Scripts/setup_mac.sh
```

### Build the OBS plugin

```bash
cmake -B Build-test \
  -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DOPENCV_BUILD_PATH=/Users/monk/Repos/LiveVisionKit/External/opencv/build \
  -DOBS_BUILD_PATH=/Users/monk/Repos/LiveVisionKit/External/obs-studio/build \
  -DEIGEN3_INCLUDE_DIR=/Users/monk/Repos/LiveVisionKit/External/eigen/install/include/eigen3 \
  Build-test 2>/dev/null || true

cmake --build Build-test --target lvk-obs -j$(sysctl -n hw.ncpu)
```

Or use the script:

```bash
bash Scripts/build_mac.sh -p
```

### Install to OBS

```bash
bash Scripts/install_mac.sh
```

Installs to `~/Library/Application Support/obs-studio/plugins/lvk-obs.plugin/`

### Test

Restart OBS, add filter "(LVK) Video Stabilizer" to a camera source. Check OBS log for:

```
Metal Warp: Initialized
Metal Tracking: Initialized
```

---

## Architecture of Changes

### Core Library (platform-agnostic, no Metal/ObjC dependencies)

**`WarpMesh.hpp/cpp`** — Added `static PlatformWarpFn PlatformWarp` function pointer. When set, the 2x2 homography warp path calls it instead of OpenCV's `cv::warpPerspective`. Falls back to `cv::remap` on macOS when Metal is not available.

**`FeatureDetector.hpp/cpp`** — Added `static PlatformDetectFn PlatformDetect` function pointer. When set, replaces `cv::FastFeatureDetector::detect()` calls with the platform implementation. All surrounding logic (adaptive thresholds, region management, non-maximal suppression) stays in C++.

**`FrameTracker.hpp/cpp`** — Added `static PlatformOpticalFlowFn PlatformOpticalFlow` function pointer. When set, replaces `cv::SparsePyrLKOpticalFlow::calc()` with the platform implementation. Converts UMat to Mat via `.getMat(cv::ACCESS_READ)` before calling. Motion estimation (RANSAC, Eigen solver) stays in C++.

### OBS Plugin (macOS-specific Metal implementation)

**`MetalHelper.hpp/mm`** (NEW) — Three Metal compute subsystems:

1. **Texture import/export**: Shared MTLBuffer staging for OBS texture transfers
2. **Perspective warp**: Metal compute shader with bilinear interpolation (used when OpenCL is off)
3. **Tracking**: FAST-9-16 detection shader (one thread per pixel, atomic output) + pyramidal Lucas-Kanade optical flow shader (one thread per point, iterative refinement with bilinear sampling). Pyramids built on CPU via `cv::pyrDown` (images are small, ~480x270).

**`Module.cpp`** — On macOS, initializes all three Metal subsystems and sets the platform hooks:

- `FeatureDetector::PlatformDetect` calls `metal::FastDetect()`
- `FrameTracker::PlatformOpticalFlow` calls `metal::OpticalFlowLK()`
- `WarpMesh::PlatformWarp` calls `metal::PerspectiveWarp()` (only when OpenCL is off)
- Cleanup in `obs_module_unload()`

**`InteropContext.cpp`** — `Supported()` returns `false` on macOS (no OpenCL-Metal interop).

**`VisionFilter.cpp`** — OpenCL stays **enabled** on the filter thread. Metal hooks receive Mat data via `.getMat()` (cheap download at tracking resolution).

**`VSFilter.cpp`** — Full quality parameters on all platforms (480x270 detection, original feature densities). macOS-specific reductions were reverted after Metal tracking was implemented.

**`Graphics.cpp`** — `glad.h` guarded with `#ifndef __APPLE__`.

**`OBSFrame.cpp / FrameIngest.cpp`** — Generic `gs_stagesurface` path handles macOS texture transfers (no Metal interop since OBS uses OpenGL on macOS).

**`CMakeLists.txt` (root)** — Removed `FATAL_ERROR` for Apple. Qt5 gated to `UNIX AND NOT APPLE`.

**`CMakeLists.txt` (plugin)** — Added OBJCXX language, Metal/Foundation/QuartzCore frameworks, MetalHelper sources, macOS OBS paths, macOS install layout. `glad.h/.c` guarded to non-Apple only. AppleCompat.hpp handles ObjC `NO` macro conflict with OpenCV.

---

## Key Design Decisions

1. **Platform hooks (function pointers)** rather than `#ifdef` in core library — keeps core platform-agnostic, OBS plugin injects Metal implementations at runtime.
2. **OpenCL stays enabled** — Metal only replaces the many-small-dispatch operations (FAST, LK). Large single-dispatch operations (4K resize, 4K warp) stay on OpenCL where translation overhead is amortized.
3. **Metal warp conditional** — `if(cv::ocl::useOpenCL()) return false;` — only activates when data is already on CPU.
4. **Separate MTLDevice per subsystem** — each Metal subsystem (`s_WarpDevice`, `s_TrackDevice`) creates its own device via `MTLCreateSystemDefaultDevice()`. On Apple Silicon there is only one GPU so they share hardware.

---

## Known Limitations

- **60fps at 4K not achievable** within OBS plugin architecture on M1 due to CPU staging surface overhead (~12ms roundtrip per frame).
- **OBS experimental Metal renderer** causes GPU command queue contention (triple Metal queues), not usable.
- **No OpenCL-Metal interop** — cannot share GPU memory between OpenCV's OpenCL and our Metal compute.
- **Metal warp rarely used** — only activates when OpenCL is disabled, which is not done in the shipping config.

---

## Future Direction: Standalone Virtual Camera App

To achieve 60fps at 4K, the entire pipeline needs to stay native:

1. **AVFoundation** captures camera as Metal textures (zero-copy on Apple Silicon).
2. **Vision framework** (`VNHomographicImageRegistrationRequest`) tracks on ANE/GPU natively.
3. Path smoothing runs on CPU (lightweight math).
4. **Metal warp** shader applies stabilization correction.
5. **CoreMediaIO DAL plugin** outputs a virtual camera device.
6. OBS captures the pre-stabilized feed.

This eliminates all CPU staging and OpenCL translation. Would require reimplementing the path smoothing and crop logic from LiveVisionKit, but the expensive operations (tracking, warping) are handled by Apple's optimized frameworks running on the Neural Engine and GPU.

---

## Files Modified

### Modified (21 files)

- `CMakeLists.txt`
- `LiveVisionKit/CMakeLists.txt`
- `LiveVisionKit/Data/SpatialMap.tpp`
- `LiveVisionKit/Math/VirtualGrid.cpp`
- `LiveVisionKit/Math/WarpMesh.cpp`
- `LiveVisionKit/Math/WarpMesh.hpp`
- `LiveVisionKit/Vision/FeatureDetector.cpp`
- `LiveVisionKit/Vision/FeatureDetector.hpp`
- `LiveVisionKit/Vision/FrameTracker.cpp`
- `LiveVisionKit/Vision/FrameTracker.hpp`
- `Modules/OBS-Plugin/CMakeLists.txt`
- `Modules/OBS-Plugin/Effects/OBSEffect.hpp`
- `Modules/OBS-Plugin/Interop/FrameIngest.cpp`
- `Modules/OBS-Plugin/Interop/FrameIngest.hpp`
- `Modules/OBS-Plugin/Interop/InteropContext.cpp`
- `Modules/OBS-Plugin/Interop/InteropContext.hpp`
- `Modules/OBS-Plugin/Interop/OBSFrame.cpp`
- `Modules/OBS-Plugin/Interop/VisionFilter.cpp`
- `Modules/OBS-Plugin/Sources/Module.cpp`
- `Modules/OBS-Plugin/Sources/Stabilisation/VSFilter.cpp`
- `Modules/OBS-Plugin/Utility/Graphics.cpp`

### New Files (6 files)

- `Modules/OBS-Plugin/Interop/MetalHelper.hpp`
- `Modules/OBS-Plugin/Interop/MetalHelper.mm`
- `Modules/OBS-Plugin/Utility/AppleCompat.hpp`
- `Scripts/build_mac.sh`
- `Scripts/install_mac.sh`
- `Scripts/setup_mac.sh`

---

## Session 2: Frame Tearing Investigation & Fixes

### Problem

Viewers reported intermittent screen/frame tearing during streams using the stabilization filter on macOS.

### Root Cause Analysis

1. **120FPS OBS configuration is the primary cause.** The stabilization filter is fully greedy — it processes every frame OBS delivers with no pacing or skipping logic. At 120FPS, OBS delivers a frame every 8.33ms, but the Metal stabilization pipeline needs ~17ms per frame. The filter is receiving frames 2x faster than it can process them, causing irregular frame delivery to the encoder and visible tearing for viewers.

2. **Metal command batching is not possible.** All 5 `waitUntilCompleted` calls in MetalHelper.mm are necessary due to strict sequential data dependencies within each frame: FastDetect → (keypoints) → OpticalFlowLK → (matched points) → CPU motion estimation → (homography) → PerspectiveWarp. Each operation's output is the next operation's input.

3. **The filter has zero frame rate awareness.** `StabilizationFilter::filter()` tracks, queues, and warps every incoming frame. `PathSmoother` uses a fixed predictive sample count (not a target frame rate). `FrameTracker` has no rate adaptation. `StreamBuffer` is a fixed-capacity circular buffer for smoothing history, not rate control.

### Changes Made

**`VisionFilter.hpp`** — Two changes:

1. **Double-buffered SourceCache**: Replaced single `OBSFrame frame_buffer` with `OBSFrame buffers[2]`, `uint8_t write_index`, and `write_buffer()`/`read_buffer()`/`swap()` methods. The write buffer is used during processing; swap occurs at chain end; the read buffer (always a complete frame) is used for output.

2. **Frame timing members**: Added `m_FrameBudgetNs`, `m_MaxFrameTimeNs`, `m_TotalFrames`, `m_OverBudgetFrames`, `m_AvgFrameTimeNs` for runtime monitoring.

**`VisionFilter.cpp`** — Three changes:

1. **Double-buffered output** in both `process()` (async path) and `render()` (sync path): Filters process into `cache.write_buffer()`. At `is_vision_filter_chain_end()`, `cache.swap()` is called and output is downloaded/rendered from `cache.read_buffer()`. This ensures the output buffer always contains a fully-processed frame.

2. **Frame time monitoring** in both `process()` and `render()`: Wraps `filter()` calls with `os_gettime_ns()` timing. Computes frame budget from OBS FPS settings on first frame. Logs warnings via OBS `blog()` when budget is exceeded, including actual/budget time, percentage over, and cumulative late-frame ratio.

3. **SourceCache methods**: Added `write_buffer()`, `read_buffer()`, and `swap()` implementations.

### Recommendations (Not Yet Implemented)

- **Set OBS to 60FPS instead of 120FPS.** The extra frames add 2x processing load with zero stabilization quality benefit. Tracking quality is determined by feature distribution at detection resolution (480x270), not by temporal sample rate.
- **Frame budget cap**: When running at >60FPS, the budget should be capped at 60FPS (16.67ms) since the stabilization pipeline cannot sustain higher rates on current hardware. (Edit was started but deferred.)
- **Frame time budget-based skipping (option C)**: If processing exceeds the frame budget, skip expensive operations and reuse the previous frame's motion estimate. Deferred pending testing with the monitoring data.
