//! The values of attributes and properties. Each parser accepts what resvg's svgtypes
//! does, and white space around the value. Null or an error is an invalid value.

const std = @import("std");
const ascii = std.ascii;
const print = std.debug.print;
const math = std.math;
const mem = std.mem;
const testing = std.testing;

const Transform = @import("Transform.zig");

pub const Error = error{InvalidValue};

/// The bits of 0xAARRGGBB, without premultiplication.
// ast-grep-ignore: public-struct-field-default -- SVG color schema: omitted alpha is opaque
pub const Color = packed struct(u32) { b: u8, g: u8, r: u8, a: u8 = 255 };

pub const ColorValue = union(enum) {
    /// The value of the color property.
    current,
    color: Color,
};

/// What to paint with where there is no paint server with the id.
pub const Fallback = union(enum) { none, current, color: Color };

pub const Paint = union(enum) {
    none,
    current,
    context_fill,
    context_stroke,
    color: Color,
    server: struct { id: []const u8, fallback: ?Fallback },
};

pub const Unit = enum { none, em, ex, px, in, cm, mm, pt, pc, percent };

// ast-grep-ignore: public-struct-field-default -- SVG length schema: user units
pub const Length = struct { number: f64, unit: Unit = .none };

pub const Origin = struct { x: Length, y: Length };

pub const ViewBox = struct { x: f64, y: f64, width: f64, height: f64 };

pub const Align = enum { min, mid, max };

// ast-grep-ignore: public-struct-field-default -- SVG aspect schema: xMidYMid meet
pub const AspectRatio = struct {
    x: Align = .mid,
    y: Align = .mid,
    /// Without a fit, stretch both axes.
    fit: enum { none, meet, slice } = .meet,
};

/// What paint-order orders.
pub const Layer = enum { fill, stroke, markers };

pub const Filter = union(enum) {
    /// An id.
    url: []const u8,
    /// Neither negative nor a percentage.
    blur: Length,
    /// No length is a percentage and the deviation is not negative.
    drop_shadow: struct { color: ColorValue, x: Length, y: Length, deviation: Length },
    /// Degrees.
    hue_rotate: f64,
    // The others are not negative.
    brightness: f64,
    contrast: f64,
    grayscale: f64,
    invert: f64,
    opacity: f64,
    saturate: f64,
    sepia: f64,
};

pub fn color(bytes: []const u8) ?ColorValue {
    var scanner: Scanner = .{ .rest = bytes };
    const result = scanner.colorValue() catch return null;
    return if (scanner.atEnd()) result else null;
}

pub fn paint(bytes: []const u8) ?Paint {
    var scanner: Scanner = .{ .rest = bytes };
    scanner.space();
    if (mem.startsWith(u8, scanner.rest, "url(")) {
        const id = scanner.url() catch return null;
        if (scanner.atEnd()) return .{ .server = .{ .id = id, .fallback = null } };
        const fallback: Fallback = if (scanner.keyword("none")) .none else switch (color(
            scanner.rest,
        ) orelse return null) {
            .current => return .{ .server = .{ .id = id, .fallback = .current } },
            .color => |c| return .{ .server = .{ .id = id, .fallback = .{ .color = c } } },
        };
        return if (scanner.atEnd()) .{ .server = .{ .id = id, .fallback = fallback } } else null;
    }
    const result: Paint = if (scanner.keyword("none"))
        .none
    else if (scanner.keyword("context-fill"))
        .context_fill
    else if (scanner.keyword("context-stroke"))
        .context_stroke
    else switch (scanner.colorValue() catch return null) {
        .current => .current,
        .color => |c| .{ .color = c },
    };
    return if (scanner.atEnd()) result else null;
}

/// The id in a link such as #id. Links to other documents are null.
pub fn href(bytes: []const u8) ?[]const u8 {
    var scanner: Scanner = .{ .rest = bytes };
    scanner.space();
    if (!scanner.take('#')) return null;
    const id = scanner.until(" ");
    return if (id.len != 0 and scanner.atEnd()) id else null;
}

/// The id in a reference such as url(#id).
pub fn url(bytes: []const u8) ?[]const u8 {
    var scanner: Scanner = .{ .rest = bytes };
    const id = scanner.url() catch return null;
    return if (scanner.atEnd()) id else null;
}

pub fn number(bytes: []const u8) ?f64 {
    var scanner: Scanner = .{ .rest = bytes };
    const result = scanner.number() catch return null;
    return if (scanner.atEnd()) result else null;
}

pub fn length(bytes: []const u8) ?Length {
    var scanner: Scanner = .{ .rest = bytes };
    const result = scanner.length() catch return null;
    return if (scanner.atEnd()) result else null;
}

/// From 0 to 1.
pub fn opacity(bytes: []const u8) ?f64 {
    var scanner: Scanner = .{ .rest = bytes };
    const result = scanner.fraction() catch return null;
    return if (scanner.atEnd()) math.clamp(result, 0, 1) else null;
}

/// Degrees.
pub fn angle(bytes: []const u8) ?f64 {
    var scanner: Scanner = .{ .rest = bytes };
    const result = scanner.angle(.optional) catch return null;
    return if (scanner.atEnd()) result else null;
}

/// An empty list leaves everything in place.
pub fn transform(bytes: []const u8) ?Transform {
    var scanner: Scanner = .{ .rest = bytes };
    var result: Transform = .{};
    while (!scanner.atEnd()) {
        const step = scanner.transform() catch return null;
        result = result.compose(step) catch return null;
        scanner.separator();
    }
    return result;
}

/// The third value moves nothing in a picture, but has to be a length.
pub fn transformOrigin(bytes: []const u8) ?Origin {
    var scanner: Scanner = .{ .rest = bytes };
    const a = scanner.position() catch return null;
    // Alone, it leaves the other axis in the center.
    var b: Position = .{ .length = .{ .number = 50, .unit = .percent }, .axis = .either };
    if (!scanner.atEnd()) {
        scanner.separator();
        b = scanner.position() catch return null;
    }
    if (!scanner.atEnd()) {
        scanner.separator();
        const depth = scanner.length() catch return null;
        if (depth.unit == .percent or !scanner.atEnd()) return null;
    }
    if (a.axis != .y and b.axis != .x) return .{ .x = a.length, .y = b.length };
    if (a.axis != .x and b.axis != .y) return .{ .x = b.length, .y = a.length };
    return null;
}

