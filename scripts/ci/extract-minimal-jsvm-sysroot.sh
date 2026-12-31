#!/usr/bin/env bash
# Build the minimal OpenHarmony x86_64 musl JSVM bundle used by the JSVM CI workflow.
#
# Bundle layout:
#   system/lib/ld-musl-x86_64.so.1   OpenHarmony musl dynamic loader (also provides libc.so)
#   lib/*.so                        DT_NEEDED closure of libjsvm.so, computed with readelf
#   sysroot/usr/include/**          OpenHarmony native SDK headers needed to compile jsbay -Dbackend=jsvm
#   sysroot/usr/lib/x86_64-linux-ohos/{Scrt1.o,crti.o,crtn.o,libc.so,libjsvm.so,libm.a,libpthread.a,libdl.a}
#   link/{clang_rt.crtbegin.o,clang_rt.crtend.o,libclang_rt.builtins.a,libunwind.a}
#
# Runtime input (one of):
#   --rootfs DIR        extracted system image (DIR/system/lib/...)
#   --system-img FILE   ext2/ext4 system.img, read with debugfs (no mount, no sudo)
#   --image-tar FILE    ohos-qemu release tarball containing */images/system.img
# Compile input:
#   --sdk-native DIR    OpenHarmony native SDK directory (contains sysroot/ and llvm/)
set -euo pipefail

ROOTFS=""
SYSTEM_IMG=""
IMAGE_TAR=""
SDK_NATIVE=""
OUT=""
ARCHIVE=""
JSBAY_SRC=""
TEST_SRC=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    --rootfs) ROOTFS="$2"; shift 2 ;;
    --system-img) SYSTEM_IMG="$2"; shift 2 ;;
    --image-tar) IMAGE_TAR="$2"; shift 2 ;;
    --sdk-native) SDK_NATIVE="$2"; shift 2 ;;
    --out) OUT="$2"; shift 2 ;;
    --archive) ARCHIVE="$2"; shift 2 ;;
    --jsbay-src) JSBAY_SRC="$2"; shift 2 ;;
    --test-src) TEST_SRC="$2"; shift 2 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

if [ -z "$OUT" ] || [ -z "$SDK_NATIVE" ]; then
  echo "usage: $0 (--rootfs DIR | --system-img FILE | --image-tar FILE) --sdk-native DIR --out DIR [--archive FILE] [--jsbay-src DIR]" >&2
  exit 2
fi
for tool in readelf tar gzip; do
  command -v "$tool" >/dev/null || { echo "missing tool: $tool" >&2; exit 1; }
done

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

