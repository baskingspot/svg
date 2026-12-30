//! What a link to an image leads to: pixels, or another document. Builder.zig
//! adds it to the tree for `<image>`, and FilterBuilder.zig for `<feImage>`.

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;

const features = @import("options");

const Builder = @import("Builder.zig");
const Error = Builder.Error;
const Document = @import("Document.zig");
const Elements = @import("Elements.zig");
const gzip = @import("gzip.zig");
const Image = @import("Image.zig");
const outline = @import("outline.zig");
const Transform = @import("Transform.zig");
const Tree = @import("Tree.zig");
const Box = Tree.Box;
const value = @import("value.zig");

const Picture = @This();

/// In pixels.
width: f64,
height: f64,
/// How much deeper drawing goes, as with a clip path.
depth: usize,
content: union(enum) { image: *const Image.Source, tree: Tree.Group },

/// What load found, for elements and for links as written.
pub const Cache = struct {
    elements: std.AutoHashMapUnmanaged(*const Elements.Element, ?Picture),
    links: std.StringHashMapUnmanaged(?Picture),

    pub const empty: Cache = .{ .elements = .empty, .links = .empty };
};

/// What the `href` of an element leads to. Null if that is nothing to draw,
/// which includes files that are broken or that the build cannot read.
pub fn load(builder: *Builder, element: *const Elements.Element) Error!?Picture {
    // References can repeat an element with a long link more often than the file is long.
    if (builder.pictures.elements.get(element)) |known| {
        if (known) |picture| try builder.reenter(picture.depth);
        return known;
    }
    const link = element.get(.href) orelse return null;
    const picture = builder.pictures.links.get(link) orelse found: {
        const found = try follow(builder, link);
        try builder.pictures.links.put(builder.scratch, link, found);
        break :found found;
    };
    try builder.pictures.elements.put(builder.scratch, element, picture);
    if (picture) |found| try builder.reenter(found.depth);
    return picture;
}

fn follow(builder: *Builder, link: []const u8) Error!?Picture {
    const bytes = if (try Data.parse(builder.scratch, link)) |data| bytes: {
        if (!data.isKnown()) {
            if (std.ascii.startsWithIgnoreCase(data.mime, "image/"))
                builder.unsupported.insert(.image);
            return null;
        }
        break :bytes data.bytes orelse return null;
    } else bytes: {
        if (mem.startsWith(u8, mem.trimStart(u8, link, " "), "#")) return null;
        const loader = builder.options.loader orelse return null;
        break :bytes try loader.load(loader.context, builder.scratch, link) orelse return null;
    };
    const format = Image.Format.detect(bytes) orelse return document(builder, bytes, .{});
    const limit = &builder.options.limits.pixels;
    const source = try builder.arena.create(Image.Source);
    source.* = Image.Source.open(builder.scratch, format, bytes, limit) catch |err| switch (err) {
        error.OutOfMemory, error.LimitExceeded => |e| return e,
        error.InvalidImage => return null,
        error.Unsupported => {
            builder.unsupported.insert(.image);
            return null;
        },
    };
    // The document outlives the link, and what a loader returned.
    source.content.file.bytes = try builder.arena.dupe(u8, bytes);
    return .{
        .width = @floatFromInt(source.width),
        .height = @floatFromInt(source.height),
        .depth = 0,
        .content = .{ .image = source },
    };
}

// ast-grep-ignore: public-struct-field-default -- options: fragment and font policy
pub const Part = struct {
    /// The id of an element, if the rest is not to be drawn.
    only: ?[]const u8 = null,
    /// A glyph has none, or it could contain itself.
    fonts: bool = true,
};