pub fn viewBox(bytes: []const u8) ?ViewBox {
    var it: Numbers = .init(bytes);
    var values: [4]f64 = undefined;
    for (&values) |*value| value.* = (it.next() catch return null) orelse return null;
    if (values[2] <= 0 or values[3] <= 0) return null;
    return .{ .x = values[0], .y = values[1], .width = values[2], .height = values[3] };
}

pub fn aspectRatio(bytes: []const u8) ?AspectRatio {
    var scanner: Scanner = .{ .rest = bytes };
    // SVG 1.1 had this for images. It does nothing.
    _ = scanner.keyword("defer");
    scanner.space();
    const word = scanner.ident();
    var result: AspectRatio = .{};
    if (mem.eql(u8, word, "none")) {
        result.fit = .none;
    } else {
        if (word.len != 8 or word[0] != 'x' or word[4] != 'Y') return null;
        const names: std.StaticStringMap(Align) = comptime .initComptime(.{
            .{ "Min", .min }, .{ "Mid", .mid }, .{ "Max", .max },
        });
        result.x = names.get(word[1..4]) orelse return null;
        result.y = names.get(word[5..8]) orelse return null;
    }
    scanner.space();
    const fit = scanner.ident();
    if (mem.eql(u8, fit, "slice")) {
        if (result.fit == .meet) result.fit = .slice;
    } else if (fit.len != 0 and !mem.eql(u8, fit, "meet")) return null;
    return result;
}

/// What the value leaves out follows in the default order, which an invalid one has too.
pub fn paintOrder(bytes: []const u8) [3]Layer {
    const default: [3]Layer = .{ .fill, .stroke, .markers };
    var order = default;
    var scanner: Scanner = .{ .rest = bytes };
    for (0..order.len) |i| {
        if (scanner.atEnd()) break;
        const layer = std.meta.stringToEnum(Layer, scanner.ident()) orelse return default;
        const found = mem.findScalar(Layer, order[i..], layer) orelse return default;
        @memmove(order[i + 1 ..][0..found], order[i..][0..found]);
        order[i] = layer;
    }
    return if (scanner.atEnd()) order else default;
}

/// Also the coordinates of a polygon, which ends before a mistake.
pub const Numbers = List(f64, Scanner.number);
pub const Lengths = List(Length, Scanner.length);

fn List(T: type, parse: fn (*Scanner) Error!T) type {
    return struct {
        scanner: Scanner,

        const Self = @This();

        pub fn init(bytes: []const u8) Self {
            return .{ .scanner = .{ .rest = bytes } };
        }

        /// Stop at an error.
        pub fn next(self: *Self) Error!?T {
            if (self.scanner.rest.len == 0) return null;
            const value = try parse(&self.scanner);
            self.scanner.separator();
            return value;
        }
    };
}

/// The list of the filter property. It is empty for none.
pub const Filters = struct {
    scanner: Scanner,

    pub fn init(bytes: []const u8) Filters {
        return .{ .scanner = .{ .rest = bytes } };
    }

    /// Stop at an error.
    pub fn next(self: *Filters) Error!?Filter {
        const scanner = &self.scanner;
        if (scanner.atEnd()) return null;
        if (scanner.keyword("none")) return if (scanner.atEnd()) null else error.InvalidValue;
        if (mem.startsWith(u8, scanner.rest, "url(")) return .{ .url = try scanner.url() };
        const names: std.StaticStringMap(std.meta.Tag(Filter)) = comptime .initComptime(.{
            .{ "blur", .blur },             .{ "drop-shadow", .drop_shadow },
            .{ "hue-rotate", .hue_rotate }, .{ "brightness", .brightness },
            .{ "contrast", .contrast },     .{ "grayscale", .grayscale },
            .{ "invert", .invert },         .{ "opacity", .opacity },
            .{ "saturate", .saturate },     .{ "sepia", .sepia },
        });
        const name = names.get(scanner.ident()) orelse return error.InvalidValue;
        scanner.space();
        if (!scanner.take('(')) return error.InvalidValue;
        scanner.space();
        const empty = mem.startsWith(u8, scanner.rest, ")");
        const result: Filter = switch (name) {
            .url => unreachable,
            .blur => .{ .blur = if (empty) .{ .number = 0 } else try scanner.deviation() },
            .hue_rotate => .{ .hue_rotate = if (empty) 0 else try scanner.angle(.required) },
            .drop_shadow => shadow: {
                // The color comes first or last.
                const first = scanner.tryColor();
                const x = try scanner.absoluteLength();
                const y = try scanner.absoluteLength();
                scanner.space();
                const blurred = scanner.rest.len != 0 and switch (scanner.rest[0]) {
                    '0'...'9', '+', '-', '.' => true,
                    else => false,
                };
                var deviation: Length = if (blurred) try scanner.length() else .{ .number = 0 };
                // As in resvg, a bad one does not blur. In blur() it is an error.
                if (deviation.number < 0 or deviation.unit == .percent)
                    deviation = .{ .number = 0 };
                break :shadow .{ .drop_shadow = .{
                    .color = first orelse scanner.tryColor() orelse .current,
                    .x = x,
                    .y = y,
                    .deviation = deviation,
                } };
            },
            inline else => |tag| amount: {
                const value = if (empty) 1 else try scanner.fraction();
                if (value < 0) return error.InvalidValue;
                break :amount @unionInit(Filter, @tagName(tag), value);
            },
        };
        try scanner.close();
        return result;
    }
};

const Position = struct { length: Length, axis: enum { x, y, either } };

