//! Bytecode cache stubs for the OpenHarmony JSVM backend.

const types = @import("../../types.zig");
const lifecycle = @import("lifecycle.zig");

pub const Context = lifecycle.Context;

pub const jsvm_bytecode_err_msg: []const u8 =
    "bytecode cache is not supported on JSVM backend (use QuickJS)";

pub const JsvmCompileResult = struct {
    bytes: ?[]u8 = null,
    err: ?[]const u8 = null,
};

pub fn jsvmCompileBytecode(
    _: Context,
    _: []const u8,
    _: []const u8,
) JsvmCompileResult {
    return .{ .bytes = null, .err = jsvm_bytecode_err_msg };
}

pub fn jsvmFreeBytecode(_: []u8) void {}

pub fn jsvmRunBytecode(
    _: Context,
    _: []const u8,
) types.EvalResult {
    return .{ .result = null, .err = jsvm_bytecode_err_msg, .err_is_heap = false };
}
