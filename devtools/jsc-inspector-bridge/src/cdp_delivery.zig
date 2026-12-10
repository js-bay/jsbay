//! Relay-to-CDP event and reply routing, call-frame normalization, and pause delivery.

const std = @import("std");
const builtin = @import("builtin");
const transport = @import("inspector_transport");
const adapters = @import("cdp_adapters.zig");
const protocol = @import("cdp_protocol.zig");
const types = @import("cdp_types.zig");
const cdp = @import("cdp.zig");

const Allocator = std.mem.Allocator;
const Bridge = cdp.Bridge;

/// Routes one relay notification or reply. Exposed so tests can feed scripted relay traffic.
pub fn deliver(self: *Bridge, data: []const u8) void {
    const owner = self.activeSession();
    if (cdp.takeTestRequestAllocationFailure(.direct_set_reply_parse)) {
        self.handleRelayParseFailure(owner, data, error.OutOfMemory);
        return;
    }
    var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, data, .{}) catch |err| {
        self.handleRelayParseFailure(owner, data, err);
        return;
    };
    defer parsed.deinit();
    const object = switch (parsed.value) {
        .object => |map| map,
        else => {
            adapters.logDrop("relay data that is not a JSON object");
            return;
        },
    };

    var arena = std.heap.ArenaAllocator.init(self.allocator);
    defer arena.deinit();
    var copy = object;
    if (object.get("method") != null) {
        if (object.get("method")) |method| {
            if (method == .string and std.mem.eql(u8, method.string, "Debugger.resumed")) {
                deliverResumedEvent(self, arena.allocator(), object, owner);
                return;
            }
        }
        deliverEvent(self, arena.allocator(), object, data, owner);
        return;
    }
    const id = object.get("id") orelse {
        adapters.logDrop("relay message without an id or method");
        return;
    };
    const relay_id: u64 = switch (id) {
        .integer => |value| if (value >= 0) @intCast(value) else {
            adapters.logDrop("relay reply with a negative id");
            return;
        },
        else => {
            adapters.logDrop("relay reply with a non-integer id");
            return;
        },
    };
    const pending = self.take(relay_id) orelse {
        adapters.logDrop("relay reply for an unknown or already answered id");
        return;
    };
    defer self.freePending(pending);
    if (builtin.is_test) if (cdp.test_pending_reply_hook) |hook| hook(cdp.test_pending_reply_hook_context.?);
    if (pending.session != 0 and !self.isCurrentSessionGeneration(pending.session, pending.session_generation)) return;
    if (pending.kind == .breakpoint_remove) {
        if (pending.breakpoint_key) |key| {
            const outcome = self.handleBreakpointRemoveReply(key, object);
            if (outcome.completion) |completion| self.sendRemoveCompletion(completion);
        }
        return;
    }
    if (pending.kind == .recovery_resume) {
        self.handleRecoveryReply(pending.session, object);
        return;
    }
    if (pending.kind == .debugger_disable) {
        const confirmed = if (object.get("result")) |result| result == .object and object.get("error") == null else false;
        self.handleDebuggerDisableReply(pending.session, pending.session_generation, pending.disable_generation orelse 0, pending.disable_cutoff_key, pending.disable_event_cutoff, pending.disable_cutoff_relay_id, object);
        if (!confirmed) {
            self.replyError(pending.session, .{ .integer = pending.client_id }, -32000, "Debugger.disable was not confirmed by the relay");
            return;
        }
    }
    if (pending.kind == .breakpoint_replay) {
        if (pending.breakpoint_key) |key| self.handleBreakpointReplayReply(key, relay_id, pending.breakpoint_script_id, object, arena.allocator());
        return;
    }
    if (pending.internal) return;
    if (pending.kind == .set_breakpoint_by_url) {
        if (pending.breakpoint_key) |key| {
            if (!self.handleInitialBreakpointReply(key, relay_id, object, arena.allocator())) return;
        }
    }
    if (pending.kind == .direct_set_breakpoint) {
        var track_failed = false;
        var direct_confirmed = false;
        if (object.get("error") == null) if (object.get("result")) |result| if (result == .object) if (result.object.get("breakpointId")) |value| {
            if (value == .string) {
                direct_confirmed = true;
                track_failed = !self.rememberDirectBreakpointId(pending.session, pending.session_generation, relay_id, value.string);
                if (!track_failed) if (pending.breakpoint_script_id) |script_id| {
                    self.mutex.lock();
                    const bound = self.bindDeferredBreakpointAliasLocked(pending.session, script_id, relay_id, value.string, value.string);
                    self.mutex.unlock();
                    if (!bound) track_failed = true;
                };
            }
        };
        if (track_failed) {
            self.failBreakpointSession(pending.session, "could not retain confirmed direct breakpoint id; target recovery requested");
            return;
        }
        self.settleDeferredCandidate(pending.session, relay_id, !direct_confirmed);
    }
    if (pending.kind == .remove_breakpoint) {
        if (pending.breakpoint_key) |key| {
            const outcome = self.handleBreakpointRemoveReply(key, object);
            if (outcome.completion) |completion| self.sendRemoveCompletion(completion);
            if (pending.breakpoint_remove_aggregate or outcome.tracked) return;
        } else if (object.get("result") != null and object.get("error") == null) {
            self.forgetDirectBreakpointRevision(pending);
        }
    }
    if (pending.merge_id != 0) return self.mergePart(pending.merge_id, object);
    copy.put(arena.allocator(), "id", .{ .integer = pending.client_id }) catch {
        if (pending.kind == .direct_set_breakpoint) self.failBreakpointSession(pending.session, "confirmed direct breakpoint reply could not be encoded; target recovery requested");
        return;
    };
    if (pending.kind != .other) copy = protocol.postProcessReply(arena.allocator(), copy, pending.kind) catch {
        adapters.logDrop("relay reply that could not be translated");
        if (pending.kind == .direct_set_breakpoint) self.failBreakpointSession(pending.session, "confirmed direct breakpoint reply could not be translated; target recovery requested");
        return;
    };
    var writer: std.Io.Writer.Allocating = .init(arena.allocator());
    if (pending.kind == .direct_set_breakpoint and cdp.takeTestRequestAllocationFailure(.direct_set_reply)) {
        self.failBreakpointSession(pending.session, "confirmed direct breakpoint reply could not be serialized; target recovery requested");
        return;
    }
    std.json.Stringify.value(std.json.Value{ .object = copy }, .{}, &writer.writer) catch {
        if (pending.kind == .direct_set_breakpoint) self.failBreakpointSession(pending.session, "confirmed direct breakpoint reply could not be serialized; target recovery requested");
        return;
    };
    self.sendReply(pending.session, pending.client_id, writer.written());
    if (pending.kind == .direct_set_breakpoint) self.recheckDeferredBreakpointEvents();
}

