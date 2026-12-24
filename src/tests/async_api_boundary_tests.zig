//! Invalid output pointers and backend selection at the public Promise boundary.

const std = @import("std");
const c_api = @import("../c_api.zig");
const helpers = @import("test_helpers.zig");

test "async boundary: invalid output pointers clear every provided output" {
    const id = helpers.nextInstanceId();
    var request: u64 = 99;
    var value: u64 = 98;
    var exception: u64 = 97;
    try std.testing.expectEqual(@as(c_int, 2), c_api.jsbay_promise_create(id, null, &value, &exception));
    try std.testing.expectEqual(@as(u64, 0), value);
    try std.testing.expectEqual(@as(u64, 0), exception);
    value = 98;
    exception = 97;
    try std.testing.expectEqual(@as(c_int, 2), c_api.jsbay_promise_create(id, &request, null, &exception));
    try std.testing.expectEqual(@as(u64, 0), request);
    try std.testing.expectEqual(@as(u64, 0), exception);
    request = 99;
    try std.testing.expectEqual(@as(c_int, 2), c_api.jsbay_promise_create(id, &request, &value, null));
    try std.testing.expectEqual(@as(u64, 0), request);
    try std.testing.expectEqual(@as(u64, 0), value);
}
