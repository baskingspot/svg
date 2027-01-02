//! Style sheets and style attributes, with the selectors of CSS 2.1 that make sense
//! in a picture. Names and values borrow the input. Nothing here is an error: as CSS
//! asks, skip what we cannot read, up to the end of its declaration or rule.

const std = @import("std");
const ArrayList = std.ArrayList;
const ascii = std.ascii;
const print = std.debug.print;
const Io = std.Io;
const mem = std.mem;
const Allocator = std.mem.Allocator;
const testing = std.testing;

/// A name as the file writes it and a value without comments around it.
pub const Declaration = struct { name: []const u8, value: []const u8, important: bool };

/// The declarations of a style attribute or of one rule.
pub const Declarations = struct {
    scanner: Scanner,

    pub fn init(bytes: []const u8) Declarations {
        return .{ .scanner = .{ .rest = bytes } };
    }

    pub fn next(self: *Declarations) ?Declaration {
        const scanner = &self.scanner;
        while (true) {
            _ = scanner.space();
            if (scanner.rest.len == 0) return null;
            if (scanner.take(';')) continue;
            if (scanner.declaration()) |found| return found;
            _ = scanner.skip(";");
        }
    }
};

pub const Rule = struct {
    selector: Selector,
    /// Counts of ids, of classes and attributes, and of names, a byte each.
    specificity: u24,
    declarations: []const Declaration,

    /// Pass it to std.mem.sort, which keeps equal rules in their order.
    pub fn lessThan(_: void, a: Rule, b: Rule) bool {
        return a.specificity < b.specificity;
    }
};

pub const Sheet = struct {
    /// In the order of the document. Selectors with a comma between them have a rule each.
    rules: []Rule,

    pub fn parse(arena: Allocator, bytes: []const u8) Allocator.Error!Sheet {
        var rules: ArrayList(Rule) = .empty;
        var scanner: Scanner = .{ .rest = bytes };
        while (true) {
            _ = scanner.space();
            if (scanner.rest.len == 0) return .{ .rules = rules.items };
            if (scanner.take('@')) {
                // Such as @import and @media.
                _ = scanner.skip(";{");
                if (scanner.take('{')) _ = scanner.skip("}");
                if (scanner.rest.len != 0) scanner.rest = scanner.rest[1..];
                continue;
            }
            const first = rules.items.len;
            while (true) {
                if (try scanner.selector(arena)) |parts| {
                    try rules.append(arena, .{
                        .selector = .{ .parts = parts },
                        .specificity = specificity(parts),
                        .declarations = &.{},
                    });
                } else _ = scanner.skip(",{");
                if (!scanner.take(',')) break;
            }
            var found: ArrayList(Declaration) = .empty;
            if (scanner.take('{')) {
                var declarations: Declarations = .init(scanner.skip("}"));
                _ = scanner.take('}');
                if (rules.items.len != first) while (declarations.next()) |declaration| {
                    try found.append(arena, declaration);
                };
            }
            if (found.items.len == 0) rules.shrinkRetainingCapacity(first);
            for (rules.items[first..]) |*rule| rule.declarations = found.items;
        }
    }
};

pub const Selector = struct {
    parts: []const Part,

    const Part = union(enum) {
        child,
        descendant,
        adjacent,
        name: []const u8,
        id: []const u8,
        class: []const u8,
        attribute: struct { name: []const u8, test_: Test = .exists, value: []const u8 = "" },
        first_child,

        fn combines(part: Part) bool {
            return switch (part) {
                .child, .descendant, .adjacent => true,
                else => false,
            };
        }
    };
    const Test = enum { exists, equals, includes, begins };

    /// Where matchChain starts on this element, after the last combinator.
    fn first(parts: []const Part) usize {
        var start = parts.len;
        while (start != 0 and !parts[start - 1].combines()) start -= 1;
        return start;
    }

    fn firstClass(selector: Selector) ?[]const u8 {
        const start = first(selector.parts);
        if (start == selector.parts.len) return null;
        return switch (selector.parts[start]) {
            .class => |class| class,
            else => null,
        };
    }
};

