//! A pull parser for XML 1.0 with namespaces, in UTF-8. It reads the entities that
//! a file declares in its DOCTYPE and fetches nothing. Strings borrow the input
//! unless a reference or a line ending changes them. Those are in the arena.

const std = @import("std");
const ArrayList = std.ArrayList;
const print = std.debug.print;
const mem = std.mem;
const Allocator = std.mem.Allocator;
const testing = std.testing;

pub const Error = error{ InvalidXml, LimitExceeded } || Allocator.Error;

// ast-grep-ignore: public-struct-field-default -- options bag: XML readers override one limit
pub const Options = struct {
    /// Of one element. Each is compared with the others.
    max_attributes: usize = 256,
    /// Bytes that all references to entities stand for.
    max_expansion: usize = 8 << 20,
};

/// Entities inside entities. This also ends circles.
const nesting_max = 10;
/// Declarations of a prefix that count at one place.
const bindings_max = 256;

pub const Namespace = enum {
    /// Nothing declares one. An empty declaration is .other, so that a rect in it is
    /// not taken for one of a file that forgot its namespace.
    none,
    svg,
    xlink,
    xml,
    other,
};

pub const Attribute = struct { namespace: Namespace, name: []const u8, value: []const u8 };

pub const Element = struct {
    namespace: Namespace,
    /// Without its prefix, like the names of attributes.
    name: []const u8,
    /// Expires on the next call. Its strings do not.
    attributes: []const Attribute,

    /// The value of an attribute without a prefix.
    pub fn get(element: Element, name: []const u8) ?[]const u8 {
        for (element.attributes) |attr| {
            if (attr.namespace == .none and mem.eql(u8, attr.name, name)) return attr.value;
        }
        return null;
    }
};

pub const Event = union(enum) {
    start: Element,
    /// Of the innermost element.
    end,
    /// All characters between two tags, however comments, CDATA sections and
    /// entities divide them.
    text: []const u8,
};

