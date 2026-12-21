#!/usr/bin/env bash
set -euo pipefail

SUPPORT_DIR="$HOME/Library/Application Support/notproton"
PLUGIN_DIR="$SUPPORT_DIR/plugins"
PLUGIN_LIB_DIR="$PLUGIN_DIR/fpslimit"

mkdir -p "$PLUGIN_DIR" "$PLUGIN_LIB_DIR"

# If run from inside the repo directory:
if [ -f "bin/libfpslimit.dylib" ] && [ -f "fpslimit.conf" ]; then
  cp -f "bin/libfpslimit.dylib" "$PLUGIN_LIB_DIR/libfpslimit.dylib"
  cp -f "fpslimit.conf" "$PLUGIN_DIR/fpslimit.conf"
  rm -f "$SUPPORT_DIR/libfpslimit.dylib"
  echo "==> Installed notproton-fpslimit successfully!"
  echo "==> Restart Steam and turn on Enable FPS Limiter in your game's Compatibility tab."
  exit 0
fi

# If bin/ doesn't exist but fpslimit.m does, compile it:
if [ -f "fpslimit.m" ] && [ -f "fpslimit.conf" ]; then
  make
  cp -f "bin/libfpslimit.dylib" "$PLUGIN_LIB_DIR/libfpslimit.dylib"
  cp -f "fpslimit.conf" "$PLUGIN_DIR/fpslimit.conf"
  rm -f "$SUPPORT_DIR/libfpslimit.dylib"
  echo "==> Built and installed notproton-fpslimit successfully!"
  echo "==> Restart Steam and turn on Enable FPS Limiter in your game's Compatibility tab."
  exit 0
fi

# Otherwise, download latest release from GitHub:
echo "==> Fetching latest release of notproton-fpslimit..."
LATEST_URL="https://github.com/Ghostkwebb/notproton-fpslimit/releases/latest/download/notproton-fpslimit.zip"
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

curl -fsSL "$LATEST_URL" -o "$TMP_DIR/notproton-fpslimit.zip"
unzip -q "$TMP_DIR/notproton-fpslimit.zip" -d "$TMP_DIR"

if [ -f "$TMP_DIR/fpslimit/libfpslimit.dylib" ]; then
  cp -f "$TMP_DIR/fpslimit/libfpslimit.dylib" "$PLUGIN_LIB_DIR/libfpslimit.dylib"
elif [ -f "$TMP_DIR/libfpslimit.dylib" ]; then
  cp -f "$TMP_DIR/libfpslimit.dylib" "$PLUGIN_LIB_DIR/libfpslimit.dylib"
else
  echo "Error: libfpslimit.dylib not found in release archive." >&2
  exit 1
fi
cp -f "$TMP_DIR/fpslimit.conf" "$PLUGIN_DIR/fpslimit.conf"
rm -f "$SUPPORT_DIR/libfpslimit.dylib"

echo "==> Installed notproton-fpslimit successfully!"
echo "==> Restart Steam and turn on Enable FPS Limiter in your game's Compatibility tab."

