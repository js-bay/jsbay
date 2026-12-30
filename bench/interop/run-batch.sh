#!/usr/bin/env bash
# Standalone public SDK batch benchmark runner measuring per-row costs across fused and unfused TurnScope APIs.
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
runner=${1:-${RUNNER:-all}}
backend=${BACKEND:-quickjs_ng}

case "$runner" in
  c_abi|swift|objc|jvm_kotlin|node_napi|harmony_napi|all) ;;
  *) echo "unsupported batch benchmark runner: $runner" >&2; exit 64 ;;
esac
case "$backend" in
  quickjs|quickjs_ng|jsc) ;;
  *) echo "unsupported backend: $backend" >&2; exit 64 ;;
esac

work=$(mktemp -d "${TMPDIR:-/tmp}/jsbay-sdk-batch.XXXXXX")
trap 'rm -rf "$work"' EXIT
prefix="$work/prefix"
mkdir -p "$work/zig-cache"

zig build --cache-dir "$work/zig-cache" --prefix "$prefix" -Dlibrary-only=true -Dshared=false "-Dbackend=$backend" -Doptimize=ReleaseFast >&2
archive="$prefix/lib/libjsbay.a"
link_flags=(-lm)
if [ "$backend" = jsc ]; then link_flags+=(-framework Foundation -framework JavaScriptCore); fi

run_c_abi() {
  "${CC:-cc}" -std=c11 -O2 -D_POSIX_C_SOURCE=200809L -Wall -Wextra -Werror \
    -I"$root/include" "$root/bench/interop/batch/c_abi_batch.c" "$archive" "${link_flags[@]}" \
    -o "$work/c_abi_batch" >&2
  "$work/c_abi_batch" "$backend"
}

run_swift() {
  local sdk target swift_flags
  sdk=$(xcrun --sdk macosx --show-sdk-path)
  target="$(uname -m)-apple-macos11.0"
  swift_flags=(-O -whole-module-optimization -swift-version 5 -target "$target" -sdk "$sdk" -I"$root/include")
  xcrun --sdk macosx swiftc "${swift_flags[@]}" -emit-library -static -emit-module \
    -module-name JsBaySDK "$root/sdk/apple/Sources/JsBaySDK/JsBaySDK.swift" \
    "$root/sdk/apple/Sources/JsBaySDK/DedicatedEngineThread.swift" \
    -emit-module-path "$work/JsBaySDK.swiftmodule" -o "$work/libJsBaySDK.a" >&2
  xcrun --sdk macosx swiftc "${swift_flags[@]}" -parse-as-library -I"$work" \
    "$root/bench/interop/batch/SwiftBatchBench.swift" "$work/libJsBaySDK.a" "$archive" \
    -framework Foundation -framework JavaScriptCore -Xlinker -lm -o "$work/swift_batch" >&2
  "$work/swift_batch" "$backend"
}

run_objc() {
  local sdk target clang_flags
  sdk=$(xcrun --sdk macosx --show-sdk-path)
  target="$(uname -m)-apple-macos11.0"
  clang_flags=(-O2 -target "$target" -isysroot "$sdk" -fobjc-arc -fblocks -Wall -Wextra -Werror -I"$root/include" -I"$root/sdk/apple/Sources/JsBayObjC/include")
  xcrun --sdk macosx clang "${clang_flags[@]}" \
    "$root/sdk/apple/Sources/JsBayObjC/JSBay.m" "$root/bench/interop/batch/ObjCBatchBench.m" \
    "$archive" -framework Foundation -framework JavaScriptCore -lm -o "$work/objc_batch" >&2
  "$work/objc_batch" "$backend"
}