pub const Reader = struct {
    arena: Allocator,
    rest: []const u8,
    max_attributes: usize,
    /// Bytes that entities may still add.
    expansion: usize,
    entities: std.StringHashMapUnmanaged([]const u8),
    /// Where to go on after each entity around the current place.
    returns: [nesting_max]Return,
    nesting: usize,
    open: ArrayList(Open),
    bindings: ArrayList(Binding),
    attributes: ArrayList(Attribute),
    seen_root: bool,
    /// The last tag was empty.
    pending_end: bool,

    const Return = struct { rest: []const u8, depth: usize };
    const Open = struct { name: []const u8, bindings: usize };
    const Binding = struct { prefix: []const u8, namespace: Namespace };

    /// The arena must outlive the strings of all events.
    pub fn init(arena: Allocator, bytes: []const u8, options: Options) Error!Reader {
        try validate(bytes);
        var self: Reader = .{
            .arena = arena,
            .rest = mem.cutPrefix(u8, bytes, "\xef\xbb\xbf") orelse bytes,
            .max_attributes = options.max_attributes,
            .expansion = options.max_expansion,
            .entities = .empty,
            .returns = undefined,
            .nesting = 0,
            .open = .empty,
            .bindings = .empty,
            .attributes = .empty,
            .seen_root = false,
            .pending_end = false,
        };
        try self.declaration();
        try self.notes();
        if (self.take("<!DOCTYPE")) try self.doctype();
        return self;
    }

    /// Read through null to know that the document is well formed.
    pub fn next(self: *Reader) Error!?Event {
        if (self.pending_end) {
            self.pending_end = false;
            return self.close();
        }
        if (self.open.items.len == 0) {
            try self.notes();
            if (self.rest.len == 0 and self.seen_root) return null;
            if (self.seen_root) return error.InvalidXml;
        } else {
            const text = try self.characters();
            if (text.len != 0) return .{ .text = text };
        }
        const event = try self.tag();
        return event;
    }

    fn close(self: *Reader) Event {
        self.bindings.shrinkRetainingCapacity(self.open.pop().?.bindings);
        return .end;
    }

    fn tag(self: *Reader) Error!Event {
        if (!self.take("<")) return error.InvalidXml;
        if (self.take("/")) {
            const name = try readName(&self.rest);
            _ = self.space();
            if (!self.take(">")) return error.InvalidXml;
            const depth = self.open.items.len;
            // An entity must close what it opens and nothing else.
            const outside = if (self.nesting == 0) 0 else self.returns[self.nesting - 1].depth;
            if (depth == outside) return error.InvalidXml;
            if (!mem.eql(u8, name.full, self.open.items[depth - 1].name)) return error.InvalidXml;
            return self.close();
        }
        const name = try readName(&self.rest);
        const outer = self.bindings.items.len;
        const prefixed = try self.readAttributes(outer);
        self.pending_end = self.take("/>");
        if (!self.pending_end and !self.take(">")) return error.InvalidXml;
        // A prefix can come before its declaration.
        const namespace = try self.resolve(name.prefix);
        if (prefixed) try self.resolveAttributes();
        self.seen_root = true;
        try self.open.append(self.arena, .{ .name = name.full, .bindings = outer });
        return .{ .start = .{
            .namespace = namespace,
            .name = name.local,
            .attributes = self.attributes.items,
        } };
    }

    /// True if a name has a prefix, which it keeps for now.
    fn readAttributes(self: *Reader, outer: usize) Error!bool {
        self.attributes.clearRetainingCapacity();
        var prefixed = false;
        while (self.space()) {
            if (self.rest.len == 0) return error.InvalidXml;
            if (self.rest[0] == '>' or self.rest[0] == '/') break;
            const name, const value = try self.readAttribute();
            const declares = mem.eql(u8, name.prefix, "xmlns");
            if (declares or mem.eql(u8, name.full, "xmlns")) {
                try self.bind(if (declares) name.local else "", value, outer);
                continue;
            }
            for (self.attributes.items) |attr| {
                if (mem.eql(u8, attr.name, name.full)) return error.InvalidXml;
            }
            if (self.attributes.items.len == self.max_attributes) return error.LimitExceeded;
            if (name.prefix.len != 0) prefixed = true;
            try self.attributes.append(self.arena, .{
                .namespace = .none,
                .name = name.full,
                .value = value,
            });
        }
        return prefixed;
    }

    fn resolveAttributes(self: *Reader) Error!void {
        const attributes = self.attributes.items;
        for (attributes, 0..) |*attr, i| {
            const prefix, const local = mem.cutScalar(u8, attr.name, ':') orelse continue;
            attr.name = local;
            attr.namespace = try self.resolve(prefix);
            // Two prefixes can stand for one namespace.
            if (attr.namespace == .other) continue;
            for (attributes[0..i]) |previous| {
                if (previous.namespace == attr.namespace and mem.eql(u8, previous.name, local))
                    return error.InvalidXml;
            }
        }
    }

    fn resolve(self: *const Reader, prefix: []const u8) Error!Namespace {
        return self.lookup(prefix) orelse if (prefix.len == 0) .none else error.InvalidXml;
    }

    fn lookup(self: *const Reader, prefix: []const u8) ?Namespace {
        var i = self.bindings.items.len;
        while (i != 0) {
            i -= 1;
            const binding = self.bindings.items[i];
            if (mem.eql(u8, binding.prefix, prefix)) return binding.namespace;
        }
        return if (mem.eql(u8, prefix, "xml")) .xml else null;
    }

    fn bind(self: *Reader, prefix: []const u8, uri: []const u8, outer: usize) Error!void {
        const known: std.StaticStringMap(Namespace) = comptime .initComptime(.{
            .{ "http://www.w3.org/2000/svg", .svg },
            .{ "http://www.w3.org/1999/xlink", .xlink },
            .{ "http://www.w3.org/XML/1998/namespace", .xml },
        });
        const namespace: Namespace = known.get(uri) orelse .other;
        if (mem.eql(u8, prefix, "xmlns") or mem.eql(u8, uri, "http://www.w3.org/2000/xmlns/") or
            mem.eql(u8, prefix, "xml") != (namespace == .xml)) return error.InvalidXml;
        for (self.bindings.items[outer..]) |binding| {
            if (mem.eql(u8, binding.prefix, prefix)) return error.InvalidXml;
        }
        // Some tools repeat the same declarations on every element.
        if (self.lookup(prefix) == namespace) return;
        if (self.bindings.items.len == bindings_max) return error.LimitExceeded;
        try self.bindings.append(self.arena, .{ .prefix = prefix, .namespace = namespace });
    }

    fn readAttribute(self: *Reader) Error!struct { Name, []const u8 } {
        const name = try readName(&self.rest);
        _ = self.space();
        if (!self.take("=")) return error.InvalidXml;
        _ = self.space();
        if (self.rest.len == 0) return error.InvalidXml;
        const quote = self.rest[0];
        const rest = self.rest[1..];
        const end = switch (quote) {
            '"' => scan(rest, "\"<&\t\n\r"),
            '\'' => scan(rest, "'<&\t\n\r"),
            else => return error.InvalidXml,
        };
        if (end == rest.len) return error.InvalidXml;
        if (rest[end] == quote) {
            self.rest = rest[end + 1 ..];
            return .{ name, rest[0..end] };
        }
        const close_quote = mem.findScalarPos(u8, rest, end, quote) orelse return error.InvalidXml;
        self.rest = rest[close_quote + 1 ..];
        var out: ArrayList(u8) = try .initCapacity(self.arena, close_quote);
        try self.normalize(&out, rest[0..close_quote], 0);
        return .{ name, out.items };
    }

    /// Replace references, and white space by spaces.
    fn normalize(self: *Reader, out: *ArrayList(u8), value: []const u8, depth: usize) Error!void {
        var rest = value;
        while (true) {
            const end = scan(rest, "<&\t\n\r");
            try out.appendSlice(self.arena, rest[0..end]);
            rest = rest[end..];
            if (rest.len == 0) return;
            switch (rest[0]) {
                '<' => return error.InvalidXml,
                '&' => switch (try readReference(&rest)) {
                    .character => |c| {
                        // One that is written in place stays as it is.
                        const blank = depth != 0 and (c == '\t' or c == '\n' or c == '\r');
                        try appendCharacter(self.arena, out, if (blank) ' ' else c);
                    },
                    .entity => |name| {
                        if (depth == nesting_max) return error.LimitExceeded;
                        try self.normalize(out, try self.expand(name), depth + 1);
                    },
                },
                else => {
                    try out.append(self.arena, ' ');
                    rest = skipBreak(rest);
                },
            }
        }
    }

    fn expand(self: *Reader, name: []const u8) Error![]const u8 {
        const value = self.entities.get(name) orelse return error.InvalidXml;
        if (value.len > self.expansion) return error.LimitExceeded;
        self.expansion -= value.len;
        return value;
    }

    /// Everything up to the next tag.
    fn characters(self: *Reader) Error![]const u8 {
        // Copy only what has more than one part.
        var first: []const u8 = "";
        var joined: ArrayList(u8) = .empty;
        while (true) {
            var end = scan(self.rest, "<&\r]");
            while (end < self.rest.len and self.rest[end] == ']') {
                if (mem.startsWith(u8, self.rest[end..], "]]>")) return error.InvalidXml;
                end += 1;
                end += scan(self.rest[end..], "<&\r]");
            }
            try self.join(&first, &joined, self.rest[0..end]);
            self.rest = self.rest[end..];
            if (self.rest.len == 0) {
                if (self.nesting == 0) return error.InvalidXml;
                self.nesting -= 1;
                if (self.open.items.len != self.returns[self.nesting].depth)
                    return error.InvalidXml;
                self.rest = self.returns[self.nesting].rest;
            } else if (self.rest[0] == '\r') {
                try self.join(&first, &joined, "\n");
                self.rest = skipBreak(self.rest);
            } else if (self.rest[0] == '&') switch (try readReference(&self.rest)) {
                .character => |c| {
                    try joined.appendSlice(self.arena, first);
                    first = "";
                    try appendCharacter(self.arena, &joined, c);
                },
                .entity => |name| {
                    if (self.nesting == nesting_max) return error.LimitExceeded;
                    self.returns[self.nesting] = .{
                        .rest = self.rest,
                        .depth = self.open.items.len,
                    };
                    self.nesting += 1;
                    self.rest = try self.expand(name);
                },
            } else if (self.take("<![CDATA[")) {
                var section = try self.until("]]>");
                while (mem.findScalar(u8, section, '\r')) |i| {
                    try self.join(&first, &joined, section[0..i]);
                    try self.join(&first, &joined, "\n");
                    section = skipBreak(section[i..]);
                }
                try self.join(&first, &joined, section);
            } else if (!try self.note()) {
                return if (joined.items.len != 0) joined.items else first;
            }
        }
    }

    fn join(
        self: *Reader,
        first: *[]const u8,
        joined: *ArrayList(u8),
        part: []const u8,
    ) Error!void {
        if (part.len == 0) return;
        if (joined.items.len == 0) {
            if (first.len == 0) {
                first.* = part;
                return;
            }
            try joined.appendSlice(self.arena, first.*);
            first.* = "";
        }
        try joined.appendSlice(self.arena, part);
    }

    fn notes(self: *Reader) Error!void {
        while (true) {
            _ = self.space();
            if (!try self.note()) return;
        }
    }

    /// Skip a comment or a processing instruction.
    fn note(self: *Reader) Error!bool {
        if (self.take("<!--")) {
            _ = try self.until("--");
            // The first double hyphen must close the comment.
            if (!self.take(">")) return error.InvalidXml;
            return true;
        }
        if (!self.take("<?")) return false;
        const target = try readName(&self.rest);
        // The declaration can only be at the very start.
        if (std.ascii.eqlIgnoreCase(target.full, "xml")) return error.InvalidXml;
        _ = try self.until("?>");
        return true;
    }

    fn declaration(self: *Reader) Error!void {
        // Such as <?xml-stylesheet?>.
        if (self.rest.len < 6 or mem.findScalar(u8, " \t\r\n", self.rest[5]) == null) return;
        if (!self.take("<?xml")) return;
        // We trust the bytes more than the encoding, as they have to be UTF-8.
        const names = [_][]const u8{ "version", "encoding", "standalone" };
        var known: usize = 0;
        while (self.space() and !mem.startsWith(u8, self.rest, "?")) {
            const name, _ = try self.readAttribute();
            const i = for (names[known..], known..) |expected, i| {
                if (mem.eql(u8, name.full, expected)) break i;
            } else return error.InvalidXml;
            if (known == 0 and i != 0) return error.InvalidXml;
            known = i + 1;
        }
        if (known == 0 or !self.take("?>")) return error.InvalidXml;
    }

    fn doctype(self: *Reader) Error!void {
        if (!self.space()) return error.InvalidXml;
        _ = try readName(&self.rest);
        _ = self.space();
        if (try self.externalId()) _ = self.space();
        if (self.take(">")) return;
        if (!self.take("[")) return error.InvalidXml;
        while (true) {
            try self.notes();
            if (self.take("]")) {
                _ = self.space();
                return if (!self.take(">")) error.InvalidXml;
            }
            if (self.take("<!ENTITY")) {
                try self.entity();
            } else if (self.take("<!ELEMENT") or self.take("<!ATTLIST") or
                self.take("<!NOTATION"))
            {
                // An attribute of ours never has a default from the DTD.
                while (true) {
                    const end = scan(self.rest, "\"'>");
                    if (end == self.rest.len) return error.InvalidXml;
                    self.rest = self.rest[end..];
                    if (self.take(">")) break;
                    _ = try self.literal();
                }
            } else return error.InvalidXml;
        }
    }

    fn entity(self: *Reader) Error!void {
        if (!self.space()) return error.InvalidXml;
        // Only a DTD can use these.
        const parameter = self.take("%");
        if (parameter and !self.space()) return error.InvalidXml;
        const name = (try readName(&self.rest)).full;
        if (!self.space()) return error.InvalidXml;
        if (!try self.externalId()) {
            const value = try self.literal();
            if (!parameter) {
                const slot = try self.entities.getOrPut(self.arena, name);
                // The first declaration counts.
                if (!slot.found_existing) slot.value_ptr.* = value;
            }
        } else if (self.space() and self.take("NDATA")) {
            if (!self.space()) return error.InvalidXml;
            _ = try readName(&self.rest);
        }
        _ = self.space();
        if (!self.take(">")) return error.InvalidXml;
    }

    fn externalId(self: *Reader) Error!bool {
        const public = self.take("PUBLIC");
        if (!public and !self.take("SYSTEM")) return false;
        for (0..if (public) 2 else 1) |_| {
            if (!self.space()) return error.InvalidXml;
            _ = try self.literal();
        }
        return true;
    }

    fn literal(self: *Reader) Error![]const u8 {
        if (self.take("\"")) return self.until("\"");
        if (self.take("'")) return self.until("'");
        return error.InvalidXml;
    }

    fn until(self: *Reader, comptime end: []const u8) Error![]const u8 {
        const i = mem.find(u8, self.rest, end) orelse return error.InvalidXml;
        defer self.rest = self.rest[i + end.len ..];
        return self.rest[0..i];
    }

    fn space(self: *Reader) bool {
        const before = self.rest.len;
        self.rest = mem.trimStart(u8, self.rest, " \t\r\n");
        return self.rest.len != before;
    }

    fn take(self: *Reader, comptime prefix: []const u8) bool {
        if (!mem.startsWith(u8, self.rest, prefix)) return false;
        self.rest = self.rest[prefix.len..];
        return true;
    }
};

