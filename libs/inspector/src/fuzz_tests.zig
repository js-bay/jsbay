//! Fuzz tests for the pure-logic CDP protocol parser and dispatcher.

const std = @import("std");
const proto = @import("inspector").protocol;

const NullSink = struct {
    fn sink() proto.Sink {
        return .{
            .ctx = null,
            .send_reply = onMsg,
            .send_event = onMsg,
        };
    }

    fn onMsg(_: ?*anyopaque, _: []const u8) void {}
};

fn fuzzEval(_: ?*anyopaque, expression: []const u8) proto.EvalOutcome {
    if (expression.len == 0) {
        return .{ .ok = false, .text = "empty", .error_name = "SyntaxError" };
    }
    return .{ .ok = true, .text = expression };
}

fn fuzzHandleMessage(_: void, smith: *std.testing.Smith) !void {
    var buf: [512]u8 = undefined;
    const len = smith.slice(&buf);
    const services = proto.Services{
        .ctx = null,
        .eval = fuzzEval,
        .target_id = "fuzz-target",
    };
    proto.handleMessage(std.testing.allocator, services, NullSink.sink(), buf[0..len]);
}

fn seed(comptime body: []const u8) []const u8 {
    const Storage = struct {
        const bytes = std.mem.toBytes(std.mem.nativeToLittle(u32, @as(u32, body.len))) ++ body[0..body.len].*;
    };
    return &Storage.bytes;
}

test "fuzz inspector protocol: handleMessage handles arbitrary payloads without traps or leaks" {
    try std.testing.fuzz({}, fuzzHandleMessage, .{
        .corpus = &.{
            seed(""),
            seed("{}"),
            seed("{\"id\":1,\"method\":\"Runtime.enable\"}"),
            seed("{\"id\":1e30,\"method\":\"Runtime.enable\"}"),
            seed("{\"id\":2,\"method\":\"Runtime.evaluate\",\"params\":{\"expression\":\"1+1\"}}"),
            seed("{\"id\":3,\"method\":\"Unknown.method\",\"params\":[]}"),
        },
    });
}
