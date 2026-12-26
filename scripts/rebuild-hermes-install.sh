#!/usr/bin/env bash
# Rebuild vendor/hermes-install + libhermes_bridge shared library from the pinned submodule.
# Requires ICU prefix (see scripts/rebuild-icu-prefix.sh). Linux and Windows MinGW use g++/libstdc++; Darwin uses clang++/libc++.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="${HERMES_SRC:-$ROOT/vendor/hermes}"
BUILD="${HERMES_BUILD:-$ROOT/vendor/hermes-build}"
PREFIX="${HERMES_PREFIX:-$ROOT/vendor/hermes-install}"
ICU="${JSBAY_ICU_PREFIX:-$ROOT/vendor/icu-prefix}"
JOBS="${JOBS:-$(nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 4)}"
BUILD_OS="$(uname -s)"
IS_WINDOWS=0
case "$BUILD_OS" in
  MINGW*|MSYS*|CYGWIN*) IS_WINDOWS=1 ;;
esac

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
  if [[ ! -f "$patch_file" ]]; then
    echo "ERROR: missing $name patch at $patch_file" >&2
    exit 1
  fi
  if git -C "$SRC" apply --check --reverse "$patch_file" >/dev/null 2>&1; then
    echo "$name patch already applied"
  elif git -C "$SRC" apply --check "$patch_file" >/dev/null 2>&1; then
    git -C "$SRC" apply "$patch_file"
  elif patch -d "$SRC" -p1 --forward --batch --dry-run -i "$patch_file" < /dev/null >/dev/null 2>&1; then
    patch -d "$SRC" -p1 --forward --batch -f -i "$patch_file" < /dev/null
  elif patch -d "$SRC" -p1 --reverse --batch --dry-run -i "$patch_file" < /dev/null >/dev/null 2>&1; then
    echo "$name patch already applied"
  else
    echo "ERROR: $name patch does not apply" >&2
    exit 1
  fi
}

apply_hermes_patch "$ROOT/vendor/hermes-drain-microtasks-hint.patch" "Hermes drainMicrotasks hint"
apply_hermes_patch "$ROOT/vendor/hermes-promise-tracker-checkpoint.patch" "Hermes Promise tracker checkpoint"
apply_hermes_patch "$ROOT/vendor/hermes-cdp-frame-url.patch" "Hermes frame URL"
apply_hermes_patch "$ROOT/vendor/hermes-cdp-cancel-pending.patch" "Hermes pending-command cancellation"
apply_hermes_patch "$ROOT/vendor/hermes-debugger-step-out.patch" "Hermes return breakpoint restoration"
apply_hermes_patch "$ROOT/vendor/hermes-array-index-negative.patch" "Hermes negative array index"
apply_hermes_patch "$ROOT/vendor/hermes-windows-threading-include.patch" "Hermes Windows Threading.inc include"
apply_hermes_patch "$ROOT/vendor/hermes-windows-localtime.patch" "Hermes Windows localtime_s"
apply_hermes_patch "$ROOT/vendor/hermes-windows-llvh-atomic.patch" "Hermes LLVH Atomic.cpp"
source "$ROOT/scripts/hermes-cmake-linker-flags.sh"
CMAKE_EXE_LINKER_FLAGS="$(hermes_cmake_exe_linker_flags_for_build "$BUILD_OS" "$ICU/lib" "$BUILD/CMakeCache.txt" "${LDFLAGS:-}")"
CMAKE_ARGS=(cmake -S "$SRC" -B "$BUILD" -G Ninja
  -DCMAKE_BUILD_TYPE=Release
  -DCMAKE_INSTALL_PREFIX="$PREFIX"
  -DHERMES_ENABLE_TEST=OFF
  -DHERMES_ENABLE_DEBUGGER=ON
  -DICU_ROOT="$ICU"
  -DCMAKE_PREFIX_PATH="$ICU")
