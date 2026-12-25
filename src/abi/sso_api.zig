const std = @import("std");
const value_mod = @import("../value/root.zig");

const sso_module = @This();

pub fn copyValidatedSso(val: value_mod.HyperValue, buffer: *[6]u8) ?[]const u8 {
    if (!val.isSso()) return null;
    if (val.ssoLength() > 6) return null;
    const copied = val.copySso(buffer);
    const slice = buffer[0..copied];
    if (!std.unicode.utf8ValidateSlice(slice)) return null;
    return slice;
}

pub const StatusCodes = struct { ok: c_int, invalid_argument: c_int, stale_value: c_int };

pub fn Operations(comptime codes: StatusCodes) type {
    return struct {
        const API_OK = codes.ok;
        const API_INVALID_ARGUMENT = codes.invalid_argument;
        const API_STALE_VALUE = codes.stale_value;

        pub fn copyValidatedSso(val: value_mod.HyperValue, buffer: *[6]u8) ?[]const u8 {
            return sso_module.copyValidatedSso(val, buffer);
        }

        pub fn toUtf8(value: u64, out_buf: ?[*]u8, out_len: ?*usize) c_int {
            const len_ptr = out_len orelse return API_INVALID_ARGUMENT;
            len_ptr.* = 0;
            const buf = out_buf orelse return API_INVALID_ARGUMENT;
            const val = value_mod.HyperValue{ .raw = value };
            if (!val.hasSsoTag()) return API_INVALID_ARGUMENT;
            var sso_buf: [6]u8 = undefined;
            const slice = sso_module.copyValidatedSso(val, &sso_buf) orelse return API_STALE_VALUE;
            @memcpy(buf[0..slice.len], slice);
            len_ptr.* = slice.len;
            return API_OK;
        }
        pub fn newString(utf8: ?[*]const u8, len: usize, out_value: ?*u64) c_int {
            const out = out_value orelse return API_INVALID_ARGUMENT;
            out.* = 0;
            if (len > 6) return API_INVALID_ARGUMENT;
            const slice = if (len == 0) "" else (utf8 orelse return API_INVALID_ARGUMENT)[0..len];
            const val = value_mod.HyperValue.fromSso(slice) orelse return API_INVALID_ARGUMENT;
            out.* = val.raw;
            return API_OK;
        }
    };
}
