const value_mod = @import("../value/root.zig");

pub const StatusCodes = struct { ok: c_int, invalid_argument: c_int, stale_value: c_int };

pub fn Operations(comptime codes: StatusCodes) type {
    return struct {
        const API_OK = codes.ok;
        const API_INVALID_ARGUMENT = codes.invalid_argument;
        const API_STALE_VALUE = codes.stale_value;

        pub fn toUtf8(value: u64, out_buf: ?[*]u8, out_len: ?*usize) c_int {
            const len_ptr = out_len orelse return API_INVALID_ARGUMENT;
            len_ptr.* = 0;
            const buf = out_buf orelse return API_INVALID_ARGUMENT;
            const val = value_mod.HyperValue{ .raw = value };
            if (!val.isSso()) return API_INVALID_ARGUMENT;
            const len = val.ssoLength();
            if (len > 6) return API_STALE_VALUE;
            var sso_buf: [6]u8 = undefined;
            const copied = val.copySso(&sso_buf);
            @memcpy(buf[0..copied], sso_buf[0..copied]);
            len_ptr.* = copied;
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
