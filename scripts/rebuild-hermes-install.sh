#!/usr/bin/env bash
# Rebuild vendor/hermes-install + libhermes_bridge.so from the pinned submodule.
# Requires ICU prefix (see scripts/rebuild-icu-prefix.sh) and g++ (libstdc++ EH shared with hermesvm).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="${HERMES_SRC:-$ROOT/vendor/hermes}"
BUILD="${HERMES_BUILD:-$ROOT/vendor/hermes-build}"
PREFIX="${HERMES_PREFIX:-$ROOT/vendor/hermes-install}"
ICU="${JSBAY_ICU_PREFIX:-$ROOT/vendor/icu-prefix}"
JOBS="${JOBS:-$(nproc 2>/dev/null || echo 4)}"
BUILD_OS="$(uname -s)"

if [[ ! -f "$SRC/CMakeLists.txt" ]]; then
  echo "ERROR: Hermes sources missing at $SRC (init submodule vendor/hermes)" >&2
  exit 1
fi
if [[ ! -d "$ICU/lib" ]]; then
  echo "ERROR: ICU prefix missing at $ICU/lib — run scripts/rebuild-icu-prefix.sh first" >&2
  exit 1
fi

mkdir -p "$BUILD" "$PREFIX"
apply_hermes_patch() {
  local patch_file="$1"
  local name="$2"
  if [[ ! -f "$patch_file" ]]; then return 0; fi
  if git -C "$SRC" apply --check --reverse "$patch_file" >/dev/null 2>&1; then
    echo "$name patch already applied"
  elif git -C "$SRC" apply --check "$patch_file" >/dev/null 2>&1; then
    git -C "$SRC" apply "$patch_file"
  elif patch -d "$SRC" -p1 --reverse --dry-run -i "$patch_file" < /dev/null >/dev/null 2>&1 && ! patch -d "$SRC" -p1 --forward --dry-run -i "$patch_file" < /dev/null >/dev/null 2>&1; then
    echo "$name patch already applied"
  else
    patch -d "$SRC" -p1 --forward --batch -f -i "$patch_file" < /dev/null
  fi
}

apply_hermes_patch "$ROOT/vendor/hermes-drain-microtasks-hint.patch" "Hermes drainMicrotasks hint"
apply_hermes_patch "$ROOT/vendor/hermes-cdp-frame-url.patch" "Hermes frame URL"
apply_hermes_patch "$ROOT/vendor/hermes-cdp-cancel-pending.patch" "Hermes pending-command cancellation"
apply_hermes_patch "$ROOT/vendor/hermes-debugger-step-out.patch" "Hermes return breakpoint restoration"
apply_hermes_patch "$ROOT/vendor/hermes-promise-generator-hook.patch" "Hermes Promise generator hook"
JSBAY_HERMES_PROMISE_TRACKER_PATCH="$ROOT/vendor/hermes-promise-tracker-source.patch" \
  bash "$SRC/utils/gen-promise-internal-bc.sh"
source "$ROOT/scripts/hermes-cmake-linker-flags.sh"
CMAKE_EXE_LINKER_FLAGS="$(hermes_cmake_exe_linker_flags_for_build "$BUILD_OS" "$ICU/lib" "$BUILD/CMakeCache.txt" "${LDFLAGS:-}")"
ICU_LINK_FLAGS=""
if [[ "$BUILD_OS" == Linux ]]; then
  ICU_LINK_FLAGS="-Wl,-rpath-link,${ICU}/lib -Wl,-rpath,${ICU}/lib"
fi
CMAKE_ARGS=(cmake -S "$SRC" -B "$BUILD" -G Ninja
  -DCMAKE_BUILD_TYPE=Release
  -DCMAKE_INSTALL_PREFIX="$PREFIX"
  -DHERMES_ENABLE_TEST=OFF
  -DHERMES_ENABLE_DEBUGGER=ON
  -DICU_ROOT="$ICU"
  -DCMAKE_PREFIX_PATH="$ICU")
if [[ -n "$CMAKE_EXE_LINKER_FLAGS" ]]; then
  CMAKE_ARGS+=("-DCMAKE_EXE_LINKER_FLAGS=$CMAKE_EXE_LINKER_FLAGS $ICU_LINK_FLAGS")
elif [[ -n "$ICU_LINK_FLAGS" ]]; then
  CMAKE_ARGS+=("-DCMAKE_EXE_LINKER_FLAGS=$ICU_LINK_FLAGS")
fi
if [[ -n "$ICU_LINK_FLAGS" ]]; then
  CMAKE_ARGS+=("-DCMAKE_SHARED_LINKER_FLAGS=${CMAKE_SHARED_LINKER_FLAGS:-} $ICU_LINK_FLAGS")
fi
"${CMAKE_ARGS[@]}"
ninja -C "$BUILD" -j"$JOBS"
ninja -C "$BUILD" install

# Hermes installs the VM API but not JSI, while the bridge is compiled against both. Keep the prefix self-contained for the bridge and downstream linker.
mkdir -p "$PREFIX/include/jsi" "$PREFIX/lib"
cp -f "$SRC/API/jsi/jsi/"*.h "$PREFIX/include/jsi/"
JSI_LIB="$(find "$BUILD" -name 'libjsi.so' -print -quit)"
if [[ -z "$JSI_LIB" ]]; then
  echo "ERROR: Hermes build did not produce libjsi.so" >&2
  exit 1
fi
cp -f "$JSI_LIB" "$PREFIX/lib/"

: "${CXX:=g++}"
export JSBAY_ICU_LIB_DIR="${JSBAY_ICU_LIB_DIR:-$ICU/lib}"
# hermes::compileJS (in-process .hbc) — required so the public bytecode ABI
# works without a hermesc binary (Android / any host without JSBAY_HERMESC).
# shellcheck disable=SC1091
source "$ROOT/scripts/hermes-compilejs-libs.sh"
mapfile -t HERMES_COMPILEJS_LIBS < <(hermes_compilejs_static_libs "$BUILD")
"$CXX" -DHERMES_ENABLE_DEBUGGER -shared -fPIC -std=c++17 -O0 -g \
  -I "$ROOT/src/backend/hermes" -I "$PREFIX/include" \
  -L "$PREFIX/lib" -L "$JSBAY_ICU_LIB_DIR" \
  -Wl,-rpath,'$ORIGIN' -Wl,-rpath,"$JSBAY_ICU_LIB_DIR" \
  -o "$PREFIX/lib/libhermes_bridge.so" \
  "$ROOT/src/backend/hermes/hermes_bridge.cpp" "$ROOT/src/backend/hermes/hermes_esm.cpp" \
  "$ROOT/src/backend/hermes/hermes_inspector.cpp" \
  "${HERMES_COMPILEJS_LIBS[@]}" \
  -lhermesvm -ljsi -lgcc_s

bash "$ROOT/scripts/native-prefix-stamp.sh" hermes write "$PREFIX"

echo "Hermes install ready: $PREFIX (bridge: libhermes_bridge.so)"
echo "Zig: export JSBAY_LIBSTDCXX=/path/to/libstdc++.a"
echo "     export JSBAY_ICU_LIB_DIR=$JSBAY_ICU_LIB_DIR"
echo "     zig build test-engine -Dbackend=hermes -Dlibstdcxx=\"\$JSBAY_LIBSTDCXX\" -Dicu-lib-dir=\"\$JSBAY_ICU_LIB_DIR\" -Dhermes-install=$PREFIX"
echo "Optional: -Dhermes-max-heap=N  or EngineConfig.max_heap_size / js_bay_engine_create2"