/// An SVG image inherits nothing and loads no other files, as SVG asks, so it
/// cannot contain itself. It shares the limits of the document around it.
pub fn document(builder: *Builder, bytes: []const u8, part: Part) Error!?Picture {
    const depth = builder.depth;
    try builder.enter();
    defer builder.depth = depth;
    var options = builder.options.*;
    options.current_color = (Document.Options{}).current_color;
    options.loader = null;
    if (!part.fonts) options.fonts = null;
    defer builder.options.limits = options.limits;
    const plain = gzip.unpack(builder.scratch, bytes, &options.limits.unpacked) catch |err|
        switch (err) {
            error.OutOfMemory, error.LimitExceeded => |e| return e,
            error.InvalidGzip => return null,
            error.UnsupportedGzip => {
                builder.unsupported.insert(.image);
                return null;
            },
        };
    const elements = Elements.parse(builder.scratch, plain, &options.limits) catch |err|
        switch (err) {
            error.OutOfMemory, error.LimitExceeded => |e| return e,
            error.InvalidXml, error.InvalidSvg => return null,
        };
    var inner: Builder = .init(
        builder.arena,
        builder.scratch,
        &elements,
        &options,
        builder.typefaces,
    );
    inner.only = part.only;
    inner.nodes = builder.nodes;
    inner.depth = builder.depth;
    inner.deepest = builder.depth;
    defer builder.nodes = inner.nodes;
    const tree = inner.build() catch |err| switch (err) {
        error.OutOfMemory, error.LimitExceeded => |e| return e,
        error.InvalidSize => return null,
    };
    builder.unsupported.setUnion(inner.unsupported);
    return .{
        .width = tree.width,
        .height = tree.height,
        .depth = inner.deepest - depth,
        .content = .{ .tree = tree.root },
    };
}

/// Add the picture with a transform from its own units, and nothing around it.
pub fn addPlain(
    picture: *const Picture,
    builder: *Builder,
    group: *Tree.Group,
    transform: Transform,
) Error!void {
    const all: Box = .{ .left = 0, .top = 0, .right = picture.width, .bottom = picture.height };
    const shown = all.map(transform);
    const node = try builder.pathNode(try outline.rect(builder.arena, shown, 0, 0), shown);
    const area = node.content.path;
    node.content = switch (picture.content) {
        .image => |source| .{ .image = .{
            .area = area,
            .source = source,
            .transform = transform,
            .smoothing = .cubic,
        } },
        .tree => |tree| content: {
            var own = tree;
            own.transform = transform.multiply(tree.transform);
            break :content .{ .group = own };
        },
    };
    group.append(node);
}

// ast-grep-ignore: public-struct-field-default -- options: SVG aspect and visibility
pub const Place = struct {
    /// Where it goes. It needs an area.
    box: Box,
    aspect: value.AspectRatio = .{},
    smoothing: Image.Smoothing = .cubic,
    /// What does not show still has a box.
    visible: bool = true,
};

/// Add the picture to a group that is not closed yet.
pub fn add(
    picture: *const Picture,
    builder: *Builder,
    group: *Tree.Group,
    place: Place,
) Error!void {
    const own: value.ViewBox = .{
        .x = 0,
        .y = 0,
        .width = picture.width,
        .height = picture.height,
    };
    var transform = Builder.fit(own, place.aspect, place.box.width(), place.box.height());
    transform.e += place.box.left;
    transform.f += place.box.top;
    const all: Box = .{ .left = 0, .top = 0, .right = own.width, .bottom = own.height };
    const shown = if (place.aspect.fit == .slice) place.box else all.map(transform);
    const node = try builder.pathNode(try outline.rect(builder.arena, shown, 0, 0), shown);
    const area = node.content.path;
    if (place.visible) switch (picture.content) {
        .image => |source| node.content = .{ .image = .{
            .area = area,
            .source = source,
            .transform = transform,
            .smoothing = place.smoothing,
        } },
        .tree => |tree| {
            const content = try builder.arena.create(Tree.Node);
            content.* = .init(.{ .group = tree });
            content.content.group.transform = transform.multiply(tree.transform);
            // What it draws does not blend with what is below, nor go beyond its
            // box, which is also what effects of the element refer to.
            var around: Tree.Group = .{
                .isolate = true,
                .clip = try builder.viewport(shown),
                .object_box = @as(?Box, shown),
            };
            around.append(content);
            around.close();
            node.content = .{ .group = around };
        },
    };
    group.append(node);
}

