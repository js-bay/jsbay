//! Allocation-free JSON top-level field scanners and encoded deferred breakpoint-id table helpers.

const std = @import("std");
const types = @import("cdp_types.zig");

const Allocator = std.mem.Allocator;

fn appendDeferredBreakpointId(allocator: Allocator, encoded: *std.ArrayListUnmanaged(u8), value: std.json.Value) !void {
    if (value != .string) return;
    try encoded.appendSlice(allocator, value.string);
    try encoded.append(allocator, 0);
}

pub fn encodeDeferredBreakpointIds(allocator: Allocator, params: std.json.ObjectMap, is_resolution: bool) ![]u8 {
    var encoded: std.ArrayListUnmanaged(u8) = .empty;
    errdefer encoded.deinit(allocator);
    if (is_resolution) {
        if (params.get("breakpointId")) |id| try appendDeferredBreakpointId(allocator, &encoded, id);
    } else {
        if (params.get("data")) |data| {
            if (data == .object) if (data.object.get("breakpointId")) |id| try appendDeferredBreakpointId(allocator, &encoded, id);
        }
        if (params.get("hitBreakpoints")) |hits| {
            if (hits == .array) for (hits.array.items) |id| try appendDeferredBreakpointId(allocator, &encoded, id);
        }
    }
    return encoded.toOwnedSlice(allocator);
}

pub fn deferredEventHasBreakpointId(encoded: []const u8, id: []const u8) bool {
    var start: usize = 0;
    while (start < encoded.len) {
        const end = std.mem.indexOfScalarPos(u8, encoded, start, 0) orelse encoded.len;
        if (std.mem.eql(u8, encoded[start..end], id)) return true;
        if (end == encoded.len) break;
        start = end + 1;
    }
    return false;
}

pub fn deferredMappingForBreakpointId(encoded: []const u8, id: []const u8) ?[]const u8 {
    var index: usize = 0;
    while (index < encoded.len) {
        const alias_end = std.mem.indexOfScalarPos(u8, encoded, index, 0) orelse return null;
        const canonical_start = alias_end + 1;
        const canonical_end = std.mem.indexOfScalarPos(u8, encoded, canonical_start, 0) orelse return null;
        if (std.mem.eql(u8, encoded[index..alias_end], id)) return encoded[canonical_start..canonical_end];
        index = canonical_end + 1;
    }
    return null;
}

pub fn deferredEventHasUnmappedBreakpointId(event: types.DeferredBreakpointEvent) bool {
    if (event.breakpoint_ids.len == 0) return true;
    var start: usize = 0;
    while (start < event.breakpoint_ids.len) {
        const end = std.mem.indexOfScalarPos(u8, event.breakpoint_ids, start, 0) orelse event.breakpoint_ids.len;
        if (deferredMappingForBreakpointId(event.breakpoint_mappings, event.breakpoint_ids[start..end]) == null) return true;
        if (end == event.breakpoint_ids.len) break;
        start = end + 1;
    }
    return false;
}

pub fn looksLikePausedEvent(data: []const u8) bool {
    var index: usize = 0;
    skipJsonWhitespace(data, &index);
    if (index >= data.len or data[index] != '{') return false;
    index += 1;
    skipJsonWhitespace(data, &index);
    var is_pause = false;
    while (index < data.len and data[index] != '}') {
        const key_start = index;
        const key_end = skipJsonString(data, index) orelse return false;
        index = key_end;
        skipJsonWhitespace(data, &index);
        if (index >= data.len or data[index] != ':') return false;
        index += 1;
        skipJsonWhitespace(data, &index);
        if (jsonStringEquals(data, key_start, key_end, "method")) {
            if (skipJsonString(data, index)) |value_end| {
                is_pause = jsonStringEquals(data, index, value_end, "Debugger.paused");
                index = value_end;
            } else {
                is_pause = false;
                if (!skipJsonValue(data, &index, 0)) return false;
            }
        } else if (!skipJsonValue(data, &index, 0)) {
            return false;
        }
        skipJsonWhitespace(data, &index);
        if (index < data.len and data[index] == ',') {
            index += 1;
            skipJsonWhitespace(data, &index);
            if (index >= data.len or data[index] == '}') return false;
        } else if (index < data.len and data[index] == '}') {
            break;
        } else return false;
    }
    if (index >= data.len or data[index] != '}') return false;
    index += 1;
    skipJsonWhitespace(data, &index);
    return index == data.len and is_pause;
}