const Name = struct { full: []const u8, prefix: []const u8, local: []const u8 };

fn readName(rest: *[]const u8) Error!Name {
    const bytes = rest.*;
    var i: usize = 0;
    var local: usize = 0;
    while (i < bytes.len) {
        const c = bytes[i];
        if (c == ':') {
            if (i == 0 or local != 0) return error.InvalidXml;
            i += 1;
            local = i;
            continue;
        }
        const starts = i == local;
        // The input is valid UTF-8, and parts of it are only cut at ASCII.
        var chars: std.unicode.Utf8Iterator = .{ .bytes = bytes, .i = i };
        const allowed = switch (c) {
            'a'...'z', 'A'...'Z', '_' => true,
            '0'...'9', '-', '.' => !starts,
            0x80...0xff => inName(chars.nextCodepoint().?, starts),
            else => false,
        };
        if (!allowed) break;
        i = @max(chars.i, i + 1);
    }
    if (i == local) return error.InvalidXml;
    rest.* = bytes[i..];
    return .{
        .full = bytes[0..i],
        .prefix = bytes[0..local -| 1],
        .local = bytes[local..i],
    };
}

/// Characters after ASCII that a name can have or start with.
fn inName(c: u21, starts: bool) bool {
    return switch (c) {
        0xb7, 0x300...0x36f, 0x203f...0x2040 => !starts,
        0xc0...0xd6, 0xd8...0xf6, 0xf8...0x2ff, 0x370...0x37d, 0x37f...0x1fff => true,
        0x200c...0x200d, 0x2070...0x218f, 0x2c00...0x2fef, 0x3001...0xd7ff => true,
        0xf900...0xfdcf, 0xfdf0...0xfffd, 0x10000...0xeffff => true,
        else => false,
    };
}