if [[ "$IS_WINDOWS" -eq 1 ]]; then
  # Hermes sources gate Windows paths on _WINDOWS (MSVC); MinGW defines _WIN32 only.
  # Windows defaults BUILD_SHARED_LIBS OFF; jsbay links hermesvm/jsi as shared libraries.
  : "${CC:=gcc}"
  : "${CXX:=g++}"
  CMAKE_ARGS+=(
    -DCMAKE_C_COMPILER="$CC"
    -DCMAKE_CXX_COMPILER="$CXX"
    -DCMAKE_C_FLAGS="-D_WINDOWS -D_USE_MATH_DEFINES"
    -DCMAKE_CXX_FLAGS="-D_WINDOWS -D_USE_MATH_DEFINES"
    -DBUILD_SHARED_LIBS=ON
    -DHERMES_BUILD_SHARED_JSI=ON
  )
fi
if [[ -n "$CMAKE_EXE_LINKER_FLAGS" ]]; then
  CMAKE_ARGS+=("-DCMAKE_EXE_LINKER_FLAGS=$CMAKE_EXE_LINKER_FLAGS")
fi
"${CMAKE_ARGS[@]}"
if [[ "$IS_WINDOWS" -eq 1 ]]; then
  # Full `ninja` / `ninja install` also builds sandbox wasm and host tools that need MSVC-only APIs (rand_s). jsbay needs shared hermesvm + jsi, plus hermesc for bytecode compile (CreateProcess from the bridge).
  ninja -C "$BUILD" -j"$JOBS" hermesvm jsi hermesc
  cmake --install "$BUILD" --prefix "$PREFIX" --component hermesvm 2>/dev/null || true
  mkdir -p "$PREFIX/bin"
  if [[ -f "$BUILD/bin/hermesc.exe" ]]; then
    cp -f "$BUILD/bin/hermesc.exe" "$PREFIX/bin/hermesc.exe"
  fi
  mkdir -p "$PREFIX/include/hermes"
  # Install header tree matches `install(DIRECTORY API/hermes ...)` (includes cdp/ and inspector/).
  if command -v rsync >/dev/null 2>&1; then
    rsync -a --include='*/' --include='*.h' --exclude='*' "$SRC/API/hermes/" "$PREFIX/include/hermes/"
  else
    (cd "$SRC/API/hermes" && find . -name '*.h' -print0 | while IFS= read -r -d '' h; do
      mkdir -p "$PREFIX/include/hermes/$(dirname "$h")"
      cp -f "$h" "$PREFIX/include/hermes/$h"
    done)
  fi
  if [[ -d "$SRC/public/hermes/Public" ]]; then
    mkdir -p "$PREFIX/include/hermes/Public"
    cp -f "$SRC/public/hermes/Public/"*.h "$PREFIX/include/hermes/Public/" 2>/dev/null || true
  fi
  if [[ -d "$BUILD/include" ]]; then
    cp -a "$BUILD/include/." "$PREFIX/include/" 2>/dev/null || true
  fi
else
  ninja -C "$BUILD" -j"$JOBS"
  ninja -C "$BUILD" install
fi

# Hermes installs the VM API but not JSI, while the bridge is compiled against both. Keep the prefix self-contained for the bridge and downstream linker.
mkdir -p "$PREFIX/include/jsi" "$PREFIX/lib"
cp -f "$SRC/API/jsi/jsi/"*.h "$PREFIX/include/jsi/"
if [[ "$BUILD_OS" == Darwin ]]; then
  JSI_LIB="$(find "$BUILD" \( -name 'libjsi.dylib' -o -name 'libjsi.so' \) -print -quit)"
  BRIDGE_NAME="libhermes_bridge.dylib"
  : "${CXX:=clang++}"
  # Darwin CMake installs hermesvm as a framework; stage a flat dylib so Zig linkSystemLibrary("hermesvm") resolves.
  HERMESVM_FW="$(find "$PREFIX" "$BUILD" -path '*/hermesvm.framework/*/hermesvm' -type f -print -quit)"
  if [[ -z "$HERMESVM_FW" ]]; then
    echo "ERROR: Hermes build did not produce hermesvm.framework" >&2
    exit 1
  fi
  cp -f "$HERMESVM_FW" "$PREFIX/lib/libhermesvm.dylib"
  install_name_tool -id '@rpath/libhermesvm.dylib' "$PREFIX/lib/libhermesvm.dylib"