/// A `data:` link, read as the URL and Fetch standards ask.
const Data = struct {
    mime: []const u8,
    /// Null if they are not the base64 that the link promises.
    bytes: ?[]const u8,

    /// Null for any other link.
    fn parse(arena: Allocator, link: []const u8) Allocator.Error!?Data {
        const url = mem.trim(u8, link, &blank);
        if (!std.ascii.startsWithIgnoreCase(url, "data:")) return null;
        const whole = url["data:".len..];
        const rest = whole[0 .. mem.findScalar(u8, whole, '#') orelse whole.len];
        const kind, const body = mem.cutScalar(u8, rest, ',') orelse
            return .{ .mime = "", .bytes = null };
        var parts = mem.splitScalar(u8, kind, ';');
        const mime = mem.trim(u8, parts.first(), &blank);
        var last: []const u8 = "";
        while (parts.next()) |part| last = part;
        const is_base64 = std.ascii.eqlIgnoreCase(mem.trim(u8, last, &blank), "base64");
        const bytes = percent(try arena.dupe(u8, body));
        return .{ .mime = mime, .bytes = if (is_base64) base64(bytes) else bytes };
    }

    const blank = blank: {
        var characters: [' ' + 1]u8 = undefined;
        for (&characters, 0..) |*c, i| c.* = i;
        break :blank characters;
    };

    /// Whether resvg reads such a file. What is in it decides how, since the type is often wrong.
    fn isKnown(data: Data) bool {
        // Text is what a link without a valid type counts as.
        if (mem.findScalar(u8, data.mime, '/') == null) return true;
        for ([_][]const u8{
            "image/png",  "image/jpeg",    "image/jpg",  "image/gif",
            "image/webp", "image/svg+xml", "text/plain",
        }) |known| if (std.ascii.eqlIgnoreCase(known, data.mime)) return true;
        return false;
    }

    /// Decode in place, and drop line breaks.
    fn percent(bytes: []u8) []u8 {
        var len: usize = 0;
        var i: usize = 0;
        while (i < bytes.len) : (i += 1) {
            const c = bytes[i];
            if (c == '\t' or c == '\n' or c == '\r') continue;
            bytes[len] = c;
            if (c == '%' and bytes.len - i > 2) if (hex(bytes[i + 1])) |high|
                if (hex(bytes[i + 2])) |low| {
                    bytes[len] = high * 16 + low;
                    i += 2;
                };
            len += 1;
        }
        return bytes[0..len];
    }

    fn hex(c: u8) ?u8 {
        return std.fmt.charToDigit(c, 16) catch null;
    }

    /// Decode in place, without white space. The padding may be missing.
    fn base64(bytes: []u8) ?[]u8 {
        var bits: u32 = 0;
        var digits: usize = 0;
        var padding: usize = 0;
        var len: usize = 0;
        for (bytes) |c| {
            if (std.ascii.isWhitespace(c)) continue;
            if (c == '=') {
                padding += 1;
                continue;
            }
            const digit = std.base64.standard.Decoder.char_to_index[c];
            if (digit == 0xff or padding != 0) return null;
            bits = bits << 6 | digit;
            digits += 1;
            // Every digit but the first of four completes a byte.
            if (digits % 4 == 1) continue;
            bytes[len] = @truncate(bits >> @intCast(6 - 2 * ((digits - 1) % 4)));
            len += 1;
        }
        if (digits % 4 == 1) return null;
        if (padding != 0 and (padding > 2 or (digits + padding) % 4 != 0)) return null;
        return bytes[0..len];
    }
};