/// Reads one part of a value after the other. A failed call can leave it anywhere.
pub const Scanner = struct {
    rest: []const u8,

    pub fn space(self: *Scanner) void {
        self.rest = mem.trimStart(u8, self.rest, " \t\r\n");
    }

    pub fn take(self: *Scanner, c: u8) bool {
        if (self.rest.len == 0 or self.rest[0] != c) return false;
        self.rest = self.rest[1..];
        return true;
    }

    fn atEnd(self: *Scanner) bool {
        self.space();
        return self.rest.len == 0;
    }

    /// Between the numbers of a list.
    fn separator(self: *Scanner) void {
        self.space();
        _ = self.take(',');
    }

    fn close(self: *Scanner) Error!void {
        self.space();
        if (!self.take(')')) return error.InvalidValue;
    }

    fn until(self: *Scanner, stops: []const u8) []const u8 {
        const end = mem.findAny(u8, self.rest, stops) orelse self.rest.len;
        defer self.rest = self.rest[end..];
        return self.rest[0..end];
    }

    /// Can be empty.
    fn ident(self: *Scanner) []const u8 {
        const end = for (self.rest, 0..) |c, i| {
            if (!ascii.isAlphanumeric(c) and c != '-' and c != '_') break i;
        } else self.rest.len;
        defer self.rest = self.rest[end..];
        return self.rest[0..end];
    }

    fn keyword(self: *Scanner, word: []const u8) bool {
        self.space();
        var after = self.*;
        if (!ascii.eqlIgnoreCase(after.ident(), word)) return false;
        self.* = after;
        return true;
    }

    /// Skips space before the number. Leaves the unit of 1em, which has no exponent.
    pub fn number(self: *Scanner) Error!f64 {
        self.space();
        const bytes = self.rest;
        var i: usize = 0;
        const negative = bytes.len != 0 and bytes[0] == '-';
        if (negative or (bytes.len != 0 and bytes[0] == '+')) i = 1;
        // Only exact while it has few digits.
        var digits: u64 = 0;
        const start = i;
        while (i < bytes.len and ascii.isDigit(bytes[i])) : (i += 1)
            digits = digits *% 10 +% (bytes[i] - '0');
        var count = i - start;
        var decimals: usize = 0;
        if (i < bytes.len and bytes[i] == '.') {
            i += 1;
            const point = i;
            while (i < bytes.len and ascii.isDigit(bytes[i])) : (i += 1)
                digits = digits *% 10 +% (bytes[i] - '0');
            decimals = i - point;
            count += decimals;
        }
        if (count == 0) return error.InvalidValue;
        var plain = count <= 15;
        if (i < bytes.len and (bytes[i] == 'e' or bytes[i] == 'E') and
            !(i + 1 < bytes.len and (bytes[i + 1] == 'm' or bytes[i + 1] == 'x')))
        {
            plain = false;
            i += 1;
            if (i < bytes.len and (bytes[i] == '+' or bytes[i] == '-')) i += 1;
            const exponent = i;
            while (i < bytes.len and ascii.isDigit(bytes[i])) i += 1;
            if (i == exponent) return error.InvalidValue;
        }
        self.rest = bytes[i..];
        if (plain) {
            // Both sides are exact, so the quotient rounds once.
            const value = @as(f64, @floatFromInt(digits)) / powers[decimals];
            return if (negative) -value else value;
        }
        const value = std.fmt.parseFloat(f64, bytes[0..i]) catch return error.InvalidValue;
        return if (math.isFinite(value)) value else error.InvalidValue;
    }

    const powers = [_]f64{
        1e0, 1e1, 1e2,  1e3,  1e4,  1e5,  1e6,  1e7,
        1e8, 1e9, 1e10, 1e11, 1e12, 1e13, 1e14, 1e15,
    };

    /// One is 100%.
    fn fraction(self: *Scanner) Error!f64 {
        const value = try self.number();
        return if (self.take('%')) value / 100 else value;
    }

    pub fn length(self: *Scanner) Error!Length {
        const value = try self.number();
        if (self.take('%')) return .{ .number = value, .unit = .percent };
        if (self.rest.len >= 2) if (std.meta.stringToEnum(Unit, self.rest[0..2])) |unit| {
            self.rest = self.rest[2..];
            return .{ .number = value, .unit = unit };
        };
        return .{ .number = value };
    }

    fn absoluteLength(self: *Scanner) Error!Length {
        const value = try self.length();
        return if (value.unit == .percent) error.InvalidValue else value;
    }

    fn deviation(self: *Scanner) Error!Length {
        const value = try self.absoluteLength();
        return if (value.number < 0) error.InvalidValue else value;
    }

    /// In degrees. Zero never needs a unit.
    fn angle(self: *Scanner, unit: enum { optional, required }) Error!f64 {
        const value = try self.number();
        const units = [_]struct { []const u8, f64 }{
            .{ "deg", 1 }, .{ "grad", 0.9 }, .{ "rad", math.deg_per_rad }, .{ "turn", 360 },
        };
        for (units) |known| if (mem.cutPrefix(u8, self.rest, known[0])) |rest| {
            self.rest = rest;
            const degrees = value * known[1];
            return if (math.isFinite(degrees)) degrees else error.InvalidValue;
        };
        return if (unit == .required and value != 0) error.InvalidValue else value;
    }

    fn url(self: *Scanner) Error![]const u8 {
        self.space();
        self.rest = mem.cutPrefix(u8, self.rest, "url(") orelse return error.InvalidValue;
        self.space();
        const quote: ?u8 = if (self.take('"')) '"' else if (self.take('\'')) '\'' else null;
        self.space();
        if (!self.take('#')) return error.InvalidValue;
        const id = if (quote) |q|
            mem.trimEnd(u8, self.until(&.{q}), " \t\r\n")
        else
            self.until(" )");
        if (id.len == 0 or mem.findAny(u8, id, "\"'") != null) return error.InvalidValue;
        self.space();
        if (quote) |q| if (!self.take(q)) return error.InvalidValue;
        try self.close();
        return id;
    }

    fn position(self: *Scanner) Error!Position {
        const words = [_]struct { []const u8, f64, @FieldType(Position, "axis") }{
            .{ "left", 0, .x },     .{ "right", 100, .x },      .{ "top", 0, .y },
            .{ "bottom", 100, .y }, .{ "center", 50, .either },
        };
        self.space();
        for (words) |word| if (mem.cutPrefix(u8, self.rest, word[0])) |rest| {
            self.rest = rest;
            return .{ .length = .{ .number = word[1], .unit = .percent }, .axis = word[2] };
        };
        return .{ .length = try self.length(), .axis = .either };
    }

    fn transform(self: *Scanner) Error!Transform {
        const Kind = enum { matrix, translate, scale, rotate, skewX, skewY };
        self.space();
        const kind = std.meta.stringToEnum(Kind, self.ident()) orelse return error.InvalidValue;
        self.space();
        if (!self.take('(')) return error.InvalidValue;
        var v: [6]f64 = undefined;
        var count: usize = 0;
        while (true) {
            self.space();
            // A comma can be the last thing in the brackets.
            if (count != 0 and self.take(')')) break;
            if (count == v.len) return error.InvalidValue;
            v[count] = try self.number();
            self.separator();
            count += 1;
        }
        switch (kind) {
            .matrix => if (count == 6) return .{
                .a = v[0],
                .b = v[1],
                .c = v[2],
                .d = v[3],
                .e = v[4],
                .f = v[5],
            },
            .translate => if (count <= 2) return .{ .e = v[0], .f = if (count == 2) v[1] else 0 },
            .scale => if (count <= 2) return .{ .a = v[0], .d = v[count - 1] },
            .rotate => if (count == 1 or count == 3) {
                const radians = math.degreesToRadians(v[0]);
                const cos = @cos(radians);
                const sin = @sin(radians);
                const x = if (count == 3) v[1] else 0;
                const y = if (count == 3) v[2] else 0;
                // Move the center to the origin, turn, and move it back.
                return .{
                    .a = cos,
                    .b = sin,
                    .c = -sin,
                    .d = cos,
                    .e = x - cos * x + sin * y,
                    .f = y - sin * x - cos * y,
                };
            },
            .skewX => if (count == 1) return .{ .c = @tan(math.degreesToRadians(v[0])) },
            .skewY => if (count == 1) return .{ .b = @tan(math.degreesToRadians(v[0])) },
        }
        return error.InvalidValue;
    }

    fn tryColor(self: *Scanner) ?ColorValue {
        var after = self.*;
        const result = after.colorValue() catch return null;
        self.* = after;
        return result;
    }

    fn colorValue(self: *Scanner) Error!ColorValue {
        self.space();
        if (self.take('#')) return .{ .color = try self.hexColor() };
        const Function = enum { rgb, rgba, hsl, hsla, hwb };
        var buffer: [20]u8 = undefined;
        const word = self.ident();
        if (word.len > buffer.len) return error.InvalidValue;
        const name = ascii.lowerString(&buffer, word);
        if (mem.eql(u8, name, "currentcolor")) return .current;
        if (mem.eql(u8, name, "transparent")) return .{ .color = @bitCast(@as(u32, 0)) };
        if (std.meta.stringToEnum(Function, name)) |function| {
            if (!self.take('(')) return error.InvalidValue;
            var result = switch (function) {
                .rgb, .rgba => try self.rgb(),
                .hsl, .hsla => try self.hsl(),
                .hwb => try self.hwb(),
            };
            self.space();
            if (!mem.startsWith(u8, self.rest, ")")) {
                // The older syntax has a comma here, which is gone by now.
                if (!self.take('/') and function == .hwb) return error.InvalidValue;
                // As in resvg, a percentage is only for the other functions.
                const alpha = switch (function) {
                    .rgb, .rgba => try self.number(),
                    .hsl, .hsla, .hwb => try self.fraction(),
                };
                result.a = byte(alpha * 255);
                self.separator();
            }
            try self.close();
            return .{ .color = result };
        }
        const value = names_of_colors.get(name) orelse return error.InvalidValue;
        return .{ .color = @bitCast(0xff000000 | @as(u32, value)) };
    }

    fn hexColor(self: *Scanner) Error!Color {
        var digits: [8]u8 = @splat(15);
        var count: usize = 0;
        for (self.rest) |c| {
            const digit = std.fmt.charToDigit(c, 16) catch break;
            if (count == digits.len) return error.InvalidValue;
            digits[count] = digit;
            count += 1;
        }
        self.rest = self.rest[count..];
        return switch (count) {
            3, 4 => .{
                .r = digits[0] * 17,
                .g = digits[1] * 17,
                .b = digits[2] * 17,
                .a = digits[3] * 17,
            },
            6, 8 => .{
                .r = digits[0] * 16 + digits[1],
                .g = digits[2] * 16 + digits[3],
                .b = digits[4] * 16 + digits[5],
                .a = digits[6] * 16 + digits[7],
            },
            else => error.InvalidValue,
        };
    }

    fn rgb(self: *Scanner) Error!Color {
        const first = try self.number();
        // The first channel decides for all three.
        const percent = self.take('%');
        self.separator();
        var others: [2]f64 = undefined;
        for (&others) |*other| {
            other.* = if (percent) try self.fraction() * 255 else try self.number();
            self.separator();
        }
        return .{
            .r = byte(if (percent) first / 100 * 255 else first),
            .g = byte(others[0]),
            .b = byte(others[1]),
        };
    }

    fn hsl(self: *Scanner) Error!Color {
        const hue = try self.angle(.optional);
        self.separator();
        const saturation: f32 = @floatCast(math.clamp(try self.fraction(), 0, 1));
        self.separator();
        const lightness: f32 = @floatCast(math.clamp(try self.fraction(), 0, 1));
        self.separator();
        const high = if (lightness <= 0.5)
            lightness * (saturation + 1)
        else
            lightness + saturation - lightness * saturation;
        return fromChannels(wheel(hue, lightness * 2 - high, high));
    }

    fn hwb(self: *Scanner) Error!Color {
        const hue = try self.angle(.optional);
        var parts: [2]f32 = undefined;
        for (&parts) |*part| {
            // The sign can be missing.
            part.* = @floatCast(math.clamp(try self.number() / 100, 0, 1));
            _ = self.take('%');
        }
        const white, const black = parts;
        if (white + black >= 1) return fromChannels(@splat(white / (white + black)));
        var channels = wheel(hue, 0, 1);
        for (&channels) |*c| c.* = c.* * (1 - white - black) + white;
        return fromChannels(channels);
    }

    fn fromChannels(channels: [3]f32) Color {
        return .{
            .r = byte(channels[0] * 255),
            .g = byte(channels[1] * 255),
            .b = byte(channels[2] * 255),
        };
    }

    /// A pure color, from its lowest to its highest channel.
    fn wheel(degrees: f64, low: f32, high: f32) [3]f32 {
        const turned: f32 = @floatCast(@mod(degrees, 360));
        const hue = turned / 60;
        return .{
            channel(hue + 2, low, high),
            channel(hue, low, high),
            channel(hue + 4, low, high),
        };
    }

    fn channel(hue: f32, low: f32, high: f32) f32 {
        const at = if (hue >= 6) hue - 6 else hue;
        if (at < 1) return low + (high - low) * at;
        if (at < 3) return high;
        if (at < 4) return low + (high - low) * (4 - at);
        return low;
    }
};