const Reference = union(enum) { character: u21, entity: []const u8 };

fn readReference(rest: *[]const u8) Error!Reference {
    const body = rest.*[1..];
    if (mem.startsWith(u8, body, "#")) {
        const base: u8 = if (mem.startsWith(u8, body, "#x")) 16 else 10;
        const digits = body[if (base == 16) 2 else 1..];
        var code: u32 = 0;
        const len = for (digits, 0..) |c, i| {
            if (c == ';') break i;
            const digit = std.fmt.charToDigit(c, base) catch return error.InvalidXml;
            code = code *| base +| digit;
        } else return error.InvalidXml;
        if (len == 0) return error.InvalidXml;
        rest.* = digits[len + 1 ..];
        return switch (code) {
            '\t', '\n', '\r', 0x20...0xd7ff, 0xe000...0xfffd, 0x10000...0x10ffff => .{
                .character = @intCast(code),
            },
            else => error.InvalidXml,
        };
    }
    var after = body;
    const name = (try readName(&after)).full;
    if (!mem.startsWith(u8, after, ";")) return error.InvalidXml;
    rest.* = after[1..];
    const predefined: std.StaticStringMap(u21) = comptime .initComptime(.{
        .{ "lt", '<' },   .{ "gt", '>' },    .{ "amp", '&' },
        .{ "quot", '"' }, .{ "apos", '\'' },
    });
    return if (predefined.get(name)) |c| .{ .character = c } else .{ .entity = name };
}

