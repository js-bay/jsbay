# Experimental Android x86_64 builds

These notes cover library-only archives for Escargot and Hermes on Android x86_64 with NDK r27c and API 24 or later. Use the NDK sysroot and Android libraries for the target ABI. Host install prefixes contain incompatible binaries.

## Native dependencies

- Build Escargot with threading enabled and ICU support disabled. Use `vendor/escargot-android-install-x86_64` for the engine, bridge and static ICU binder.
- Build ICU host tools first, then cross-compile ICU into `vendor/icu-android-prefix-x86_64`. Build standalone Hermes with host `hermesc` via `IMPORT_HOST_COMPILERS` and install it in `vendor/hermes-android-install-x86_64`.
- Use `-Dandroid-sysroot` for the NDK sysroot and `-Dlibstdcxx` for the absolute path to the x86_64 NDK `libc++_static.a` archive.

## Archive and shared library

Use `-Dshared=false -Dlibrary-only=true -Dtarget=x86_64-linux-android.24` with the backend options below. The C entry point `jsbay_engine_create` is a `pub export fn` in `src/c_api.zig`. Use the API-specific NDK Clang++ driver with `-shared` for the final link.

### Escargot

```sh
# Zig options
-Dbackend=escargot -Descargot-install=vendor/escargot-android-install-x86_64

# NDK link inputs
-Wl,--whole-archive libjsbay.a -Wl,--no-whole-archive \
  libescargot.a libgc-lib.a liblibbf.a liblibsimdutf.a libruntime-icu-binder-static.a \
  -static-libstdc++ libatomic.a -llog -lm -ldl
```

The archive already contains `escargot_bridge.o`. Link it only once.

### Hermes

```sh
# Zig options
-Dbackend=hermes -Dhermes-install=vendor/hermes-android-install-x86_64 \
  -Dicu-lib-dir=vendor/icu-android-prefix-x86_64/lib

# NDK link inputs
-Wl,--whole-archive libjsbay.a -Wl,--no-whole-archive \
  -lhermes_bridge -lhermesvm -ljsi -static-libstdc++ -llog -lm -ldl
```

For a shell smoke test, put the x86_64 copies of `libhermes_bridge.so`, `libhermesvm.so`, `libjsi.so` and `libc++_shared.so` on the device's `LD_LIBRARY_PATH`. Load the shared library and evaluate a simple script through the C ABI.
