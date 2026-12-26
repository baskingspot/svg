//! The renderer that the score measures. README.md says how to replace it.

const std = @import("std");

const svg = @import("svg");

/// Return tightly packed premultiplied BGRA8. An error counts as refused.
pub fn draw(gpa: std.mem.Allocator, bytes: []const u8, width: usize, height: usize) ![]const u8 {
    const pixels = try gpa.alloc(u8, width * height * 4);
    const scratch = try gpa.create(svg.Scratch);
    try svg.render(bytes, scratch, width, height, pixels, 0xff000000);
    return pixels;
}