fn appendCharacter(arena: Allocator, out: *ArrayList(u8), c: u21) Allocator.Error!void {
    var buffer: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(c, &buffer) catch unreachable;
    try out.appendSlice(arena, buffer[0..len]);
}

/// Skip one byte, or both of a line ending.
fn skipBreak(bytes: []const u8) []const u8 {
    return bytes[if (mem.startsWith(u8, bytes, "\r\n")) 2 else 1..];
}

const Block = @Vector(16, u8);

/// Index of the first of these bytes, or the length.
fn scan(bytes: []const u8, comptime stops: []const u8) usize {
    var i: usize = 0;
    while (bytes.len - i >= @sizeOf(Block)) : (i += @sizeOf(Block)) {
        const block: Block = bytes[i..][0..@sizeOf(Block)].*;
        var hits: @Vector(16, bool) = @splat(false);
        inline for (stops) |stop| hits = hits | (block == @as(Block, @splat(stop)));
        if (std.simd.firstTrue(hits)) |lane| return i + lane;
    }
    return for (bytes[i..], i..) |c, j| {
        if (mem.findScalar(u8, stops, c) != null) break j;
    } else bytes.len;
}

/// All bytes must be UTF-8 and characters of XML.
fn validate(bytes: []const u8) Error!void {
    var ascii = true;
    var i: usize = 0;
    while (i < bytes.len) : (i += @sizeOf(Block)) {
        var chunk: [@sizeOf(Block)]u8 = @splat(' ');
        const len = @min(chunk.len, bytes.len - i);
        if (len == chunk.len) chunk = bytes[i..][0..chunk.len].* else @memcpy(
            chunk[0..len],
            bytes[i..],
        );
        var block: Block = chunk;
        // Tab, line feed and carriage return become spaces.
        inline for ("\t\n\r") |c| {
            block = @select(u8, block == @as(Block, @splat(c)), @as(Block, @splat(' ')), block);
        }
        if (@reduce(.Min, block) < ' ') return error.InvalidXml;
        if (@reduce(.Max, block) >= 0x80) ascii = false;
    }
    if (ascii) return;
    if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidXml;
    // U+FFFE and U+FFFF.
    inline for (.{ "\xef\xbf\xbe", "\xef\xbf\xbf" }) |c| {
        if (mem.find(u8, bytes, c) != null) return error.InvalidXml;
    }
}

