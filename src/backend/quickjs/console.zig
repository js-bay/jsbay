//! QuickJS `console.*` bindings delegated to `quickjs_common/console.zig`.

const impl = @import("../quickjs_common/console.zig").create(@import("c_api.zig"), @import("exception.zig"));

pub const ConsoleBinding = impl.ConsoleBinding;
pub const console_bindings = impl.console_bindings;
pub const jsConsoleLog = impl.jsConsoleLog;
