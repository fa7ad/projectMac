#!/usr/bin/env bash
# Builds two benchmark binaries from main.m into vendor/angle-test:
#   angle-test  GLES libprojectM (vendor/gles) on ANGLE's Metal backend (vendor/angle)
#   cgl-test    desktop-GL libprojectM ($PREFIX, the app's usual one) on CGL, the baseline
# Needs: GLES=1 PREFIX=vendor/gles scripts/deps.sh, and
#   vendor/vcpkg/vcpkg install "angle[metal]:arm64-osx-dynamic" --x-install-root=vendor/angle
# Run either as: vendor/angle-test/<binary> <preset.milk | idle://> projectMac/Resources/Textures [seconds]
set -euo pipefail
# shellcheck source=scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../scripts/lib.sh"
SRC="$REPO_ROOT/tools/angle-test/main.m"
ANGLE="$REPO_ROOT/vendor/angle/arm64-osx-dynamic"
OUT="$REPO_ROOT/vendor/angle-test"
mkdir -p "$OUT"

clang -O2 -fobjc-arc "$SRC" -o "$OUT/angle-test" \
  -I"$REPO_ROOT/vendor/gles/include" -I"$ANGLE/include" "$REPO_ROOT/vendor/gles/lib/libprojectM-4.a" \
  -L"$ANGLE/lib" -llibEGL_angle -llibGLESv2_angle -Wl,-rpath,"$ANGLE/lib" \
  -lc++ -framework Cocoa -framework QuartzCore

clang -O2 -fobjc-arc -DCGL -DGL_SILENCE_DEPRECATION -Wno-deprecated-declarations "$SRC" -o "$OUT/cgl-test" \
  -I"$PREFIX/include" "$PREFIX/lib/libprojectM-4.a" \
  -lc++ -framework Cocoa -framework QuartzCore -framework OpenGL

log "Built $OUT/angle-test and $OUT/cgl-test"