elif [[ "$IS_WINDOWS" -eq 1 ]]; then
  JSI_LIB=""
  for jsi_name in libjsi.dll jsi.dll; do
    JSI_LIB="$(find "$BUILD" -name "$jsi_name" -print -quit || true)"
    if [[ -n "$JSI_LIB" ]]; then
      break
    fi
  done
  if [[ -z "$JSI_LIB" ]]; then
    echo "ERROR: Hermes build did not produce the JSI runtime DLL" >&2
    exit 1
  fi
  BRIDGE_NAME="libhermes_bridge.dll"
  : "${CXX:=g++}"
else
  JSI_LIB="$(find "$BUILD" -name 'libjsi.so' -print -quit)"
  BRIDGE_NAME="libhermes_bridge.so"
  : "${CXX:=g++}"
fi
if [[ -z "$JSI_LIB" ]]; then
  echo "ERROR: Hermes build did not produce libjsi shared library" >&2
  exit 1
fi
if [[ "$BUILD_OS" == Darwin ]]; then
  cp -f "$JSI_LIB" "$PREFIX/lib/libjsi.dylib"
  install_name_tool -id '@rpath/libjsi.dylib' "$PREFIX/lib/libjsi.dylib"
else
  cp -f "$JSI_LIB" "$PREFIX/lib/"
fi
if [[ "$IS_WINDOWS" -eq 1 ]]; then
  JSI_DIR="$(dirname "$JSI_LIB")"
  for companion in libjsi.dll jsi.dll; do
    if [[ -f "$JSI_DIR/$companion" && "$JSI_DIR/$companion" != "$JSI_LIB" ]]; then
      cp -f "$JSI_DIR/$companion" "$PREFIX/lib/"
    fi
  done
  JSI_IMPLIB="$(find "$BUILD" -name 'libjsi.dll.a' -print -quit || true)"
  if [[ -n "$JSI_IMPLIB" ]]; then
    cp -f "$JSI_IMPLIB" "$PREFIX/lib/"
  fi
  for hermes_name in libhermesvm.dll libhermesvm.dll.a hermesvm.dll; do
    found="$(find "$BUILD" -name "$hermes_name" -print -quit || true)"
    if [[ -n "$found" ]]; then
      cp -f "$found" "$PREFIX/lib/"
    fi
  done
fi

export JSBAY_ICU_LIB_DIR="${JSBAY_ICU_LIB_DIR:-$ICU/lib}"
BRIDGE_OUT="$PREFIX/lib/$BRIDGE_NAME"
if [[ "$BUILD_OS" == Darwin ]]; then
  "$CXX" -DHERMES_ENABLE_DEBUGGER -shared -fPIC -std=c++17 -O0 -g \
    -I "$ROOT/src/backend/hermes" -I "$PREFIX/include" \
    -L "$PREFIX/lib" -L "$JSBAY_ICU_LIB_DIR" \
    -Wl,-rpath,@loader_path -Wl,-rpath,"$JSBAY_ICU_LIB_DIR" \
    -o "$BRIDGE_OUT" \
    "$ROOT/src/backend/hermes/hermes_bridge.cpp" "$ROOT/src/backend/hermes/hermes_esm.cpp" \
    "$ROOT/src/backend/hermes/hermes_inspector.cpp" \
    -lhermesvm -ljsi -lc++ -framework CoreFoundation
  install_name_tool -id '@rpath/libhermes_bridge.dylib' "$BRIDGE_OUT"