fn byte(value: anytype) u8 {
    return @intFromFloat(@round(math.clamp(value, 0, 255)));
}

const names_of_colors: std.StaticStringMap(u24) = .initComptime(.{
    .{ "aliceblue", 0xf0f8ff },
    .{ "antiquewhite", 0xfaebd7 },
    .{ "aqua", 0x00ffff },
    .{ "aquamarine", 0x7fffd4 },
    .{ "azure", 0xf0ffff },
    .{ "beige", 0xf5f5dc },
    .{ "bisque", 0xffe4c4 },
    .{ "black", 0x000000 },
    .{ "blanchedalmond", 0xffebcd },
    .{ "blue", 0x0000ff },
    .{ "blueviolet", 0x8a2be2 },
    .{ "brown", 0xa52a2a },
    .{ "burlywood", 0xdeb887 },
    .{ "cadetblue", 0x5f9ea0 },
    .{ "chartreuse", 0x7fff00 },
    .{ "chocolate", 0xd2691e },
    .{ "coral", 0xff7f50 },
    .{ "cornflowerblue", 0x6495ed },
    .{ "cornsilk", 0xfff8dc },
    .{ "crimson", 0xdc143c },
    .{ "cyan", 0x00ffff },
    .{ "darkblue", 0x00008b },
    .{ "darkcyan", 0x008b8b },
    .{ "darkgoldenrod", 0xb8860b },
    .{ "darkgray", 0xa9a9a9 },
    .{ "darkgreen", 0x006400 },
    .{ "darkgrey", 0xa9a9a9 },
    .{ "darkkhaki", 0xbdb76b },
    .{ "darkmagenta", 0x8b008b },
    .{ "darkolivegreen", 0x556b2f },
    .{ "darkorange", 0xff8c00 },
    .{ "darkorchid", 0x9932cc },
    .{ "darkred", 0x8b0000 },
    .{ "darksalmon", 0xe9967a },
    .{ "darkseagreen", 0x8fbc8f },
    .{ "darkslateblue", 0x483d8b },
    .{ "darkslategray", 0x2f4f4f },
    .{ "darkslategrey", 0x2f4f4f },
    .{ "darkturquoise", 0x00ced1 },
    .{ "darkviolet", 0x9400d3 },
    .{ "deeppink", 0xff1493 },
    .{ "deepskyblue", 0x00bfff },
    .{ "dimgray", 0x696969 },
    .{ "dimgrey", 0x696969 },
    .{ "dodgerblue", 0x1e90ff },
    .{ "firebrick", 0xb22222 },
    .{ "floralwhite", 0xfffaf0 },
    .{ "forestgreen", 0x228b22 },
    .{ "fuchsia", 0xff00ff },
    .{ "gainsboro", 0xdcdcdc },
    .{ "ghostwhite", 0xf8f8ff },
    .{ "gold", 0xffd700 },
    .{ "goldenrod", 0xdaa520 },
    .{ "gray", 0x808080 },
    .{ "green", 0x008000 },
    .{ "greenyellow", 0xadff2f },
    .{ "grey", 0x808080 },
    .{ "honeydew", 0xf0fff0 },
    .{ "hotpink", 0xff69b4 },
    .{ "indianred", 0xcd5c5c },
    .{ "indigo", 0x4b0082 },
    .{ "ivory", 0xfffff0 },
    .{ "khaki", 0xf0e68c },
    .{ "lavender", 0xe6e6fa },
    .{ "lavenderblush", 0xfff0f5 },
    .{ "lawngreen", 0x7cfc00 },
    .{ "lemonchiffon", 0xfffacd },
    .{ "lightblue", 0xadd8e6 },
    .{ "lightcoral", 0xf08080 },
    .{ "lightcyan", 0xe0ffff },
    .{ "lightgoldenrodyellow", 0xfafad2 },
    .{ "lightgray", 0xd3d3d3 },
    .{ "lightgreen", 0x90ee90 },
    .{ "lightgrey", 0xd3d3d3 },
    .{ "lightpink", 0xffb6c1 },
    .{ "lightsalmon", 0xffa07a },
    .{ "lightseagreen", 0x20b2aa },
    .{ "lightskyblue", 0x87cefa },
    .{ "lightslategray", 0x778899 },
    .{ "lightslategrey", 0x778899 },
    .{ "lightsteelblue", 0xb0c4de },
    .{ "lightyellow", 0xffffe0 },
    .{ "lime", 0x00ff00 },
    .{ "limegreen", 0x32cd32 },
    .{ "linen", 0xfaf0e6 },
    .{ "magenta", 0xff00ff },
    .{ "maroon", 0x800000 },
    .{ "mediumaquamarine", 0x66cdaa },
    .{ "mediumblue", 0x0000cd },
    .{ "mediumorchid", 0xba55d3 },
    .{ "mediumpurple", 0x9370db },
    .{ "mediumseagreen", 0x3cb371 },
    .{ "mediumslateblue", 0x7b68ee },
    .{ "mediumspringgreen", 0x00fa9a },
    .{ "mediumturquoise", 0x48d1cc },
    .{ "mediumvioletred", 0xc71585 },
    .{ "midnightblue", 0x191970 },
    .{ "mintcream", 0xf5fffa },
    .{ "mistyrose", 0xffe4e1 },
    .{ "moccasin", 0xffe4b5 },
    .{ "navajowhite", 0xffdead },
    .{ "navy", 0x000080 },
    .{ "oldlace", 0xfdf5e6 },
    .{ "olive", 0x808000 },
    .{ "olivedrab", 0x6b8e23 },
    .{ "orange", 0xffa500 },
    .{ "orangered", 0xff4500 },
    .{ "orchid", 0xda70d6 },
    .{ "palegoldenrod", 0xeee8aa },
    .{ "palegreen", 0x98fb98 },
    .{ "paleturquoise", 0xafeeee },
    .{ "palevioletred", 0xdb7093 },
    .{ "papayawhip", 0xffefd5 },
    .{ "peachpuff", 0xffdab9 },
    .{ "peru", 0xcd853f },
    .{ "pink", 0xffc0cb },
    .{ "plum", 0xdda0dd },
    .{ "powderblue", 0xb0e0e6 },
    .{ "purple", 0x800080 },
    .{ "red", 0xff0000 },
    .{ "rosybrown", 0xbc8f8f },
    .{ "royalblue", 0x4169e1 },
    .{ "saddlebrown", 0x8b4513 },
    .{ "salmon", 0xfa8072 },
    .{ "sandybrown", 0xf4a460 },
    .{ "seagreen", 0x2e8b57 },
    .{ "seashell", 0xfff5ee },
    .{ "sienna", 0xa0522d },
    .{ "silver", 0xc0c0c0 },
    .{ "skyblue", 0x87ceeb },
    .{ "slateblue", 0x6a5acd },
    .{ "slategray", 0x708090 },
    .{ "slategrey", 0x708090 },
    .{ "snow", 0xfffafa },
    .{ "springgreen", 0x00ff7f },
    .{ "steelblue", 0x4682b4 },
    .{ "tan", 0xd2b48c },
    .{ "teal", 0x008080 },
    .{ "thistle", 0xd8bfd8 },
    .{ "tomato", 0xff6347 },
    .{ "turquoise", 0x40e0d0 },
    .{ "violet", 0xee82ee },
    .{ "wheat", 0xf5deb3 },
    .{ "white", 0xffffff },
    .{ "whitesmoke", 0xf5f5f5 },
    .{ "yellow", 0xffff00 },
    .{ "yellowgreen", 0x9acd32 },
});

