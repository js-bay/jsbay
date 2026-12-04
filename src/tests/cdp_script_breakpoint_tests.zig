//! CDP tests for Debugger.setBreakpoint, Debugger.searchInContent, and Debugger.continueToLocation.

const std = @import("std");
const testing = std.testing;
const backend = @import("../backend.zig");
const reference = @import("cdp_reference_tests.zig");

const EvalBox = reference.EvalBox;
const openSession = reference.openSession;
const idMarker = reference.idMarker;
const stepProtocolMessage = reference.stepProtocolMessage;
const enableDebugger = reference.enableDebugger;
const setBreakpoint = reference.setBreakpoint;
const pauseOn = reference.pauseOn;
const resumeSession = reference.resumeSession;

test "cdp: Debugger.setBreakpoint binds a breakpoint to one scriptId" {
    if (comptime !backend.supportsDebugger(backend.active_backend)) return;
    const alloc = testing.allocator;
    var session = try openSession(alloc, "cdp-set-breakpoint");
    defer session.deinit();
    try enableDebugger(&session);

    var first = EvalBox{ .id = session.id, .script = "function fromFirst() { var a = 1; globalThis.hitFirst = a }\n", .filename = "dup.js" };
    defer first.deinit();
    try session.spawn(&first);
    session.joinEval();
    try testing.expect(first.ok);
    try session.expect(try session.wait("\"url\":\"dup.js\"", 40));

    const script_at = std.mem.indexOf(u8, session.got.items, "\"url\":\"dup.js\"") orelse return error.TestUnexpectedResult;
    const region_start = if (script_at > 80) script_at - 80 else 0;
    const region = session.got.items[region_start..@min(session.got.items.len, script_at + 180)];
    const sid_at = std.mem.indexOf(u8, region, "\"scriptId\":\"") orelse return error.TestUnexpectedResult;
    const sid_start = sid_at + "\"scriptId\":\"".len;
    const sid_end = std.mem.indexOfScalar(u8, region[sid_start..], '"') orelse return error.TestUnexpectedResult;
    const script_id = region[sid_start .. sid_start + sid_end];

    const params = try std.fmt.allocPrint(alloc, "{{\"location\":{{\"scriptId\":\"{s}\",\"lineNumber\":0}}}}", .{script_id});
    defer alloc.free(params);
    const mark = session.got.items.len;
    const id = try session.command("Debugger.setBreakpoint", params);
    const marker = try idMarker(alloc, id);
    defer alloc.free(marker);
    try session.expect(try session.waitFrom(mark, marker, 40));
    const response = session.got.items[mark..];
    try testing.expect(std.mem.indexOf(u8, response, "Method not found") == null);
    try testing.expect(std.mem.indexOf(u8, response, "\"breakpointId\"") != null);
    try testing.expect(std.mem.indexOf(u8, response, "\"actualLocation\"") != null);
    try testing.expect(std.mem.indexOf(u8, response, "\"locations\"") == null);

    var second = EvalBox{ .id = session.id, .script = "function fromSecond() { var b = 2; globalThis.hitSecond = b }\n", .filename = "dup.js" };
    defer second.deinit();
    try session.spawn(&second);
    session.joinEval();
    try testing.expect(second.ok);

    var call_second = EvalBox{ .id = session.id, .script = "globalThis.hitSecond = 0; fromSecond(); globalThis.hitSecond", .filename = "caller.js" };
    defer call_second.deinit();
    const before_second = session.got.items.len;
    try session.spawn(&call_second);
    const paused_second = try session.waitFrom(before_second, "Debugger.paused", 20);
    session.joinEval();
    try testing.expect(!paused_second);
    try testing.expectEqualStrings("2", call_second.result);

    var call_first = EvalBox{ .id = session.id, .script = "globalThis.hitFirst = 0; fromFirst(); globalThis.hitFirst", .filename = "caller.js" };
    defer call_first.deinit();
    _ = try pauseOn(&session, &call_first);
    try resumeSession(&session);
    try testing.expectEqualStrings("1", call_first.result);
}

