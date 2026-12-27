#!/usr/bin/env bash
# Rebuild vendor/escargot-install from the pinned submodule (THREADING + platform TLS).
# Fresh clone: git submodule update --init --recursive vendor/escargot
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="${ESCARGOT_SRC:-$ROOT/vendor/escargot}"
BUILD="${ESCARGOT_BUILD:-$ROOT/vendor/escargot-build}"
PREFIX="${ESCARGOT_PREFIX:-$ROOT/vendor/escargot-install}"
JOBS="${JOBS:-$(nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 4)}"
BUILD_OS="$(uname -s)"
IS_WINDOWS=0
case "$BUILD_OS" in
  MINGW*|MSYS*|CYGWIN*) IS_WINDOWS=1 ;;
esac

if [[ ! -f "$SRC/CMakeLists.txt" ]]; then
  echo "ERROR: Escargot sources missing at $SRC (init submodule vendor/escargot --recursive)" >&2
  exit 1
fi

for patch_file in \
  "$ROOT/vendor/escargot-debugger.patch" \
  "$ROOT/vendor/escargot-shared-gc.patch" \
  "$ROOT/vendor/escargot-rapidjson-size_t.patch" \
  "$ROOT/vendor/escargot-windows-interface.patch" \
  "$ROOT/vendor/escargot-windows-debugger-tcp.patch" \
  "$ROOT/vendor/escargot-windows-dateobject-ll.patch" \
  "$ROOT/vendor/escargot-windows-tzname.patch" \
  "$ROOT/vendor/escargot-windows-winnt-stack.patch" \
  "$ROOT/vendor/escargot-windows-gcutil-winalloc.patch" \
  "$ROOT/vendor/escargot-number-tag-shift-check.patch" \
  "$ROOT/vendor/escargot-windows-stack-pointer-seh.patch"
do
  if [[ ! -f "$patch_file" ]]; then
    echo "ERROR: missing Escargot patch $patch_file" >&2
    exit 1
  fi
  if git -C "$SRC" apply --check --reverse "$patch_file" >/dev/null 2>&1; then
    echo "Escargot patch $(basename "$patch_file") already applied"
  elif git -C "$SRC" apply --check "$patch_file" >/dev/null 2>&1; then
    git -C "$SRC" apply "$patch_file"
  elif patch -d "$SRC" -p1 --forward --batch --dry-run -i "$patch_file" < /dev/null >/dev/null 2>&1; then
    patch -d "$SRC" -p1 --forward --batch -f -i "$patch_file" < /dev/null
  elif patch -d "$SRC" -p1 --reverse --batch --dry-run -i "$patch_file" < /dev/null >/dev/null 2>&1; then
    echo "Escargot patch $(basename "$patch_file") already applied"
  elif [[ "$(basename "$patch_file")" == escargot-debugger.patch || "$(basename "$patch_file")" == escargot-shared-gc.patch ]] && [[ -f "$ROOT/vendor/escargot-from-main.patch" ]] && patch -d "$SRC" -p1 --forward --batch --dry-run -i "$ROOT/vendor/escargot-from-main.patch" < /dev/null >/dev/null 2>&1; then
    patch -d "$SRC" -p1 --forward --batch -i "$ROOT/vendor/escargot-from-main.patch" < /dev/null
    echo "Escargot patch migrated from the previous patched checkout"
  elif [[ "$(basename "$patch_file")" == escargot-shared-gc.patch ]] && [[ -f "$ROOT/vendor/escargot-from-previous.patch" ]] && patch -d "$SRC" -p1 --forward --batch --dry-run -i "$ROOT/vendor/escargot-from-previous.patch" < /dev/null >/dev/null 2>&1; then
    patch -d "$SRC" -p1 --forward --batch -i "$ROOT/vendor/escargot-from-previous.patch" < /dev/null
    echo "Escargot patch migrated from the previous patched checkout"
  elif [[ "$(basename "$patch_file")" == escargot-shared-gc.patch ]] && [[ -f "$ROOT/vendor/escargot-from-snapshot.patch" ]] && patch -d "$SRC" -p1 --forward --batch --dry-run -i "$ROOT/vendor/escargot-from-snapshot.patch" < /dev/null >/dev/null 2>&1; then
    patch -d "$SRC" -p1 --forward --batch -i "$ROOT/vendor/escargot-from-snapshot.patch" < /dev/null
    echo "Escargot patch migrated from the previous patched checkout"
  else
    echo "ERROR: Escargot patch $(basename "$patch_file") does not apply" >&2
    exit 1
  fi
done

# Linux keeps pthread-key TLS + GNU2 local-exec for Zig/g++ linking. Darwin rejects both TLS hacks (Escargot CMake notes) and has no -mtls-dialect=gnu2; use plain TLS with clang++/libc++.
# Windows MinGW also rejects GNU2 and glibc pthread-key TLS offsets.
CMAKE_TLS_ARGS=()
CMAKE_PLATFORM_ARGS=()
ESCARGOT_SHELL=ON
if [[ "$BUILD_OS" == Darwin ]]; then
  CMAKE_TLS_ARGS=(
    -DESCARGOT_TLS_ACCESS_BY_PTHREAD_KEY=OFF
    -DESCARGOT_TLS_ACCESS_BY_ADDRESS=OFF
    -DESCARGOT_FORCE_TLS_DIALECT_GNU2=OFF
  )
  : "${CXX:=clang++}"
