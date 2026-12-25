const std = @import("std");
const backend = @import("../backend.zig");
const ActiveEngine = backend.ActiveEngine;
const api_backend = @import("api_backend.zig");
const utf16_backend = @import("../utf16_backend.zig");
const packed_api_value = @import("packed_api_value.zig");
const value_mod = @import("../value/root.zig");

pub const StatusCodes = struct { ok: c_int, invalid_argument: c_int, instance_not_found: c_int, stale_value: c_int, out_of_memory: c_int };

pub fn Operations(comptime Utf16: type, comptime Utf16Buffer: type, comptime ops: type, comptime hostStringGet: anytype, comptime codes: StatusCodes) type {
    return struct {
        const API_OK = codes.ok;
        const API_INVALID_ARGUMENT = codes.invalid_argument;
        const API_INSTANCE_NOT_FOUND = codes.instance_not_found;
        const API_STALE_VALUE = codes.stale_value;
        const API_OUT_OF_MEMORY = codes.out_of_memory;

        pub fn newString(instance_id: c_int, input: Utf16, out_value: *u64) c_int {
            out_value.* = 0;
            const units: []const u16 = if (input.data) |ptr| ptr[0..input.len] else if (input.len == 0) &.{} else return API_INVALID_ARGUMENT;
            const id: i32 = @intCast(instance_id);
            if (ops.packedTagOf(id) != null) {
                const ready = switch (ops.packedInstanceReady(id)) {
                    .status => |status| return status,
                    .ok => |ok| ok,
                };
                var packed_js = switch (ops.beginPackedJsOp(id, ready.tag, ready.ctx_addr)) {
                    .status => |status| return status,
                    .ok => |ok| ok,
                };
                defer packed_js.deinit();
                const result = @import("../backend_dispatch.zig").valueNewStringUtf16(ready.tag, ready.ctx_addr, units);
                if (!ops.drainPackedJobs(&packed_js)) {
                    if (result) |value| @import("../backend_dispatch.zig").timerFreeValue(ready.tag, ready.ctx_addr, value.slice()) else |_| {}
                    return API_INSTANCE_NOT_FOUND;
                }
                const value = result catch |err| return switch (err) {
                    error.OutOfMemory => API_OUT_OF_MEMORY,
                    error.InvalidArgument => API_INVALID_ARGUMENT,
                };
                return ops.packedNewFromResult(id, .{ .value = value }, ready.tag, ready.ctx_addr, out_value);
            }
            var op = switch (ops.beginApiOp(id)) {
                .status => |status| return status,
                .ok => |ok| ok,
            };
            defer op.deinit();
            return switch (utf16_backend.newStringUtf16(op.ctx, units)) {
                .ok => |val| ops.apiStore(id, val, out_value),
                .exception => |exception| blk: {
                    // `utf16_backend.newStringUtf16` currently only returns `.ok`/`.out_of_memory`, and `newString` has no `out_exception` slot.
                    ActiveEngine.freeValue(op.ctx, exception);
                    break :blk API_OUT_OF_MEMORY;
                },
                .out_of_memory => API_OUT_OF_MEMORY,
            };
        }

        fn utf8ToOwnedUtf16(allocator: std.mem.Allocator, bytes: []const u8) ?[]u16 {
            const units = std.unicode.utf8ToUtf16LeAlloc(allocator, bytes) catch return null;
            if (@import("builtin").cpu.arch.endian() == .big) {
                for (units) |*unit| unit.* = std.mem.littleToNative(u16, unit.*);
            }
            return units;
        }

        pub fn toUtf16(allocator: std.mem.Allocator, value: u64, out_text: *Utf16Buffer, out_exception: *u64) c_int {
            out_text.* = .{ .data = null, .len = 0 };
            out_exception.* = 0;
            const val = value_mod.HyperValue{ .raw = value };
            if (val.isSso()) {
                if (val.ssoLength() > 6) return API_STALE_VALUE;
                var buffer: [6]u8 = undefined;
                const slice = buffer[0..val.copySso(&buffer)];
                if (!std.unicode.utf8ValidateSlice(slice)) return API_STALE_VALUE;
                const units = utf8ToOwnedUtf16(allocator, slice) orelse return API_OUT_OF_MEMORY;
                out_text.* = .{ .data = units.ptr, .len = units.len };
                return API_OK;
            }
            if (val.isPrimitive()) return API_INVALID_ARGUMENT;
            if (hostStringGet(value)) |entry| {
                const units = utf8ToOwnedUtf16(allocator, entry.bytes) orelse return API_OUT_OF_MEMORY;
                out_text.* = .{ .data = units.ptr, .len = units.len };
                return API_OK;
            }
            if (packed_api_value.isPackedHandle(value)) {
                var data = switch (ops.beginPackedValueOp(value)) {
                    .status => |status| return status,
                    .ok => |ok| ok,
                };
                defer data.deinit();
                const dispatch = @import("../backend_dispatch.zig");
                const result = dispatch.valueToUtf16(allocator, data.js.tag, data.js.ctx_addr, data.bytes());
                if (!ops.drainPackedJobs(&data.js) or @import("../runtime/instance_map.zig").isTeardownPending(data.js.id)) {
                    if (result) |payload| switch (payload) {
                        .units => |units| allocator.free(units),
                        .exception => |exc| dispatch.timerFreeValue(data.js.tag, data.js.ctx_addr, exc.slice()),
                    } else |_| {}
                    return API_INSTANCE_NOT_FOUND;
                }
                const payload = result catch |err| return switch (err) {
                    error.OutOfMemory => API_OUT_OF_MEMORY,
                    error.InvalidArgument => API_INVALID_ARGUMENT,
                };
                return switch (payload) {
                    .exception => |exc| blk: {
                        const status = ops.packedStore(data.js.id, data.js.tag, data.js.ctx_addr, exc, out_exception);
                        break :blk if (status == API_OK) 1 else status;
                    },
                    .units => |units| blk: {
                        out_text.* = .{ .data = units.ptr, .len = units.len };
                        break :blk API_OK;
                    },
                };
            }
            var data = switch (ops.beginValueOp(value)) {
                .status => |status| return status,
                .ok => |ok| ok,
            };
            defer data.deinit();
            const result = utf16_backend.toUtf16(allocator, data.op.ctx, data.value);
            if (!ops.drainApiJobs(&data.op)) {
                switch (result) {
                    .ok => |units| allocator.free(units),
                    .exception => |exc| ActiveEngine.freeValue(data.op.ctx, exc),
                    else => {},
                }
                return API_INSTANCE_NOT_FOUND;
            }
            return switch (result) {
                .ok => |units| blk: {
                    out_text.* = .{ .data = units.ptr, .len = units.len };
                    break :blk API_OK;
                },
                .exception => |exc| blk: {
                    const status = ops.apiStore(data.op.id, exc, out_exception);
                    break :blk if (status == API_OK) 1 else status;
                },
                .out_of_memory => API_OUT_OF_MEMORY,
                .invalid_argument => API_INVALID_ARGUMENT,
            };
        }

        pub fn freeUtf16(allocator: std.mem.Allocator, text: Utf16Buffer) void {
            if (text.data) |data| allocator.free(data[0..text.len]);
        }
    };
}
