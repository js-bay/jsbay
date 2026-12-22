# HyperValue

HyperValue is a Zig library for tagged values and generational handle indexing. It is intended for runtimes and FFI bindings that need to store primitive values and track live handles.

## Representation

- **64-bit NaN Boxing (`Value`)**: Encodes doubles, 32-bit signed integers, booleans, null, undefined, empty sentinels, and engine handles into a single 64-bit word using the upper quiet-NaN space (`0xFFF8_0000_0000_0000` to `0xFFFF_FFFF_FFFF_FFFF`).
- **Small String Optimization (SSO)**: Stores UTF-8 strings up to 6 bytes in the 48-bit NaN payload without heap allocation. `ssoEquals` compares packed values.
- **Generational Handle Map (`GenerationalSlotMap`)**: Provides O(1) handle lookups. Each handle carries a 16-bit generation counter to distinguish successive uses of a slot. Per-instance doubly linked slot lists allow allocation-free bulk teardown (`detachFirstForInstance`).
- **32-Bit Target Support (`SplitBox32`)**: Provides a 64-bit pair layout that maps directly to 32-bit calling conventions (such as ARM AAPCS) without altering 64-bit semantics.

## Out of Scope

HyperValue intentionally excludes application-level concerns:

- It does not contain string hashing, string dictionaries, or protocol atom dispatchers.
- It does not contain event routing, bit-matrices, or scheduler tasks.
- It has no dependencies on JavaScriptCore, QuickJS, Hermes, or any host bridge protocols.

## Memory and Safety Invariants

- **IEEE-754 Safety**: All floating-point doubles, negative zero (`-0.0`), infinities, and subnormals remain distinct from tagged values. Hardware signaling NaNs are canonicalized in the integer domain to prevent CPU traps.
- **Allocation-free removal**: `GenerationalSlotMap.remove` and instance teardown never allocate memory and cannot fail.
- **Zero Allocations for Primitives**: Int32, booleans, floats, null, undefined, and SSO strings up to 6 bytes never touch the heap or take mutex locks.

## Usage

```zig
const std = @import("std");
const hyper_value = @import("hyper_value");
const Value = hyper_value.Value;
const GenerationalSlotMap = hyper_value.GenerationalSlotMap;

// Box and unbox primitives in registers
const num = Value.fromInt32(42);
const sso = Value.fromSso("status").?;

// Query types without branching cascades
if (sso.isSso()) {
    var buf: [6]u8 = undefined;
    const len = sso.copySso(&buf);
    _ = buf[0..len];
}

// Manage live engine handles safely
var slot_map = GenerationalSlotMap.init(std.testing.allocator);
defer slot_map.deinit();

const handle = try slot_map.allocateSlot(1, 0xCAFE);
if (slot_map.get(handle)) |payload| {
    _ = payload;
}
slot_map.remove(handle);
```

## Testing

Run the package test suite:

```sh
zig build test
```
