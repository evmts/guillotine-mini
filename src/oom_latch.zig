//! Allocation-failure latch for the EVM's allocators.
//!
//! Nested calls and creates report many internal errors as an ordinary failed child frame,
//! which is correct for EVM-visible errors but not for a host out-of-memory condition: the
//! parent would continue and the transaction could succeed with a different result than on
//! a host with more memory. The latch records every failed allocation so the transaction
//! entry points can roll back and report `OutOfMemory` instead of committing.
const std = @import("std");

pub const OomLatch = struct {
    child: std.mem.Allocator,
    /// Set when `child` refused an allocation. Cleared by the owner at transaction start.
    tripped: bool = false,

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    /// Allocator that forwards to `child`. `self` must not move while it is in use.
    pub fn allocator(self: *OomLatch) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *OomLatch = @ptrCast(@alignCast(ctx));
        const memory = self.child.rawAlloc(len, alignment, ret_addr);
        if (memory == null) self.tripped = true;
        return memory;
    }

    // A refused in-place resize or remap is not a failure: the caller falls back to `alloc`.
    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *OomLatch = @ptrCast(@alignCast(ctx));
        return self.child.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *OomLatch = @ptrCast(@alignCast(ctx));
        return self.child.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *OomLatch = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

test "OomLatch forwards allocations and latches only a refused allocation" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 2 });
    var latch: OomLatch = .{ .child = failing.allocator() };
    const guarded = latch.allocator();

    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(guarded);
    try list.appendSlice(guarded, "abc");
    const first = try guarded.alloc(u8, 16);
    defer guarded.free(first);
    try std.testing.expect(!latch.tripped);

    try std.testing.expectError(error.OutOfMemory, guarded.alloc(u8, 16));
    try std.testing.expect(latch.tripped);

    // FailingAllocator refuses every allocation from its index on; lift that to test reset.
    failing.fail_index = std.math.maxInt(usize);
    latch.tripped = false;
    const later = try guarded.alloc(u8, 8);
    guarded.free(later);
    try std.testing.expect(!latch.tripped);
    try std.testing.expectEqualStrings("abc", list.items);
}
