# CMPH (Comptime Minimal Perfect Hash)

`ComptimeMinimalPerfectHash` builds a lookup table for a fixed set of string keys during compilation. `match` hashes an input, checks the candidate key, and returns its index or `null`. The generated lookup does not allocate at runtime.

## Usage

```zig
const std = @import("std");
const cmph = @import("cmph");

const HTTP_METHODS = [_][]const u8{
    "GET", "POST", "PUT", "DELETE", "HEAD", "OPTIONS", "PATCH",
};

const MethodMatcher = cmph.ComptimeMinimalPerfectHash(&HTTP_METHODS);

pub fn route(method: []const u8) ?usize {
    return MethodMatcher.match(method);
}
```

## Testing

```sh
zig build test
```
