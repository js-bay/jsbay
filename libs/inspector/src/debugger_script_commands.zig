//! Debugger.setBreakpoint, Debugger.searchInContent, and Debugger.continueToLocation request handlers.

const unicode_case = @import("unicode_case.zig");

pub fn Module(comptime Host: type) type {
    return struct {
        const std = @import("std");
        const backend = Host.backend;
        const debugger_mod = Host.debugger;
        const json_writer = @import("json_writer.zig").Module(Host);
        const state_mod = @import("state.zig").Module(Host);
        const transport_mod = @import("transport.zig");

        const InspectorState = state_mod.InspectorState;

        pub const LocationParams = struct {
            script_id: u32,
            line: i32,
            column: i32,
        };

        pub fn handles(method: []const u8) bool {
            return std.mem.eql(u8, method, "Debugger.setBreakpoint") or
                std.mem.eql(u8, method, "Debugger.searchInContent") or
                std.mem.eql(u8, method, "Debugger.continueToLocation");
        }

        pub fn handle(
            state: *InspectorState,
            session_id: transport_mod.SessionId,
            request_id: i64,
            method: []const u8,
            root: std.json.Value,
        ) void {
            if (std.mem.eql(u8, method, "Debugger.setBreakpoint")) {
                handleSetBreakpoint(state, session_id, request_id, root);
            } else if (std.mem.eql(u8, method, "Debugger.searchInContent")) {
                handleSearchInContent(state, session_id, request_id, root);
            } else {
                handleContinueToLocation(state, session_id, request_id, root);
            }
        }

        pub fn objectParams(root: std.json.Value) ?std.json.ObjectMap {
            if (root != .object) return null;
            const params = root.object.get("params") orelse return null;
            if (params != .object) return null;
            return params.object;
        }

        pub fn stringField(object: std.json.ObjectMap, name: []const u8) ?[]const u8 {
            const value = object.get(name) orelse return null;
            if (value != .string) return null;
            return value.string;
        }

        pub fn boolField(object: std.json.ObjectMap, name: []const u8) ?bool {
            const value = object.get(name) orelse return null;
            if (value != .bool) return null;
            return value.bool;
        }

        pub fn nonnegativeI32Field(object: std.json.ObjectMap, name: []const u8) ?i32 {
            const value = object.get(name) orelse return null;
            const raw: i64 = switch (value) {
                .integer => |n| n,
                .float => |f| if (std.math.isFinite(f) and @floor(f) == f and f >= 0.0 and f <= @as(f64, @floatFromInt(std.math.maxInt(i32))))
                    @intFromFloat(f)
                else
                    return null,
                else => return null,
            };
            if (raw < 0 or raw > std.math.maxInt(i32)) return null;
            return @intCast(raw);
        }

        pub fn locationParams(params: std.json.ObjectMap, name: []const u8) ?LocationParams {
            const value = params.get(name) orelse return null;
            if (value != .object) return null;
            const object = value.object;
            const raw_script_id = stringField(object, "scriptId") orelse return null;
            const script_id = std.fmt.parseInt(u32, raw_script_id, 10) catch return null;
            const raw_line = nonnegativeI32Field(object, "lineNumber") orelse return null;
            const raw_column = if (object.get("columnNumber") != null)
                nonnegativeI32Field(object, "columnNumber") orelse return null
            else
                0;
            return .{ .script_id = script_id, .line = raw_line, .column = raw_column };
        }

        /// Converts a zero-based CDP line to the one-based line used by the debugger, rejecting values whose successor does not fit in i32.
        pub fn oneBasedLine(line0: i32) ?i32 {
            return std.math.add(i32, line0, 1) catch null;
        }

        fn prepareDebuggerConfiguration(state: *InspectorState, session_id: transport_mod.SessionId, request_id: i64) bool {
            if (comptime backend.supportsSourceJournal(backend.active_backend)) {
                if (!debugger_mod.prepare(state.instance_id)) {
                    json_writer.sendError(state, session_id, request_id, -32000, "Unable to prepare debugger configuration");
                    return false;
                }
            }
            return true;
        }

        fn sendResumed(state: *InspectorState) void {
            var sessions: std.ArrayList(transport_mod.SessionId) = .empty;
            defer sessions.deinit(state.allocator);
            state_mod.snapshotDebuggerSessions(state, &sessions);
            for (sessions.items) |session_id| {
                json_writer.sendDebuggerResumed(state, session_id);
            }
        }

        fn handleSetBreakpoint(state: *InspectorState, session_id: transport_mod.SessionId, request_id: i64, root: std.json.Value) void {
            const params = objectParams(root) orelse {
                json_writer.sendInvalidParams(state, session_id, request_id, "params");
                return;
            };
            const location = locationParams(params, "location") orelse {
                json_writer.sendInvalidParams(state, session_id, request_id, "location");
                return;
            };
            const line = oneBasedLine(location.line) orelse {
                json_writer.sendInvalidParams(state, session_id, request_id, "location.lineNumber");
                return;
            };
            const condition = stringField(params, "condition") orelse "";
            if (!prepareDebuggerConfiguration(state, session_id, request_id)) return;
            const installed = debugger_mod.setBreakpointForScript(state.instance_id, location.script_id, line, location.column, condition) catch |err| {
                switch (err) {
                    error.UnknownScript, error.InvalidLocation, error.UnresolvedLocation => json_writer.sendInvalidParams(state, session_id, request_id, "location"),
                    error.OutOfMemory => json_writer.sendError(state, session_id, request_id, -32000, "Out of memory while setting breakpoint"),
                    error.DebuggerUnavailable, error.NotPaused => json_writer.sendError(state, session_id, request_id, -32000, "Debugger is unavailable"),
                }
                return;
            };
            json_writer.sendSetBreakpointResult(state, session_id, request_id, installed.id, .{
                .script_id = installed.script_id,
                .line = installed.line,
                .column = installed.column,
            });
        }

        fn handleSearchInContent(state: *InspectorState, session_id: transport_mod.SessionId, request_id: i64, root: std.json.Value) void {
            const params = objectParams(root) orelse {
                json_writer.sendInvalidParams(state, session_id, request_id, "params");
                return;
            };
            const raw = stringField(params, "scriptId") orelse {
                json_writer.sendInvalidParams(state, session_id, request_id, "scriptId");
                return;
            };
            const query = stringField(params, "query") orelse {
                json_writer.sendInvalidParams(state, session_id, request_id, "query");
                return;
            };
            if (boolField(params, "isRegex") orelse false) {
                json_writer.sendError(state, session_id, request_id, -32000, "Debugger.searchInContent regex queries are not supported");
                return;
            }
            const case_sensitive = boolField(params, "caseSensitive") orelse false;
            const id = std.fmt.parseInt(u32, raw, 10) catch 0;
            const script = debugger_mod.scriptById(state.instance_id, id) orelse {
                json_writer.sendInvalidParams(state, session_id, request_id, "scriptId");
                return;
            };
            defer debugger_mod.freeScriptInfo(script);
            const matches = collectSearchMatches(state.allocator, script.source, query, case_sensitive) catch {
                json_writer.sendError(state, session_id, request_id, -32000, "out of memory while searching script content");
                return;
            };
            defer state.allocator.free(matches);
            json_writer.sendSearchInContentResult(state, session_id, request_id, matches);
        }

        fn handleContinueToLocation(state: *InspectorState, session_id: transport_mod.SessionId, request_id: i64, root: std.json.Value) void {
            const params = objectParams(root) orelse {
                json_writer.sendInvalidParams(state, session_id, request_id, "params");
                return;
            };
            const location = locationParams(params, "location") orelse {
                json_writer.sendInvalidParams(state, session_id, request_id, "location");
                return;
            };
            const line = oneBasedLine(location.line) orelse {
                json_writer.sendInvalidParams(state, session_id, request_id, "location.lineNumber");
                return;
            };
            if (stringField(params, "targetCallFrames")) |target| {
                if (!std.mem.eql(u8, target, "any")) {
                    json_writer.sendError(state, session_id, request_id, -32000, "Debugger.continueToLocation targetCallFrames current is not supported");
                    return;
                }
            }
            if (!debugger_mod.isPaused(state.instance_id)) {
                json_writer.sendError(state, session_id, request_id, -32000, "Can only perform operation while paused");
                return;
            }
            if (!prepareDebuggerConfiguration(state, session_id, request_id)) return;
            debugger_mod.continueToLocation(state.instance_id, location.script_id, line, location.column) catch |err| {
                switch (err) {
                    error.NotPaused => json_writer.sendError(state, session_id, request_id, -32000, "Can only perform operation while paused"),
                    error.UnknownScript, error.InvalidLocation, error.UnresolvedLocation => json_writer.sendError(state, session_id, request_id, -32000, "Cannot continue to specified location"),
                    error.OutOfMemory => json_writer.sendError(state, session_id, request_id, -32000, "Out of memory while continuing to location"),
                    error.DebuggerUnavailable => json_writer.sendError(state, session_id, request_id, -32000, "Debugger is unavailable"),
                }
                return;
            };
            json_writer.sendEmptyResult(state, session_id, request_id);
            sendResumed(state);
        }

        fn collectSearchMatches(allocator: std.mem.Allocator, source: []const u8, query: []const u8, case_sensitive: bool) std.mem.Allocator.Error![]json_writer.SearchMatchJson {
            var list: std.ArrayList(json_writer.SearchMatchJson) = .empty;
            errdefer list.deinit(allocator);
            var line_number: usize = 0;
            var start: usize = 0;
            while (source.len > 0 and start <= source.len) {
                const newline = std.mem.indexOfScalarPos(u8, source, start, '\n') orelse source.len;
                var line = source[start..newline];
                if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
                if (line.len > 0 and lineContains(line, query, case_sensitive)) {
                    try list.append(allocator, .{ .line_number = line_number, .line_content = line });
                }
                if (newline == source.len) break;
                start = newline + 1;
                line_number += 1;
                // A trailing newline ends the last line; it does not start another empty line.
                if (start == source.len) break;
            }
            return list.toOwnedSlice(allocator);
        }

        fn lineContains(line: []const u8, query: []const u8, case_sensitive: bool) bool {
            if (query.len == 0) return line.len > 0;
            if (case_sensitive) return std.mem.indexOf(u8, line, query) != null;
            return unicode_case.containsIgnoreCase(line, query);
        }
    };
}
