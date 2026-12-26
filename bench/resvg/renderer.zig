//! The renderer that the score measures.

const std = @import("std");

const Document = @import("svg").Document;

/// Return tightly packed premultiplied BGRA8. An error counts as refused.
pub fn draw(gpa: std.mem.Allocator, bytes: []const u8, width: usize, height: usize) ![]const u8 {
    var document: Document = try .parse(gpa, bytes, .{});
    defer document.deinit(gpa);
    if (document.unsupported.count() != 0) return error.Unsupported;
    const pixels = try gpa.alloc(u8, width * height * 4);
    try document.render(gpa, .{
        .pixels = pixels,
        .width = width,
        .height = height,
        .format = .bgra8_premul,
    });
    return pixels;
}