fn expectData(mime: []const u8, bytes: ?[]const u8, link: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const data = (try Data.parse(arena.allocator(), link)).?;
    try testing.expectEqualStrings(mime, data.mime);
    if (bytes) |b| try testing.expectEqualStrings(b, data.bytes.?) else try testing.expectEqual(
        null,
        data.bytes,
    );
}

test "data links in base64 and in percent signs" {
    try expectData("image/png", "light work.", "data:image/png;base64,bGlnaHQgd29yay4=");
    try expectData("image/png", "light work", " DATA:image/png ;x=y; BASE64,bGln aHQg\nd29yaw");
    try expectData("image/png", "light wor", "data:image/png;base64,bGlnaHQgd29y");
    try expectData("image/png", "light w", "data:image/png;base64,bGlnaHQgdw%3D%3d#x");
    try expectData("image/svg+xml", "<a b='%'/>%4", "data:image/svg+xml;utf8,%3Ca b='%'/%3e%4#,");
    try expectData("", "", "data:,");
    // One digit is no byte, and padding only completes four digits at the end.
    for ([_][]const u8{ "bGlna", "bGln=", "bGk=x", "bG=", "bA===", "bGl-" }) |bad| {
        const link = try mem.concat(testing.allocator, u8, &.{ "data:;base64,", bad });
        defer testing.allocator.free(link);
        try expectData("", null, link);
    }
    try testing.expectEqual(null, try Data.parse(testing.failing_allocator, "a.png?data:,"));
}

const head = "<svg xmlns='http://www.w3.org/2000/svg' ";

/// Two pixels, red and a blue that lets half through.
const png = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAIAAAABCAYAAAD0In+KAAAADklEQVR42mP4z" ++
    "8AAQg0AD3oDfmqBMeEAAAAASUVORK5CYII=";

/// A lime rectangle in a file of one pixel.
const svgz = "H4sIAAAAAAAC/0WMMQ6AIBDAvsJ2G4c6aYDPKAIJqIGL5/OFwbg1aVNdby+enI5qIBBdCyIzS57k" ++
    "WTyOSilsBQiOGwU" ++
    "DA4jgog/U0eriVvrU/KuGe0zJQIrZAVrdH/YFwUwF0msAAAA=";

/// Draw a file on pixels as 0xAARRGGBB, premultiplied, one row of them.
fn draw(gpa: Allocator, bytes: []const u8, options: Document.Options, pixels: []u32) !void {
    var parsed: Document = try .parse(gpa, bytes, options);
    defer parsed.deinit(gpa);
    try testing.expectEqual(0, parsed.unsupported.count());
    try parsed.render(gpa, .{
        .pixels = mem.sliceAsBytes(pixels),
        .width = pixels.len,
        .height = 1,
        .format = .bgra8_premul,
    });
}

fn expectPixels(body: []const u8, options: Document.Options, comptime expected: []const u32) !void {
    const gpa = testing.allocator;
    const bytes = try mem.concat(gpa, u8, &.{ head, body, "</svg>" });
    defer gpa.free(bytes);
    var pixels: [expected.len]u32 = undefined;
    try draw(gpa, bytes, options, &pixels);
    try testing.expectEqualSlices(u32, expected, &pixels);
}

test "image-rendering decides how pixels grow, and one in its own size stays sharp" {
    if (!features.image) return error.SkipZigTest;
    const red = 0xffff0000;
    const blue = 0x80000080;
    try expectPixels("viewBox='0 0 4 1'><image x='1' href='" ++ png ++ "'/>", .{}, //
        &.{ 0, red, blue, 0 });
    const place = "viewBox='0 0 4 1'><image width='4' height='1' preserveAspectRatio='none' ";
    try expectPixels(place ++ "image-rendering='optimizeSpeed' href='" ++ png ++ "'/>", .{}, //
        &.{ red, red, blue, blue });
    // A quarter and three quarters of the way between the two.
    try expectPixels(place ++ "style='image-rendering:smooth' href='" ++ png ++ "'/>", .{}, //
        &.{ red, 0xdfbf0020, 0xa0400060, blue });
}