elif [[ "$IS_WINDOWS" -eq 1 ]]; then
  CMAKE_TLS_ARGS=(
    -DESCARGOT_TLS_ACCESS_BY_PTHREAD_KEY=OFF
    -DESCARGOT_TLS_ACCESS_BY_ADDRESS=OFF
    -DESCARGOT_FORCE_TLS_DIALECT_GNU2=OFF
  )
  : "${CC:=gcc}"
  : "${CXX:=g++}"
  CMAKE_PLATFORM_ARGS=(
    -DCMAKE_C_COMPILER="$CC"
    -DCMAKE_CXX_COMPILER="$CXX"
    -DCMAKE_CXX_FLAGS="-fext-numeric-literals -fpermissive -D_WIN32_WINNT=0x0602 -DGC_NOT_DLL"
  )
  ESCARGOT_SHELL=OFF
else
  CMAKE_TLS_ARGS=(
    -DESCARGOT_TLS_ACCESS_BY_PTHREAD_KEY=ON
    -DESCARGOT_TLS_ACCESS_BY_ADDRESS=OFF
    -DESCARGOT_FORCE_TLS_DIALECT_GNU2=ON
  )
  : "${CXX:=g++}"
fi

mkdir -p "$BUILD" "$PREFIX/lib" "$PREFIX/include"
cmake -S "$SRC" -B "$BUILD" -G Ninja \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_INSTALL_PREFIX="$PREFIX" \
  -DESCARGOT_THREADING=ON \
  "${CMAKE_TLS_ARGS[@]}" \
  -DESCARGOT_LIBICU_SUPPORT=OFF \
  -DESCARGOT_DEBUGGER=ON \
  -DESCARGOT_CODE_CACHE=OFF \
  -DESCARGOT_ENABLE_SHELL="$ESCARGOT_SHELL" \
  ${CMAKE_PLATFORM_ARGS[@]+"${CMAKE_PLATFORM_ARGS[@]}"}
ninja -C "$BUILD" -j"$JOBS"

# Install headers + static libs into prefix (layout expected by build.zig addEscargotSources).
mkdir -p "$PREFIX/include" "$PREFIX/lib"
if [[ -d "$SRC/src/api" ]]; then
  # Public headers ship as EscargotPublic.h via install or source tree — prefer build/install.
  true
fi
# Copy artifacts used by jsbay (names from existing install layout).
for lib in libescargot.a libgc-lib.a liblibbf.a liblibsimdutf.a libruntime-icu-binder-static.a; do
  if [[ -f "$BUILD/$lib" ]]; then
    cp -f "$BUILD/$lib" "$PREFIX/lib/$lib"
  elif [[ -f "$BUILD/third_party/GCutil/$lib" ]]; then
    cp -f "$BUILD/third_party/GCutil/$lib" "$PREFIX/lib/$lib"
  else
    # search
    found="$(find "$BUILD" -name "$lib" -print -quit || true)"
    if [[ -n "$found" ]]; then cp -f "$found" "$PREFIX/lib/$lib"; else echo "ERROR: missing required Escargot archive $lib in $BUILD" >&2; exit 1; fi
  fi
done
# Headers must be refreshed after applying a debugger API patch.
if [[ -f "$SRC/src/api/EscargotPublic.h" ]]; then
  cp -f "$SRC/src/api/EscargotPublic.h" "$PREFIX/include/"
  # related public headers
  find "$SRC/src/api" -maxdepth 1 -name '*.h' -exec cp -f {} "$PREFIX/include/" \;
fi
if [[ -d "$SRC/third_party/GCutil/include/gc" ]]; then
  mkdir -p "$PREFIX/include/gc"
  cp -f "$SRC/third_party/GCutil/include/gc/"*.h "$PREFIX/include/gc/"
  cp -f "$SRC/third_party/GCutil/include/"*.h "$PREFIX/include/" 2>/dev/null || true
fi

# Bridge .o (static into Zig link). Linux: g++ with local-exec TLS (GNU2). Darwin: clang++/libc++. Windows: MinGW g++.
BRIDGE_CXX_FLAGS=(-c -std=c++17 -O0 -g)
if [[ "$IS_WINDOWS" -eq 0 ]]; then
  BRIDGE_CXX_FLAGS+=(-fPIC)
else
  # MinGW makes gc_cpp.h inline global operator new/delete as GC_MALLOC/GC_FREE. libstdc++ allocates std::string with malloc, so that replacement frees non-GC pointers.
  BRIDGE_CXX_FLAGS+=(-DGC_NOT_DLL)
fi
"$CXX" "${BRIDGE_CXX_FLAGS[@]}" -DESCARGOT_DEBUGGER \
  -I "$ROOT/src/backend/escargot" -I "$PREFIX/include" \
  -o "$PREFIX/lib/escargot_bridge.o" \
  "$ROOT/src/backend/escargot/escargot_bridge.cpp"

"$CXX" "${BRIDGE_CXX_FLAGS[@]}" -DESCARGOT_DEBUGGER -DJSBAY_TESTING \
  -I "$ROOT/src/backend/escargot" -I "$PREFIX/include" \
  -o "$PREFIX/lib/escargot_bridge_testing.o" \
  "$ROOT/src/backend/escargot/escargot_bridge.cpp"

bash "$ROOT/scripts/native-prefix-stamp.sh" escargot write "$PREFIX"

echo "Escargot install ready: $PREFIX"
if [[ "$BUILD_OS" == Darwin ]]; then
  echo "Zig: zig build test-engine -Dbackend=escargot -Descargot-install=$PREFIX"
else
  echo "Zig: export JSBAY_LIBSTDCXX=/path/to/libstdc++.a"
  echo "     zig build test-engine -Dbackend=escargot -Dlibstdcxx=\"\$JSBAY_LIBSTDCXX\" -Descargot-install=$PREFIX"
fi