fn expectColor(expected: ?u32, bytes: []const u8) !void {
    errdefer print("{s}\n", .{bytes});
    const found: ?u32 = if (color(bytes)) |c| @bitCast(c.color) else null;
    try testing.expectEqual(expected, found);
}

test "colors in every notation" {
    for ([_]struct { []const u8, ?u32 }{
        .{ "#1af", 0xff11aaff },              .{ " #1AF8\n", 0x8811aaff },
        .{ "#01aBfe", 0xff01abfe },           .{ "#12345678", 0x78123456 },
        .{ "#12", null },                     .{ "#12345", null },
        .{ "#123456789", null },              .{ "#12g", null },
        .{ "Red", 0xffff0000 },               .{ "lightgoldenrodyellow", 0xfffafad2 },
        .{ "transparent", 0 },                .{ "reddish", null },
        .{ "rgb(1,20 , 255)", 0xff0114ff },   .{ "RGB(1.4 1.5 300)", 0xff0102ff },
        .{ "rgb(10%,-3%,200%)", 0xff1a00ff }, .{ "rgb(1,2,3,.5)", 0x80010203 },
        .{ "rgba(1 2 3 / .5)", 0x80010203 },  .{ "rgb(1,2%,3)", null },
        .{ "rgba(1,2,3,50%)", null },         .{ "rgb(1,2)", null },
        .{ "rgb(1,2,3", null },               .{ "rgb (1,2,3)", null },
        .{ "rgb(1,2,3) x", null },            .{ "hsl(120, 100%, 25%)", 0xff008000 },
        .{ "hsl(-1turn 1 .5)", 0xffff0000 },  .{ "hsla(240deg 50% 75% / 0.2)", 0x339f9fdf },
        .{ "hwb(60 20% 40%)", 0xff999933 },   .{ "hwb(300 80 80 / 1)", 0xff808080 },
        .{ "hwb(1 2 3 4)", null },            .{ "", null },
        .{ "url(#a)", null },
    }) |case| try expectColor(case[1], case[0]);
    try testing.expectEqual(ColorValue.current, color(" currentcolor ").?);
}

