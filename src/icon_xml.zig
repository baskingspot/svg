//! XML 1.0 subset for UTF-8 icons. Names are ASCII, with optional namespace prefixes.

const std = @import("std");
const mem = std.mem;
const testing = std.testing;

pub const max_depth = 32;
pub const max_attributes = 64;
pub const Error = error{ InvalidXml, TooLarge };

pub const Event = union(enum) { start: Tag, end: []const u8 };
pub const Tag = struct {
    name: []const u8,
    attributes: []const Attribute,
    /// The document from this element on. See Reader.element.
    source: []const u8 = "",

    pub fn get(tag: Tag, name: []const u8) ?[]const u8 {
        for (tag.attributes) |attr| if (mem.eql(u8, attr.name, name)) return attr.value;
        return null;
    }
};
pub const Attribute = struct { name: []const u8, value: []const u8 };

pub const Reader = struct {
    bytes: []const u8,
    stack: [max_depth][]const u8 = undefined,
    depth: usize = 0,
    attributes: [max_attributes]Attribute = undefined,
    seen_root: bool = false,
    pending_end: bool = false,
    has_prolog: bool = true,

    /// Read one element of a document again, up to its end. Pass its source.
    pub fn element(source: []const u8) Reader {
        return .{ .bytes = source, .has_prolog = false };
    }

    /// Read through null to validate the document. Discard the reader on error.
    /// Strings borrow the input. The attribute list expires on the next call.
    pub fn next(self: *Reader) Error!?Event {
        if (self.pending_end) {
            self.pending_end = false;
            self.depth -= 1;
            return .{ .end = self.stack[self.depth] };
        }
        if (self.has_prolog) {
            self.has_prolog = false;
            try self.prolog();
            try self.comments();
            if (self.take("<!DOCTYPE")) try self.doctype();
        }
        try self.comments();
        if (self.bytes.len == 0) {
            if (!self.seen_root or self.depth != 0) return error.InvalidXml;
            return null;
        }
        const source = self.bytes;
        if (!self.take("<")) return error.InvalidXml;
        if (self.take("/")) {
            const name = try self.readName();
            _ = self.space();
            if (!self.take(">") or self.depth == 0) return error.InvalidXml;
            self.depth -= 1;
            if (!mem.eql(u8, name, self.stack[self.depth])) return error.InvalidXml;
            return .{ .end = name };
        }

        if (self.depth == 0 and self.seen_root) return error.InvalidXml;
        if (self.depth == max_depth) return error.TooLarge;
        const name = try self.readName();
        const attributes = try self.readAttributes();
        self.pending_end = self.take("/>");
        if (!self.pending_end and !self.take(">")) return error.InvalidXml;
        self.seen_root = true;
        self.stack[self.depth] = name;
        self.depth += 1;
        return .{ .start = .{ .name = name, .attributes = attributes, .source = source } };
    }

    /// Take the text up to the next tag or comment, with its references as written.
    pub fn text(self: *Reader) []const u8 {
        if (self.pending_end) return "";
        const end = mem.findScalar(u8, self.bytes, '<') orelse self.bytes.len;
        defer self.bytes = self.bytes[end..];
        return self.bytes[0..end];
    }

    fn comments(self: *Reader) Error!void {
        while (true) {
            _ = self.space();
            // Icons have no text to draw, but editors leave stray bytes behind.
            if (self.depth != 0) _ = self.text();
            if (!self.take("<!--")) return;
            // The first double hyphen must close the comment.
            const end = mem.find(u8, self.bytes, "--") orelse return error.InvalidXml;
            self.bytes = self.bytes[end..];
            if (!self.take("-->")) return error.InvalidXml;
        }
    }

    // Only a name and where to find the definitions, which we never fetch. An
    // internal subset could define entities and default attributes.
    fn doctype(self: *Reader) Error!void {
        if (!self.space()) return error.InvalidXml;
        _ = try self.readName();
        while (mem.findAny(u8, self.bytes, "\"'<[>")) |end| {
            const c = self.bytes[end];
            self.bytes = self.bytes[end + 1 ..];
            switch (c) {
                '>' => return,
                '"', '\'' => {
                    const close = mem.findScalar(u8, self.bytes, c) orelse return error.InvalidXml;
                    self.bytes = self.bytes[close + 1 ..];
                },
                else => return error.InvalidXml,
            }
        }
        return error.InvalidXml;
    }

    fn prolog(self: *Reader) Error!void {
        const view = std.unicode.Utf8View.init(self.bytes) catch return error.InvalidXml;
        var chars = view.iterator();
        while (chars.nextCodepoint()) |c| {
            if (c < 32 and c != '\t' and c != '\n' and c != '\r') return error.InvalidXml;
            if (c == 0xfffe or c == 0xffff) return error.InvalidXml;
        }
        _ = self.take("\xef\xbb\xbf");
        if (!self.take("<?xml")) return;
        const fields = try self.readAttributes();
        if (!self.take("?>") or fields.len == 0) return error.InvalidXml;
        if (!mem.eql(u8, fields[0].name, "version")) return error.InvalidXml;
        if (!mem.eql(u8, fields[0].value, "1.0")) return error.InvalidXml;
        var rest = fields[1..];
        if (rest.len > 0 and mem.eql(u8, rest[0].name, "encoding")) {
            if (!std.ascii.eqlIgnoreCase(rest[0].value, "UTF-8")) return error.InvalidXml;
            rest = rest[1..];
        }
        if (rest.len == 0) return;
        if (rest.len != 1 or !mem.eql(u8, rest[0].name, "standalone")) return error.InvalidXml;
        const value = rest[0].value;
        if (!mem.eql(u8, value, "yes") and !mem.eql(u8, value, "no")) return error.InvalidXml;
    }

    fn readAttributes(self: *Reader) Error![]const Attribute {
        var count: usize = 0;
        while (self.space()) {
            if (self.bytes.len == 0) return error.InvalidXml;
            switch (self.bytes[0]) {
                '/', '>', '?' => break,
                else => {},
            }
            if (count == max_attributes) return error.TooLarge;
            const name = try self.readName();
            for (self.attributes[0..count]) |previous| {
                if (mem.eql(u8, previous.name, name)) return error.InvalidXml;
            }
            _ = self.space();
            if (!self.take("=")) return error.InvalidXml;
            _ = self.space();
            if (self.bytes.len == 0) return error.InvalidXml;
            const quote = self.bytes[0];
            if (quote != '\'' and quote != '"') return error.InvalidXml;
            self.bytes = self.bytes[1..];
            const end = mem.findScalar(u8, self.bytes, quote) orelse return error.InvalidXml;
            const value = self.bytes[0..end];
            if (mem.findAny(u8, value, "<&") != null) return error.InvalidXml;
            self.attributes[count] = .{ .name = name, .value = value };
            count += 1;
            self.bytes = self.bytes[end + 1 ..];
        }
        return self.attributes[0..count];
    }

    fn readName(self: *Reader) Error![]const u8 {
        const start = self.bytes;
        try self.namePart();
        if (self.take(":")) try self.namePart();
        return start[0 .. start.len - self.bytes.len];
    }

    fn namePart(self: *Reader) Error!void {
        if (self.bytes.len == 0) return error.InvalidXml;
        if (!std.ascii.isAlphabetic(self.bytes[0]) and self.bytes[0] != '_')
            return error.InvalidXml;
        for (self.bytes) |c| switch (c) {
            'a'...'z', 'A'...'Z', '0'...'9', '_', '-', '.' => self.bytes = self.bytes[1..],
            else => break,
        };
    }

    fn space(self: *Reader) bool {
        const before = self.bytes.len;
        self.bytes = mem.trimStart(u8, self.bytes, " \t\r\n");
        return self.bytes.len != before;
    }

    fn take(self: *Reader, prefix: []const u8) bool {
        if (!mem.startsWith(u8, self.bytes, prefix)) return false;
        self.bytes = self.bytes[prefix.len..];
        return true;
    }
};