/// Reads only a valid top-level integer relay id without allocating a parsed JSON tree.
pub fn topLevelRelayId(data: []const u8) ?u64 {
    var index: usize = 0;
    skipJsonWhitespace(data, &index);
    if (index >= data.len or data[index] != '{') return null;
    index += 1;
    skipJsonWhitespace(data, &index);
    var relay_id: ?u64 = null;
    var has_method = false;
    while (index < data.len and data[index] != '}') {
        const key_start = index;
        const key_end = skipJsonString(data, index) orelse return null;
        index = key_end;
        skipJsonWhitespace(data, &index);
        if (index >= data.len or data[index] != ':') return null;
        index += 1;
        skipJsonWhitespace(data, &index);
        const value_start = index;
        if (!skipJsonValue(data, &index, 0)) return null;
        if (jsonStringEquals(data, key_start, key_end, "id")) {
            if (relay_id != null) return null;
            relay_id = std.fmt.parseInt(u64, data[value_start..index], 10) catch return null;
        } else if (jsonStringEquals(data, key_start, key_end, "method")) {
            has_method = true;
        }
        skipJsonWhitespace(data, &index);
        if (index < data.len and data[index] == ',') {
            index += 1;
            skipJsonWhitespace(data, &index);
            if (index >= data.len or data[index] == '}') return null;
        } else if (index < data.len and data[index] == '}') {
            break;
        } else return null;
    }
    if (index >= data.len or data[index] != '}') return null;
    index += 1;
    skipJsonWhitespace(data, &index);
    if (index != data.len) return null;
    return if (has_method) null else relay_id;
}

fn jsonStringEquals(data: []const u8, start: usize, end: usize, expected: []const u8) bool {
    if (start >= end or data[start] != '"' or data[end - 1] != '"') return false;
    var index = start + 1;
    var output_index: usize = 0;
    while (index < end - 1) {
        var byte = data[index];
        if (byte == '\\') {
            index += 1;
            if (index >= end - 1) return false;
            byte = switch (data[index]) {
                '"' => '"',
                '\\' => '\\',
                '/' => '/',
                'b' => 8,
                'f' => 12,
                'n' => '\n',
                'r' => '\r',
                't' => '\t',
                'u' => blk: {
                    if (index + 4 >= end - 1) return false;
                    var codepoint: u16 = 0;
                    for (data[index + 1 .. index + 5]) |digit| {
                        const nibble: u16 = switch (digit) {
                            '0'...'9' => digit - '0',
                            'a'...'f' => digit - 'a' + 10,
                            'A'...'F' => digit - 'A' + 10,
                            else => return false,
                        };
                        codepoint = (codepoint << 4) | nibble;
                    }
                    if (codepoint > 0x7f) return false;
                    index += 4;
                    break :blk @intCast(codepoint);
                },
                else => return false,
            };
        } else if (byte >= 0x80) {
            return false;
        }
        if (output_index >= expected.len or expected[output_index] != byte) return false;
        output_index += 1;
        index += 1;
    }
    return output_index == expected.len;
}

fn skipJsonWhitespace(data: []const u8, index: *usize) void {
    while (index.* < data.len and (data[index.*] == ' ' or data[index.*] == '\n' or data[index.*] == '\r' or data[index.*] == '\t')) : (index.* += 1) {}
}