test "paint is a color, a keyword or a reference with a fallback" {
    const red: Color = .{ .r = 255, .g = 0, .b = 0 };
    for ([_]struct { []const u8, ?Paint }{
        .{ " none ", .none },
        .{ "currentColor", .current },
        .{ "context-fill", .context_fill },
        .{ "context-stroke", .context_stroke },
        .{ "red", .{ .color = red } },
        .{ "none red", null },
        .{ "url()", null },
        .{ "url(#)", null },
        .{ "url(a.svg#b)", null },
        .{ "url('#a)", null },
        .{ "url(#a'b)", null },
        .{ "url(#a) nothing", null },
        .{ "url(#a) none none", null },
    }) |case| {
        errdefer print("{s}\n", .{case[0]});
        try testing.expectEqualDeep(case[1], paint(case[0]));
    }
    for ([_]struct { []const u8, []const u8, ?Fallback }{
        .{ "url(#a)", "a", null },
        .{ "  url(  #a   )  ", "a", null },
        .{ "url( ' #a b ' )none", "a b", .none },
        .{ "url(\"#a)\") currentColor", "a)", .current },
        .{ "url(#0-1) red", "0-1", .{ .color = red } },
    }) |case| {
        errdefer print("{s}\n", .{case[0]});
        const server = paint(case[0]).?.server;
        try testing.expectEqualStrings(case[1], server.id);
        try testing.expectEqualDeep(case[2], server.fallback);
    }
    try testing.expectEqualStrings("a)", href(" #a) ").?);
    for ([_][]const u8{ "", "#", "a#b", "#a b" }) |bad| try testing.expectEqual(null, href(bad));
}

