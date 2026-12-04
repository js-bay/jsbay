# simd_utf

SIMD-assisted Unicode transcoding and validation in Zig.

`simd_utf` validates UTF-8 and converts between UTF-8 and UTF-16. Its ASCII paths process 16 UTF-8 bytes or 8 UTF-16 code units per vector; other code points use Zig's Unicode routines.

## Features

- **Vectorized ASCII paths**: Processes 16-byte ASCII blocks with vector operations.
- **UTF-8 validation**: Checks ASCII blocks with vectors and validates other sequences with Zig's Unicode routines.
- **UTF-16 ASCII path**: Processes 8 code units per vector operation.
- **Bi-Directional Support**: Full support for UTF-8 to UTF-16 and UTF-16 to UTF-8 transcoding.
- **Embedded NUL Preservation**: Safely preserves null bytes (`\x00`) without early termination.
- **Unpaired surrogate handling**: Replaces unpaired UTF-16 surrogates with the Unicode replacement character (`U+FFFD`).
- **Zero Allocations**: Functions operate on caller-supplied destination slices without heap allocation.

## Usage

```zig
const std = @import("std");
const simd_utf = @import("simd_utf");

// Fast ASCII check
const ascii = simd_utf.isAscii("hello world");

// Transcode UTF-8 to UTF-16
var utf16_buf: [128]u16 = undefined;
const count = try simd_utf.transcodeUtf8ToUtf16(&utf16_buf, "Hello 🚀");

// Transcode UTF-16 back to UTF-8
var utf8_buf: [128]u8 = undefined;
const written = try simd_utf.transcodeUtf16ToUtf8(&utf8_buf, utf16_buf[0..count]);
```

## Testing

```sh
zig build test
```
