//! An SVG document, ready to draw at any size. It follows resvg where SVG
//! leaves a choice or where files get SVG wrong.

const std = @import("std");
const math = std.math;
const Allocator = std.mem.Allocator;
const testing = std.testing;

const Builder = @import("Builder.zig");
const Elements = @import("Elements.zig");
const Layer = @import("Layer.zig");
const Renderer = @import("Renderer.zig");
const Transform = @import("Transform.zig");
const Tree = @import("Tree.zig");

const Document = @This();

arena: std.heap.ArenaAllocator.State,
tree: Tree,
/// The size that the file asks for, in pixels.
width: f32,
height: f32,
/// What the file uses that render leaves out.
unsupported: Features,

pub const Feature = enum {
    blend_mode,
    filter,
    foreign_object,
    image,
    marker,
    mask,
    pattern,
    text,
    vector_effect,
};
pub const Features = std.EnumSet(Feature);

pub const Options = struct {
    /// What currentColor means outside of the file, as 0xAARRGGBB.
    current_color: u32 = 0xff000000,
    /// In pixels, for lengths relative to it.
    font_size: f32 = 12,
    /// The languages that systemLanguage may name, without a region to mean all.
    languages: []const []const u8 = &.{"en"},
    /// Without it, links that leave the document lead nowhere.
    loader: ?Loader = null,
    limits: Limits = .{},
};

/// Gets the files that a document links to, such as images. svg never opens any itself.
pub const Loader = struct {
    context: ?*anyopaque = null,
    /// Return the bytes behind a link, which is as written but without entities,
    /// or null to draw nothing. They must last until parse returns, as they do
    /// if they come from the arena.
    load: *const fn (
        context: ?*anyopaque,
        arena: Allocator,
        link: []const u8,
    ) Allocator.Error!?[]const u8,
};

/// Files beyond them fail with error.LimitExceeded.
pub const Limits = struct {
    elements: usize = 1_000_000,
    /// Attributes of one element.
    attributes: usize = 256,
    /// Bytes that entities expand to.
    entities: usize = 8 << 20,
    /// Steps to compare the selectors of style sheets with elements.
    style: u64 = 1 << 28,
    /// Elements to draw, where references repeat some.
    nodes: usize = 1_000_000,
    /// Elements and references inside each other.
    depth: usize = 256,
};

pub const ParseError = Allocator.Error || error{
    InvalidXml,
    InvalidSvg,
    InvalidSize,
    LimitExceeded,
};
pub const RenderError = Allocator.Error || error{ InvalidSize, OutputTooSmall, LimitExceeded };

/// The document keeps nothing of bytes or options. To use its memory again for
/// the next one, pass the allocator of an arena and reset that instead of deinit.
pub fn parse(gpa: Allocator, bytes: []const u8, options: Options) ParseError!Document {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const elements: Elements = try .parse(scratch.allocator(), bytes, options.limits);
    var builder: Builder = .{
        .arena = arena.allocator(),
        .scratch = scratch.allocator(),
        .elements = &elements,
        .options = &options,
    };
    const tree = try builder.build();
    return .{
        .arena = arena.state,
        .tree = tree,
        .width = tree.width,
        .height = tree.height,
        .unsupported = builder.unsupported,
    };
}

pub fn deinit(self: *Document, gpa: Allocator) void {
    self.arena.promote(gpa).deinit();
    self.* = undefined;
}

pub const Format = enum {
    rgba8,
    rgba8_premul,
    bgra8,
    bgra8_premul,
    /// Only alpha.
    a8,

    pub fn bytesPerPixel(format: Format) usize {
        return if (format == .a8) 1 else 4;
    }
};

pub const Target = struct {
    pixels: []u8,
    width: usize,
    height: usize,
    /// Bytes from one row to the next. The rows follow each other by default.
    stride: ?usize = null,
    format: Format = .rgba8,
    /// About how many pixels and edges to draw in all before it fails with
    /// error.LimitExceeded.
    work_max: u64 = 1 << 32,
};

/// The side of an image.
pub const side_max = 2047;

/// Replace the pixels with the document, as large as fits and in the middle. An
/// error leaves them as they were. Threads may draw the same document at once.
pub fn render(self: *const Document, gpa: Allocator, target: Target) RenderError!void {
    const width = target.width;
    const height = target.height;
    if (width == 0 or height == 0 or width > side_max or height > side_max)
        return error.InvalidSize;
    const row_len = width * target.format.bytesPerPixel();
    const stride = target.stride orelse row_len;
    if (stride < row_len or target.pixels.len < row_len or
        (target.pixels.len - row_len) / stride < height - 1) return error.OutputTooSmall;
    var canvas: Layer = try .init(gpa, .{
        .left = 0,
        .top = 0,
        .right = @intCast(width),
        .bottom = @intCast(height),
    });
    defer canvas.deinit(gpa);
    var renderer: Renderer = try .init(gpa, target.work_max);
    defer renderer.deinit();
    try renderer.draw(&self.tree.root, self.fit(width, height), .{
        .layer = &canvas,
        .box = canvas.box,
    });
    for (0..height) |y| write(
        target.format,
        target.pixels[y * stride ..][0..row_len],
        canvas.pixels[y * width ..][0..width],
    );
}

fn fit(self: *const Document, width: usize, height: usize) Transform {
    const w: f64 = @floatFromInt(width);
    const h: f64 = @floatFromInt(height);
    const x = w / self.width;
    const y = h / self.height;
    const scale = @min(x, y);
    const left = w - self.width * scale;
    const top = h - self.height * scale;
    // Whoever rounded the size of the image wants no gap for the rest of a pixel.
    if (left < 1 and top < 1) return .{ .a = x, .d = y };
    return .{ .a = scale, .d = scale, .e = left / 2, .f = top / 2 };
}

fn write(format: Format, out: []u8, pixels: []const Layer.Pixel) void {
    switch (format) {
        .a8 => for (out, pixels) |*o, p| {
            o.* = p[3];
        },
        .bgra8_premul => @memcpy(out, @as([]const u8, @ptrCast(pixels))),
        inline else => |f| for (pixels, 0..) |p, i| {
            var q = p;
            if (f == .rgba8 or f == .bgra8) for (q[0..3]) |*channel| {
                const alpha: u32 = @max(1, p[3]);
                channel.* = @intCast((@as(u32, channel.*) * 255 + alpha / 2) / alpha);
            };
            if (f == .rgba8 or f == .rgba8_premul) std.mem.swap(u8, &q[0], &q[2]);
            out[i * 4 ..][0..4].* = q;
        },
    }
}

test {
    _ = Builder;
    _ = Elements;
    _ = Layer;
    _ = Renderer;
    _ = Tree;
}