test "feImage fits an image to its part of the filter, or to all of it" {
    if (!features.image) return error.SkipZigTest;
    const red = 0xffff0000;
    const blue = 0x80000080;
    const start = "viewBox='0 0 4 1'><rect width='1' height='1' filter='url(#f)'/>" ++
        "<filter id='f' x='0' y='0' width='4' height='1'><feImage image-rendering='optimizeSpeed' ";
    try expectPixels(start ++ "x='1' width='2' href='" ++ png ++ "'/></filter>", .{}, //
        &.{ 0, red, blue, 0 });
    try expectPixels(start ++ "preserveAspectRatio='none' href='" ++ png ++ "'/></filter>", .{}, //
        &.{ red, red, blue, blue });
}

test "GIF, WebP and JPEG files draw whatever type the link names" {
    if (!features.image) return error.SkipZigTest;
    const start = "viewBox='0 0 2 1'><image width='2' height='2' href='data:image/png;base64,";
    try expectPixels(start ++
        "R0lGODlhAgACAPECAP8AAAAA/////wAAACH5BAAAAAAALAAAAAACAAIAAAICRFwAOw=='/>", .{}, //
        &.{ 0xffff0000, 0xff0000ff });
    try expectPixels(start ++
        "UklGRh4AAABXRUJQVlA4TBEAAAAvAUAAAA8Q87//8x8OMqL/AQA='/>", .{}, //
        &.{ 0xffff0000, 0xff0000ff });
    try expectPixels(start ++
        "/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAMCAgICAgMCAgIDAwMDBAYEBAQEBAgGBgUGCQgKCgkICQkK" ++
        "DA8MCgsOCwkJDRENDg8QEBEQCgwSExIQEw8QEBD/wAALCAABAAEBAREA/8QAFAABAAAAAAAAAAAA" ++
        "AAAAAAAAAP/EABQQAQAAAAAAAAAAAAAAAAAAAAD/2gAIAQEAAD8AP//Z'/>", .{}, //
        &.{ 0xff808080, 0xff808080 });
}

const Files = struct {
    calls: usize = 0,

    fn load(context: ?*anyopaque, arena: Allocator, link: []const u8) Allocator.Error!?[]const u8 {
        const self: *Files = @ptrCast(@alignCast(context));
        self.calls += 1;
        if (!mem.eql(u8, link, "a b&.svg")) return null;
        const bytes = try arena.dupe(u8, head ++
            \\width='2' height='1'><rect width='1' height='1' fill='currentColor'/>
            \\<path d='M1 0h9v9h-9' fill='#00f'/><image width='9' height='9' href='a b&amp;.svg'/>
            \\</svg>
        );
        return bytes;
    }
};

test "an SVG image stays in its box, inherits nothing and loads nothing" {
    var files: Files = .{};
    try expectPixels(
        \\viewBox='0 0 5 1' color='red' fill='red'><image id='a' x='1' href='a b&amp;.svg'/>
        \\<image href='missing.svg'/><image href='#a'/><use href='#a' x='3'/>
        \\<image x='4' width='1' height='1' href='a b&amp;.svg' visibility='hidden'/>
    , .{
        .current_color = 0xffffffff,
        .loader = .{ .context = &files, .load = Files.load },
    }, &.{ 0, 0xff000000, 0xff0000ff, 0, 0xff000000 });
    // Once for each link.
    try testing.expectEqual(2, files.calls);
}