test "cdp: Debugger.searchInContent finds matching lines in one scriptId" {
    if (comptime !backend.supportsDebugger(backend.active_backend)) return;
    const alloc = testing.allocator;
    var session = try openSession(alloc, "cdp-search-in-content");
    defer session.deinit();
    try enableDebugger(&session);

    var loaded = EvalBox{
        .id = session.id,
        .script = "const Alpha = 1;\nconst beta = 2;\nconst ALPHA = 3;\nconst AlphaAgain = Alpha;\nconst Éclair = 5;\n",
        .filename = "search-target.js",
    };
    defer loaded.deinit();
    try session.spawn(&loaded);
    session.joinEval();
    try testing.expect(loaded.ok);
    try session.expect(try session.wait("\"url\":\"search-target.js\"", 40));

    const script_at = std.mem.indexOf(u8, session.got.items, "\"url\":\"search-target.js\"") orelse return error.TestUnexpectedResult;
    const region_start = if (script_at > 80) script_at - 80 else 0;
    const region = session.got.items[region_start..@min(session.got.items.len, script_at + 220)];
    const sid_at = std.mem.indexOf(u8, region, "\"scriptId\":\"") orelse return error.TestUnexpectedResult;
    const sid_start = sid_at + "\"scriptId\":\"".len;
    const sid_end = std.mem.indexOfScalar(u8, region[sid_start..], '"') orelse return error.TestUnexpectedResult;
    const script_id = try alloc.dupe(u8, region[sid_start .. sid_start + sid_end]);
    defer alloc.free(script_id);

    const insensitive_params = try std.fmt.allocPrint(alloc, "{{\"scriptId\":\"{s}\",\"query\":\"alpha\"}}", .{script_id});
    defer alloc.free(insensitive_params);
    const insensitive_mark = session.got.items.len;
    const insensitive_id = try session.command("Debugger.searchInContent", insensitive_params);
    try session.expect(try session.waitResponseId(insensitive_mark, insensitive_id, 40));
    const insensitive = try stepProtocolMessage(&session, insensitive_mark, insensitive_id, null);
    defer insensitive.deinit();
    try testing.expect(insensitive.value.object.get("error") == null);
    const insensitive_result = insensitive.value.object.get("result") orelse return error.MissingResult;
    const insensitive_matches = insensitive_result.object.get("result") orelse return error.MissingResult;
    try testing.expect(insensitive_matches == .array);
    try testing.expectEqual(@as(usize, 3), insensitive_matches.array.items.len);
    try expectSearchMatch(insensitive_matches.array.items[0], 0, "const Alpha = 1;");
    try expectSearchMatch(insensitive_matches.array.items[1], 2, "const ALPHA = 3;");
    try expectSearchMatch(insensitive_matches.array.items[2], 3, "const AlphaAgain = Alpha;");

    const sensitive_params = try std.fmt.allocPrint(alloc, "{{\"scriptId\":\"{s}\",\"query\":\"Alpha\",\"caseSensitive\":true}}", .{script_id});
    defer alloc.free(sensitive_params);
    const sensitive_mark = session.got.items.len;
    const sensitive_id = try session.command("Debugger.searchInContent", sensitive_params);
    try session.expect(try session.waitResponseId(sensitive_mark, sensitive_id, 40));
    const sensitive = try stepProtocolMessage(&session, sensitive_mark, sensitive_id, null);
    defer sensitive.deinit();
    try testing.expect(sensitive.value.object.get("error") == null);
    const sensitive_result = sensitive.value.object.get("result") orelse return error.MissingResult;
    const sensitive_matches = sensitive_result.object.get("result") orelse return error.MissingResult;
    try testing.expect(sensitive_matches == .array);
    try testing.expectEqual(@as(usize, 2), sensitive_matches.array.items.len);
    try expectSearchMatch(sensitive_matches.array.items[0], 0, "const Alpha = 1;");
    try expectSearchMatch(sensitive_matches.array.items[1], 3, "const AlphaAgain = Alpha;");

    const unicode_params = try std.fmt.allocPrint(alloc, "{{\"scriptId\":\"{s}\",\"query\":\"éclair\"}}", .{script_id});
    defer alloc.free(unicode_params);
    const unicode_mark = session.got.items.len;
    const unicode_id = try session.command("Debugger.searchInContent", unicode_params);
    try session.expect(try session.waitResponseId(unicode_mark, unicode_id, 40));
    const unicode = try stepProtocolMessage(&session, unicode_mark, unicode_id, null);
    defer unicode.deinit();
    try testing.expect(unicode.value.object.get("error") == null);
    const unicode_result = unicode.value.object.get("result") orelse return error.MissingResult;
    const unicode_matches = unicode_result.object.get("result") orelse return error.MissingResult;
    try testing.expect(unicode_matches == .array);
    try testing.expectEqual(@as(usize, 1), unicode_matches.array.items.len);
    try expectSearchMatch(unicode_matches.array.items[0], 4, "const Éclair = 5;");
}

