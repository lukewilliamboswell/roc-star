//! Identifies the private ownership box used by measurement, without hiding
//! user allocations or changing the allocator's address/size layout.
const std = @import("std");

pub const Error = error{ Overflow, AlreadyPending, NoPending, WrongScope, WrongBox };

/// Keep the existing one-word host prefix. Requested lengths never include it.
/// The bytes one process can address on every system roc-star supports.
const address_space = 1 << 47;

/// Whether any machine could serve a block of `requested` bytes. A size that
/// no machine can is a mistake in the program, not a shortage of memory.
pub fn addressable(requested: usize) bool {
    return requested < address_space;
}

pub fn pack(requested: usize, bookkeeping: bool) Error!usize {
    return (std.math.mul(usize, requested, 2) catch return error.Overflow) | @intFromBool(bookkeeping);
}

pub fn length(metadata: usize) usize {
    return metadata >> 1;
}

pub fn isBookkeeping(metadata: usize) bool {
    return metadata & 1 != 0;
}

pub const ReturnBox = struct {
    scope: ?u64 = null,
    waiting: bool = false,
    allocation_start: ?usize = null,
    allocation_end: usize = 0,

    pub fn prepare(self: *ReturnBox, scope: u64) Error!void {
        if (self.scope != null) return error.AlreadyPending;
        self.* = .{ .scope = scope, .waiting = true };
    }

    /// Only the next allocation is scaffolding. Payload teardown and any other
    /// allocations continue through the ordinary counters and active scopes.
    pub fn claim(self: *ReturnBox, address: usize, requested: usize) Error!bool {
        if (!self.waiting) return false;
        const end = std.math.add(usize, address, requested) catch return error.Overflow;
        self.waiting = false;
        self.allocation_start = address;
        self.allocation_end = end;
        return true;
    }

    pub fn finish(self: *ReturnBox, scope: u64, boxed: usize) Error!void {
        const expected = self.scope orelse return error.NoPending;
        if (scope != expected) return error.WrongScope;
        if (self.allocation_start) |start| {
            if (boxed < start or boxed > self.allocation_end) return error.WrongBox;
        }
        // Unit/static boxes and already erased callables may need no allocation.
        // Clear the marker in every case before ordinary Roc execution resumes.
        self.* = .{};
    }
};

test "metadata preserves requested lengths and one-word allocator layout" {
    for ([_]usize{ 0, 1, 8, 17, 4096, std.math.maxInt(usize) >> 1 }) |requested| {
        for ([_]bool{ false, true }) |internal| {
            const encoded = try pack(requested, internal);
            try std.testing.expectEqual(requested, length(encoded));
            try std.testing.expectEqual(internal, isBookkeeping(encoded));
        }
    }
    try std.testing.expectError(error.Overflow, pack(std.math.maxInt(usize), false));
}

test "only the ownership container is tagged and ordinary allocations remain visible" {
    var state: ReturnBox = .{};
    try std.testing.expect(!try state.claim(100, 32));
    try state.prepare(7);
    try std.testing.expect(try state.claim(100, 40));
    try std.testing.expect(!try state.claim(200, 16));
    try state.finish(7, 116);
    try std.testing.expect(state.scope == null and !state.waiting);
    try std.testing.expect(!try state.claim(300, 16));
}

test "unit static and already erased boxes cannot leave a stale marker" {
    var state: ReturnBox = .{};
    for ([_]usize{ 0, 100 }) |boxed| {
        try state.prepare(1);
        try state.finish(1, boxed);
        try std.testing.expect(!try state.claim(200, 24));
    }
}

test "invalid box protocols fail explicitly" {
    var state: ReturnBox = .{};
    try std.testing.expectError(error.NoPending, state.finish(1, 0));
    try state.prepare(1);
    try std.testing.expectError(error.AlreadyPending, state.prepare(2));
    try std.testing.expectError(error.WrongScope, state.finish(2, 0));
    try std.testing.expect(try state.claim(100, 40));
    try std.testing.expectError(error.WrongBox, state.finish(1, 200));
    try state.finish(1, 108);
}

test "aligned allocation layout preserves alignment, metadata, and realloc contents" {
    const native = @import("native.zig");
    for ([_]usize{ 1, 2, 4, 8, 16, 32, 64 }) |alignment| {
        const actual_align = @max(alignment, @alignOf(usize));
        for ([_]usize{ 0, 1, 7, 16, 257, 4096, 65536 }) |len| {
            const total = len + actual_align;
            var base: ?*anyopaque = null;
            if (native.windows) {
                base = native._aligned_malloc(total, actual_align);
            } else {
                try std.testing.expectEqual(@as(c_int, 0), std.c.posix_memalign(&base, actual_align, total));
            }
            try std.testing.expect(base != null);
            const base_addr = @intFromPtr(base.?);
            try std.testing.expectEqual(@as(usize, 0), base_addr % actual_align);
            const user_addr = base_addr + actual_align;
            try std.testing.expectEqual(@as(usize, 0), user_addr % actual_align);
            const meta_ptr: *usize = @ptrFromInt(user_addr - @sizeOf(usize));
            meta_ptr.* = try pack(len, false);
            const payload: [*]u8 = @ptrFromInt(user_addr);
            for (0..len) |i| payload[i] = @truncate(i ^ alignment);
            // Verify metadata survived payload writes and matches requested length.
            try std.testing.expectEqual(len, length(meta_ptr.*));
            try std.testing.expect(!isBookkeeping(meta_ptr.*));
            // Simulate realloc to both larger and smaller sizes.
            const new_len: usize = if (len < 128) len + 97 else len / 2;
            var next_base: ?*anyopaque = null;
            if (native.windows) {
                next_base = native._aligned_malloc(new_len + actual_align, actual_align);
            } else {
                try std.testing.expectEqual(@as(c_int, 0), std.c.posix_memalign(&next_base, actual_align, new_len + actual_align));
            }
            try std.testing.expect(next_base != null);
            const next_user: [*]u8 = @ptrFromInt(@intFromPtr(next_base.?) + actual_align);
            const copy_len = @min(len, new_len);
            @memcpy(next_user[0..copy_len], payload[0..copy_len]);
            for (0..copy_len) |i| try std.testing.expectEqual(@as(u8, @truncate(i ^ alignment)), next_user[i]);
            if (native.windows) {
                native._aligned_free(base.?);
                native._aligned_free(next_base.?);
            } else {
                std.c.free(base.?);
                std.c.free(next_base.?);
            }
        }
    }
}

test "a size beyond the address space is told from a large one" {
    try std.testing.expect(addressable(0));
    try std.testing.expect(addressable(1 << 40));
    try std.testing.expect(!addressable(1 << 47));
    try std.testing.expect(!addressable(std.math.maxInt(usize)));
    // Whatever is addressable fits the metadata word.
    _ = try pack(address_space - 1, true);
}