/// A class can rule out a selector at a known cost only if it is the first test.
/// For example, rect.x can fail at rect without ever paying for .x.
pub const ClassIndex = struct {
    const Set = std.bit_set.Dynamic;

    heads: std.StringHashMapUnmanaged(usize),
    next: []usize,
    other: Set,
    selected: Set,
    count: u64,
    cost: u64,

    pub fn init(arena: Allocator, rules: []const Rule) !?ClassIndex {
        // For a few rules the scan is cheaper than a hash table.
        if (rules.len < 8) return null;
        for (rules) |rule| {
            if (rule.selector.firstClass() != null) break;
        } else return null;
        var index: ClassIndex = .{
            .heads = .empty,
            .next = try arena.alloc(usize, rules.len),
            .other = try .initEmpty(arena, rules.len),
            .selected = try .initEmpty(arena, rules.len),
            .count = 0,
            .cost = 0,
        };
        for (rules, 0..) |rule, i| {
            const class = rule.selector.firstClass() orelse {
                index.other.set(i);
                continue;
            };
            const entry = try index.heads.getOrPutValue(arena, class, rules.len);
            index.next[i] = entry.value_ptr.*;
            entry.value_ptr.* = i;
            index.count += 1;
            index.cost += 1 + class.len;
        }
        return index;
    }

    /// Each rule at most once, in cascade order, even for repeated classes.
    pub fn candidates(self: *ClassIndex, list: []const u8, work: *u64) !Set.Iterator(.{}) {
        // matchChain charges one comparison and includes charges the whole list.
        // Pay for misses here. The ordinary matcher charges the rest.
        const lists = std.math.mul(u64, self.count, list.len) catch return error.LimitExceeded;
        if (lists > work.* or self.cost > work.* - lists) return error.LimitExceeded;
        var skipped = self.cost + lists;
        self.selected.unsetAll();
        self.selected.setUnion(self.other);
        var it = mem.tokenizeAny(u8, list, whitespace);
        while (it.next()) |class| {
            var i = self.heads.get(class) orelse continue;
            while (i < self.next.len and !self.selected.isSet(i)) : (i = self.next[i]) {
                self.selected.set(i);
                skipped -= 1 + class.len + list.len;
            }
        }
        work.* -= skipped;
        return self.selected.iterator(.{});
    }
};

fn specificity(parts: []const Selector.Part) u24 {
    var counts: [3]u8 = @splat(0);
    for (parts) |part| switch (part) {
        .id => counts[0] +|= 1,
        .class, .attribute, .first_child => counts[1] +|= 1,
        .name => counts[2] +|= 1,
        .child, .descendant, .adjacent => {},
    };
    return @as(u24, counts[0]) << 16 | @as(u24, counts[1]) << 8 | counts[2];
}

/// The element needs these methods. Those that return an element return its type.
///
///     name() []const u8                    without a prefix
///     attribute([]const u8) ?[]const u8    the first with this name in any namespace
///     parent() ?Element
///     previousSibling() ?Element           not text
///
/// Many rules, each compared with many elements, can take hours. Matching uses up
/// work, about one unit for each comparison and byte.
pub fn matches(selector: Selector, element: anytype, work: *u64) error{LimitExceeded}!bool {
    var found = try matchChain(selector.parts, element, work) orelse return false;
    // The nearest ancestor that fits leaves the most ancestors for the rest, so
    // there is no need to come back and try another.
    while (found.parts) |parts| {
        var ancestor = found.element.parent();
        found = while (ancestor) |e| : (ancestor = e.parent()) {
            if (try matchChain(parts, e, work)) |outer| break outer;
        } else return false;
    }
    return true;
}

fn Chain(Element: type) type {
    return struct {
        element: Element,
        /// What an ancestor of the element still has to match.
        parts: ?[]const Selector.Part,
    };
}

