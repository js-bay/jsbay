//! debug_gate: High-performance, hardware-sympathetic cross-engine debug flow control.
//!
//! Provides zero-cost execution gating, hardware-accelerated script breakpoint
//! bit matrices, and compact sparse position indexers.

pub const gatekeeper = @import("gatekeeper.zig");
pub const script_matrix = @import("script_matrix.zig");
pub const linepack = @import("linepack.zig");
pub const bit_matrix = @import("bit_matrix.zig");

pub const AtomicGate = gatekeeper.AtomicGate;
pub const GateFlags = gatekeeper.GateFlags;
pub const ScriptBitMatrix = script_matrix.ScriptBitMatrix;
pub const LinePack = linepack.LinePack;
pub const Checkpoint = linepack.Checkpoint;
pub const BitMatrix = bit_matrix.BitMatrix;
pub const BitMatrixIterator = bit_matrix.BitMatrixIterator;