fn skipJsonString(data: []const u8, start: usize) ?usize {
    if (start >= data.len or data[start] != '"') return null;
    var index = start + 1;
    while (index < data.len) : (index += 1) {
        if (data[index] == '\\') {
            index += 1;
            if (index >= data.len) return null;
            switch (data[index]) {
                '"', '\\', '/', 'b', 'f', 'n', 'r', 't' => {},
                'u' => {
                    if (index + 4 >= data.len) return null;
                    for (data[index + 1 .. index + 5]) |digit| if (!isHexDigit(digit)) return null;
                    index += 4;
                },
                else => return null,
            }
        } else if (data[index] == '"') return index + 1 else if (data[index] < 0x20) return null;
    }
    return null;
}

fn isHexDigit(digit: u8) bool {
    return (digit >= '0' and digit <= '9') or (digit >= 'a' and digit <= 'f') or (digit >= 'A' and digit <= 'F');
}

fn skipJsonValue(data: []const u8, index: *usize, depth: usize) bool {
    if (depth > 128 or index.* >= data.len) return false;
    switch (data[index.*]) {
        '"' => {
            index.* = skipJsonString(data, index.*) orelse return false;
            return true;
        },
        '{' => {
            index.* += 1;
            skipJsonWhitespace(data, index);
            if (index.* < data.len and data[index.*] == '}') {
                index.* += 1;
                return true;
            }
            while (index.* < data.len and data[index.*] != '}') {
                index.* = skipJsonString(data, index.*) orelse return false;
                skipJsonWhitespace(data, index);
                if (index.* >= data.len or data[index.*] != ':') return false;
                index.* += 1;
                skipJsonWhitespace(data, index);
                if (!skipJsonValue(data, index, depth + 1)) return false;
                skipJsonWhitespace(data, index);
                if (index.* < data.len and data[index.*] == ',') {
                    index.* += 1;
                    skipJsonWhitespace(data, index);
                    if (index.* >= data.len or data[index.*] == '}') return false;
                } else break;
            }
            if (index.* >= data.len or data[index.*] != '}') return false;
            index.* += 1;
            return true;
        },
        '[' => {
            index.* += 1;
            skipJsonWhitespace(data, index);
            if (index.* < data.len and data[index.*] == ']') {
                index.* += 1;
                return true;
            }
            while (index.* < data.len and data[index.*] != ']') {
                if (!skipJsonValue(data, index, depth + 1)) return false;
                skipJsonWhitespace(data, index);
                if (index.* < data.len and data[index.*] == ',') {
                    index.* += 1;
                    skipJsonWhitespace(data, index);
                    if (index.* >= data.len or data[index.*] == ']') return false;
                } else break;
            }
            if (index.* >= data.len or data[index.*] != ']') return false;
            index.* += 1;
            return true;
        },
        else => {
            const start = index.*;
            if (std.mem.startsWith(u8, data[start..], "true")) {
                index.* += 4;
                return true;
            }
            if (std.mem.startsWith(u8, data[start..], "false")) {
                index.* += 5;
                return true;
            }
            if (std.mem.startsWith(u8, data[start..], "null")) {
                index.* += 4;
                return true;
            }
            if (data[index.*] == '-') index.* += 1;
            if (index.* >= data.len) return false;
            if (data[index.*] == '0') {
                index.* += 1;
            } else if (data[index.*] >= '1' and data[index.*] <= '9') {
                while (index.* < data.len and data[index.*] >= '0' and data[index.*] <= '9') : (index.* += 1) {}
            } else return false;
            if (index.* < data.len and data[index.*] == '.') {
                index.* += 1;
                const fraction_start = index.*;
                while (index.* < data.len and data[index.*] >= '0' and data[index.*] <= '9') : (index.* += 1) {}
                if (index.* == fraction_start) return false;
            }
            if (index.* < data.len and (data[index.*] == 'e' or data[index.*] == 'E')) {
                index.* += 1;
                if (index.* < data.len and (data[index.*] == '+' or data[index.*] == '-')) index.* += 1;
                const exponent_start = index.*;
                while (index.* < data.len and data[index.*] >= '0' and data[index.*] <= '9') : (index.* += 1) {}
                if (index.* == exponent_start) return false;
            }
            return index.* > start;
        },
    }
}
