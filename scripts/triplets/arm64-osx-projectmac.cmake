# vcpkg triplet for ANGLE: static, for the app's minimum macOS (deps.sh passes it in), not the
# build machine's, so the app doesn't link libraries built for a newer OS than it supports.
set(VCPKG_TARGET_ARCHITECTURE arm64)
set(VCPKG_CRT_LINKAGE dynamic)
set(VCPKG_LIBRARY_LINKAGE static)
set(VCPKG_CMAKE_SYSTEM_NAME Darwin)
set(VCPKG_OSX_ARCHITECTURES arm64)
set(VCPKG_OSX_DEPLOYMENT_TARGET "$ENV{DEPLOYMENT_TARGET}")
set(VCPKG_ENV_PASSTHROUGH DEPLOYMENT_TARGET)
