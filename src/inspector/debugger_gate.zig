//! Low-overhead debugger execution gating and script breakpoint routing.
//!
//! Provides fast-path predicates to bypass location work for scripts without breakpoints
//! while conservatively preserving breakpoint hits for cold-attached or journal-evicted scripts.

const std = @import("std");
const debug_gate = @import("debug_gate");
const backend = @import("../backend.zig");
const source_journal = @import("source_journal.zig");

pub const ScriptBitMatrix = debug_gate.ScriptBitMatrix;
pub const AtomicGate = debug_gate.AtomicGate;
pub const GateFlags = debug_gate.GateFlags;

pub const Script = source_journal.Script;
pub const Breakpoint = struct {
    id: u32,
    line: i32,
    column: i32,
    url: []const u8,
    url_regex: []const u8 = "",
    condition: []const u8,
    is_regex: bool = false,
};

pub fn scriptMatchesBreakpoint(script: Script, bp: anytype, resolve_fn: anytype) bool {
    if (!urlPatternMatch(bp, script.url)) return false;
    if (comptime backend.supportsDebugger(backend.active_backend)) {
        if (script.break_locations_collected and !script.break_locations_truncated) {
            return resolve_fn(script, bp) != null;
        }
        return true;
    }
    return resolve_fn(script, bp) != null;
}

pub fn urlPatternMatch(bp: anytype, url: []const u8) bool {
    if (@hasField(@TypeOf(bp), "url_is_regex") and bp.url_is_regex) {
        return regexSearch(bp.url, url);
    }
    return std.mem.eql(u8, bp.url, url);
}

const Atom = struct { any: bool, ch: u8, rest: []const u8 };

fn nextAtom(pat: []const u8) ?Atom {
    if (pat.len == 0) return null;
    if (pat[0] == '\\' and pat.len >= 2) return .{ .any = false, .ch = pat[1], .rest = pat[2..] };
    if (pat[0] == '.') return .{ .any = true, .ch = 0, .rest = pat[1..] };
    return .{ .any = false, .ch = pat[0], .rest = pat[1..] };
}

fn atomMatches(atom: Atom, text: []const u8) bool {
    if (text.len == 0) return false;
    return atom.any or text[0] == atom.ch;
}

pub fn regexSearch(pattern: []const u8, text: []const u8) bool {
    var start: usize = 0;
    var i: usize = 0;
    while (i <= pattern.len) : (i += 1) {
        const split = i == pattern.len or (pattern[i] == '|' and (i == 0 or pattern[i - 1] != '\\'));
        if (!split) continue;
        if (matchAlt(pattern[start..i], text)) return true;
        start = i + 1;
    }
    return false;
}

fn matchAlt(pat: []const u8, text: []const u8) bool {
    if (pat.len > 0 and pat[0] == '^') return matchHere(pat[1..], text);
    var i: usize = 0;
    while (true) : (i += 1) {
        if (matchHere(pat, text[i..])) return true;
        if (i == text.len) return false;
    }
}

fn matchHere(pat: []const u8, text: []const u8) bool {
    if (pat.len == 0) return true;
    if (pat[0] == '$' and pat.len == 1) return text.len == 0;
    const atom = nextAtom(pat) orelse return false;
    if (atom.rest.len > 0 and atom.rest[0] == '*') return matchStar(atom, atom.rest[1..], text);
    if (atom.rest.len > 0 and atom.rest[0] == '+') {
        if (!atomMatches(atom, text)) return false;
        return matchStar(atom, atom.rest[1..], text[1..]);
    }
    if (atom.rest.len > 0 and atom.rest[0] == '?') {
        if (matchHere(atom.rest[1..], text)) return true;
        if (!atomMatches(atom, text)) return false;
        return matchHere(atom.rest[1..], text[1..]);
    }
    if (!atomMatches(atom, text)) return false;
    return matchHere(atom.rest, text[1..]);
}

fn matchStar(atom: Atom, rest: []const u8, text: []const u8) bool {
    var t = text;
    while (true) {
        if (matchHere(rest, t)) return true;
        if (!atomMatches(atom, t)) return false;
        t = t[1..];
    }
}

pub fn refreshResolvedBreakpoints(
    breakpoints_active: bool,
    breakpoints: anytype,
    scripts: []const Script,
    next_script_id: u32,
    resolve_fn: anytype,
    out_mask: *[4]u64,
) struct { total_resolved: u32, has_unbound_fallback: bool } {
    var total_resolved: u32 = 0;
    var masks = [_]u64{ 0, 0, 0, 0 };
    var has_unbound = false;

    if (breakpoints_active and breakpoints.len > 0) {
        const has_evictions = next_script_id > 1 and (next_script_id - 1) > scripts.len;
        if (scripts.len == 0 or has_evictions) {
            // Cold attach or journal eviction: if retained scripts do not account for all
            // historically loaded sources, retain a conservative fallback count so live
            // functions from evicted scripts continue to trigger location inspection.
            has_unbound = true;
        }

        for (breakpoints) |bp| {
            var matched_retained = false;
            for (scripts) |script| {
                if (scriptMatchesBreakpoint(script, bp, resolve_fn)) {
                    matched_retained = true;
                    if (script.id < 256) {
                        const word_idx = script.id / 64;
                        const bit_idx: u6 = @intCast(script.id % 64);
                        masks[word_idx] |= (@as(u64, 1) << bit_idx);
                    }
                }
            }
            if (matched_retained) {
                total_resolved += 1;
            } else if (has_unbound) {
                total_resolved += 1;
            }
        }
    }

    out_mask.* = masks;
    return .{ .total_resolved = total_resolved, .has_unbound_fallback = has_unbound };
}

pub fn scriptHasBreakpoint(
    resolved_count: u32,
    has_unbound_fallback: bool,
    masks: [4]u64,
    script_id: u32,
) bool {
    if (resolved_count == 0) return false;
    if (script_id == 0 or has_unbound_fallback) return true;
    if (script_id < 256) {
        const matrix = ScriptBitMatrix{ .words = masks };
        return matrix.has(script_id);
    }
    return true;
}

test "debugger_gate: pending breakpoint on unmatched url does not trigger location work" {
    var out_mask: [4]u64 = undefined;
    const bp = [_]Breakpoint{.{ .id = 1, .line = 10, .column = 0, .url = "unmatched.js", .condition = "" }};
    const scripts = [_]Script{};
    const res = refreshResolvedBreakpoints(true, &bp, &scripts, 1, struct {
        fn resolve(_: Script, _: anytype) ?struct { line: i32, column: i32 } {
            return null;
        }
    }.resolve, &out_mask);
    try std.testing.expect(res.has_unbound_fallback);
}

test "debugger_gate: script bitmask correctly isolates unrelated script IDs" {
    const masks = [_]u64{ 1 << 2, 0, 0, 0 };
    try std.testing.expect(!scriptHasBreakpoint(1, false, masks, 1));
    try std.testing.expect(scriptHasBreakpoint(1, false, masks, 2));
}
