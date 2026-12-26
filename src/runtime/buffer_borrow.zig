//! Reentrant buffer-borrow guard for synchronous host access to JS ArrayBuffers.
const std = @import("std");

threadlocal var tl_borrow_top: ?*BufferBorrowGuard = null;

pub const BufferBorrowGuard = struct {
    instance_id: i32,
    prev: ?*BufferBorrowGuard = null,

    pub fn enter(self: *BufferBorrowGuard) void {
        self.prev = tl_borrow_top;
        tl_borrow_top = self;
    }

    pub fn exit(self: *BufferBorrowGuard) void {
        tl_borrow_top = self.prev;
    }
};

pub inline fn isBufferBorrowActive(instance_id: i32) bool {
    const top = tl_borrow_top orelse return false;
    return isBufferBorrowActiveSlow(top, instance_id);
}

noinline fn isBufferBorrowActiveSlow(top: *BufferBorrowGuard, instance_id: i32) bool {
    var cur: ?*BufferBorrowGuard = top;
    while (cur) |node| : (cur = node.prev) {
        if (node.instance_id == instance_id) return true;
    }
    return false;
}