/// Match from the end up to a descendant combinator. Until there, each element is given.
fn matchChain(
    selector: []const Selector.Part,
    last: anytype,
    work: *u64,
) error{LimitExceeded}!?Chain(@TypeOf(last)) {
    var parts = selector;
    var element = last;
    while (true) {
        const start = Selector.first(parts);
        for (parts[start..]) |part| {
            const cost = switch (part) {
                .class => |class| class.len,
                .attribute => |attribute| attribute.value.len,
                else => 0,
            };
            try spend(work, 1 + cost);
            if (!try matchPart(part, element, work)) return null;
        }
        if (start == 0) return .{ .element = element, .parts = null };
        try spend(work, 1);
        parts = parts[0 .. start - 1];
        element = switch (selector[start - 1]) {
            .descendant => return .{ .element = element, .parts = parts },
            .child => element.parent(),
            .adjacent => element.previousSibling(),
            else => unreachable,
        } orelse return null;
    }
}

fn matchPart(part: Selector.Part, element: anytype, work: *u64) error{LimitExceeded}!bool {
    switch (part) {
        .name => |name| return mem.eql(u8, element.name(), name),
        .id => |id| return mem.eql(u8, element.attribute("id") orelse return false, id),
        .class => |class| {
            return includes(element.attribute("class") orelse return false, class, work);
        },
        .attribute => |attribute| {
            const value = element.attribute(attribute.name) orelse return false;
            return switch (attribute.test_) {
                .exists => true,
                .equals => mem.eql(u8, value, attribute.value),
                .includes => includes(value, attribute.value, work),
                // Such as en and en-US.
                .begins => if (mem.cutPrefix(u8, value, attribute.value)) |rest|
                    rest.len == 0 or rest[0] == '-'
                else
                    false,
            };
        },
        .first_child => return element.previousSibling() == null,
        .child, .descendant, .adjacent => unreachable,
    }
}

fn includes(list: []const u8, word: []const u8, work: *u64) error{LimitExceeded}!bool {
    try spend(work, list.len);
    var it = mem.tokenizeAny(u8, list, whitespace);
    while (it.next()) |found| if (mem.eql(u8, found, word)) return true;
    return false;
}

fn spend(work: *u64, cost: usize) error{LimitExceeded}!void {
    if (cost > work.*) return error.LimitExceeded;
    work.* -= cost;
}

const whitespace = " \t\r\n\x0c";