fn validate(bytes: []const u8) Error!void {
    var reader: Reader = .{ .bytes = bytes };
    while (try reader.next()) |_| {}
}

test "declaration, comments, borrowed attributes and balanced events" {
    var reader: Reader = .{ .bytes = "\xef\xbb\xbf<?xml version='1.0' encoding='utf-8' " ++
        "standalone='no'?>" ++
        "<!--α--><svg>\r\n<g:path x:id = 'a>b'\td=\"\" /><!-- --></svg > <!--end-->" };
    const root = (try reader.next()).?.start;
    try testing.expectEqualStrings("svg", root.name);
    try testing.expectEqual(0, root.attributes.len);
    const child = (try reader.next()).?.start;
    try testing.expectEqualStrings("g:path", child.name);
    try testing.expectEqual(2, child.attributes.len);
    try testing.expectEqualStrings("x:id", child.attributes[0].name);
    try testing.expectEqualStrings("a>b", child.attributes[0].value);
    try testing.expectEqualStrings("d", child.attributes[1].name);
    try testing.expectEqualStrings("", child.attributes[1].value);
    try testing.expectEqualStrings("g:path", (try reader.next()).?.end);
    try testing.expectEqualStrings("svg", (try reader.next()).?.end);
    try testing.expect(try reader.next() == null);
    try validate("<svg/>");
}

