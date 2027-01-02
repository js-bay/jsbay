//! Low-overhead debugger execution gating and script breakpoint routing.
//!
//! Provides fast-path predicates to bypass location work for scripts without breakpoints while conservatively preserving breakpoint hits for cold-attached or journal-evicted scripts.

const std = @import("std");
const backend = @import("../backend.zig");
const source_journal = @import("source_journal.zig");

pub const Script = source_journal.Script;
pub const Breakpoint = struct {
    id: u32,
    line: i32,
    column: i32,
    url: []const u8,
    url_is_regex: bool = false,
    condition: []const u8,
};

fn scriptIdMatches(bp: anytype, script_id: u32) bool {
    if (!@hasField(@TypeOf(bp), "script_id")) return true;
    if (bp.script_id == 0) return true;
    return bp.script_id == script_id;
}

pub fn scriptMatchesBreakpoint(script: Script, bp: anytype, resolve_fn: anytype) bool {
    if (!scriptIdMatches(bp, script.id)) return false;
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

fn pipeIsEscaped(pattern: []const u8, i: usize) bool {
    var slashes: usize = 0;
    var j = i;
    while (j > 0 and pattern[j - 1] == '\\') {
        slashes += 1;
        j -= 1;
    }
    return slashes % 2 == 1;
}

const max_regex_pattern_len: usize = 4096;
const max_regex_depth: usize = 128;
const max_regex_steps: usize = 10_000;

pub fn regexSearch(pattern: []const u8, text: []const u8) bool {
    if (pattern.len > max_regex_pattern_len) return false;
    var steps_left: usize = max_regex_steps;
    var start: usize = 0;
    var i: usize = 0;
    while (i <= pattern.len) : (i += 1) {
        const split = i == pattern.len or (pattern[i] == '|' and !pipeIsEscaped(pattern, i));
        if (!split) continue;
        if (matchAlt(pattern[start..i], text, &steps_left)) return true;
        if (steps_left == 0) return false;
        start = i + 1;
    }
    return false;
}

fn matchAlt(pat: []const u8, text: []const u8, steps_left: *usize) bool {
    if (pat.len > 0 and pat[0] == '^') return matchHere(pat[1..], text, 0, steps_left);
    var i: usize = 0;
    while (true) : (i += 1) {
        if (steps_left.* == 0) return false;
        if (matchHere(pat, text[i..], 0, steps_left)) return true;
        if (i == text.len) return false;
    }
}

fn matchHere(pattern: []const u8, input: []const u8, depth: usize, steps_left: *usize) bool {
    if (depth >= max_regex_depth) return false;
    var pat = pattern;
    var text = input;
    while (true) {
        if (steps_left.* == 0) return false;
        steps_left.* -= 1;
        if (pat.len == 0) return true;
        if (pat[0] == '$' and pat.len == 1) return text.len == 0;
        const atom = nextAtom(pat) orelse return false;
        if (atom.rest.len > 0 and atom.rest[0] == '*') return matchStar(atom, atom.rest[1..], text, depth + 1, steps_left);
        if (atom.rest.len > 0 and atom.rest[0] == '+') {
            if (!atomMatches(atom, text)) return false;
            return matchStar(atom, atom.rest[1..], text[1..], depth + 1, steps_left);
        }
        if (atom.rest.len > 0 and atom.rest[0] == '?') {
            if (matchHere(atom.rest[1..], text, depth + 1, steps_left)) return true;
            if (!atomMatches(atom, text)) return false;
            pat = atom.rest[1..];
            text = text[1..];
            continue;
        }
        if (!atomMatches(atom, text)) return false;
        pat = atom.rest;
        text = text[1..];
    }
}

fn matchStar(atom: Atom, rest: []const u8, text: []const u8, depth: usize, steps_left: *usize) bool {
    var t = text;
    while (true) {
        if (steps_left.* == 0) return false;
        if (matchHere(rest, t, depth, steps_left)) return true;
        if (steps_left.* == 0) return false;
        if (!atomMatches(atom, t)) return false;
        t = t[1..];
    }
}

pub fn refreshResolvedBreakpoints(
    breakpoints_active: bool,
    breakpoints: anytype,
    scripts: []const Script,
    next_script_id: u32,
    has_pre_collector_bytecode: bool,
    resolve_fn: anytype,
    out_bp_mask: *[4]u64,
    out_ret_mask: *[4]u64,
) struct { total_resolved: u32, has_unbound_fallback: bool } {
    var total_resolved: u32 = 0;
    var bp_masks = [_]u64{ 0, 0, 0, 0 };
    var ret_masks = [_]u64{ 0, 0, 0, 0 };
    var has_unbound = false;

    for (scripts) |script| {
        if (script.id < 256) {
            const word_idx = script.id / 64;
            const bit_idx: u6 = @intCast(script.id % 64);
            ret_masks[word_idx] |= (@as(u64, 1) << bit_idx);
        }
    }

    if (breakpoints_active and breakpoints.len > 0) {
        const has_evictions = next_script_id > 1 and (next_script_id - 1) > scripts.len;
        const potential_unretained = scripts.len == 0 or has_evictions or has_pre_collector_bytecode;

        var has_unrepresentable_bp = false;
        for (breakpoints) |bp| {
            var matched_retained = false;
            for (scripts) |script| {
                if (scriptMatchesBreakpoint(script, bp, resolve_fn)) {
                    matched_retained = true;
                    if (script.id < 256) {
                        const word_idx = script.id / 64;
                        const bit_idx: u6 = @intCast(script.id % 64);
                        bp_masks[word_idx] |= (@as(u64, 1) << bit_idx);
                    } else {
                        // Matching scripts whose IDs exceed the 256-bit mask cannot be tracked in the bitmask, requiring fallback routing.
                        has_unrepresentable_bp = true;
                    }
                }
            }
            if (matched_retained or potential_unretained) {
                total_resolved += 1;
            }
        }
        // Fallback is required when pre-collector bytecode or journal evictions may leave live functions outside the retained inventory, or when matching scripts exceed the 256-bit mask.
        has_unbound = (potential_unretained and total_resolved > 0) or has_unrepresentable_bp;
    }

    out_bp_mask.* = bp_masks;
    out_ret_mask.* = ret_masks;
    return .{ .total_resolved = total_resolved, .has_unbound_fallback = has_unbound };
}

pub inline fn scriptHasWordBreakpoint(
    resolved_count: u32,
    has_unbound_fallback: bool,
    bp_word: u64,
    ret_word: u64,
    script_id: u32,
) bool {
    if (resolved_count == 0) return false;
    if (script_id < 256) {
        const bit_idx: u6 = @intCast(script_id % 64);
        const bit = @as(u64, 1) << bit_idx;
        // Retained scripts have definitive breakpoint membership and ignore unbound fallbacks.
        if ((ret_word & bit) != 0) {
            return (bp_word & bit) != 0;
        }
    }
    return has_unbound_fallback;
}

pub fn scriptHasBreakpoint(
    resolved_count: u32,
    has_unbound_fallback: bool,
    bp_masks: [4]u64,
    ret_masks: [4]u64,
    script_id: u32,
) bool {
    if (resolved_count == 0) return false;
    if (script_id < 256) {
        const word_idx = script_id / 64;
        return scriptHasWordBreakpoint(resolved_count, has_unbound_fallback, bp_masks[word_idx], ret_masks[word_idx], script_id);
    }
    return has_unbound_fallback;
}

test "debugger_gate: pending breakpoint on unmatched url does not trigger location work" {
    var out_bp_mask: [4]u64 = undefined;
    var out_ret_mask: [4]u64 = undefined;
    const bp = [_]Breakpoint{.{ .id = 1, .line = 10, .column = 0, .url = "unmatched.js", .condition = "" }};
    const scripts = [_]Script{};
    const res = refreshResolvedBreakpoints(true, &bp, &scripts, 1, false, struct {
        fn resolve(_: Script, _: anytype) ?struct { line: i32, column: i32 } {
            return null;
        }
    }.resolve, &out_bp_mask, &out_ret_mask);
    try std.testing.expect(res.has_unbound_fallback);
}

test "debugger_gate: script bitmask correctly isolates unrelated script IDs" {
    const bp_masks = [_]u64{ 1 << 2, 0, 0, 0 };
    const ret_masks = [_]u64{ (1 << 1) | (1 << 2), 0, 0, 0 };
    try std.testing.expect(!scriptHasBreakpoint(1, true, bp_masks, ret_masks, 1));
    try std.testing.expect(scriptHasBreakpoint(1, false, bp_masks, ret_masks, 2));
    try std.testing.expect(scriptHasBreakpoint(1, true, bp_masks, ret_masks, 0));
}

test "debugger_gate: matched breakpoints tighten and clear unbound fallback" {
    var out_bp_mask: [4]u64 = undefined;
    var out_ret_mask: [4]u64 = undefined;
    const bp = [_]Breakpoint{.{ .id = 1, .line = 10, .column = 0, .url = "matched.js", .condition = "" }};
    var url_buf = "matched.js".*;
    var src_buf = "x".*;
    const scripts = [_]Script{.{
        .id = 1,
        .url = &url_buf,
        .source = &src_buf,
        .end_line = 1,
        .end_column = 1,
        .hash = undefined,
        .source_map_url = &.{},
        .break_locations_collected = true,
        .break_locations_truncated = false,
    }};
    const res = refreshResolvedBreakpoints(true, &bp, &scripts, 2, false, struct {
        fn resolve(_: Script, _: anytype) ?struct { line: i32, column: i32 } {
            return .{ .line = 10, .column = 0 };
        }
    }.resolve, &out_bp_mask, &out_ret_mask);
    try std.testing.expect(!res.has_unbound_fallback);
    try std.testing.expectEqual(@as(u32, 1), res.total_resolved);
}

test "debugger_gate: matched breakpoints preserve unbound fallback when pre-collector bytecode exists" {
    var out_bp_mask: [4]u64 = undefined;
    var out_ret_mask: [4]u64 = undefined;
    const bp = [_]Breakpoint{.{ .id = 1, .line = 10, .column = 0, .url = "matched.js", .condition = "" }};
    var url_buf1 = "matched.js".*;
    var src_buf1 = "x".*;
    var url_buf2 = "clean.js".*;
    var src_buf2 = "y".*;
    const scripts = [_]Script{
        .{
            .id = 1,
            .url = &url_buf1,
            .source = &src_buf1,
            .end_line = 1,
            .end_column = 1,
            .hash = undefined,
            .source_map_url = &.{},
            .break_locations_collected = true,
            .break_locations_truncated = false,
        },
        .{
            .id = 2,
            .url = &url_buf2,
            .source = &src_buf2,
            .end_line = 1,
            .end_column = 1,
            .hash = undefined,
            .source_map_url = &.{},
            .break_locations_collected = true,
            .break_locations_truncated = false,
        },
    };
    const res = refreshResolvedBreakpoints(true, &bp, &scripts, 3, true, struct {
        fn resolve(s: Script, _: anytype) ?struct { line: i32, column: i32 } {
            if (std.mem.eql(u8, s.url, "matched.js")) return .{ .line = 10, .column = 0 };
            return null;
        }
    }.resolve, &out_bp_mask, &out_ret_mask);
    try std.testing.expect(res.has_unbound_fallback);
    try std.testing.expectEqual(@as(u32, 1), res.total_resolved);
    // Known clean script with retained metadata filters through the bitmask and does not trigger location work.
    try std.testing.expect(!scriptHasBreakpoint(res.total_resolved, res.has_unbound_fallback, out_bp_mask, out_ret_mask, 2));
    // Old untagged function with tag 0 routes to fallback.
    try std.testing.expect(scriptHasBreakpoint(res.total_resolved, res.has_unbound_fallback, out_bp_mask, out_ret_mask, 0));
}

test "debugger_gate: script IDs above 255 retain unbound fallback for matching breakpoints" {
    var out_bp_mask: [4]u64 = undefined;
    var out_ret_mask: [4]u64 = undefined;
    const bp = [_]Breakpoint{.{ .id = 1, .line = 10, .column = 0, .url = "high-id.js", .condition = "" }};
    var url_buf = "high-id.js".*;
    var src_buf = "x".*;
    const scripts = [_]Script{.{
        .id = 300,
        .url = &url_buf,
        .source = &src_buf,
        .end_line = 1,
        .end_column = 1,
        .hash = undefined,
        .source_map_url = &.{},
        .break_locations_collected = true,
        .break_locations_truncated = false,
    }};
    const res = refreshResolvedBreakpoints(true, &bp, &scripts, 301, false, struct {
        fn resolve(_: Script, _: anytype) ?struct { line: i32, column: i32 } {
            return .{ .line = 10, .column = 0 };
        }
    }.resolve, &out_bp_mask, &out_ret_mask);
    try std.testing.expect(res.has_unbound_fallback);
    try std.testing.expectEqual(@as(u32, 1), res.total_resolved);
    try std.testing.expect(scriptHasBreakpoint(res.total_resolved, res.has_unbound_fallback, out_bp_mask, out_ret_mask, 300));
}

test "debugger_gate: urlRegex alternation respects backslash parity before pipe" {
    // CDP urlRegex follows JavaScript: a '|' is an alternation only when the number of immediately preceding backslashes is even.
    try std.testing.expect(regexSearch("\\|", "|"));
    try std.testing.expect(!regexSearch("\\|", "x"));
    try std.testing.expect(regexSearch("\\\\|", "\\"));
    try std.testing.expect(regexSearch("\\\\|", "zzz"));
    try std.testing.expect(regexSearch("a\\\\|b", "b"));
    try std.testing.expect(regexSearch("a\\\\|b", "a\\"));
    try std.testing.expect(!regexSearch("a\\\\|b", "zzz"));
    try std.testing.expect(regexSearch("\\\\\\|", "\\|"));
    try std.testing.expect(!regexSearch("\\\\\\|", "|"));
}

test "debugger_gate: regex matches long linear patterns and stays bounded" {
    const linear: [300]u8 = @splat('a');
    try std.testing.expect(regexSearch("^" ++ linear ++ "$", &linear));
    try std.testing.expect(regexSearch(".*" ++ linear ++ "$", "prefix" ++ linear));
    try std.testing.expect(!regexSearch("^" ++ linear ++ "$", linear[0..299]));

    var quantified: [600]u8 = undefined;
    for (0..300) |i| {
        quantified[i * 2] = 'a';
        quantified[i * 2 + 1] = '*';
    }
    var path: [602]u8 = undefined;
    path[0] = '^';
    @memcpy(path[1..601], &quantified);
    path[601] = 'b';
    try std.testing.expect(!regexSearch(&path, &linear));
}