const Scanner = struct {
    rest: []const u8,

    /// Skip white space and comments. An open comment takes the rest.
    fn space(self: *Scanner) bool {
        const before = self.rest.len;
        while (true) {
            self.rest = mem.trimStart(u8, self.rest, whitespace);
            if (!self.comment()) return self.rest.len != before;
        }
    }

    fn comment(self: *Scanner) bool {
        const body = mem.cutPrefix(u8, self.rest, "/*") orelse return false;
        self.rest = if (mem.find(u8, body, "*/")) |end| body[end + 2 ..] else "";
        return true;
    }

    fn take(self: *Scanner, byte: u8) bool {
        if (self.rest.len == 0 or self.rest[0] != byte) return false;
        self.rest = self.rest[1..];
        return true;
    }

    fn ident(self: *Scanner) ?[]const u8 {
        const bytes = self.rest;
        var end: usize = 0;
        while (end < bytes.len) : (end += 1) switch (bytes[end]) {
            'a'...'z', 'A'...'Z', '_', '-', 0x80...0xff => {},
            '0'...'9' => if (mem.allEqual(u8, bytes[0..end], '-')) return null,
            else => break,
        };
        if (mem.allEqual(u8, bytes[0..end], '-')) return null;
        self.rest = bytes[end..];
        return bytes[0..end];
    }

    /// The inside of a string, with its escapes as written.
    fn string(self: *Scanner) ?[]const u8 {
        const quote = self.rest[0];
        const bytes = self.rest[1..];
        var i: usize = 0;
        while (i < bytes.len) : (i += 1) switch (bytes[i]) {
            '\\' => i += 1,
            // An open string ends with its line.
            '\n' => break,
            '"', '\'' => |c| if (c == quote) {
                self.rest = bytes[i + 1 ..];
                return bytes[0..i];
            },
            else => {},
        };
        self.rest = bytes[@min(i, bytes.len)..];
        return null;
    }

    /// Go on to the first of these bytes that is not in a string or in brackets.
    /// Returns what was there, without comments and space around it.
    fn skip(self: *Scanner, comptime stops: []const u8) []const u8 {
        _ = self.space();
        const bytes = self.rest;
        var end: usize = 0;
        var depth: usize = 0;
        while (self.rest.len != 0) {
            const c = self.rest[0];
            if (depth == 0 and mem.findScalar(u8, stops, c) != null) break;
            switch (c) {
                '"', '\'' => _ = self.string(),
                '\\' => self.rest = self.rest[@min(2, self.rest.len)..],
                else => {
                    if (self.space()) continue;
                    if (c == '(' or c == '[' or c == '{') depth += 1;
                    if (c == ')' or c == ']' or c == '}') depth -|= 1;
                    self.rest = self.rest[1..];
                },
            }
            end = bytes.len - self.rest.len;
        }
        return bytes[0..end];
    }

    fn declaration(self: *Scanner) ?Declaration {
        const name = self.ident() orelse return null;
        _ = self.space();
        if (!self.take(':')) return null;
        const value = self.skip(";!");
        const important = self.take('!');
        if (important) {
            _ = self.space();
            const word = self.ident() orelse return null;
            if (!ascii.eqlIgnoreCase(word, "important")) return null;
            _ = self.space();
        }
        if (value.len == 0 or (self.rest.len != 0 and self.rest[0] != ';')) return null;
        return .{ .name = name, .value = value, .important = important };
    }

    /// Up to a comma or a brace. Null if we do not support it.
    fn selector(self: *Scanner, arena: Allocator) Allocator.Error!?[]const Selector.Part {
        var parts: ArrayList(Selector.Part) = .empty;
        // An element has to follow, at the start and after a combinator.
        var fresh = true;
        _ = self.space();
        while (self.rest.len != 0) {
            const part: ?Selector.Part = switch (self.rest[0]) {
                ',', '{' => break,
                ' ', '\t', '\r', '\n', '\x0c', '>', '+' => {
                    _ = self.space();
                    const combinator: Selector.Part = if (self.take('>'))
                        .child
                    else if (self.take('+'))
                        .adjacent
                    else if (self.rest.len == 0 or self.rest[0] == ',' or self.rest[0] == '{')
                        break
                    else
                        .descendant;
                    if (fresh) return null;
                    fresh = true;
                    _ = self.space();
                    try parts.append(arena, combinator);
                    continue;
                },
                '/' => if (self.comment()) continue else return null,
                '*' => any: {
                    if (!fresh) return null;
                    _ = self.take('*');
                    break :any null;
                },
                '.' => .{ .class = self.identAfter('.') orelse return null },
                '#' => .{ .id = self.identAfter('#') orelse return null },
                ':' => pseudo: {
                    // No link, pointer or language to match in a picture.
                    const name = self.identAfter(':') orelse return null;
                    if (!ascii.eqlIgnoreCase(name, "first-child")) return null;
                    break :pseudo .first_child;
                },
                '[' => self.attribute() orelse return null,
                else => name: {
                    if (!fresh) return null;
                    break :name .{ .name = self.ident() orelse return null };
                },
            };
            fresh = false;
            if (part) |p| try parts.append(arena, p);
        }
        return if (fresh) null else parts.items;
    }

    fn identAfter(self: *Scanner, byte: u8) ?[]const u8 {
        return if (self.take(byte)) self.ident() else null;
    }

    fn attribute(self: *Scanner) ?Selector.Part {
        _ = self.take('[');
        _ = self.space();
        const name = self.ident() orelse return null;
        _ = self.space();
        if (self.take(']')) return .{ .attribute = .{ .name = name } };
        const test_: Selector.Test = if (self.take('~'))
            .includes
        else if (self.take('|'))
            .begins
        else
            .equals;
        if (!self.take('=')) return null;
        _ = self.space();
        if (self.rest.len == 0) return null;
        const quoted = self.rest[0] == '"' or self.rest[0] == '\'';
        const value = (if (quoted) self.string() else self.ident()) orelse return null;
        _ = self.space();
        if (!self.take(']')) return null;
        return .{ .attribute = .{ .name = name, .test_ = test_, .value = value } };
    }
};

fn expectDeclarations(expected: []const u8, bytes: []const u8) !void {
    var buffer: [256]u8 = undefined;
    var out: Io.Writer = .fixed(&buffer);
    var it: Declarations = .init(bytes);
    while (it.next()) |found| {
        const mark = if (found.important) "!" else "";
        try out.print("{s}={s}{s}|", .{ found.name, found.value, mark });
    }
    try testing.expectEqualStrings(expected, out.buffered());
}