run_jvm_kotlin() {
  local jdk_home gradle_lib os_include lib_ext link_ext classes_dir
  if [ -n "${JAVA_HOME:-}" ]; then
    jdk_home=$JAVA_HOME
  elif [ -d /opt/homebrew/opt/openjdk@17/libexec/openjdk.jdk/Contents/Home/include/darwin ]; then
    jdk_home=/opt/homebrew/opt/openjdk@17/libexec/openjdk.jdk/Contents/Home
  else
    jdk_home=/opt/homebrew/opt/openjdk@17
  fi
  gradle_lib=${KOTLIN_GRADLE_LIB:-$(find "$HOME/.gradle/wrapper/dists/gradle-8.7-bin" -path '*/gradle-8.7/lib' -type d -print -quit)}
  mkdir -p "$work/jvm/classes"
  classes_dir="$work/jvm/classes"
  case "$(uname -s)" in
    Darwin)
      os_include="$jdk_home/include/darwin"
      if [ ! -d "$os_include" ]; then os_include="$jdk_home/include"; fi
      lib_ext=dylib
      link_ext=("${link_flags[@]}")
      ;;
    Linux) os_include="$jdk_home/include/linux"; lib_ext=so; link_ext=(-lm -pthread -ldl) ;;
    *) echo "unsupported OS for jvm_kotlin batch bench" >&2; exit 2 ;;
  esac
  "${CC:-cc}" -std=c11 -O2 -Wall -Wextra -Werror -fPIC -shared \
    -I"$jdk_home/include" -I"$os_include" -I"$root/include" \
    "$root/sdk/android/jsbay/src/main/cpp/jsbay_android.c" "$archive" "${link_ext[@]}" \
    -o "$work/jvm/libjsbay_android.$lib_ext" >&2
  "$jdk_home/bin/javac" -encoding UTF-8 -d "$classes_dir" \
    "$root/tests/android-sdk/android/os/Handler.java" \
    "$root/tests/android-sdk/android/os/Looper.java" \
    "$root/tests/android-sdk/android/os/HandlerThread.java" >&2
  "$jdk_home/bin/java" -cp "$gradle_lib/*" org.jetbrains.kotlin.cli.jvm.K2JVMCompiler \
    -no-stdlib -classpath "$classes_dir:$gradle_lib/kotlin-stdlib-1.9.22.jar:$gradle_lib/annotations-24.0.1.jar" \
    -d "$classes_dir" "$root"/sdk/android/jsbay/src/main/kotlin/io/jsbay/*.kt \
    "$root/bench/interop/batch/KotlinBatchBench.kt" >&2
  "$jdk_home/bin/java" -Djava.library.path="$work/jvm" -cp "$classes_dir:$gradle_lib/kotlin-stdlib-1.9.22.jar" \
    bench.KotlinBatchBench "$backend"
}

find_node_include() {
  local node_bin node_exe node_prefix candidate
  node_bin=${NODE_BIN:-node}
  if [ -n "${NODE_INCLUDE:-}" ]; then printf '%s\n' "$NODE_INCLUDE"; return; fi
  node_exe=$("$node_bin" -p 'process.execPath')
  node_prefix=$("$node_bin" -p 'process.config.variables.node_prefix || ""')
  for candidate in /opt/homebrew/include/node /usr/local/include/node "$(dirname "$node_exe")/../include/node" "$node_prefix/include/node" /usr/include/node; do
    if [ -f "$candidate/node_api.h" ] && [ -f "$(dirname "$candidate")/uv.h" ]; then
      printf '%s\n' "$candidate"
      return
    fi
  done
  for candidate in "$(dirname "$node_exe")/../include/node" "$node_prefix/include/node" /usr/include/node /usr/local/include/node /opt/homebrew/include/node; do
    if [ -f "$candidate/node_api.h" ]; then printf '%s\n' "$candidate"; return; fi
  done
  return 1
}

run_node_napi() {
  local node_bin node_inc flags
  node_bin=${NODE_BIN:-node}
  node_inc=$(find_node_include)
  case "$(uname -s)" in
    Darwin) flags=(-O2 -dynamiclib -undefined dynamic_lookup -framework JavaScriptCore -framework Foundation) ;;
    Linux) flags=(-O2 -shared -fPIC -pthread) ;;
    *) echo "unsupported OS for node_napi batch bench" >&2; exit 2 ;;
  esac
  "${CXX:-c++}" -std=c++17 "${flags[@]}" -I"$root/include" -I"$root/sdk/node/include" \
    -I"$node_inc" -I"$(dirname "$node_inc")" "$root/sdk/node/src/jsbay_node.cpp" "$archive" \
    -o "$work/jsbay_node.node" >&2
  "$node_bin" "$root/bench/interop/batch/node_batch.cjs" "$work/jsbay_node.node" "$backend"
}

run_harmony_napi() {
  local node_bin node_inc flags
  node_bin=${NODE_BIN:-node}
  node_inc=$(find_node_include)
  case "$(uname -s)" in
    Darwin) flags=(-O2 -dynamiclib -undefined dynamic_lookup "${link_flags[@]}") ;;
    Linux) flags=(-O2 -shared -fPIC) ;;
    *) echo "unsupported OS for harmony_napi batch bench" >&2; exit 2 ;;
  esac
  "${CXX:-c++}" -std=c++17 "${flags[@]}" -I"$root/tests/harmony-sdk/node_napi/include" \
    -I"$node_inc" -I"$root/include" "$root/sdk/harmony/src/main/cpp/jsbay_harmony.cpp" "$archive" \
    -o "$work/jsbay_harmony.node" >&2
  "$node_bin" "$root/bench/interop/batch/harmony_batch.cjs" "$work/jsbay_harmony.node" "$backend"
}

case "$runner" in
  c_abi) run_c_abi ;;
  swift) run_swift ;;
  objc) run_objc ;;
  jvm_kotlin) run_jvm_kotlin ;;
  node_napi) run_node_napi ;;
  harmony_napi) run_harmony_napi ;;
  all)
    run_c_abi
    if [ "$(uname -s)" = Darwin ]; then
      run_swift
      run_objc
    fi
    run_jvm_kotlin
    run_node_napi
    run_harmony_napi
    ;;
esac