test "a file is decoded when it is drawn, and draws nothing if its pixels are broken" {
    if (!features.image) return error.SkipZigTest;
    const gpa = testing.allocator;
    // The document must not need what the loader returned.
    const Loader = struct {
        fn load(context: ?*anyopaque, _: Allocator, _: []const u8) Allocator.Error!?[]const u8 {
            const bytes: *const []const u8 = @ptrCast(@alignCast(context));
            return bytes.*;
        }
    };
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var bytes: []u8 = @constCast((try Data.parse(arena.allocator(), png)).?.bytes.?);
    const file = head ++ "viewBox='0 0 4 1'><image href='a.png'/><image x='2' href='a.png'/></svg>";
    for ([_]bool{ false, true }) |is_broken| {
        // In the middle of the compressed pixels.
        if (is_broken) bytes[45] ^= 0xff;
        const good = try gpa.dupe(u8, bytes);
        defer gpa.free(good);
        var parsed: Document = try .parse(gpa, file, .{
            .loader = .{ .context = @ptrCast(&bytes), .load = Loader.load },
        });
        defer parsed.deinit(gpa);
        @memset(bytes, 0);
        defer @memcpy(bytes, good);
        try testing.expectEqual(0, parsed.unsupported.count());
        var pixels: [4]u32 = undefined;
        try parsed.render(gpa, .{
            .pixels = mem.sliceAsBytes(&pixels),
            .width = 4,
            .height = 1,
            .format = .bgra8_premul,
        });
        const red = 0xffff0000;
        const blue = 0x80000080;
        const expected: [4]u32 = if (is_broken) @splat(0) else .{ red, blue, red, blue };
        try testing.expectEqualSlices(u32, &expected, &pixels);
    }
}

test "compressed documents and images, whole or broken" {
    if (!features.gzip) return error.SkipZigTest;
    const link = "data:image/svg+xml;base64," ++ svgz;
    try expectPixels("viewBox='0 0 2 1'><image href='" ++ link ++ "'/>", .{}, //
        &.{ 0xff00ff00, 0 });
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const file: []u8 = @constCast((try Data.parse(arena.allocator(), link)).?.bytes.?);
    var pixels: [1]u32 = undefined;
    try draw(testing.allocator, file, .{}, &pixels);
    try testing.expectEqual(0xff00ff00, pixels[0]);
    for ([_]usize{ 2, 17, 40, file.len - 1 }) |len| try testing.expectError(
        error.InvalidGzip,
        draw(testing.allocator, file[0..len], .{}, &pixels),
    );
    // The last byte that fits, and one less.
    const size = mem.readInt(u32, file[file.len - 4 ..][0..4], .little);
    try draw(testing.allocator, file, .{ .limits = .{ .unpacked = size } }, &pixels);
    try testing.expectError(error.LimitExceeded, draw(
        testing.allocator,
        file,
        .{ .limits = .{ .unpacked = size - 1 } },
        &pixels,
    ));
}

