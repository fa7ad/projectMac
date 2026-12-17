#!/usr/bin/env bash
set -euo pipefail
# shellcheck source=scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
cd "$REPO_ROOT"

# Builds the app's two native dependencies from source into $PREFIX: libprojectM 4.x for
# OpenGL ES, and ANGLE (OpenGL ES on Metal, static, via vcpkg). Also run by CI
# (.github/actions/setup-build), so keep the build invocations here only.

SRC_DIR="$REPO_ROOT/vendor/projectm"
BUILD_DIR="$SRC_DIR/build"
VCPKG_DIR="$REPO_ROOT/vendor/vcpkg"
ANGLE_DIR="$REPO_ROOT/vendor/angle-static"
TRIPLET=arm64-osx-projectmac

require_tools git cmake ninja

# Runs a command as is, or with sudo when $PREFIX isn't writable.
as_prefix_owner() {
  mkdir -p "$PREFIX" 2>/dev/null || true
  if [ -w "$PREFIX" ]; then "$@"; else log "$PREFIX is not writable, using sudo"; sudo "$@"; fi
}

# Clones (or updates) $1 into $2 and checks out $3 detached.
checkout() {
  local repo="$1" dir="$2" ref="$3"
  if [ -d "$dir/.git" ]; then
    log "Updating $dir to $repo @ $ref"
    git -C "$dir" remote set-url origin "$repo"
  else
    log "Cloning $repo into $dir"
    mkdir -p "$(dirname "$dir")"
    git init -q "$dir"
    git -C "$dir" remote add origin "$repo"
  fi
  git -C "$dir" fetch --quiet --depth 1 origin "$ref"
  git -C "$dir" checkout --quiet --detach FETCH_HEAD
}

checkout "$PROJECTM_REPO" "$SRC_DIR" "$PROJECTM_REF"
git -C "$SRC_DIR" submodule update --init --depth 1

log "Configuring libprojectM for OpenGL ES (prefix $PREFIX, deployment target $DEPLOYMENT_TARGET)"
cmake -S "$SRC_DIR" -B "$BUILD_DIR" \
  -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$PREFIX" \
  -DBUILD_SHARED_LIBS=OFF -DENABLE_PLAYLIST=ON -DENABLE_TESTING=OFF -DENABLE_SDL_UI=OFF \
  -DENABLE_SYSTEM_GLM=ON -DENABLE_GLES=ON \
  -DCMAKE_OSX_DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET"
cmake --build "$BUILD_DIR" --parallel
as_prefix_owner cmake --install "$BUILD_DIR"
log "Installed libprojectM into $PREFIX"

checkout "$VCPKG_REPO" "$VCPKG_DIR" "$VCPKG_REF"
[ -x "$VCPKG_DIR/vcpkg" ] || "$VCPKG_DIR/bootstrap-vcpkg.sh" -disableMetrics
log "Building ANGLE (vcpkg angle[metal], $TRIPLET)"
DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET" "$VCPKG_DIR/vcpkg" install "angle[metal]:$TRIPLET" \
  --overlay-triplets="$REPO_ROOT/scripts/triplets" --x-install-root="$ANGLE_DIR" --disable-metrics
as_prefix_owner mkdir -p "$PREFIX/include" "$PREFIX/lib"
for dir in EGL GLES2 GLES3 KHR; do
  as_prefix_owner rm -rf "$PREFIX/include/$dir"
  as_prefix_owner cp -R "$ANGLE_DIR/$TRIPLET/include/$dir" "$PREFIX/include/"
done
# Named so the app can link them as -lEGL_angle -lGLESv2_angle -lANGLE. Not vcpkg's own
# static zlib: in $PREFIX/lib it would shadow the system's; the app links the system's (-lz).
as_prefix_owner cp "$ANGLE_DIR/$TRIPLET/lib/libEGL_angle.a" "$ANGLE_DIR/$TRIPLET/lib/libGLESv2_angle.a" "$PREFIX/lib/"
as_prefix_owner cp "$ANGLE_DIR/$TRIPLET/lib/ANGLE.a" "$PREFIX/lib/libANGLE.a"
log "Installed ANGLE into $PREFIX"
