//! Internal test facade for out-of-tree whitebox verification suites.
//!
//! Keeps internal runtime, ABI, and handle-table symbols out of the public `jsbay` module (`src/root.zig`) while allowing whitebox consumers to exercise internals alongside the C ABI without linking a second copy of global runtime state.

pub const backend = @import("backend.zig");
pub const c_api = @import("c_api.zig");
pub const engine = @import("engine.zig");
pub const types = @import("types.zig");

pub const dispatch = @import("runtime/dispatch.zig");
pub const instance_map = @import("runtime/instance_map.zig");
pub const js_scheduler = @import("runtime/js_scheduler.zig");
pub const promise = @import("runtime/promise.zig");
pub const runtime_control = @import("runtime/runtime_control.zig");
pub const turn_directory = @import("runtime/turn_directory.zig");

pub const api_async = @import("abi/api_async.zig");
pub const api_value = @import("abi/api_value.zig");
pub const handle_codec = @import("abi/handle_codec.zig");
pub const local_scope = @import("abi/local_scope.zig");
pub const property_keys = @import("abi/property_keys.zig");

pub const inspector = @import("inspector/root.zig");
pub const value = @import("value/root.zig");

pub const hyper_value = @import("abi/js_value.zig");
pub const js_event_loop = @import("js_event_loop");
pub const paged_slab = @import("paged_slab");
pub const wake_loop = @import("wake_loop");
