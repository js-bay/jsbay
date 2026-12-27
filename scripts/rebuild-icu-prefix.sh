#!/usr/bin/env bash
# Build a local ICU prefix for Hermes (libicuuc/icui18n/icudata).
# Default: ICU 73 sources from GitHub release tarball into vendor/icu-prefix.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PREFIX="${ICU_PREFIX:-$ROOT/vendor/icu-prefix}"
VER="${ICU_VERSION:-73.2}"
SRC_DIR="${ICU_SRC:-$ROOT/vendor/icu-src}"
BUILD="${ICU_BUILD:-$ROOT/vendor/icu-build}"
JOBS="${JOBS:-$(nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 4)}"
BUILD_OS="$(uname -s)"
IS_WINDOWS=0
case "$BUILD_OS" in
  MINGW*|MSYS*|CYGWIN*) IS_WINDOWS=1 ;;
esac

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

: "${CC:=gcc}"
: "${CXX:=g++}"

if [[ "$IS_WINDOWS" -eq 1 ]]; then
  # Prefer mingw32-make; avoid "C:/Program Files/make/make.exe" (spaces break ICU makefiles).
  # Prefer a space-free shell (e.g. junction to Git usr) so config.status can re-exec sh.
  if command -v mingw32-make >/dev/null 2>&1; then
    export MAKE="$(command -v mingw32-make)"
  elif command -v make >/dev/null 2>&1; then
    export MAKE="$(command -v make)"
  fi
  export CXXFLAGS="${CXXFLAGS:+$CXXFLAGS }-fext-numeric-literals"
  case "${MAKE:-}" in
    *' '*)
      echo "ERROR: MAKE path contains spaces ($MAKE); put mingw32-make ahead of Program Files make on PATH" >&2
      exit 1
      ;;
  esac
  if [[ -z "${CONFIG_SHELL:-}" ]]; then
    for candidate in /c/tools/git-usr/bin/sh.exe "$(command -v sh 2>/dev/null || true)"; do
      if [[ -n "$candidate" && -x "$candidate" && "$candidate" != *' '* ]]; then
        export CONFIG_SHELL="$candidate"
        export SHELL="$candidate"
        break
      fi
    done
  fi
  if [[ -z "${CONFIG_SHELL:-}" ]]; then
    echo "ERROR: CONFIG_SHELL is unset and no space-free sh.exe was found; create a space-free junction to sh.exe" >&2
    exit 1
  fi
  case "${CONFIG_SHELL:-}" in
    *' '*)
      echo "ERROR: CONFIG_SHELL path contains spaces ($CONFIG_SHELL); create a space-free junction to sh.exe" >&2
      exit 1
      ;;
  esac
  # Out-of-tree build with mixed Windows paths; rewrite any leftover spaced shell paths after configure.
  mkdir -p "$BUILD"
  cd "$BUILD"
  # Always configure with the current prefix: a cached config.status keeps the prefix from an earlier run.
  "$SRC_DIR/source/runConfigureICU" MinGW --prefix="$PREFIX" --disable-samples --disable-tests
  find . -type f \( -name Makefile -o -name '*Makefile*' -o -name config.status -o -name '*.inc' -o -name '*.mk' \) -print0 \
    | xargs -0 -r sed -i \
      -e "s|C:/Program Files/Git/usr/bin/sh.exe|$CONFIG_SHELL|g" \
      -e 's|C:\\Program Files\\Git\\usr\\bin\\sh.exe|'"$CONFIG_SHELL"'|g'
  # mingw32-make cannot open MSYS /<drive>/ paths. Rewrite them to <DRIVE>:/, including pkgdataMakefile.
  find . -type f \( -name Makefile -o -name '*Makefile*' -o -name config.status -o -name '*.inc' -o -name '*.mk' \) -print0 \
    | xargs -0 -r sed -i -E 's#(^|[[:space:]"\x27=:])/([a-zA-Z])/#\1\U\2:/#g'
  # g++ 16 libstdc++ __float128 Q suffixes need GNU dialect (icu defaults to -std=c++11 -pedantic).
  if [[ -f ./icudefs.mk ]]; then
    sed -i 's/-std=c++11/-std=gnu++11/g' ./icudefs.mk
    if ! grep -q 'fext-numeric-literals' ./icudefs.mk; then
      sed -i 's/^CXXFLAGS = /CXXFLAGS = -fext-numeric-literals /' ./icudefs.mk
    fi
  fi
  "$MAKE" -j"$JOBS"
  "$MAKE" install
  # Zig windows-gnu linkSystemLibrary paths_first looks for libNAME.a / NAME.dll, not libNAME.dll.a.
  for base in icuuc icui18n icudata; do
    if [[ -f "$PREFIX/lib/lib${base}.dll.a" ]]; then
      cp -f "$PREFIX/lib/lib${base}.dll.a" "$PREFIX/lib/lib${base}.a"
    fi
    if [[ -f "$PREFIX/lib/lib${base}.dll" ]]; then
      cp -f "$PREFIX/lib/lib${base}.dll" "$PREFIX/lib/${base}.dll"
    fi
  done
  # MinGW ICU installs i18n and data as icuin and icudt. Zig links icui18n and icudata.
  icu_major="$(sed -n 's/^#define U_ICU_VERSION_MAJOR_NUM[[:space:]]\{1,\}\([0-9]\{1,\}\).*/\1/p' "$PREFIX/include/unicode/uvernum.h" 2>/dev/null | head -n 1)"
  icu_major="${icu_major:-${VER%%.*}}"
  alias_icu_name() {
    local short="$1"
    local long="$2"
    local dir
    local copied_lib=0
    for dir in "$PREFIX/lib" "$PREFIX/bin"; do
      if [[ -f "$dir/lib${short}.dll.a" ]]; then
        cp -f "$dir/lib${short}.dll.a" "$PREFIX/lib/lib${long}.a"
        copied_lib=1
        break
      fi
    done
    if [[ "$copied_lib" -eq 0 ]]; then
      for dir in "$PREFIX/lib" "$PREFIX/bin"; do
        if [[ -f "$dir/lib${short}.a" ]]; then
          cp -f "$dir/lib${short}.a" "$PREFIX/lib/lib${long}.a"
          break
        fi
      done
    fi
    local dll
    for dll in \
      "$PREFIX/bin/${short}${icu_major}.dll" \
      "$PREFIX/lib/${short}${icu_major}.dll" \
      "$PREFIX/bin/lib${short}${icu_major}.dll" \
      "$PREFIX/lib/lib${short}${icu_major}.dll" \
      "$PREFIX/bin/${short}.dll" \
      "$PREFIX/lib/${short}.dll" \
      "$PREFIX/bin/lib${short}.dll" \
      "$PREFIX/lib/lib${short}.dll"; do
      [[ -f "$dll" ]] || continue
      cp -f "$dll" "$PREFIX/lib/${long}.dll"
      break
    done
  }
  alias_icu_name icuin icui18n
  alias_icu_name icudt icudata
else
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

fi
echo "ICU ready: $PREFIX (export JSBAY_ICU_LIB_DIR=$PREFIX/lib)"