fn deliverResumedEvent(self: *Bridge, allocator: Allocator, object: std.json.ObjectMap, owner: ?transport.SessionId) void {
    const session = owner orelse return;
    self.frontend_mutex.lock();
    defer self.frontend_mutex.unlock();
    if (!self.sessionAttached(session)) return;
    if (builtin.is_test) if (cdp.test_resumed_delivery_hook) |hook| hook(cdp.test_resumed_delivery_hook_context.?);
    self.clearScopeMerges();
    self.discardDeferredPauseEvents(session);
    self.answerResume(session);
    const translated = postProcessEvent(self, allocator, object, "") catch {
        adapters.logDrop("relay resumed event that could not be translated");
        return;
    };
    self.broadcast(allocator, translated);
}

/// Processes a relay event through the same path used by ordinary delivery. Caller owns the allocator for all translated values.
pub fn deliverEvent(self: *Bridge, allocator: Allocator, object: std.json.ObjectMap, raw_data: []const u8, owner: ?transport.SessionId) void {
    if (self.deferUnmappedBreakpointEvent(object, raw_data, owner)) return;
    const method = object.get("method") orelse return;
    const is_pause = method == .string and std.mem.eql(u8, method.string, "Debugger.paused");
    if (is_pause) {
        const session = owner orelse return;
        self.frontend_mutex.lock();
        defer self.frontend_mutex.unlock();
        if (!self.sessionAttached(session)) return;
        if (builtin.is_test) if (cdp.test_pause_translation_hook) |hook| hook(cdp.test_pause_translation_hook_context.?);
        const translated = postProcessEvent(self, allocator, object, "") catch {
            adapters.logDrop("relay pause event that could not be translated");
            self.failBreakpointSessionLocked(session, "pause event translation failed; target recovery requested");
            return;
        };
        if (!sendEventToSessionLocked(self, session, allocator, translated)) {
            self.failBreakpointSessionLocked(session, "pause event could not be delivered; target recovery requested");
        }
        return;
    }
    const translated = postProcessEvent(self, allocator, object, "") catch {
        adapters.logDrop("relay event that could not be translated");
        return;
    };
    self.broadcast(allocator, translated);
}

