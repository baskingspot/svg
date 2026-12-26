//! The renderer that the score measures.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const Document = @import("svg").Document;

const FontDirectory = @import("FontDirectory.zig");

/// The files that a document links to.
pub const Neighbors = struct {
    io: Io,
    /// The document itself.
    path: []const u8,

    pub fn load(
        context: ?*anyopaque,
        arena: Allocator,
        link: []const u8,
    ) Allocator.Error!?[]const u8 {
        const self: *const Neighbors = @ptrCast(@alignCast(context));
        const dir = Io.Dir.path.dirname(self.path) orelse ".";
        const path = try Io.Dir.path.join(arena, &.{ dir, link });
        return Io.Dir.cwd().readFileAlloc(self.io, path, arena, .unlimited) catch |err|
            switch (err) {
                error.OutOfMemory => |e| e,
                // resvg does not get files from the network either.
                else => null,
            };
    }
};

/// Take fonts from the directory next to the suite's root, which is above the file's.
fn fontPath(gpa: Allocator, path: []const u8) ![]const u8 {
    const end = std.mem.findLast(u8, path, "tests/tests/") orelse return error.NoFonts;
    return std.mem.concat(gpa, u8, &.{ path[0..end], "tests/fonts" });
}

/// Return tightly packed premultiplied BGRA8. An error counts as refused.
pub fn draw(gpa: Allocator, io: Io, path: []const u8, width: usize, height: usize) ![]const u8 {
    const bytes = try Io.Dir.cwd().readFileAlloc(io, path, gpa, .unlimited);
    var neighbors: Neighbors = .{ .io = io, .path = path };
    var directory: FontDirectory = .{ .io = io, .path = try fontPath(gpa, path) };
    var document: Document = try .parse(gpa, bytes, .{
        .loader = .{ .context = &neighbors, .load = Neighbors.load },
        .fonts = directory.fonts(),
    });
    if (directory.failure) |err| return err;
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