test "images share the limits of the document" {
    const gpa = testing.allocator;
    var pixels: [1]u32 = undefined;
    // Each document is an image in the next one.
    var link: std.ArrayList(u8) = .empty;
    defer link.deinit(gpa);
    try link.appendSlice(gpa, head ++ "width='1' height='1'><rect width='1' height='1'/></svg>");
    for (0..3) |_| {
        const old = try link.toOwnedSlice(gpa);
        defer gpa.free(old);
        try link.appendSlice(gpa, head ++ "width='1' height='1'><image href='data:image/svg+xml,");
        for (old) |c| if (std.ascii.isAlphanumeric(c)) try link.append(gpa, c) else {
            try link.print(gpa, "%{x:0>2}", .{c});
        };
        try link.appendSlice(gpa, "'/></svg>");
    }
    // Three images and what is in the last, with one more step into each image.
    try draw(gpa, link.items, .{ .limits = .{ .nodes = 4, .depth = 7, .elements = 8 } }, &pixels);
    try testing.expectEqual(0xff000000, pixels[0]);
    for ([_]Document.Limits{ .{ .nodes = 3 }, .{ .depth = 6 }, .{ .elements = 7 } }) |limits|
        try testing.expectError(
            error.LimitExceeded,
            draw(gpa, link.items, .{ .limits = limits }, &pixels),
        );

    // One that is known already may still go too deep in another place.
    const again = head ++ "width='1' height='1'><image id='a' href='data:image/svg+xml," ++
        "%3Csvg xmlns=%22http://www.w3.org/2000/svg%22 width=%221%22 height=%221%22>" ++
        "%3Cg>%3Cg>%3Crect width=%221%22 height=%221%22/>%3C/g>%3C/g>%3C/svg>'/>" ++
        "<g><use href='#a'/></g></svg>";
    try draw(gpa, again, .{ .limits = .{ .depth = 7 } }, &pixels);
    try testing.expectError(
        error.LimitExceeded,
        draw(gpa, again, .{ .limits = .{ .depth = 6 } }, &pixels),
    );

    if (!features.image) return error.SkipZigTest;
    const twice = head ++ "viewBox='0 0 1 1'><image href='" ++ png ++ "'/><image href='" ++ png;
    try draw(gpa, twice ++ "'/></svg>", .{ .limits = .{ .pixels = 2 } }, &pixels);
    try testing.expectError(
        error.LimitExceeded,
        draw(gpa, twice ++ "#2'/></svg>", .{ .limits = .{ .pixels = 3 } }, &pixels),
    );
    // 60,000 by 60,000 pixels in 68 bytes.
    try testing.expectError(error.LimitExceeded, draw(gpa, head ++
        "viewBox='0 0 1 1'><image href='data:;base64,iVBORw0KGgoAAAANSUhEUgAA6mAAAOpgCAYAAACA0n" ++
        "VCAAAAC0lEQVR42mNgAAIAAAUAAen63NgAAAAASUVORK5CYII='/></svg>", .{}, &pixels));
}

test "running out of memory in an image leaks nothing" {
    if (!features.image or !features.gzip) return error.SkipZigTest;
    const bytes = head ++ "viewBox='0 0 1 1'><image href='" ++ png ++
        "'/><image href='data:image/svg+xml;base64," ++ svgz ++ "'/></svg>";
    var pixels: [1]u32 = undefined;
    try testing.checkAllAllocationFailures(
        testing.allocator,
        draw,
        .{ bytes, Document.Options{}, &pixels },
    );
}

test "without decoders, files that need one are unsupported and SVG images draw" {
    const gpa = testing.allocator;
    var expected: Document.Features = .empty;
    if (!features.image) expected.insert(.image);
    var parsed: Document = try .parse(gpa, head ++ "width='1' height='1'><image href='" ++ png ++
        "'/></svg>", .{});
    defer parsed.deinit(gpa);
    try testing.expectEqualDeep(expected, parsed.unsupported);

    expected = .empty;
    if (!features.gzip) expected.insert(.image);
    var compressed: Document = try .parse(gpa, head ++
        "width='1' height='1'><image href='data:image/svg+xml;base64," ++ svgz ++ "'/></svg>", .{});
    defer compressed.deinit(gpa);
    try testing.expectEqualDeep(expected, compressed.unsupported);
    var pixels: [1]u32 = undefined;
    const file = "\x1f\x8b" ++ @as([30]u8, @splat(0));
    try testing.expectError(
        if (features.gzip) error.InvalidGzip else error.UnsupportedGzip,
        draw(gpa, file, .{}, &pixels),
    );
    try expectPixels("viewBox='0 0 1 1'><image href='data:image/svg+xml," ++
        "%3Csvg xmlns=%22http://www.w3.org/2000/svg%22 width=%221%22 height=%221%22>" ++
        "%3Cpath fill=%22red%22 d=%22M0 0h1v1h-1%22/>%3C/svg>'/>", .{}, &.{0xffff0000});
}
