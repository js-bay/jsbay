#!/usr/bin/env bash
# Build a local ICU prefix for Hermes (libicuuc/icui18n/icudata).
# Default: ICU 73 sources from GitHub release tarball into vendor/icu-prefix.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PREFIX="${ICU_PREFIX:-$ROOT/vendor/icu-prefix}"
VER="${ICU_VERSION:-73.2}"
SRC_DIR="${ICU_SRC:-$ROOT/vendor/icu-src}"
BUILD="${ICU_BUILD:-$ROOT/vendor/icu-build}"

mkdir -p "$(dirname "$SRC_DIR")"
if [[ ! -f "$SRC_DIR/source/configure" ]]; then
  url="https://github.com/unicode-org/icu/releases/download/release-${VER//./-}/icu4c-${VER//./_}-src.tgz"
  echo "Downloading $url"
  tmp="$(mktemp)"
  curl -fsSL -o "$tmp" "$url"
  rm -rf "$SRC_DIR"
  mkdir -p "$SRC_DIR"
  tar -xzf "$tmp" -C "$SRC_DIR" --strip-components=1
  rm -f "$tmp"
fi

mkdir -p "$BUILD"
cd "$BUILD"
"$SRC_DIR/source/configure" --prefix="$PREFIX" --disable-samples --disable-tests
make -j"$(nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 4)"
make install

# Darwin ICU installs dylibs with bare install names (libicuuc.73.dylib). Zig/Hermes add an LC_RPATH to this prefix, so rewrite ids and cross-deps to @rpath/… so dyld resolves them without DYLD_LIBRARY_PATH.
if [[ "$(uname -s)" == Darwin ]]; then
  shopt -s nullglob
  for lib in "$PREFIX/lib"/libicu*.*.dylib; do
    [[ -L "$lib" ]] && continue
    base="$(basename "$lib")"
    preferred=""
    for link in "$PREFIX/lib"/libicu*.dylib; do
      [[ -L "$link" ]] || continue
      [[ "$(realpath "$link")" == "$(realpath "$lib")" ]] || continue
      link_base="$(basename "$link")"
      # Prefer the major-version soname (libicuuc.73.dylib) that the linker records.
      dots="${link_base//[^.]}"
      if [[ ${#dots} -eq 2 ]]; then
        preferred="$link_base"
        break
      fi
    done
    [[ -n "$preferred" ]] || preferred="$base"
    install_name_tool -id "@rpath/$preferred" "$lib"
  done
  for lib in "$PREFIX/lib"/libicu*.*.dylib; do
    [[ -L "$lib" ]] && continue
    while IFS= read -r dep; do
      case "$dep" in
        libicu*.dylib)
          install_name_tool -change "$dep" "@rpath/$dep" "$lib"
          ;;
      esac
    done < <(otool -L "$lib" | awk 'NR>1 {print $1}')
  done
fi

echo "ICU ready: $PREFIX (export JSBAY_ICU_LIB_DIR=$PREFIX/lib)"
