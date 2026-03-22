# Building LiveVisionKit on macOS

This guide covers building the LVK OBS plugin on macOS. Both Apple Silicon (M1/M2/M3/M4) and Intel Macs are supported. The build scripts auto-detect your architecture and configure everything accordingly.

## Requirements

### Hardware
- **Apple Silicon**: Any M1 or newer Mac
- **Intel**: Any Mac from 2015 or later with Metal GPU support

### Software
- **macOS**: 12 Monterey or later recommended
- **Xcode Command Line Tools**: `xcode-select --install`
- **Homebrew**: https://brew.sh
- **OBS Studio**: Install OBS before building (the plugin links against the installed OBS runtime)
- **Git**: Included with Xcode Command Line Tools

### Homebrew Dependencies

The setup script installs `cmake` and `pkg-config` automatically. You also need:

```bash
brew install cmake pkg-config simde speexdsp
```

- `cmake` / `pkg-config` — build system tools
- `simde` — required on Apple Silicon for SSE emulation in OBS headers; also used on Intel builds
- `speexdsp` — required by OBS's audio filter module during the OBS dependency build

## Build Steps

### 1. Clone the repository

```bash
git clone https://github.com/QuantuMonk/LiveVisionKit.git
cd LiveVisionKit
git checkout MacOS-Support
```

### 2. Build the plugin

```bash
./Scripts/build_mac.sh -p -c Release
```

Flags:
- `-p` — build the OBS plugin
- `-e` — build the video editor (Linux only, not applicable on macOS)
- `-c Release` — build configuration (`Release` or `Debug`)
- `-i` — auto-install the plugin into OBS plugin directories via CMake

On first run, the setup script (`setup_mac.sh`) will automatically:
1. Clone and build **OpenCV 4.8.0** as a static library
2. Clone and build **Eigen 3.4** (header-only, generates CMake package)
3. Clone and build **OBS Studio 28.0.0** (for headers and link library)

This initial setup takes 10-20 minutes depending on your machine. Subsequent builds only recompile LVK itself.

### 3. Install the plugin

```bash
./Scripts/install_mac.sh -c -b ./Build
```

Flags:
- `-c` — clean any existing plugin install before copying
- `-b BUILD_DIR` — path to the LVK build directory (defaults to `../Build-test`)

This creates a `.plugin` bundle at:
```
~/Library/Application Support/obs-studio/plugins/lvk-obs.plugin
```

The install script handles:
- Creating the macOS bundle directory structure
- Copying the built `liblvk-obs.dylib` as the bundle executable
- Fixing rpaths so the plugin can find OBS frameworks at runtime
- Installing effect/data files into the bundle's Resources directory

### 4. Verify in OBS

Launch OBS Studio and check the log (Help > Log Files > View Current Log) for:
```
[LiveVisionKit] Initializing...
[LiveVisionKit] Metal Warp: Initialized
[LiveVisionKit] Metal Tracking: Available (using CPU path for lower latency)
```

The stabilization filter should appear under Filters when you right-click a source.

## Architecture Notes

### Apple Silicon (arm64)
- Feature detection and optical flow run on CPU via OpenCV's NEON-optimized routines
- Perspective warp runs on Metal GPU compute
- This hybrid approach avoids GPU synchronization overhead for sparse tracking workloads

### Intel (x86_64)
- Feature detection and optical flow run on CPU via OpenCV's SSE/AVX-optimized routines
- Perspective warp runs on Metal GPU compute (requires a Metal-capable GPU, i.e., Mac from 2015+)
- OpenCL is available but the OpenCL-to-Metal translation layer is bypassed in favor of native Metal

### Build Script Architecture Detection

The build scripts use `uname -m` to detect the host architecture and pass it to CMake as `CMAKE_OSX_ARCHITECTURES`. There is no cross-compilation — you build on the machine you intend to run on. If you need binaries for a different architecture, build on that target machine.

## Troubleshooting

### `'obs-module.h' file not found` or OBS header errors
The OBS dependency build may fail if your Homebrew FFmpeg version is incompatible with OBS 28. As a workaround, you can manually install the OBS headers and link against your installed OBS.app:

```bash
# Copy headers from OBS source
mkdir -p Dependencies/obs-studio/build/install/include/obs
cp -R Dependencies/obs-studio/libobs/*.h Dependencies/obs-studio/build/install/include/obs/
cp -R Dependencies/obs-studio/libobs/{util,graphics,media-io,callback} Dependencies/obs-studio/build/install/include/obs/
cp Dependencies/obs-studio/build/config/obsconfig.h Dependencies/obs-studio/build/install/include/obs/

# Symlink libobs from installed OBS
mkdir -p Dependencies/obs-studio/build/install/lib
ln -sf "/Applications/OBS.app/Contents/Frameworks/libobs.framework/Versions/A/libobs" \
    Dependencies/obs-studio/build/install/lib/libobs.dylib
```

Then run `build_mac.sh` without the setup step by configuring and building manually from the `Build` directory.

### OpenCV zlib compilation error (`_stdio.h` / `expected identifier`)
This is a known issue with OpenCV 4.8.0's bundled zlib and newer Xcode SDKs. Add `-DBUILD_ZLIB=OFF` to the OpenCV CMake configuration in `setup_mac.sh` to use the system zlib instead.

### `SIMDe not found` warning
Install SIMDe via Homebrew: `brew install simde`. This is required for OBS headers to compile on ARM, and is also used on Intel builds.

### Plugin not loading in OBS
- Verify the bundle exists: `ls ~/Library/Application\ Support/obs-studio/plugins/lvk-obs.plugin/Contents/MacOS/`
- Check for missing dylib dependencies: `otool -L ~/Library/Application\ Support/obs-studio/plugins/lvk-obs.plugin/Contents/MacOS/lvk-obs`
- Ensure OBS and the plugin were built for the same architecture: `file ~/Library/Application\ Support/obs-studio/plugins/lvk-obs.plugin/Contents/MacOS/lvk-obs`