/// One line per event, such as `<svg:rect id="a">`, `"text"` and `</>`.
fn dump(arena: Allocator, bytes: []const u8, options: Options) ![]const u8 {
    var out: ArrayList(u8) = .empty;
    var reader: Reader = try .init(arena, bytes, options);
    while (try reader.next()) |event| switch (event) {
        .start => |element| {
            try out.print(arena, "<{t}:{s}", .{ element.namespace, element.name });
            for (element.attributes) |a| {
                try out.print(arena, " {t}:{s}=\"{s}\"", .{ a.namespace, a.name, a.value });
            }
            try out.appendSlice(arena, ">\n");
        },
        .end => try out.appendSlice(arena, "</>\n"),
        .text => |text| try out.print(arena, "\"{s}\"\n", .{text}),
    };
    return out.items;
}

fn expectEvents(expected: []const u8, bytes: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings(expected, try dump(arena.allocator(), bytes, .{}));
}

fn expectFailure(expected: Error, bytes: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    errdefer print("{s}\n", .{bytes});
    try testing.expectError(expected, dump(arena.allocator(), bytes, .{}));
}

test "prefixes stand for the namespace that the nearest declaration gives them" {
    try expectEvents(
        \\<svg:svg xlink:href="#a" xml:space="preserve" none:href="#b">
        \\<none:g>
        \\</>
        \\<other:g other:x="1">
        \\<svg:rect>
        \\</>
        \\</>
        \\<svg:rect>
        \\</>
        \\</>
        \\
    , "\xef\xbb\xbf<?xml version='1.0' encoding=\"utf-8\"?><!-- - -->" ++
        "<s:svg l:href='#a' xml:space='preserve' href = '#b' " ++
        "xmlns:s='http://www.w3.org/2000/svg' xmlns:l='http://www.w3.org/1999/xlink'>" ++
        "<g/><g xmlns='o' xmlns:p='o' p:x='1'><s:rect/></g><s:rect/></s:svg >\n<?end?>");
    try expectEvents(
        "<svg:a>\n<other:b>\n</>\n</>\n",
        "<a xmlns='http://www.w3.org/2000/svg'><b xmlns=''/></a>",
    );
}