DEBUGFS=""
DEBUGFS_LIBS=""
ensure_debugfs() {
  if command -v debugfs >/dev/null 2>&1; then DEBUGFS="$(command -v debugfs)"; return; fi
  if [ -x /usr/sbin/debugfs ]; then DEBUGFS=/usr/sbin/debugfs; return; fi
  if [ -x /sbin/debugfs ]; then DEBUGFS=/sbin/debugfs; return; fi
  # Not preinstalled: unpack the distribution packages into a private directory (no root required).
  local dl="$WORK/debs"
  mkdir -p "$dl"
  ( cd "$dl" && apt-get download e2fsprogs libss2 libcom-err2 >/dev/null 2>&1 || true
    apt-get download libext2fs2t64 >/dev/null 2>&1 || apt-get download libext2fs2 >/dev/null 2>&1 || true )
  for d in "$dl"/*.deb; do [ -f "$d" ] && dpkg-deb -x "$d" "$dl/x"; done
  DEBUGFS="$(find "$dl/x" -name debugfs -type f -print -quit 2>/dev/null || true)"
  DEBUGFS_LIBS="$(find "$dl/x" -name 'libext2fs.so.2' -printf '%h' -quit 2>/dev/null || true)"
  if [ -z "$DEBUGFS" ]; then
    echo "debugfs is unavailable and could not be unpacked from distribution packages" >&2
    exit 1
  fi
}
dbg() {
  if [ -n "$DEBUGFS_LIBS" ]; then
    LD_LIBRARY_PATH="$DEBUGFS_LIBS${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" "$DEBUGFS" "$@"
  else
    "$DEBUGFS" "$@"
  fi
}

if [ -n "$IMAGE_TAR" ]; then
  member="$(tar -tzf "$IMAGE_TAR" | grep -E '(^|/)images/system\.img$' | head -n 1 || true)"
  if [ -z "$member" ]; then echo "system.img not found in $IMAGE_TAR" >&2; exit 1; fi
  mkdir -p "$WORK/img"
  tar -xzf "$IMAGE_TAR" -C "$WORK/img" "$member"
  SYSTEM_IMG="$WORK/img/$member"
fi
if [ -z "$ROOTFS" ] && [ -z "$SYSTEM_IMG" ]; then
  echo "one of --rootfs, --system-img or --image-tar is required" >&2
  exit 2
fi
if [ -n "$SYSTEM_IMG" ] && [ -z "$ROOTFS" ]; then ensure_debugfs; fi

# Search order mirrors the OpenHarmony loader search path used for native execution.
SEARCH_DIRS="system/lib64/ndk system/lib64 system/lib64/chipset-sdk-sp system/lib64/platformsdk system/lib64/chipset-pub-sdk system/lib64/chipset-sdk system/lib64/module vendor/lib64 system/lib"

img_type() {
  local st
  st="$(dbg -R "stat /$1" "$SYSTEM_IMG" 2>/dev/null || true)"
  if printf '%s' "$st" | grep -q 'Type: symlink'; then
    printf 'symlink %s' "$(printf '%s\n' "$st" | sed -n 's/.*Fast link dest: "\(.*\)"/\1/p' | head -n 1)"
  elif printf '%s' "$st" | grep -q 'Type: regular'; then
    printf 'file'
  elif printf '%s' "$st" | grep -q 'Type: directory'; then
    printf 'dir'
  fi
}

normalize() {
  local IFS=/ part
  local -a out=()
  for part in $1; do
    case "$part" in
      ''|.) ;;
      ..) if [ "${#out[@]}" -gt 0 ]; then unset 'out[-1]'; fi ;;
      *) out+=("$part") ;;
    esac
  done
  local IFS=/
  printf '%s' "${out[*]}"
}

fetch() {
  local rel="$1" dest="$2" depth=0 info target
  if [ -n "$ROOTFS" ]; then
    [ -e "$ROOTFS/$rel" ] || return 1
    cp -L "$ROOTFS/$rel" "$dest"
    return 0
  fi
  while [ "$depth" -lt 16 ]; do
    info="$(img_type "$rel")"
    case "$info" in
      file) dbg -R "dump /$rel $dest" "$SYSTEM_IMG" >/dev/null 2>&1; [ -s "$dest" ]; return ;;
      symlink*)
        target="${info#symlink }"
        case "$target" in
          /*) rel="${target#/}" ;;
          *) rel="$(normalize "$(dirname "$rel")/$target")" ;;
        esac
        depth=$((depth + 1)) ;;
      *) return 1 ;;
    esac
  done
  return 1
}

locate() {
  local name="$1" d
  for d in $SEARCH_DIRS; do
    if [ -n "$ROOTFS" ]; then
      if [ -e "$ROOTFS/$d/$name" ]; then printf '%s' "$d/$name"; return 0; fi
    else
      if [ -n "$(img_type "$d/$name")" ]; then printf '%s' "$d/$name"; return 0; fi
    fi
  done
  return 1
}

rm -rf "$OUT"
mkdir -p "$OUT/system/lib" "$OUT/lib" "$OUT/sysroot" "$OUT/link"

fetch system/lib/ld-musl-x86_64.so.1 "$OUT/system/lib/ld-musl-x86_64.so.1" || { echo "ld-musl-x86_64.so.1 not found" >&2; exit 1; }
chmod +x "$OUT/system/lib/ld-musl-x86_64.so.1"

declare -A seen=()
queue=(libjsvm.so)
: > "$OUT/runtime-closure.txt"
while [ "${#queue[@]}" -gt 0 ]; do
  cur="${queue[0]}"; queue=("${queue[@]:1}")
  [ -n "${seen[$cur]:-}" ] && continue
  seen[$cur]=1
  if [ "$cur" = libc.so ]; then
    echo "libc.so provided-by system/lib/ld-musl-x86_64.so.1" >> "$OUT/runtime-closure.txt"
    continue
  fi
  rel="$(locate "$cur" || true)"
  if [ -z "$rel" ]; then echo "missing runtime library: $cur" >&2; exit 1; fi
  fetch "$rel" "$OUT/lib/$cur" || { echo "failed to extract $rel" >&2; exit 1; }
  echo "$cur $rel" >> "$OUT/runtime-closure.txt"
  while read -r dep; do
    [ -n "$dep" ] && queue+=("$dep")
  done < <(readelf -d "$OUT/lib/$cur" | sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p')
done

SDK_SYSROOT="$SDK_NATIVE/sysroot"
[ -d "$SDK_SYSROOT/usr/include" ] || { echo "SDK sysroot not found under $SDK_NATIVE" >&2; exit 1; }
HDRS="$WORK/headers.txt"
: > "$HDRS"
if [ -n "$JSBAY_SRC" ] && command -v zig >/dev/null 2>&1; then
  ( cd "$JSBAY_SRC" && zig cc -target x86_64-linux-ohos -fPIC -M -I src/backend/jsvm -I include \
      -isystem "$SDK_SYSROOT/usr/include/x86_64-linux-ohos" -isystem "$SDK_SYSROOT/usr/include" \
      src/backend/jsvm/jsvm_bridge.c src/platform/ohos_compat.c include/jsbay.h ${TEST_SRC:+"$TEST_SRC"} ) \
    | tr ' \t' '\n\n' | grep "^$SDK_SYSROOT/" | sed "s#^$SDK_SYSROOT/##" | sort -u > "$HDRS" || true
fi
if [ ! -s "$HDRS" ]; then
  cat > "$HDRS" <<'EOF'
usr/include/alloca.h
usr/include/ark_runtime/jsvm.h
usr/include/ark_runtime/jsvm_types.h
usr/include/asm-generic/bitsperlong.h
usr/include/asm-generic/int-ll64.h
usr/include/asm-generic/posix_types.h
usr/include/asm-generic/types.h
usr/include/dlfcn.h
usr/include/errno.h
usr/include/features.h
usr/include/fortify/fortify.h
usr/include/fortify/stdio.h
usr/include/fortify/stdlib.h
usr/include/fortify/string.h
usr/include/fortify/unistd.h
usr/include/info/application_target_sdk_version.h
usr/include/linux/compiler.h
usr/include/linux/compiler_types.h
usr/include/linux/posix_types.h
usr/include/linux/stat.h
usr/include/linux/stddef.h
usr/include/linux/types.h
usr/include/math.h
usr/include/pthread.h
usr/include/sched.h
usr/include/stdarg.h
usr/include/stdbool.h
usr/include/stddef.h
usr/include/stdint.h
usr/include/stdio.h
usr/include/stdlib.h
usr/include/string.h
usr/include/strings.h
usr/include/sys/syscall.h
usr/include/time.h
usr/include/unistd.h
usr/include/x86_64-linux-ohos/asm/bitsperlong.h
usr/include/x86_64-linux-ohos/asm/posix_types.h
usr/include/x86_64-linux-ohos/asm/posix_types_64.h
usr/include/x86_64-linux-ohos/asm/types.h
usr/include/x86_64-linux-ohos/bits/alltypes.h
usr/include/x86_64-linux-ohos/bits/errno.h
usr/include/x86_64-linux-ohos/bits/posix.h
usr/include/x86_64-linux-ohos/bits/stdint.h
usr/include/x86_64-linux-ohos/bits/syscall.h
EOF
fi
while read -r h; do
  [ -z "$h" ] && continue
  mkdir -p "$OUT/sysroot/$(dirname "$h")"
  cp -L "$SDK_SYSROOT/$h" "$OUT/sysroot/$h"
done < "$HDRS"

LIBDIR="$SDK_SYSROOT/usr/lib/x86_64-linux-ohos"
mkdir -p "$OUT/sysroot/usr/lib/x86_64-linux-ohos"
for f in Scrt1.o crti.o crtn.o libc.so libjsvm.so libm.a libpthread.a libdl.a; do
  cp -L "$LIBDIR/$f" "$OUT/sysroot/usr/lib/x86_64-linux-ohos/$f"
done

RT="$(find "$SDK_NATIVE/llvm/lib/clang" -type d -path '*/lib/x86_64-linux-ohos' -print -quit 2>/dev/null || true)"
if [ -z "$RT" ]; then echo "clang runtime directory for x86_64-linux-ohos not found" >&2; exit 1; fi
cp -L "$RT/clang_rt.crtbegin.o" "$RT/clang_rt.crtend.o" "$RT/libclang_rt.builtins.a" "$OUT/link/"
UNWIND="$SDK_NATIVE/llvm/lib/x86_64-linux-ohos/libunwind.a"
[ -f "$UNWIND" ] || UNWIND="$(find "$SDK_NATIVE/llvm/lib" -path '*x86_64-linux-ohos*' -name libunwind.a -print -quit)"
cp -L "$UNWIND" "$OUT/link/libunwind.a"

( cd "$OUT" && find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 sha256sum > SHA256SUMS )

echo "runtime libraries: $(find "$OUT/lib" -type f | wc -l)"
echo "bundle bytes (uncompressed): $(du -sb "$OUT" | cut -f1)"
if [ -n "$ARCHIVE" ]; then
  mkdir -p "$(dirname "$ARCHIVE")"
  ARCHIVE="$(cd "$(dirname "$ARCHIVE")" && pwd)/$(basename "$ARCHIVE")"
  case "$ARCHIVE" in
    *.tar.zst)
      ( cd "$OUT" && tar --sort=name --owner=0 --group=0 --numeric-owner -cf - . | zstd -19 -q -o "$ARCHIVE" -f ) ;;
    *)
      ( cd "$OUT" && tar --sort=name --owner=0 --group=0 --numeric-owner -cf - . | gzip -9n > "$ARCHIVE" ) ;;
  esac
  echo "archive bytes (compressed): $(stat -c %s "$ARCHIVE")"
  sha256sum "$ARCHIVE"
fi