test "numbers, lengths, angles and lists of them" {
    for ([_]struct { []const u8, ?f64 }{
        .{ " -.5 ", -0.5 },
        .{ "+1.", 1 },
        .{ "1e-2", 0.01 },
        .{ "1E+2", 100 },
        .{ "0.1", 0.1 },
        .{ "123456789.123456789", 123456789.123456789 },
        .{ "9007199254740993", 9007199254740992 },
        .{ "1e999", null },
        .{ "1e", null },
        .{ "1e+", null },
        .{ "", null },
        .{ ".", null },
        .{ "-", null },
        .{ "+-1", null },
        .{ "0x10", null },
        .{ "1_0", null },
        .{ "nan", null },
        .{ "1em", null },
        .{ "1 2", null },
    }) |case| {
        errdefer print("{s}\n", .{case[0]});
        try testing.expectEqual(case[1], number(case[0]));
    }
    for ([_]struct { []const u8, ?Length }{
        .{ "1em", .{ .number = 1, .unit = .em } }, .{ "1e1ex", .{ .number = 10, .unit = .ex } },
        .{ "5 ", .{ .number = 5 } },               .{ "5%", .{ .number = 5, .unit = .percent } },
        .{ "5pc", .{ .number = 5, .unit = .pc } }, .{ "5p", null },
        .{ "5 px", null },                         .{ "5none", null },
    }) |case| {
        errdefer print("{s}\n", .{case[0]});
        try testing.expectEqualDeep(case[1], length(case[0]));
    }
    try testing.expectEqual(90, angle("90").?);
    try testing.expectEqual(90, angle("100grad").?);
    try testing.expectEqual(90, angle("0.25turn").?);
    try testing.expectApproxEqRel(180, angle("3.141592653589793rad").?, 1e-15);
    try testing.expectEqual(null, angle("90 deg"));
    try testing.expectEqual(0.25, opacity("25%").?);
    try testing.expectEqual(1, opacity("2").?);
    try testing.expectEqual(null, opacity("1px"));

    var numbers: Numbers = .init(" 1-2.5.5 ,3,x");
    for ([_]f64{ 1, -2.5, 0.5, 3 }) |want| try testing.expectEqual(want, (try numbers.next()).?);
    try testing.expectError(error.InvalidValue, numbers.next());
    var lengths: Lengths = .init("1px 2%,");
    try testing.expectEqual(.px, (try lengths.next()).?.unit);
    try testing.expectEqual(2, (try lengths.next()).?.number);
    try testing.expectEqual(null, try lengths.next());
}

fn expectTransform(expected: [6]f64, bytes: []const u8) !void {
    errdefer print("{s}\n", .{bytes});
    const t = transform(bytes).?;
    for (expected, [_]f64{ t.a, t.b, t.c, t.d, t.e, t.f }) |want, found| {
        try testing.expectApproxEqAbs(want, found, 1e-12);
    }
}

test "transforms apply from right to left" {
    try expectTransform(.{ 1, 0, 0, 1, 0, 0 }, " ");
    try expectTransform(.{ 1, 2, 3, 4, 5, 6 }, "matrix(1 2,3 4 5 6)");
    try expectTransform(.{ 2, 0, 0, 3, 10, -2 }, "translate(10-2), scale (2,3,) ,");
    try expectTransform(.{ 2, 0, 0, 2, 6, 0 }, "scale(2)translate(3)");
    try expectTransform(.{ 0, 1, -1, 0, 10, 4 }, "rotate(90 3 7)");
    try expectTransform(.{ 0, 1, -1, 0, 0, 0 }, "rotate(90)");
    try expectTransform(.{ 1, 0, 1, 1, 0, 0 }, "skewX(45)");
    try expectTransform(.{ 1, 1, 0, 1, 0, 0 }, "skewY(45)");
    for ([_][]const u8{
        "scale()",
        "scale(1 2 3)",
        "rotate(1 2)",
        "matrix(1 2 3 4 5)",
        "matrix(1 2 3 4 5 6 7)",
        "skewX(1 2)",
        "scale(1",
        "Scale(1)",
        "scale(1),,",
        "scale(1,,2)",
        "scale(,1)",
        "translate(1px)",
        "none",
        "scale(1e300) scale(1e300)",
    }) |bad| {
        errdefer print("{s}\n", .{bad});
        try testing.expectEqual(null, transform(bad));
    }
}

test "an origin has an axis for each word" {
    const percent = struct {
        fn of(n: f64) Length {
            return .{ .number = n, .unit = .percent };
        }
    }.of;
    for ([_]struct { []const u8, ?Origin }{
        .{ "left", .{ .x = percent(0), .y = percent(50) } },
        .{ "bottom ", .{ .x = percent(50), .y = percent(100) } },
        .{ "5", .{ .x = .{ .number = 5 }, .y = percent(50) } },
        .{ "top right", .{ .x = percent(100), .y = percent(0) } },
        .{ "center left", .{ .x = percent(0), .y = percent(50) } },
        .{ "25%, top 3px", .{ .x = percent(25), .y = percent(0) } },
        .{ "1 2 3%", null },
        .{ "left right", null },
        .{ "top bottom", null },
        .{ "1 2 3 4", null },
        .{ "", null },
    }) |case| {
        errdefer print("{s}\n", .{case[0]});
        try testing.expectEqualDeep(case[1], transformOrigin(case[0]));
    }
}