test "text joins what comments, sections, references and entities divide" {
    try expectEvents(
        \\<none:a none:x="1  2 &<é">
        \\"
        \\one < two] <b>
        \\& é]"
        \\<none:b>
        \\</>
        \\</>
        \\
    , "<!DOCTYPE a><a x='1\r\n\t2 &amp;&lt;&#xE9;'>\r\none<!-- - --> &lt;<?pi?> two] " ++
        "<![CDATA[<b>\r]]>&#38; \u{e9}]<b/></a>");
}

test "entities add text, values and whole elements" {
    const doctype = "<!DOCTYPE svg PUBLIC '-//W3C//DTD>' \"http://[\" [\n<!ELEMENT a (b|c)>" ++
        "<!ATTLIST a b CDATA '>'><!-- ]> --><?pi ]>?><!ENTITY % p 'no'>\n<!ENTITY e SYSTEM 'f'>" ++
        "<!ENTITY n SYSTEM 'f' NDATA g><!ENTITY t \"a\nb\"><!ENTITY t 'second'>" ++
        "<!ENTITY tt '[&t;&#10;&t;]'><!ENTITY g '1<g x=\"&tt;\">2</g>'>] >";
    try expectEvents(
        \\<none:a>
        \\"01"
        \\<none:g none:x="[a b a b]">
        \\"2"
        \\</>
        \\"3[a
        \\b
        \\a
        \\b]"
        \\</>
        \\
    , doctype ++ "<a>0&g;3&tt;</a>");
    for ([_][]const u8{ "&p;", "&e;", "&n;", "&u;" }) |unknown| {
        var buffer: [1024]u8 = undefined;
        try expectFailure(
            error.InvalidXml,
            try mem.print(&buffer, "{s}<a>{s}</a>", .{ doctype, unknown }),
        );
    }
    // An entity cannot open or close an element for others.
    for ([_][]const u8{ "<b>", "</a>", "</a><a>", "<b></a>" }) |part| {
        var buffer: [128]u8 = undefined;
        try expectFailure(error.InvalidXml, try mem.print(
            &buffer,
            "<!DOCTYPE a [<!ENTITY e '{s}'>]><a>&e;</a>",
            .{part},
        ));
    }
}

test "reject malformed documents including every truncated prefix" {
    const document = "<?xml version='1.0' standalone='no'?><!DOCTYPE a SYSTEM 'x' " ++
        "[<!ENTITY e '1'>]><a xmlns:x='y' x:b='&e;'>&e;<![CDATA[2]]><!--3--><c/>4</a>";
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    _ = try dump(arena.allocator(), document, .{});
    for (0..document.len) |i| try expectFailure(error.InvalidXml, document[0..i]);
    for ([_][]const u8{
        " \t\n",                                             "<!--only-->",
        "<a/><b/>",                                          "</a>",
        "<a></A>",                                           "<a><b></a></b>",
        "text<a/>",                                          "<a/>tail",
        "<a>]]></a>",                                        "<a x='<'/>",
        "<a x='&lt'/>",                                      "<a x='& '/>",
        "<a x=y/>",                                          "<a x=''y=''/>",
        "<a x='' y='' x='2'/>",                              "<1/>",
        "<a:b:c xmlns:a='x'/>",                              "<a: />",
        "<:a/>",                                             "<a / >",
        "<a></ a>",                                          "<!--a--b--><a/>",
        "<a/><!--x--->",                                     "<a x='\x01'/>",
        "<!--\xff--><a/>",                                   "<a>\u{ffff}</a>",
        "<a>&#0;</a>",                                       "<a>&#xd800;</a>",
        "<a>&#x110000;</a>",                                 "<a>&#4294967296;</a>",
        "<a>&#;</a>",                                        "<a>&#x;</a>",
        "<?xml?><a/>",                                       "<?xml encoding='utf-8'?><a/>",
        " <?xml version='1.0'?><a/>",                        "<a/><?xml version='1.0'?>",
        "<!DOCTYPE><a/>",                                    "<!DOCTYPE a><!DOCTYPE a><a/>",
        "<a><!DOCTYPE a></a>",                               "<!DOCTYPE a [<!ENTITY b>]><a/>",
        "<!DOCTYPE a [%b;]><a/>",                            "<x:a/>",
        "<a x:b=''/>",                                       "<a xmlns:xml='x'/>",
        "<a xmlns:xmlns='x'/>",                              "<a xmlns:x='x' xmlns:x='y'/>",
        "<a><b xmlns:x='x'/><x:b/></a>",                     "<a xmlns:x='x'></a><x:b/>",
        "<a xmlns='http://www.w3.org/2000/xmlns/'/>",
        "<a xmlns:x='http://www.w3.org/1999/xlink' xmlns:y='http://www.w3.org/1999/xlink' " ++
            "x:b='' y:b=''/>",
        "<a xmlns='http://www.w3.org/XML/1998/namespace'/>",
    }) |bad| try expectFailure(error.InvalidXml, bad);
}