test "reject malformed or unsupported XML including every truncated prefix" {
    const document = "<?xml version='1.0'?><!--ok-->" ++
        "<!DOCTYPE svg PUBLIC '-//W3C//DTD>' \"http://www.w3.org/[\" ><!----><svg><g " ++
        "id='x'/></svg>";
    try validate(document);
    for (0..document.len) |i| try testing.expectError(error.InvalidXml, validate(document[0..i]));
    for ([_][]const u8{
        "",                           " \t\n",
        "<!--only-->",                "<a/><b/>",
        "</a>",                       "<a></A>",
        "<a><b></a></b>",             "text<a/>",
        "<a/>tail",                   "<!DOCTYPE a [<!ENTITY b 'c'>]><a/>",
        "<!DOCTYPE><a/>",             "<!DOCTYPE a><!DOCTYPE a><a/>",
        "<!DOCTYPE a>",               "<a><!DOCTYPE a></a>",
        "<a><![CDATA[ ]]></a>",       "<a>text",
        "<a x='&#9;'/>",              "<a x='<'/>",
        "<a x=y/>",                   "<a x=''y=''/>",
        "<a x='' y='' x='2'/>",       "<1/>",
        "<a:b:c/>",                   "<a: />",
        "<a / >",                     "<a></ a>",
        "<!--a--b--><a/>",            "<a/><!--x--->",
        "<a x='\x00'/>",              "<!--\xff--><a/>",
        "<?pi?><a/>",                 "<?xml?><a/>",
        " <?xml version='1.0'?><a/>", "<?xml version='1.0' encoding='utf-16'?><a/>",
        "<a/><?xml version='1.0'?>",
    }) |bad| try testing.expectError(error.InvalidXml, validate(bad));
}

test "limits include the last legal element, attribute and byte" {
    var buffer: [4096]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    for (0..max_depth) |_| try out.writeAll("<g>");
    for (0..max_depth) |_| try out.writeAll("</g>");
    try validate(out.buffered());
    @memcpy(buffer[max_depth * 3 ..][0..4], "<g/>");
    try testing.expectError(error.TooLarge, validate(out.buffered()));

    out = .fixed(&buffer);
    try out.writeAll("<svg");
    for (0..max_attributes) |i| try out.print(" a{d}=''", .{i});
    try out.writeAll("/>");
    try validate(out.buffered());
    out.end -= 2;
    try out.writeAll(" extra=''/>");
    try testing.expectError(error.TooLarge, validate(out.buffered()));
}
