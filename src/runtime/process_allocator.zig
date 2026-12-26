//! Centralized allocator for process-global runtime tables and C ABI bridges.
//!
//! Internal runtime and ABI modules obtain their global allocator from here instead of referencing std.heap.c_allocator directly.

const std = @import("std");

pub const allocator: std.mem.Allocator = std.heap.c_allocator;
