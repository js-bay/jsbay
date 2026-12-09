#!/usr/bin/env bash
# Stage and pack one desktop library release archive and record GitHub step outputs.
set -euo pipefail

ver="${1:?usage: pack-desktop-lib.sh <version> <arch> <backend> <sha>}"
arch="${2:?usage: pack-desktop-lib.sh <version> <arch> <backend> <sha>}"
backend="${3:?usage: pack-desktop-lib.sh <version> <arch> <backend> <sha>}"
sha="${4:?usage: pack-desktop-lib.sh <version> <arch> <backend> <sha>}"

runner_temp="${RUNNER_TEMP:?RUNNER_TEMP is required}"
github_output="${GITHUB_OUTPUT:?GITHUB_OUTPUT is required}"

name="jsbay-${ver}-${arch}-${backend}"
stage="$runner_temp/$name"
mkdir -p "$stage/lib" "$stage/include"

if [ -f zig-out/lib/libjsbay.a ]; then
  cp zig-out/lib/libjsbay.a "$stage/lib/"
elif [ -f zig-out/lib/jsbay.lib ]; then
  cp zig-out/lib/jsbay.lib "$stage/lib/"
else
  echo "No libjsbay.a / jsbay.lib under zig-out/lib:"
  ls -la zig-out/lib || true
  exit 1
fi

cp include/jsbay*.h include/module.modulemap "$stage/include/"
cp zig-out/include/jsbay.h "$stage/include/jsbay.h" 2>/dev/null || true
cp LICENSE THIRD_PARTY_NOTICES.md "$stage/"
printf '%s\n' "$ver" > "$stage/VERSION"
printf '%s\n' "$sha" > "$stage/COMMIT"
printf '%s\n' "$backend" > "$stage/backend"

archive="$name.tar.gz"
tar -C "$runner_temp" -czf "$archive" "$name"
tar -tzf "$archive" | grep -Fx "$name/LICENSE"
tar -tzf "$archive" | grep -Fx "$name/THIRD_PARTY_NOTICES.md"

echo "archive=$archive" >> "$github_output"
echo "name=$name" >> "$github_output"