test "declarations keep strings and brackets whole and skip only what is wrong" {
    try expectDeclarations("fill=green|", "/*text*/fill:green/*text*/");
    try expectDeclarations(
        "fill=url( \"#a;b\" ) red!|-x-y=1 , 2|font='a\\';'|src=url(data:a;b)|",
        " ;; fill : url( \"#a;b\" ) red ! IMPORTANT;;-x-y:/**/1 , 2 /*;*/ ;font:'a\\';';" ++
            "src:url(data:a;b)",
    );
    try expectDeclarations(
        "a=1|b=2|x='1|c=3|",
        "a:1;:x;1:2;x;x:;x y:1;x:1!no;x:1!important 2;x!:1;{x:1;y:1};b:2;x:'1\n;c:3",
    );
    try expectDeclarations("", "fill");
    try expectDeclarations("a=(1;b:2|", "a:(1;b:2");
    try expectDeclarations("a=1|", "a:1/*;b:2");
}

/// Elements in document order, each with its depth.
const TestElement = struct {
    all: []const Row,
    index: usize,

    const Row = struct { usize, []const u8, []const [2][]const u8 };

    pub fn name(self: TestElement) []const u8 {
        return self.all[self.index][1];
    }

    pub fn attribute(self: TestElement, key: []const u8) ?[]const u8 {
        for (self.all[self.index][2]) |pair| if (mem.eql(u8, pair[0], key)) return pair[1];
        return null;
    }

    pub fn parent(self: TestElement) ?TestElement {
        return self.before(1);
    }

    pub fn previousSibling(self: TestElement) ?TestElement {
        return self.before(0);
    }

    fn before(self: TestElement, up: usize) ?TestElement {
        const depth = self.all[self.index][0];
        var i = self.index;
        while (i != 0) {
            i -= 1;
            if (self.all[i][0] + up == depth) return .{ .all = self.all, .index = i };
            if (self.all[i][0] < depth) return null;
        }
        return null;
    }
};

const test_tree = [_]TestElement.Row{
    .{ 0, "svg", &.{} },
    .{ 1, "g", &.{ .{ "id", "a" }, .{ "class", "x  y" } } },
    .{ 2, "g", &.{.{ "lang", "en-US" }} },
    .{ 3, "rect", &.{.{ "class", "xy" }} },
    .{ 3, "path", &.{.{ "class", "y\tz" }} },
    .{ 3, "g", &.{} },
    .{ 4, "rect", &.{ .{ "id", "b" }, .{ "k", "" } } },
};

test "selectors match elements by name, attribute and place" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    // The rows of the tree that match, and the specificity.
    for ([_]struct { []const u8, []const u8, u24 }{
        .{ "*", "0123456", 0 },
        .{ "rect", "36", 0x000001 },
        .{ ".x", "1", 0x000100 },
        .{ "g.y#a", "1", 0x010101 },
        .{ "[class]", "134", 0x000100 },
        .{ "[ class ~= 'y' ]", "14", 0x000100 },
        .{ "[class=\"x  y\"]", "1", 0x000100 },
        .{ "[class=xy]", "3", 0x000100 },
        .{ "[lang|=en]", "2", 0x000100 },
        .{ "[lang|=en-U]", "", 0x000100 },
        .{ "[k='']", "6", 0x000100 },
        .{ ":first-child", "01236", 0x000100 },
        .{ "rect + path+g", "5", 0x000003 },
        .{ "g>rect", "36", 0x000002 },
        .{ "svg > rect", "", 0x000002 },
        .{ "g/**/ /**/rect", "36", 0x000002 },
        .{ "/**/.x/**/.y ", "1", 0x000200 },
        // The nearest g is not the one with the id.
        .{ "#a > g rect", "36", 0x010002 },
        .{ "#a > g > g rect", "6", 0x010003 },
        .{ "path + g > rect", "6", 0x000003 },
        .{ "svg g g g rect", "6", 0x000005 },
        .{ "svg g g g g rect", "", 0x000006 },
        .{ "g#a * *", "3456", 0x010001 },
    }) |case| {
        errdefer print("{s}\n", .{case[0]});
        const text = try mem.concat(arena.allocator(), u8, &.{ case[0], "{a:b}" });
        const sheet: Sheet = try .parse(arena.allocator(), text);
        try testing.expectEqual(1, sheet.rules.len);
        try testing.expectEqual(case[2], sheet.rules[0].specificity);
        var found: ArrayList(u8) = .empty;
        for (test_tree, 0..) |_, i| {
            var work: u64 = 1000;
            const element: TestElement = .{ .all = &test_tree, .index = i };
            if (try matches(sheet.rules[0].selector, element, &work))
                try found.print(arena.allocator(), "{d}", .{i});
        }
        try testing.expectEqualStrings(case[1], found.items);
    }
}

