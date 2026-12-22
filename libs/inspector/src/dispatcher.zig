pub fn Module(comptime Host: type) type {
    // CDP message parse + dispatch.
    //
    // Speaks JSON-RPC: parses `{"id":N,"method":"...","params":{...}}` from DevTools and routes each `method` to the appropriate domain handler. Cheap string compares are sufficient — the surface is small.
    //
    // Methods we implement live in `runtime.zig`. Methods that DevTools sends during its bring-up handshake but don't need behaviour (e.g. `Profiler.enable`) are answered with an empty `{}` so DevTools proceeds happily. `Debugger.*` breakpoints and stepping are handled in `debugger_cdp.zig` on the reader thread.
    //
    // Also exposes `transportEventHandler`, the callback handed to `transport.start`, which routes session lifecycle events to `state.addSession` / `state.removeSession` and message events here.

    return struct {
        const std = @import("std");
        const backend = Host.backend;
        const build_options = Host.build_options;
        const dispatch = Host.dispatch;
        const transport_mod = @import("transport.zig");
        const json_writer = @import("json_writer.zig").Module(Host);
        const runtime_eval = @import("runtime_eval.zig").Module(Host);
        const runtime_objects = @import("runtime_objects.zig").Module(Host);
        const state_mod = @import("state.zig").Module(Host);
        const runtime_replay = @import("console_replay.zig").Module;
        const command_queue = @import("command_queue.zig").Module(Host);
        const console_cdp = @import("console.zig").Module(Host);
        const debugger_cdp = @import("debugger_cdp.zig").Module(Host);
        const native_cdp = @import("native_cdp.zig").Module(Host);
        const await_promise = @import("await_promise.zig").Module(Host);

        const InspectorState = state_mod.InspectorState;

        pub const RuntimeEnableBarrierForTesting = struct {
            reached: std.atomic.Value(bool) = .init(false),
            continue_after_context: std.atomic.Value(bool) = .init(false),
        };

        const RuntimeEnableTestHooks = if (@import("builtin").is_test) struct {
            var barrier_address: std.atomic.Value(usize) = .init(0);
        } else struct {};

        pub fn setRuntimeEnableBarrierForTesting(_barrier: ?*RuntimeEnableBarrierForTesting) void {
            if (comptime @import("builtin").is_test) {
                RuntimeEnableTestHooks.barrier_address.store(if (_barrier) |value| @intFromPtr(value) else 0, .release);
            }
        }

        fn pauseRuntimeEnableAfterContextForTesting() void {
            if (comptime @import("builtin").is_test) {
                const address = RuntimeEnableTestHooks.barrier_address.load(.acquire);
                if (address == 0) return;
                const barrier: *RuntimeEnableBarrierForTesting = @ptrFromInt(address);
                barrier.reached.store(true, .release);
                while (!barrier.continue_after_context.load(.acquire)) std.Thread.yield() catch {};
            }
        }

        // ---------------------------------------------------------------------------
        // Transport event handler
        // ---------------------------------------------------------------------------

        pub fn deliveryObserver(ctx: ?*anyopaque, session_id: transport_mod.SessionId, token: u64) void {
            const state: *InspectorState = @ptrCast(@alignCast(ctx.?));
            if (!state_mod.tryAcquireStateLease(state)) return;
            var frame: dispatch.TaskOwnerFrame = undefined;
            dispatch.enterTaskOwnerFrame(&frame, state.instance_id, state);
            defer {
                dispatch.leaveTaskOwnerFrame(&frame);
                state_mod.releaseStateLease(state);
            }
            native_cdp.deliveryComplete(state, session_id, token);
        }

        pub fn transportEventHandler(ctx: ?*anyopaque, event: transport_mod.Event) void {
            const state: *InspectorState = @ptrCast(@alignCast(ctx.?));
            // A host may synchronously call inspector.stop from sendText while handling this event. Hold a state lease and mark the callback as owner work so teardown waits for every use below to return.
            if (!state_mod.tryAcquireStateLease(state)) return;
            var owner_frame: dispatch.TaskOwnerFrame = undefined;
            dispatch.enterTaskOwnerFrame(&owner_frame, state.instance_id, state);
            defer {
                const deferred = dispatch.leaveTaskOwnerFrameDeferred(&owner_frame);
                state_mod.releaseStateLease(state);
                if (deferred) |d| dispatch.handOffDeferredDestroy(d);
            }
            switch (event.kind) {
                .session_opened => {
                    if (!state_mod.addSession(state, event.session_id) or !native_cdp.sessionOpened(state, event.session_id)) {
                        state.transport.closeSession(event.session_id);
                    }
                },
                .session_closed => {
                    command_queue.discardSession(&state.commands, state.allocator, event.session_id);
                    native_cdp.sessionClosed(state, event.session_id);
                    // The debugger owns session removal because it must turn the vanished session's async-depth request into an owner task. Await cleanup may still inspect its pending records afterwards.
                    debugger_cdp.sessionClosed(state, event.session_id);
                    await_promise.closeSession(state, event.session_id);
                    console_cdp.releaseClosedSession(state, event.session_id);
                },
                .message => handleMessageEvent(state, event.session_id, event.payload),
            }
        }

        // The queue mutex protects only admission and ownership transfer; protocol dispatch and transport callbacks always run unlocked.
        fn handleMessageEvent(state: *InspectorState, session_id: transport_mod.SessionId, payload: []const u8) void {
            const should_drain = command_queue.admit(&state.commands, state.allocator, session_id, payload) catch {
                state.transport.closeSession(session_id);
                return;
            };
            if (!should_drain) return;

            dispatchMessageIfLive(state, session_id, payload);
            while (true) {
                if (state_mod.isClosing(state)) {
                    command_queue.clear(&state.commands, state.allocator);
                    return;
                }
                const message = command_queue.next(&state.commands) orelse return;
                dispatchMessageIfLive(state, message.session_id, message.payload);
                state.allocator.free(message.payload);
            }
        }

        fn dispatchMessageIfLive(state: *InspectorState, session_id: transport_mod.SessionId, payload: []const u8) void {
            if (!state_mod.isClosing(state) and state_mod.hasSession(state, session_id)) handleMessage(state, session_id, payload);
        }

        // ---------------------------------------------------------------------------
        // CDP message parse + dispatch
        // ---------------------------------------------------------------------------

        // Read request id + method + params string out of the raw JSON text.
        const ParsedRequest = struct {
            /// CDP request ids are signed integers. Messages without one are JSON-RPC notifications; this server has no notification-only CDP methods, so malformed ids and notifications are dropped before dispatch rather than manufacturing an id-zero reply.
            id: i64,
            method: []const u8, // borrowed slice into Parsed tree
            // Keep Parsed alive so method/params slices stay valid.
            parsed: std.json.Parsed(std.json.Value),

            fn deinit(self: *ParsedRequest) void {
                self.parsed.deinit();
            }
        };

        fn parseRequest(alloc: std.mem.Allocator, text: []const u8) ?ParsedRequest {
            var parsed = std.json.parseFromSlice(std.json.Value, alloc, text, .{}) catch return null;
            if (parsed.value != .object) {
                parsed.deinit();
                return null;
            }
            const obj = parsed.value.object;
            const method_val = obj.get("method") orelse {
                parsed.deinit();
                return null;
            };
            if (method_val != .string) {
                parsed.deinit();
                return null;
            }
            const id_val = obj.get("id") orelse {
                parsed.deinit();
                return null;
            };
            const id: i64 = switch (id_val) {
                .integer => |i| i,
                // Do not convert JSON floats here: a large finite exponent can trap during float-to-int conversion, and CDP declares this field as an integer rather than a generic JSON number.
                else => {
                    parsed.deinit();
                    return null;
                },
            };
            return .{
                .id = id,
                .method = method_val.string,
                .parsed = parsed,
            };
        }

        fn handleMessage(state: *InspectorState, session_id: transport_mod.SessionId, text: []const u8) void {
            const alloc = state.allocator;

            var req = parseRequest(alloc, text) orelse {
                // Unparseable — silently drop.
                return;
            };
            defer req.deinit();

            const id = req.id;
            const method = req.method;

            if (native_cdp.handle(state, session_id, id, method, text)) return;

            // Dispatch table — we do cheap string compares here; the surface is small.
            if (std.mem.eql(u8, method, "Schema.getDomains")) {
                sendSchemaDomains(state, session_id, id);
                return;
            }
            if (std.mem.eql(u8, method, "Runtime.enable")) {
                // Context first, then buffered console events. Enabling the session is paired with the replay inside enableRuntimeAndReplayConsole so a concurrent console call is delivered once.
                _ = runtime_replay.beginEnable(state, session_id);
                json_writer.sendEmptyResult(state, session_id, id);
                json_writer.sendExecutionContextCreated(state, session_id);
                pauseRuntimeEnableAfterContextForTesting();
                console_cdp.enableRuntimeAndReplayConsole(state, session_id);
                return;
            }
            if (std.mem.eql(u8, method, "Runtime.discardConsoleEntries")) {
                console_cdp.handleDiscardConsoleEntries(state, session_id, id);
                return;
            }
            if (std.mem.eql(u8, method, "Runtime.disable")) {
                runtime_replay.setEnabled(state, session_id, false);
                json_writer.sendEmptyResult(state, session_id, id);
                return;
            }
            if (std.mem.eql(u8, method, "Runtime.evaluate")) {
                runtime_eval.handleEvaluate(state, session_id, id, req.parsed.value);
                return;
            }
            if (std.mem.eql(u8, method, "Runtime.getProperties")) {
                runtime_objects.handleGetProperties(state, session_id, id, req.parsed.value);
                return;
            }
            if (std.mem.eql(u8, method, "Runtime.callFunctionOn")) {
                runtime_eval.handleCallFunctionOn(state, session_id, id, req.parsed.value);
                return;
            }
            if (std.mem.eql(u8, method, "Runtime.releaseObject")) {
                runtime_objects.handleReleaseObject(state, session_id, id, req.parsed.value);
                return;
            }
            if (std.mem.eql(u8, method, "Runtime.releaseObjectGroup")) {
                runtime_objects.handleReleaseObjectGroup(state, session_id, id, req.parsed.value);
                return;
            }
            if (std.mem.eql(u8, method, "Runtime.getIsolateId")) {
                json_writer.sendIsolateId(state, session_id, id);
                return;
            }
            if (std.mem.eql(u8, method, "Runtime.getHeapUsage")) {
                const heap = @import("heap.zig").Module(Host);
                heap.scheduleUsage(state, session_id, id);
                return;
            }
            if (std.mem.eql(u8, method, "Runtime.awaitPromise")) {
                await_promise.handle(state, session_id, id, req.parsed.value);
                return;
            }
            if (std.mem.eql(u8, method, "HeapProfiler.takeHeapSnapshot")) {
                const heap = @import("heap.zig").Module(Host);
                heap.scheduleSnapshot(state, session_id, id, req.parsed.value);
                return;
            }
            if (std.mem.eql(u8, method, "HeapProfiler.collectGarbage")) {
                const heap = @import("heap.zig").Module(Host);
                heap.scheduleCollection(state, session_id, id);
                return;
            }
            if (std.mem.startsWith(u8, method, "Performance.")) {
                const performance = @import("performance.zig").Module(Host);
                performance.handle(state, session_id, id, method, req.parsed.value);
                return;
            }
            if (std.mem.startsWith(u8, method, "Profiler.")) {
                const profiler = @import("profiler.zig").Module(Host);
                profiler.handle(state, session_id, id, method, req.parsed.value);
                return;
            }
            if (debugger_cdp.handle(state, session_id, id, method, req.parsed.value)) return;

            // No-op stubs — respond with `{}` so DevTools proceeds.
            if (isNoOpMethod(method)) {
                json_writer.sendEmptyResult(state, session_id, id);
                return;
            }

            // Unknown method — respond with JSON-RPC method-not-found error.
            json_writer.sendMethodNotFound(state, session_id, id, method);
        }

        fn sendSchemaDomains(state: *InspectorState, session_id: transport_mod.SessionId, request_id: i64) void {
            const protocol_domains = @import("protocol-domains.zig");
            const domains = switch (backend.active_backend) {
                .quickjs_ng => if (build_options.heap_snapshot) &protocol_domains.quickjs_ng else &protocol_domains.quickjs_ng_no_heap,
                .quickjs => if (build_options.heap_snapshot) &protocol_domains.quickjs else &protocol_domains.quickjs_no_heap,
                .jsc, .jsvm => &protocol_domains.jsc,
                .hermes, .v8 => &protocol_domains.hermes,
                .escargot => &protocol_domains.escargot,
            };
            var out: std.Io.Writer.Allocating = .init(state.allocator);
            defer out.deinit();
            out.writer.print("{{\"id\":{d},\"result\":{{\"domains\":[", .{request_id}) catch return;
            for (domains, 0..) |domain, index| {
                if (index != 0) out.writer.writeByte(',') catch return;
                out.writer.print("{{\"name\":\"{s}\",\"version\":\"{s}\"}}", .{ domain.name, domain.version }) catch return;
            }
            out.writer.writeAll("]}}") catch return;
            json_writer.sendJson(state, session_id, out.written());
        }

        fn isNoOpMethod(method: []const u8) bool {
            const stubs = [_][]const u8{
                "Runtime.runIfWaitingForDebugger",
                "Debugger.setBlackboxPatterns",
                "Log.enable",
                "Log.disable",
                "Log.clear",
                "Log.startViolationsReport",
                "Page.enable",
                "DOM.enable",
                "CSS.enable",
                "Target.setDiscoverTargets",
                "Target.setAutoAttach",
                "Inspector.enable",
                "Inspector.disable",
                "HeapProfiler.enable",
                "HeapProfiler.disable",
            };
            for (stubs) |s| {
                if (std.mem.eql(u8, method, s)) return true;
            }
            return false;
        }
    };
}
