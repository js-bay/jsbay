//! ES module stubs for the OpenHarmony JSVM backend.

const types = @import("../../types.zig");
const lifecycle = @import("lifecycle.zig");

pub const Context = lifecycle.Context;

pub const jsvm_module_err_msg: []const u8 =
    "ES modules are not supported on JSVM backend (use QuickJS)";

pub fn installModuleLoader(_: Context, _: *const types.ModuleLoader) void {}

pub fn uninstallModuleLoader(_: Context) void {}

pub fn jsvmEvalModule(_: Context, _: []const u8, _: []const u8) types.EvalResult {
    return .{ .result = null, .err = jsvm_module_err_msg, .err_is_heap = false };
}

pub fn jsvmImportModule(_: Context, _: []const u8) types.EvalResult {
    return .{ .result = null, .err = jsvm_module_err_msg, .err_is_heap = false };
}