test "a sheet drops a selector it cannot read, but not the ones beside it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_]struct { []const u8, []const u8 }{
        .{ "", "" },
        .{ "/* a */ .a{b:1;c:2}.b { d : 3 }", "b=1 c=2 | d=3 | " },
        .{ "a,b{c:1}", "c=1 | c=1 | " },
        .{ "a:hover,b:nth-child(1,2) c, d{e:1}f{g:2}", "e=1 | g=2 | " },
        .{ "a~b{c:1}a b >{c:2}> a{c:3}a**{c:4}a|b{c:5}a::b{c:6}[a^=b]{c:7},{c:8}", "" },
        .{ "@charset \"{\"; @media x { a{b:1} } c{d:2} @import 'e'", "d=2 | " },
        .{ "a{} b{;} c{d:1", "d=1 | " },
        .{ "a{b:'}'; c:{d:e}; f:url(})} g{h:1}", "b='}' c={d:e} f=url(}) | h=1 | " },
        .{ "a", "" },
        .{ "}a{b:1}c{d:2}", "d=2 | " },
    }) |case| {
        errdefer print("{s}\n", .{case[0]});
        const sheet: Sheet = try .parse(arena.allocator(), case[0]);
        var out: ArrayList(u8) = .empty;
        for (sheet.rules) |rule| {
            for (rule.declarations) |d| {
                try out.print(arena.allocator(), "{s}={s} ", .{ d.name, d.value });
            }
            try out.appendSlice(arena.allocator(), "| ");
        }
        try testing.expectEqualStrings(case[1], out.items);
    }
}

test "matching a deep tree takes little work and stops at its limit" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var rows: [200]TestElement.Row = undefined;
    for (&rows, 0..) |*row, i| row.* = .{ i, "g", &.{} };
    // Trying every way to pick 20 of 200 ancestors would never end.
    const names: [20][2]u8 = @splat("g ".*);
    const text = try mem.concat(arena.allocator(), u8, &.{ "a ", @ptrCast(&names), "{a:b}" });
    const sheet: Sheet = try .parse(arena.allocator(), text);
    const deepest: TestElement = .{ .all = &rows, .index = rows.len - 1 };
    var work: u64 = 1000;
    try testing.expect(!try matches(sheet.rules[0].selector, deepest, &work));
    work = 100;
    try testing.expectError(
        error.LimitExceeded,
        matches(sheet.rules[0].selector, deepest, &work),
    );
}

test "fuzz: any sheet parses, and matching stops" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var buffer: [512]u8 = undefined;
            const bytes = buffer[0..smith.slice(&buffer)];
            var arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena.deinit();
            const sheet: Sheet = try .parse(arena.allocator(), bytes);
            for (sheet.rules) |rule| {
                try testing.expect(rule.declarations.len != 0);
                for (rule.declarations) |d| {
                    try testing.expect(d.name.len != 0 and d.value.len != 0);
                }
                for (test_tree, 0..) |_, i| {
                    var work: u64 = 100_000;
                    const element: TestElement = .{ .all = &test_tree, .index = i };
                    _ = try matches(rule.selector, element, &work);
                }
            }
        }
    }.run, .{ .corpus = &.{
        "@a{b}/**/g#a > .y + *[class~='z']:first-child, rect{fill:url(\"#a\")!important;b:'\\''}",
    } });
}