test "view boxes, aspect ratios and paint orders" {
    try testing.expectEqualDeep(
        ViewBox{ .x = 0, .y = -1, .width = 2, .height = 3 },
        viewBox("0,-1 2 3"),
    );
    for ([_][]const u8{ "", "0 0 1", "0 0 0 1", "0 0 1 -1", "0 0 a 1" }) |bad|
        try testing.expectEqual(null, viewBox(bad));
    try testing.expectEqualDeep(AspectRatio{ .fit = .none }, aspectRatio("none slice"));
    try testing.expectEqualDeep(
        AspectRatio{ .x = .min, .y = .max, .fit = .slice },
        aspectRatio(" defer xMinYMax  slice "),
    );
    try testing.expectEqualDeep(AspectRatio{}, aspectRatio("xMidYMid"));
    for ([_][]const u8{ "", "xMidYmid", "xMidYMid crop", "xMid", "slice" }) |bad|
        try testing.expectEqual(null, aspectRatio(bad));
    for ([_]struct { []const u8, [3]Layer }{
        .{ "markers", .{ .markers, .fill, .stroke } },
        .{ "stroke markers", .{ .stroke, .markers, .fill } },
        .{ "stroke stroke", .{ .fill, .stroke, .markers } },
        .{ "stroke markers fill qwe", .{ .fill, .stroke, .markers } },
        .{ "normal", .{ .fill, .stroke, .markers } },
        .{ "", .{ .fill, .stroke, .markers } },
    }) |case| try testing.expectEqual(case[1], paintOrder(case[0]));
}

test "filter lists" {
    const red: ColorValue = .{ .color = .{ .r = 255, .g = 0, .b = 0 } };
    const zero: Length = .{ .number = 0 };
    for ([_]struct { []const u8, []const Filter, bool }{
        .{ "", &.{}, true },
        .{ " none ", &.{}, true },
        .{
            "url(#a) url('#b')blur() blur( 2mm )",
            &.{
                .{ .url = "a" },
                .{ .url = "b" },
                .{ .blur = zero },
                .{ .blur = .{ .number = 2, .unit = .mm } },
            },
            true,
        },
        .{
            "sepia() sepia(50%) invert(2) hue-rotate() hue-rotate(0) hue-rotate(0.5turn)",
            &.{
                .{ .sepia = 1 },
                .{ .sepia = 0.5 },
                .{ .invert = 2 },
                .{ .hue_rotate = 0 },
                .{ .hue_rotate = 0 },
                .{ .hue_rotate = 180 },
            },
            true,
        },
        .{
            "drop-shadow(red 1 2) drop-shadow(1 2 3 red) drop-shadow(currentColor 1 2 3)" ++
                "drop-shadow(1 2 -3)",
            &.{
                .{ .drop_shadow = .{
                    .color = red,
                    .x = .{ .number = 1 },
                    .y = .{ .number = 2 },
                    .deviation = zero,
                } },
                .{ .drop_shadow = .{
                    .color = red,
                    .x = .{ .number = 1 },
                    .y = .{ .number = 2 },
                    .deviation = .{ .number = 3 },
                } },
                .{ .drop_shadow = .{
                    .color = .current,
                    .x = .{ .number = 1 },
                    .y = .{ .number = 2 },
                    .deviation = .{ .number = 3 },
                } },
                .{ .drop_shadow = .{
                    .color = .current,
                    .x = .{ .number = 1 },
                    .y = .{ .number = 2 },
                    .deviation = zero,
                } },
            },
            true,
        },
        .{ "opacity(1) none x", &.{.{ .opacity = 1 }}, false },
        .{ "grayscale() hue-rotate(random) opacity(0.5)", &.{.{ .grayscale = 1 }}, false },
        .{ "hue-rotate(45)", &.{}, false },
        .{ "blur(-1)", &.{}, false },
        .{ "blur(5%)", &.{}, false },
        .{ "blur(1 2)", &.{}, false },
        .{ "contrast(-1)", &.{}, false },
        .{ "drop-shadow()", &.{}, false },
        .{ "drop-shadow(4)", &.{}, false },
        .{ "drop-shadow(red, 1, 2)", &.{}, false },
        .{ "drop-shadow(1% 2 3)", &.{}, false },
        .{ "drop-shadow(1 2 3 4)", &.{}, false },
        .{ "url()", &.{}, false },
        .{ "url", &.{}, false },
    }) |case| {
        errdefer print("{s}\n", .{case[0]});
        var it: Filters = .init(case[0]);
        for (case[1]) |want| try testing.expectEqualDeep(want, (try it.next()).?);
        if (case[2]) try testing.expectEqual(null, try it.next()) else {
            try testing.expectError(error.InvalidValue, it.next());
        }
    }
}

test "fuzz: values are finite and lists end" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var buffer: [128]u8 = undefined;
            const bytes = buffer[0..smith.slice(&buffer)];
            _ = paint(bytes);
            _ = color(bytes);
            _ = href(bytes);
            _ = url(bytes);
            _ = aspectRatio(bytes);
            _ = paintOrder(bytes);
            if (opacity(bytes)) |n| try testing.expect(n >= 0 and n <= 1);
            if (angle(bytes)) |n| try testing.expect(math.isFinite(n));
            if (transformOrigin(bytes)) |origin| {
                try testing.expect(math.isFinite(origin.x.number));
                try testing.expect(math.isFinite(origin.y.number));
            }
            if (viewBox(bytes)) |box| try testing.expect(box.width > 0 and box.height > 0);
            if (transform(bytes)) |t| {
                try testing.expect(math.isFinite(t.a) and math.isFinite(t.f));
            }
            if (number(bytes)) |found| {
                const text = mem.trim(u8, bytes, " \t\r\n");
                try testing.expectEqual(try std.fmt.parseFloat(f64, text), found);
            }
            inline for (.{ Numbers, Lengths, Filters }) |Values| {
                var it: Values = .init(bytes);
                var count: usize = 0;
                while (it.next() catch null) |_| count += 1;
                try testing.expect(count <= bytes.len);
            }
        }
    }.run, .{ .corpus = &.{
        "rotate(-12.5e1 3,4)translate(1)",      "url('#a') hsl(1turn 5% 5% / .5)",
        "drop-shadow(red 1px 2mm 3) sepia(5%)", "left 5%",
        "xMidYMax slice",                       "stroke markers",
    } });
}
