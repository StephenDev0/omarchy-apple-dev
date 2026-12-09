#!/usr/bin/env bash
# Build libOmarchyMetalShim.a for each Apple platform SDK present in the Darwin SDK bundle.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
SRC="$HERE/omarchy_metal_shim.m"

BUNDLE="${1:-${DARWIN_SDK_BUNDLE:-}}"
if [ -z "$BUNDLE" ]; then
  for b in "${XDG_CONFIG_HOME:-$HOME/.config}/swiftpm/swift-sdks/darwin.artifactbundle" "$HOME/.swiftpm/swift-sdks/darwin.artifactbundle"; do
    [ -d "$b" ] && { BUNDLE="$b"; break; }
  done
fi
if [ -z "$BUNDLE" ] || [ ! -d "$BUNDLE/Developer/Platforms" ]; then
  echo "metal-shim: no darwin SDK bundle found" >&2
  exit 1
fi

SWIFT_BIN_DIR=$(dirname "$(readlink -f "$(command -v swift)")")
CLANG="$SWIFT_BIN_DIR/clang"
LLVM_AR="$SWIFT_BIN_DIR/llvm-ar"
if [ ! -x "$LLVM_AR" ]; then
  LLVM_AR=$(command -v llvm-ar || command -v ar)
fi

build_slice() { # PlatformName Triple
  local plat="$1" triple="$2"
  local pdir="$BUNDLE/Developer/Platforms/$plat.platform"
  local sdk="$pdir/Developer/SDKs/$plat.sdk"
  [ -d "$sdk" ] || return 0
  local outdir="$pdir/Developer/usr/lib"
  mkdir -p "$outdir"
  local tmp
  tmp=$(mktemp -d)
  "$CLANG" \
    -target "$triple" \
    -isysroot "$sdk" \
    -fobjc-abi-version=2 \
    -fno-objc-arc \
    -O2 \
    -Wall -Wextra -Wno-unused-parameter \
    -c "$SRC" -o "$tmp/omarchy_metal_shim.o"
  rm -f "$outdir/libOmarchyMetalShim.a"
  "$LLVM_AR" rcs "$outdir/libOmarchyMetalShim.a" "$tmp/omarchy_metal_shim.o"
  rm -rf "$tmp"
  echo "  built $plat: $outdir/libOmarchyMetalShim.a ($triple)"
}

echo "== Building libOmarchyMetalShim.a =="
build_slice iPhoneOS arm64-apple-ios13.0
build_slice iPhoneSimulator arm64-apple-ios13.0-simulator
build_slice MacOSX arm64-apple-macos13.0
build_slice AppleTVOS arm64-apple-tvos13.0
build_slice AppleTVSimulator arm64-apple-tvos13.0-simulator
build_slice XROS arm64-apple-xros1.0
build_slice XRSimulator arm64-apple-xros1.0-simulator
