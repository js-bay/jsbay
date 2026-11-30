//! Gatekeeper: Hardware-sympathetic 64-bit atomic debug flow control gate.
//!
//! Exposes a single 64-bit atomic state word that can be shared across language
//! engines (QuickJS, JSC, Hermes, etc.) to allow zero-branch, single-cycle
//! short-circuiting in engine dispatch hot paths.

const std = @import("std");
const ScriptBitMatrix = @import("script_matrix.zig").ScriptBitMatrix;

pub const GateFlags = struct {
    pub const NONE: u64 = 0;
    pub const GLOBAL_PAUSE: u64 = 1 << 0;
    pub const STEP_INTO: u64 = 1 << 1;
    pub const STEP_OVER: u64 = 1 << 2;
    pub const STEP_OUT: u64 = 1 << 3;
    pub const EXCEPTION_HOLD: u64 = 1 << 4;
    pub const HAS_RESOLVED_BP: u64 = 1 << 5;
    pub const COLD_ATTACH: u64 = 1 << 6;
    pub const SUPPRESS: u64 = 1 << 7;
    pub const SKIP_ALL_PAUSES: u64 = 1 << 8;
    pub const NOT_ALIVE: u64 = 1 << 9;

    pub const STEP_MASK: u64 = STEP_INTO | STEP_OVER | STEP_OUT;
    pub const GLOBAL_TRACK_MASK: u64 = GLOBAL_PAUSE | STEP_MASK | EXCEPTION_HOLD | COLD_ATTACH;
    pub const INHIBIT_MASK: u64 = SUPPRESS | SKIP_ALL_PAUSES | NOT_ALIVE;
};

pub const AtomicGate = struct {
    state: std.atomic.Value(u64) = .init(GateFlags.NONE),

    pub fn init(initial: u64) AtomicGate {
        return .{ .state = .init(initial) };
    }

    /// Single-cycle test for engine hot loop. If this returns false, the engine
    /// can execute without entering any debugger or location tracking code.
    pub inline fn isActive(self: *const AtomicGate) bool {
        return self.state.load(.monotonic) != GateFlags.NONE;
    }

    pub inline fn raw(self: *const AtomicGate) u64 {
        return self.state.load(.acquire);
    }

    pub inline fn setFlags(self: *AtomicGate, flags: u64) void {
        _ = self.state.fetchOr(flags, .release);
    }

    pub inline fn clearFlags(self: *AtomicGate, flags: u64) void {
        _ = self.state.fetchAnd(~flags, .release);
    }

    pub inline fn store(self: *AtomicGate, flags: u64) void {
        self.state.store(flags, .release);
    }

    /// Fast-path decision for hot location notification hooks.
    /// Evaluates inhibitions (suppress, skip_all, dead), global demands,
    /// and script-isolated resolved breakpoints in a single 64-bit atomic test.
    pub inline fn evaluateLocationWork(
        self: *const AtomicGate,
        script_id: u32,
        script_matrix: *const ScriptBitMatrix,
    ) bool {
        const current = self.state.load(.monotonic);
        if ((current & GateFlags.INHIBIT_MASK) != 0) return false;
        if ((current & GateFlags.GLOBAL_TRACK_MASK) != 0) return true;
        if ((current & GateFlags.HAS_RESOLVED_BP) != 0) {
            if (script_id == 0 or script_matrix.isAllZero()) return true;
            return script_matrix.has(script_id);
        }
        return false;
    }
};
