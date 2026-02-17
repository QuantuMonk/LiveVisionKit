#!/bin/bash
#
# Installs the lvk-obs plugin into OBS Studio on macOS as a .plugin bundle.
# Usage: ./install_mac.sh [-c] [-b BUILD_DIR]
#   -c              Clean: remove existing plugin install before copying
#   -b BUILD_DIR    Path to the LVK build directory (default: ../Build-test)
#

set -euo pipefail

# Defaults
clean=false
scripts_path=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" &>/dev/null && pwd)
build_dir="${scripts_path}/../Build-test"

# Parse arguments
while getopts "cb:" args; do
    case $args in
        c) clean=true ;;
        b) build_dir=${OPTARG} ;;
        *) echo "Usage: $0 [-c] [-b BUILD_DIR]"; exit 1 ;;
    esac
done

# Paths
plugin_name="lvk-obs"
bundle_name="${plugin_name}.plugin"
obs_plugins_dir="$HOME/Library/Application Support/obs-studio/plugins"
bundle_dir="${obs_plugins_dir}/${bundle_name}"
dylib_src="${build_dir}/Modules/OBS-Plugin/lib${plugin_name}.dylib"
data_src="${scripts_path}/../Modules/OBS-Plugin/Data"

# Verify the built dylib exists
if [ ! -f "$dylib_src" ]; then
    echo "Error: dylib not found at ${dylib_src}"
    echo "Build the project first, or specify the build directory with -b."
    exit 1
fi

# Clean existing install if requested (both old-style and bundle)
if [ "$clean" = true ]; then
    for old in "${obs_plugins_dir}/${plugin_name}" "${bundle_dir}"; do
        if [ -d "$old" ]; then
            echo "Cleaning existing install at ${old}..."
            rm -rf "$old"
        fi
    done
fi

# Create bundle directory structure
mkdir -p "${bundle_dir}/Contents/MacOS"
mkdir -p "${bundle_dir}/Contents/Resources"

# Write Info.plist
cat > "${bundle_dir}/Contents/Info.plist" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>${plugin_name}</string>
    <key>CFBundleIdentifier</key>
    <string>dev.crowsinc.obs-plugins.${plugin_name}</string>
    <key>CFBundleVersion</key>
    <string>1.3.0</string>
    <key>CFBundleExecutable</key>
    <string>${plugin_name}</string>
    <key>CFBundlePackageType</key>
    <string>BNDL</string>
</dict>
</plist>
EOF

# Install binary (rename from liblvk-obs.dylib to lvk-obs)
binary_dst="${bundle_dir}/Contents/MacOS/${plugin_name}"
echo "Installing binary -> ${binary_dst}"
cp -f "$dylib_src" "$binary_dst"

# Fix rpaths: replace hardcoded build paths with OBS-relative paths
echo "Fixing rpaths..."
rpaths=$(otool -l "$binary_dst" | grep -A2 LC_RPATH | grep "path " | awk '{print $2}' || true)
for rpath in $rpaths; do
    install_name_tool -delete_rpath "$rpath" "$binary_dst" 2>/dev/null || true
done
install_name_tool -add_rpath "@executable_path/../Frameworks" "$binary_dst" 2>/dev/null || true
install_name_tool -add_rpath "@loader_path/../Frameworks" "$binary_dst" 2>/dev/null || true

# Install data files into Resources
echo "Installing data files -> ${bundle_dir}/Contents/Resources/"
cp -Rf "$data_src"/ "${bundle_dir}/Contents/Resources/"

echo "Done. Plugin bundle installed to ${bundle_dir}"