test "limits stop entities that multiply or refer to themselves, and long lists" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const doctype = "<!DOCTYPE a [<!ENTITY a '&b;'><!ENTITY b '&a;'><!ENTITY x '12345'>" ++
        "<!ENTITY y '&x;&x;'>]>";
    try expectFailure(error.LimitExceeded, doctype ++ "<a>&a;</a>");
    try expectFailure(error.LimitExceeded, doctype ++ "<a b='&a;'/>");
    // The references in y count too.
    for ([_][]const u8{ "<a>&y;</a>", "<a b='&y;'/>" }) |body| {
        const bytes = try mem.concat(arena.allocator(), u8, &.{ doctype, body });
        _ = try dump(arena.allocator(), bytes, .{ .max_expansion = 16 });
        try testing.expectError(
            error.LimitExceeded,
            dump(arena.allocator(), bytes, .{ .max_expansion = 15 }),
        );
    }
    _ = try dump(arena.allocator(), "<a b='' c=''/>", .{ .max_attributes = 2 });
    try testing.expectError(
        error.LimitExceeded,
        dump(arena.allocator(), "<a b='' c='' d=''/>", .{ .max_attributes = 2 }),
    );
    var out: ArrayList(u8) = .empty;
    try out.appendSlice(arena.allocator(), "<a");
    for (0..bindings_max + 1) |i| try out.print(arena.allocator(), " xmlns:a{d}='a'", .{i});
    try out.appendSlice(arena.allocator(), "/>");
    try expectFailure(error.LimitExceeded, out.items);
}

test "fuzz: events stay balanced and within the limits" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var buffer: [512]u8 = undefined;
            const bytes = buffer[0..smith.slice(&buffer)];
            var arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena.deinit();
            var reader = Reader.init(arena.allocator(), bytes, .{
                .max_attributes = 4,
                .max_expansion = 1024,
            }) catch return;
            var depth: usize = 0;
            var elements: usize = 0;
            var text: usize = 0;
            while (reader.next() catch return) |event| switch (event) {
                .start => |element| {
                    depth += 1;
                    elements += 1;
                    try testing.expect(element.name.len != 0 and element.attributes.len <= 4);
                },
                .end => depth -= 1,
                .text => |part| {
                    text += part.len;
                    try testing.expect(depth != 0 and part.len != 0);
                },
            };
            try testing.expectEqual(0, depth);
            try testing.expect(elements != 0);
            try testing.expect(elements * 4 + text <= bytes.len + 1024);
        }
    }.run, .{ .corpus = &.{
        "<!DOCTYPE a [<!ENTITY e '<b c=\"&#10;\">&f;</b>'><!ENTITY f 'x'>]><a>&e;&amp;</a>",
        "<?xml version='1.0'?><s:a xmlns:s='http://www.w3.org/2000/svg'><![CDATA[x]]></s:a>",
    } });
}
