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
make -j"$(nproc 2>/dev/null || echo 4)"
make install

# ICU on Darwin records bare install names such as libicuuc.73.dylib.
# dyld then does not search LC_RPATH, so a Hermes test binary linked with
# -rpath vendor/icu-prefix/lib aborts unless DYLD_LIBRARY_PATH is set.
# Rewrite those names to @rpath/... after install. Linux is unchanged.
if [[ "$(uname -s)" == Darwin ]]; then
  resolve_path() {
    if command -v realpath >/dev/null 2>&1; then
      realpath "$1"
    else
      python3 -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$1"
    fi
  }
  shopt -s nullglob
  icu_libs=()
  for lib in "$PREFIX/lib"/libicu*.dylib; do
    [[ -L "$lib" ]] && continue
    [[ -f "$lib" ]] || continue
    icu_libs+=("$lib")
  done
  for lib in "${icu_libs[@]}"; do
    base="$(basename "$lib")"
    preferred=""
    lib_real="$(resolve_path "$lib")"
    for link in "$PREFIX/lib"/libicu*.dylib; do
      [[ -L "$link" ]] || continue
      [[ "$(resolve_path "$link")" == "$lib_real" ]] || continue
      link_base="$(basename "$link")"
      dots="${link_base//[^.]}"
      if [[ ${#dots} -eq 2 ]]; then
        preferred="$link_base"
        break
      fi
    done
    [[ -n "$preferred" ]] || preferred="$base"
    install_name_tool -id "@rpath/$preferred" "$lib"
  done
  for lib in "${icu_libs[@]}"; do
    while IFS= read -r dep; do
      case "$dep" in
        @rpath/*|/*) continue ;;
        libicu*) install_name_tool -change "$dep" "@rpath/$dep" "$lib" ;;
      esac
    done < <(otool -L "$lib" | awk 'NR>1 { print $1 }')
  done
fi

echo "ICU ready: $PREFIX (export JSBAY_ICU_LIB_DIR=$PREFIX/lib)"