elif [[ "$IS_WINDOWS" -eq 1 ]]; then
  "$CXX" -DHERMES_ENABLE_DEBUGGER -shared -std=c++17 -O0 -g \
    -I "$ROOT/src/backend/hermes" -I "$PREFIX/include" \
    -L "$PREFIX/lib" -L "$JSBAY_ICU_LIB_DIR" \
    -Wl,--out-implib,"$PREFIX/lib/libhermes_bridge.dll.a" \
    -o "$BRIDGE_OUT" \
    "$ROOT/src/backend/hermes/hermes_bridge.cpp" "$ROOT/src/backend/hermes/hermes_esm.cpp" \
    "$ROOT/src/backend/hermes/hermes_inspector.cpp" \
    -lhermesvm -ljsi -lgcc_s
  BRIDGE_IMPLIB="$(find "$PREFIX/lib" \( -name 'libhermes_bridge.dll.a' -o -name 'hermes_bridge.dll.a' \) -print -quit || true)"
  if [[ -z "$BRIDGE_IMPLIB" && -f "$BRIDGE_OUT" ]]; then
    if [[ -f "${BRIDGE_OUT}.a" && "${BRIDGE_OUT}.a" != "$PREFIX/lib/libhermes_bridge.dll.a" ]]; then
      mv -f "${BRIDGE_OUT}.a" "$PREFIX/lib/libhermes_bridge.dll.a"
    elif command -v gendef >/dev/null 2>&1 && command -v dlltool >/dev/null 2>&1; then
      (cd "$PREFIX/lib" && gendef "$(basename "$BRIDGE_OUT")" && dlltool -d libhermes_bridge.def -l libhermes_bridge.dll.a -D "$(basename "$BRIDGE_OUT")")
    fi
  fi
  for base in hermes_bridge hermesvm jsi; do
    if [[ -f "$PREFIX/lib/lib${base}.dll.a" ]]; then
      cp -f "$PREFIX/lib/lib${base}.dll.a" "$PREFIX/lib/lib${base}.a"
    fi
    if [[ -f "$PREFIX/lib/lib${base}.dll" ]]; then
      cp -f "$PREFIX/lib/lib${base}.dll" "$PREFIX/lib/${base}.dll"
    fi
  done
  (
    shopt -s nullglob
    for icu_base in icuuc icuin icudt; do
      copied=0
      for icu_dll in \
        "$ICU/bin/${icu_base}"*.dll \
        "$ICU/lib/${icu_base}"*.dll \
        "$ICU/bin/lib${icu_base}"*.dll \
        "$ICU/lib/lib${icu_base}"*.dll; do
        [[ -f "$icu_dll" ]] || continue
        cp -f "$icu_dll" "$PREFIX/lib/"
        copied=1
      done
      if [[ "$copied" -eq 0 ]]; then
        echo "ERROR: missing Windows ICU DLL matching ${icu_base}*.dll or lib${icu_base}*.dll in $ICU" >&2
        exit 1
      fi
    done
  )
else
  "$CXX" -DHERMES_ENABLE_DEBUGGER -shared -fPIC -std=c++17 -O0 -g \
    -I "$ROOT/src/backend/hermes" -I "$PREFIX/include" \
    -L "$PREFIX/lib" -L "$JSBAY_ICU_LIB_DIR" \
    -Wl,-rpath,'$ORIGIN' -Wl,-rpath,"$JSBAY_ICU_LIB_DIR" \
    -o "$BRIDGE_OUT" \
    "$ROOT/src/backend/hermes/hermes_bridge.cpp" "$ROOT/src/backend/hermes/hermes_esm.cpp" \
    "$ROOT/src/backend/hermes/hermes_inspector.cpp" \
    -lhermesvm -ljsi -lgcc_s
fi

bash "$ROOT/scripts/native-prefix-stamp.sh" hermes write "$PREFIX"

echo "Hermes install ready: $PREFIX (bridge: $BRIDGE_NAME)"
if [[ "$BUILD_OS" == Darwin ]]; then
  echo "Zig: export JSBAY_ICU_LIB_DIR=$JSBAY_ICU_LIB_DIR"
  echo "     zig build test-engine -Dbackend=hermes -Dicu-lib-dir=\"\$JSBAY_ICU_LIB_DIR\" -Dhermes-install=$PREFIX"
else
  echo "Zig: export JSBAY_LIBSTDCXX=/path/to/libstdc++.a"
  echo "     export JSBAY_ICU_LIB_DIR=$JSBAY_ICU_LIB_DIR"
  echo "     zig build test-engine -Dbackend=hermes -Dlibstdcxx=\"\$JSBAY_LIBSTDCXX\" -Dicu-lib-dir=\"\$JSBAY_ICU_LIB_DIR\" -Dhermes-install=$PREFIX"
fi
echo "Optional: -Dhermes-max-heap=N  or EngineConfig.max_heap_size / jsbay_engine_create"