fn sendEventToSessionLocked(self: *Bridge, session: transport.SessionId, allocator: Allocator, object: std.json.ObjectMap) bool {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    std.json.Stringify.value(std.json.Value{ .object = object }, .{}, &writer.writer) catch return false;
    if (writer.written().len > types.max_frontend_bytes or !self.sessionAttached(session)) return false;
    return self.frontend.sendText(session, writer.written());
}

pub fn postProcessEvent(self: *Bridge, allocator: Allocator, object: std.json.ObjectMap, breakpoint_mappings: []const u8) !std.json.ObjectMap {
    const method = switch (object.get("method") orelse return object) {
        .string => |text| text,
        else => return object,
    };
    // Debugger.resumed lifecycle changes are handled by deliverResumedEvent while the frontend owner is locked.
    const params_value = object.getPtr("params") orelse return object;
    var params = switch (params_value.*) {
        .object => |*map| map,
        else => return object,
    };
    if (std.mem.eql(u8, method, "Debugger.scriptParsed")) {
        if (params.getPtr("url")) |url_value| {
            if (url_value.* == .string and url_value.string.len == 0) {
                if (params.get("sourceURL")) |source| {
                    if (source == .string and source.string.len != 0) url_value.* = .{ .string = source.string };
                }
            }
        }
        self.recordScript(params.*);
        const script_id = params.get("scriptId");
        const url = params.get("url");
        if (script_id != null and script_id.? == .string and url != null and url.? == .string) {
            self.replayBreakpointsForScript(script_id.?.string, url.?.string, allocator);
        }
        return object;
    }
    if (std.mem.eql(u8, method, "Debugger.breakpointResolved")) {
        if (params.getPtr("breakpointId")) |breakpoint_id| try self.canonicalizeDeferredBreakpointId(allocator, breakpoint_id, breakpoint_mappings);
        return object;
    }
    if (!std.mem.eql(u8, method, "Debugger.paused")) return object;
    const reason = params.get("reason") orelse return object;
    if (reason == .string) {
        const mapped: ?[]const u8 = if (std.mem.eql(u8, reason.string, "Breakpoint") or std.mem.eql(u8, reason.string, "DebuggerStatement") or std.mem.eql(u8, reason.string, "PauseOnNextStatement"))
            "other"
        else if (std.mem.eql(u8, reason.string, "FunctionCall"))
            "instrumentation"
        else if (std.mem.eql(u8, reason.string, "BlackboxedScript"))
            "other"
        else
            null;
        if (mapped) |replacement| params.put(allocator, "reason", .{ .string = replacement }) catch {};
    }
    if (reason == .string and std.mem.eql(u8, reason.string, "Breakpoint")) {
        if (params.get("data")) |data| {
            if (data == .object) {
                if (params.get("hitBreakpoints") == null) {
                    if (data.object.get("breakpointId")) |breakpoint_id| {
                        if (breakpoint_id == .string) {
                            if (params.get("callFrames")) |frames| {
                                if (frames == .array and frames.array.items.len > 0 and frames.array.items[0] == .object) {
                                    const location = frames.array.items[0].object.get("location") orelse std.json.Value{ .null = {} };
                                    if (location == .object) {
                                        const script_id = location.object.get("scriptId") orelse std.json.Value{ .null = {} };
                                        if (script_id == .string) {
                                            const raw_ids = [_]std.json.Value{breakpoint_id};
                                            self.markBreakpointReplayResolved(script_id.string, &raw_ids);
                                        }
                                    }
                                }
                            }
                            var hit = std.json.Array.init(allocator);
                            hit.append(breakpoint_id) catch {};
                            params.put(allocator, "hitBreakpoints", .{ .array = hit }) catch {};
                        }
                    }
                }
                if (params.getPtr("data")) |data_value| {
                    if (data_value.* == .object) {
                        if (data_value.*.object.getPtr("breakpointId")) |breakpoint_id| try self.canonicalizeDeferredBreakpointId(allocator, breakpoint_id, breakpoint_mappings);
                    }
                }
            }
        }
    }
    if (params.getPtr("hitBreakpoints")) |hit_value| {
        if (hit_value.* == .array) {
            if (params.get("callFrames")) |frames| {
                if (frames == .array and frames.array.items.len > 0 and frames.array.items[0] == .object) {
                    const location = frames.array.items[0].object.get("location") orelse std.json.Value{ .null = {} };
                    if (location == .object) {
                        const script_id = location.object.get("scriptId") orelse std.json.Value{ .null = {} };
                        if (script_id == .string) self.markBreakpointReplayResolved(script_id.string, hit_value.array.items);
                    }
                }
            }
            for (hit_value.array.items) |*breakpoint_id| try self.canonicalizeDeferredBreakpointId(allocator, breakpoint_id, breakpoint_mappings);
        }
    }
    // CDP has a fixed scope type enumeration; the relay uses its own lexical scope names.
    if (params.get("callFrames")) |frames| {
        if (frames == .array) {
            for (frames.array.items) |frame| {
                if (frame != .object) continue;
                const scope_chain = frame.object.get("scopeChain") orelse continue;
                if (scope_chain != .array) continue;
                var seen_closure = false;
                var block_object: ?[]const u8 = null;
                var local_object: ?[]const u8 = null;
                for (scope_chain.array.items) |scope| {
                    if (scope != .object) continue;
                    const scope_type = scope.object.get("type") orelse continue;
                    if (scope_type != .string) continue;
                    const is_closure = std.mem.eql(u8, scope_type.string, "closure");
                    const is_block = std.mem.eql(u8, scope_type.string, "nestedLexical");
                    if (is_block or is_closure) {
                        if (scope.object.get("object")) |scope_object| {
                            if (scope_object == .object) {
                                if (scope_object.object.get("objectId")) |object_id| {
                                    if (object_id == .string) {
                                        if (is_block and block_object == null) block_object = object_id.string;
                                        if (is_closure and !seen_closure and local_object == null) local_object = object_id.string;
                                    }
                                }
                            }
                        }
                    }
                    const mapped: ?[]const u8 = if (std.mem.eql(u8, scope_type.string, "nestedLexical"))
                        "block"
                    else if (std.mem.eql(u8, scope_type.string, "globalLexicalEnvironment"))
                        "script"
                    else if (is_closure)
                        if (seen_closure) null else "local"
                    else
                        null;
                    if (is_closure) seen_closure = true;
                    if (mapped) |replacement| {
                        if (scope.object.getPtr("type")) |slot| slot.* = .{ .string = replacement };
                    }
                }
                if (block_object != null and local_object != null) self.recordScopeMerge(local_object.?, block_object.?);
            }
        }
    }
    // CDP call frames carry the script URL; the relay keeps it only in `Debugger.scriptParsed`.
    if (params.getPtr("callFrames")) |frames_value| {
        if (frames_value.* == .array) {
            for (frames_value.array.items) |*frame| {
                if (frame.* != .object) continue;
                if (frame.object.getPtr("functionName")) |name_value| {
                    if (name_value.* == .string and std.mem.eql(u8, name_value.string, "global code")) name_value.* = .{ .string = "" };
                }
                if (frame.object.get("url") != null) continue;
                const location = frame.object.get("location") orelse continue;
                if (location != .object) continue;
                const script_value = location.object.get("scriptId") orelse continue;
                if (script_value != .string) continue;
                const url = (self.scriptUrlDup(allocator, script_value.string) catch continue) orelse continue;
                frame.object.put(allocator, "url", .{ .string = url }) catch {};
            }
            self.normalizeStepOutPause(allocator, params);
            self.storeCaller(frames_value.array);
        }
    }
    return object;
}
