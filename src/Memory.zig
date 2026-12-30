//! Bounds how much memory one render has at a time. All that it allocates goes
//! through here, so layers, masks and what later features add need no counting
//! of their own.

const std = @import("std");
const mem = std.mem;
const Alignment = mem.Alignment;
const Allocator = mem.Allocator;
const testing = std.testing;

const Memory = @This();

child: Allocator,
/// Bytes that may still be allocated.
left: usize,
/// Whether an allocation failed because of the limit, and not in the child.
exceeded: bool,

/// Valid as long as this stays where it is.
pub fn allocator(self: *Memory) Allocator {
    return .{ .ptr = self, .vtable = &.{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    } };
}

fn alloc(context: *anyopaque, len: usize, alignment: Alignment, address: usize) ?[*]u8 {
    const self: *Memory = @ptrCast(@alignCast(context));
    if (len > self.left) {
        self.exceeded = true;
        return null;
    }
    const result = self.child.rawAlloc(len, alignment, address) orelse return null;
    self.left -= len;
    return result;
}

// Whoever asks to grow in place allocates again if that fails, so it sets no flag.
fn resize(
    context: *anyopaque,
    bytes: []u8,
    alignment: Alignment,
    len: usize,
    address: usize,
) bool {
    const self: *Memory = @ptrCast(@alignCast(context));
    if (len > bytes.len and len - bytes.len > self.left) return false;
    if (!self.child.rawResize(bytes, alignment, len, address)) return false;
    self.left = self.left + bytes.len - len;
    return true;
}

fn remap(
    context: *anyopaque,
    bytes: []u8,
    alignment: Alignment,
    len: usize,
    address: usize,
) ?[*]u8 {
    const self: *Memory = @ptrCast(@alignCast(context));
    if (len > bytes.len and len - bytes.len > self.left) return null;
    const result = self.child.rawRemap(bytes, alignment, len, address) orelse return null;
    self.left = self.left + bytes.len - len;
    return result;
}

fn free(context: *anyopaque, bytes: []u8, alignment: Alignment, address: usize) void {
    const self: *Memory = @ptrCast(@alignCast(context));
    self.child.rawFree(bytes, alignment, address);
    self.left += bytes.len;
}

test "only what is alive counts, however it grew, and the flag tells the limit apart" {
    var failing: testing.FailingAllocator = .init(testing.allocator, .{});
    var memory: Memory = .{
        .child = failing.allocator(),
        .left = 10_000,
        .exceeded = false,
    };
    const gpa = memory.allocator();
    var list: std.ArrayList(u8) = .empty;
    for (0..400) |i| try list.append(gpa, @truncate(i));
    try testing.expectEqual(10_000 - list.capacity, memory.left);
    list.shrinkAndFree(gpa, 10);
    try testing.expectEqual(9_990, memory.left);
    failing.fail_index = failing.alloc_index;
    try testing.expectError(error.OutOfMemory, gpa.alloc(u8, 9_990));
    try testing.expect(!memory.exceeded);
    try testing.expectError(error.OutOfMemory, gpa.alloc(u8, 9_991));
    try testing.expect(memory.exceeded);
    list.deinit(gpa);
    try testing.expectEqual(10_000, memory.left);
}