fn expectSearchMatch(match: std.json.Value, line_number: i64, line_content: []const u8) !void {
    try testing.expect(match == .object);
    const line = match.object.get("lineNumber") orelse return error.MissingLineNumber;
    try testing.expect(line == .integer and line.integer == line_number);
    const content = match.object.get("lineContent") orelse return error.MissingLineContent;
    try testing.expect(content == .string);
    try testing.expectEqualStrings(line_content, content.string);
}

test "cdp: Debugger.continueToLocation pauses at the target line once" {
    if (comptime !backend.supportsDebugger(backend.active_backend)) return;
    const alloc = testing.allocator;
    var session = try openSession(alloc, "cdp-continue-to-location");
    defer session.deinit();
    try enableDebugger(&session);
    try setBreakpoint(&session, "continue-to.js", 6);

    var box = EvalBox{
        .id = session.id,
        .script = "function work() {\n  var a = 1;\n  var b = 2;\n  var c = 3;\n  return a + b + c;\n}\nwork();\n",
        .filename = "continue-to.js",
    };
    defer box.deinit();
    const first_pause = try pauseOn(&session, &box);
    const first = try stepProtocolMessage(&session, first_pause, null, "Debugger.paused");
    defer first.deinit();
    const first_line = try pausedTopLine(first.value);
    try testing.expectEqual(@as(i64, 6), first_line);
    const script_id = try pausedTopScriptId(alloc, first.value);
    defer alloc.free(script_id);

    const params = try std.fmt.allocPrint(alloc, "{{\"location\":{{\"scriptId\":\"{s}\",\"lineNumber\":4}}}}", .{script_id});
    defer alloc.free(params);
    const mark = session.got.items.len;
    const id = try session.command("Debugger.continueToLocation", params);
    try session.expect(try session.waitResponseId(mark, id, 40));
    const reply = try stepProtocolMessage(&session, mark, id, null);
    defer reply.deinit();
    try testing.expect(reply.value.object.get("error") == null);
    try session.expect(try session.waitFrom(mark, "Debugger.paused", 80));
    const second = try stepProtocolMessage(&session, mark, null, "Debugger.paused");
    defer second.deinit();
    const second_line = try pausedTopLine(second.value);
    try testing.expectEqual(@as(i64, 4), second_line);

    try resumeSession(&session);
    try testing.expect(box.ok);
    try testing.expectEqualStrings("6", box.result);

    var again = EvalBox{
        .id = session.id,
        .script = "function work() {\n  var a = 1;\n  var b = 2;\n  var c = 3;\n  return a + b + c;\n}\nwork();\n",
        .filename = "continue-to.js",
    };
    defer again.deinit();
    const again_pause = try pauseOn(&session, &again);
    const again_event = try stepProtocolMessage(&session, again_pause, null, "Debugger.paused");
    defer again_event.deinit();
    try testing.expectEqual(@as(i64, 6), try pausedTopLine(again_event.value));
    const after_resume = session.got.items.len;
    _ = try session.command("Debugger.resume", "");
    try session.expect(try session.waitFrom(after_resume, "Debugger.resumed", 40));
    const later_pause = try session.waitFrom(after_resume, "Debugger.paused", 15);
    session.joinEval();
    try testing.expect(!later_pause);
    try testing.expectEqualStrings("6", again.result);
}

fn pausedTopFrameObject(message: std.json.Value) !std.json.Value {
    const params = message.object.get("params") orelse return error.MissingParams;
    const frames = params.object.get("callFrames") orelse return error.MissingFrames;
    if (frames != .array or frames.array.items.len == 0) return error.MissingFrames;
    return frames.array.items[0];
}

fn pausedTopLine(message: std.json.Value) !i64 {
    const frame = try pausedTopFrameObject(message);
    const location = frame.object.get("location") orelse return error.MissingLocation;
    const line = location.object.get("lineNumber") orelse return error.MissingLineNumber;
    if (line != .integer) return error.MissingLineNumber;
    return line.integer;
}

fn pausedTopScriptId(alloc: std.mem.Allocator, message: std.json.Value) ![]u8 {
    const frame = try pausedTopFrameObject(message);
    const location = frame.object.get("location") orelse return error.MissingLocation;
    const script = location.object.get("scriptId") orelse return error.MissingScriptId;
    if (script != .string) return error.MissingScriptId;
    return alloc.dupe(u8, script.string);
}
