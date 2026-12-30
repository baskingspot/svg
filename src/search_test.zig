//! Seeded documents whose pixels are known in advance, and damaged copies of
//! them. The generator picks geometry first and then one of many spellings.
//! It paints the same geometry on its own: curves from their definition,
//! arcs from their center, coverage and blending in floating point. A stroke is
//! the union of what the nib sweeps, of joins and of caps, on a grid of points.

const std = @import("std");
const print = std.debug.print;
const Io = std.Io;
const math = std.math;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;

const Document = @import("Document.zig");

const walks = 200;
const campaign_walks = 20_000;
const side_max = 24;
const strips = 32;
/// Points per pixel in a strip, one bit each.
const Dots = u64;
const Point = @Vector(2, f64);

/// Column vectors, as in the specification: x' = ax + cy + e.
const Matrix = struct {
    m: [6]f64 = .{ 1, 0, 0, 1, 0, 0 },

    fn times(l: Matrix, r: Matrix) Matrix {
        const p = l.m;
        const q = r.m;
        return .{ .m = .{
            p[0] * q[0] + p[2] * q[1],        p[1] * q[0] + p[3] * q[1],
            p[0] * q[2] + p[2] * q[3],        p[1] * q[2] + p[3] * q[3],
            p[0] * q[4] + p[2] * q[5] + p[4], p[1] * q[4] + p[3] * q[5] + p[5],
        } };
    }

    fn area(l: Matrix) f64 {
        return l.m[0] * l.m[3] - l.m[1] * l.m[2];
    }

    /// Cramer's rule.
    fn undo(l: Matrix, p: Point) Point {
        const x = p[0] - l.m[4];
        const y = p[1] - l.m[5];
        return .{ (x * l.m[3] - y * l.m[2]) / l.area(), (l.m[0] * y - l.m[1] * x) / l.area() };
    }

    fn apply(l: Matrix, p: Point) Point {
        return .{ l.m[0] * p[0] + l.m[2] * p[1] + l.m[4], l.m[1] * p[0] + l.m[3] * p[1] + l.m[5] };
    }
};

const Style = struct {
    matrix: Matrix,
    color: u32,
    fill: Fill = .{ .rgb = 0 },
    fill_opacity: f64 = 1,
    even_odd: bool = false,
    clip_even_odd: bool = false,
    stroke: Fill = .none,
    stroke_opacity: f64 = 1,
    width: f64 = 1,
    cap: Cap = .butt,
    join: Join = .miter,
    miter_limit: f64 = 4,
    order: Order = .normal,
    dashes: [3]f64 = undefined,
    dash_count: usize = 0,
    dash_offset: f64 = 0,

    const Fill = union(enum) { rgb: u32, none, current, gradient: usize };
    const Cap = enum { butt, round, square };
    const Join = enum { miter, round, bevel };
    const Order = enum {
        normal,
        stroke,
        markers,
        @"fill stroke",
        @"stroke markers",
        @"markers stroke",
    };

    fn paint(style: *const Style, source: Fill) ?u32 {
        return switch (source) {
            .none, .gradient => null,
            .rgb => |rgb| 0xff000000 | rgb,
            .current => style.color,
        };
    }
};

/// Where its numbers are fractions of the shape's box, or in the shape's units.
const Gradient = struct {
    radial: bool,
    in_box: bool,
    matrix: Matrix = .{},
    spread: Spread = .pad,
    /// From p to q, or a circle at p by r that shrinks toward q.
    p: Point,
    q: Point,
    r: f64 = 0,
    stops: [4]Stop = undefined,
    stop_count: usize = 0,

    const Spread = enum { pad, reflect, repeat };
    const Stop = struct { offset: f64, color: [4]f64 };

    /// Where a point lies between the start and the end.
    fn position(self: *const Gradient, x: Point) f64 {
        if (!self.radial) {
            const along = self.q - self.p;
            return @reduce(.Add, (x - self.p) * along) / @reduce(.Add, along * along);
        }
        // Every circle lies inside the next one. Close in on the first that reaches the point.
        var low: f64 = 0;
        var high: f64 = 1;
        while (!self.reaches(x, high)) high *= 2;
        for (0..60) |_| {
            const middle = (low + high) / 2;
            if (self.reaches(x, middle)) high = middle else low = middle;
        }
        return high;
    }

    fn reaches(self: *const Gradient, x: Point, t: f64) bool {
        const d = x - self.q - (self.p - self.q) * @as(Point, @splat(t));
        return math.hypot(d[0], d[1]) <= t * self.r;
    }

    /// Straight color and alpha from 0 to 255 and to 1.
    fn color(self: *const Gradient, at: f64) [4]f64 {
        var t = at;
        switch (self.spread) {
            .pad => {},
            .repeat => t = @mod(t, 1),
            .reflect => {
                t = @mod(t, 2);
                if (t > 1) t = 2 - t;
            },
        }
        const stops = self.stops[0..self.stop_count];
        if (t < stops[0].offset) return stops[0].color;
        var i = stops.len - 1;
        while (stops[i].offset > t) i -= 1;
        if (i == stops.len - 1) return stops[i].color;
        const part = (t - stops[i].offset) / (stops[i + 1].offset - stops[i].offset);
        var result: [4]f64 = undefined;
        for (&result, stops[i].color, stops[i + 1].color) |*c, a, b|
            c.* = a * (1 - part) + b * part;
        return result;
    }
};

/// How the path arrives at a point and leaves it, where that differs from the
/// chords next to it. Only a curve is smooth, and never turns by a join.
const Bend = struct { in: ?Point = null, out: ?Point = null, smooth: bool = false };

const Case = struct {
    random: std.Random,
    writer: Io.Writer,
    text: [32 * 1024]u8 = undefined,
    width: usize,
    height: usize,
    current_color: u32,
    /// Premultiplied BGRA from 0 to 255, and how far a pixel may be off.
    pixels: [side_max * side_max][4]f64 = @splat(@splat(0)),
    tolerances: [side_max * side_max]f64 = @splat(0.51),
    clips: usize = 0,
    shapes: usize = 0,
    gradients: [3]Gradient = undefined,
    gradient_count: usize = 0,
    /// Names what a reference before it draws.
    references: usize = 0,
    id: ?usize = null,
    // Of the shape being written, in user space.
    contours: [16]struct { start: usize, len: usize, closed: bool = false } = undefined,
    contour_count: usize = 0,
    points: [4096]Point = undefined,
    bends: [4096]Bend = undefined,
    point_count: usize = 0,
    curved: bool = false,
    arrival: ?Point = null,
    crossings: [4096]Crossing = undefined,
    // Of the stroke being painted: its ink, and what it reaches within slack.
    ink: [side_max * strips][side_max]Dots = undefined,
    reach: [side_max * strips][side_max]Dots = undefined,
    /// Where a trace of length decides what is there.
    doubtful: [side_max * side_max]bool = undefined,
    stroke_matrix: Matrix = undefined,
    // Of the list being written.
    quiet: bool = true,
    dotted: bool = false,

    fn init(self: *Case, random: std.Random) !void {
        self.* = .{
            .random = random,
            .writer = undefined,
            .width = random.intRangeAtMost(usize, 1, side_max),
            .height = random.intRangeAtMost(usize, 1, side_max),
            .current_color = random.int(u32),
        };
        if (random.boolean()) self.height = self.width;
        self.writer = .fixed(&self.text);
        try self.document();
    }

    fn one(self: *Case, options: []const []const u8) []const u8 {
        return options[self.random.uintLessThan(usize, options.len)];
    }

    fn chance(self: *Case, out_of: usize) bool {
        return self.random.uintLessThan(usize, out_of) == 0;
    }

    /// A short decimal, as artwork has them.
    fn short(self: *Case, low: f64, high: f64) f64 {
        const steps: f64 = if (self.random.boolean()) 1 else 100;
        return @round((low + (high - low) * self.random.float(f64)) * steps) / steps;
    }

    // Curves too small to see end in any direction, and a stroke would show it.
    fn visibleLength(self: *Case, high: f64) f64 {
        const length = self.short(0, high);
        return if (length < 0.3) 0 else length;
    }

    fn print(self: *Case, comptime format: []const u8, args: anytype) !void {
        try self.writer.print(format, args);
    }

    // Numbers, with every separator the grammar lets us drop dropped at times.

    fn listStart(self: *Case) !void {
        self.quiet = true;
        try self.print("{s}", .{self.one(&.{ "", "", " ", "\n\t" })});
    }

    fn number(self: *Case, value: f64) !void {
        var buffer: [512]u8 = undefined;
        var text = try mem.print(&buffer, "{d}", .{value});
        if (text.len < 12 and value != 0 and self.chance(8)) {
            text = try mem.print(&buffer, "{e}", .{value});
        } else {
            const negative = text[0] == '-';
            if (mem.startsWith(
                u8,
                text[@intFromBool(negative)..],
                "0.",
            ) and self.random.boolean()) {
                text = text[1..];
                if (negative) text[0] = '-';
            }
        }
        const signed = text[0] == '-';
        const plus = !signed and self.chance(8);
        const joins = self.quiet or signed or plus or (text[0] == '.' and self.dotted);
        if (!joins or self.random.boolean()) {
            const gaps: []const []const u8 = if (self.quiet) &.{
                "",
                " ",
            } else &.{ " ", ",", " , ", "\n", ", " };
            try self.print("{s}", .{self.one(gaps)});
        }
        try self.print("{s}{s}", .{ if (plus) "+" else "", text });
        self.quiet = false;
        self.dotted = mem.findAny(u8, text, ".e") != null;
    }

    fn pair(self: *Case, p: Point) !void {
        try self.number(p[0]);
        try self.number(p[1]);
    }

    // Attributes and inheritance.

    fn attribute(self: *Case, name: []const u8, value: f64) !void {
        try self.print(" {s}='", .{name});
        try self.listStart();
        try self.number(value);
        try self.print("{s}'", .{self.one(&.{ "", "", "px", " " })});
    }

    fn transform(self: *Case) !Matrix {
        return self.transformAs("transform");
    }

    fn transformAs(self: *Case, name: []const u8) !Matrix {
        const Kind = enum { translate, scale, rotate, pivot, skew_x, skew_y, matrix };
        var result: Matrix = .{};
        try self.print(" {s}='", .{name});
        for (0..self.random.intRangeAtMost(usize, 1, 3)) |i| {
            if (i != 0) try self.print("{s}", .{self.one(&.{ "", " ", ",", " , ", "\n" })});
            const kind = self.random.enumValue(Kind);
            const function = switch (kind) {
                .pivot => "rotate",
                .skew_x => "skewX",
                .skew_y => "skewY",
                else => |plain| @tagName(plain),
            };
            try self.print("{s}{s}(", .{ function, self.one(&.{ "", "", " " }) });
            try self.listStart();
            const step = switch (kind) {
                .translate => try self.translate(),
                .scale => try self.scale(),
                .rotate, .pivot => try self.rotate(kind == .pivot),
                .skew_x, .skew_y => try self.skew(kind == .skew_x),
                .matrix => blk: {
                    var step: Matrix = undefined;
                    for (&step.m, 0..) |*v, at| {
                        v.* = if (at < 4) self.short(-1, 1) else self.short(-5, 5);
                        try self.number(v.*);
                    }
                    break :blk step;
                },
            };
            result = result.times(step);
            try self.print("{s})", .{self.one(&.{ "", "", " " })});
        }
        try self.print("'", .{});
        return result;
    }

    fn translate(self: *Case) !Matrix {
        const x = self.short(-8, 8);
        try self.number(x);
        if (self.chance(3)) return .{ .m = .{ 1, 0, 0, 1, x, 0 } };
        const y = self.short(-8, 8);
        try self.number(y);
        return .{ .m = .{ 1, 0, 0, 1, x, y } };
    }

    fn scale(self: *Case) !Matrix {
        const x = self.short(-2, 2);
        try self.number(x);
        if (self.chance(3)) return .{ .m = .{ x, 0, 0, x, 0, 0 } };
        const y = self.short(-2, 2);
        try self.number(y);
        return .{ .m = .{ x, 0, 0, y, 0, 0 } };
    }

    fn rotate(self: *Case, around: bool) !Matrix {
        const degrees = if (self.random.boolean()) self.short(
            -400,
            400,
        ) else 90 * self.short(-4, 4);
        const s = @sin(degrees * math.pi / 180.0);
        const c = @cos(degrees * math.pi / 180.0);
        const spin: Matrix = .{ .m = .{ c, s, -s, c, 0, 0 } };
        try self.number(degrees);
        if (!around) return spin;
        const x = self.short(-9, 9);
        const y = self.short(-9, 9);
        try self.pair(.{ x, y });
        const to: Matrix = .{ .m = .{ 1, 0, 0, 1, x, y } };
        return to.times(spin).times(.{ .m = .{ 1, 0, 0, 1, -x, -y } });
    }

    fn skew(self: *Case, along_x: bool) !Matrix {
        const degrees = self.short(-60, 60);
        const slope = @tan(degrees * math.pi / 180.0);
        try self.number(degrees);
        return .{ .m = if (along_x) .{ 1, 0, slope, 1, 0, 0 } else .{ 1, slope, 0, 1, 0, 0 } };
    }

    /// Write some properties, as attributes, as CSS, or in both places with
    /// CSS on top. Return the opacity, which does not inherit. That is 0 for a
    /// hidden element, as it draws nothing either.
    fn paint(self: *Case, style: *Style, may_hide: bool) !f64 {
        var opacity: f64 = 1;
        var hidden_element = false;
        var css: [512]u8 = undefined;
        var list: Io.Writer = .fixed(&css);
        const Property = enum {
            fill,
            color,
            @"fill-opacity",
            @"fill-rule",
            @"clip-rule",
            stroke,
            @"stroke-width",
            @"stroke-linecap",
            @"stroke-linejoin",
            @"stroke-miterlimit",
            @"stroke-opacity",
            @"stroke-dasharray",
            @"stroke-dashoffset",
            @"paint-order",
            opacity,
            display,
        };
        for (std.enums.values(Property)) |property| {
            if (!self.chance(3)) continue;
            if (property == .display and !may_hide) continue;
            var buffer: [64]u8 = undefined;
            const value = try self.propertyValue(&buffer, property == .color, @tagName(property));
            const styled = self.chance(3);
            if (styled) try list.print("{s}{t}{s}:{s}{s}{s}", .{
                self.one(&.{ "", " " }),
                property,
                self.one(&.{ "", " " }),
                self.one(&.{ "", " " }),
                value.text,
                self.one(&.{ ";", " ; ", ";;" }),
            });
            if (!styled) try self.print(" {t}='{s}'", .{ property, value.text });
            if (styled and self.chance(3)) {
                var other: [64]u8 = undefined;
                const hidden = try self.propertyValue(
                    &other,
                    property == .color,
                    @tagName(property),
                );
                try self.print(" {t}='{s}'", .{ property, hidden.text });
            }
            switch (property) {
                .fill => style.fill = value.fill,
                .color => style.color = 0xff000000 | value.fill.rgb,
                .@"fill-opacity" => style.fill_opacity = value.number,
                .@"fill-rule" => style.even_odd = value.even_odd,
                .@"clip-rule" => style.clip_even_odd = value.even_odd,
                .stroke => style.stroke = value.fill,
                .@"stroke-width" => style.width = value.number,
                .@"stroke-linecap" => style.cap = value.cap,
                .@"stroke-linejoin" => style.join = value.join,
                .@"stroke-miterlimit" => style.miter_limit = value.number,
                .@"stroke-opacity" => style.stroke_opacity = value.number,
                .@"stroke-dasharray" => {
                    style.dashes = value.dashes;
                    style.dash_count = value.dash_count;
                },
                .@"stroke-dashoffset" => style.dash_offset = value.number,
                .@"paint-order" => style.order = value.order,
                .opacity => opacity = value.number,
                .display => hidden_element = mem.eql(u8, value.text, "none"),
            }
        }
        if (self.chance(8)) try self.print("{s}", .{self.one(&.{
            " stroke-linestyle='2'",   " data-name='#fff'",     " aria-hidden='true'",
            " inkscape:label='x > y'", " xml:space='preserve'", " role='img'",
        })});
        if (list.end != 0) try self.print(" style='{s}'", .{list.buffered()});
        return if (hidden_element) 0 else opacity;
    }

    const Value = struct {
        text: []const u8 = "",
        fill: Style.Fill = .none,
        number: f64 = 0,
        even_odd: bool = false,
        cap: Style.Cap = .butt,
        join: Style.Join = .miter,
        order: Style.Order = .normal,
        dashes: [3]f64 = undefined,
        dash_count: usize = 0,
    };

    fn propertyValue(self: *Case, buffer: []u8, plain: bool, name: []const u8) !Value {
        if (mem.eql(u8, name, "display"))
            return .{ .text = self.one(&.{
                "none",
                "block",
                "inline",
                "inline",
                "inline",
                "inline",
            }) };
        if (mem.endsWith(u8, name, "opacity")) {
            const n = self.short(0, 1);
            return .{ .number = n, .text = try mem.print(buffer, "{d}", .{n}) };
        }
        if (mem.endsWith(u8, name, "width")) {
            const n = self.short(0, if (self.random.boolean()) 2 else 9);
            const suffix = self.one(&.{ "", "", "px" });
            return .{ .number = n, .text = try mem.print(buffer, "{d}{s}", .{ n, suffix }) };
        }
        if (mem.endsWith(u8, name, "limit")) {
            const n = self.short(1, 6);
            return .{ .number = n, .text = try mem.print(buffer, "{d}", .{n}) };
        }
        if (mem.endsWith(u8, name, "offset")) {
            // Off the round numbers, so no dash ends right at a corner.
            const n = self.short(-9, 30) + 0.0137;
            return .{
                .number = n,
                .text = try mem.print(buffer, "{d}{s}", .{ n, self.one(&.{ "", "px" }) }),
            };
        }
        if (mem.endsWith(u8, name, "dasharray")) {
            var value: Value = .{ .dash_count = self.random.uintAtMost(usize, 3) };
            var text: Io.Writer = .fixed(buffer);
            for (value.dashes[0..value.dash_count], 0..) |*length, i| {
                length.* = self.short(0, 7);
                if (i == 0) length.* += 0.3171;
                if (i != 0) try text.writeAll(self.one(&.{ " ", ",", " , " }));
                try text.print("{d}", .{length.*});
            }
            if (value.dash_count == 0) try text.writeAll("none");
            value.text = text.buffered();
            return value;
        }
        if (mem.endsWith(u8, name, "cap")) {
            const cap = self.random.enumValue(Style.Cap);
            return .{ .cap = cap, .text = @tagName(cap) };
        }
        if (mem.endsWith(u8, name, "join")) {
            const join = self.random.enumValue(Style.Join);
            return .{ .join = join, .text = @tagName(join) };
        }
        if (mem.endsWith(u8, name, "order")) {
            const order = self.random.enumValue(Style.Order);
            return .{ .order = order, .text = @tagName(order) };
        }
        if (mem.endsWith(u8, name, "rule")) {
            const even_odd = self.random.boolean();
            return .{ .even_odd = even_odd, .text = if (even_odd) "evenodd" else "nonzero" };
        }
        if (!plain and self.gradient_count != 0 and self.chance(3)) {
            const index = self.random.uintLessThan(usize, self.gradient_count);
            const quote = self.one(&.{ "", "", "\"", " " });
            const text = try mem.print(buffer, "url({s}#g{d}{s})", .{ quote, index, quote });
            return .{ .fill = .{ .gradient = index }, .text = text };
        }
        switch (self.random.uintLessThan(u8, if (plain) 4 else 6)) {
            0 => return .{ .fill = .{ .rgb = 0 }, .text = "black" },
            1 => return .{ .fill = .{ .rgb = 0xffffff }, .text = "white" },
            2 => {
                const rgb = self.random.int(u24);
                return .{
                    .fill = .{ .rgb = rgb },
                    .text = try mem.print(buffer, "#{x:0>6}", .{rgb}),
                };
            },
            3 => {
                const d = self.random.int(u12);
                const rgb = @as(
                    u32,
                    d >> 8,
                ) * 0x110000 + @as(u32, d >> 4 & 15) * 0x1100 + @as(u32, d & 15) * 0x11;
                return .{
                    .fill = .{ .rgb = rgb },
                    .text = try mem.print(buffer, "#{X:0>3}", .{d}),
                };
            },
            4 => return .{ .fill = .none, .text = "none" },
            else => return .{
                .fill = .current,
                .text = self.one(&.{ "currentColor", "currentcolor" }),
            },
        }
    }

    // Gradients. Each may take attributes and stops from a second element.

    fn gradient(self: *Case, index: usize) !Gradient {
        var g: Gradient = .{
            .radial = self.random.boolean(),
            .in_box = self.random.boolean(),
            .p = undefined,
            .q = undefined,
        };
        const Place = enum { neither, own, other, both };
        const Key = enum { x1, y1, x2, y2, cx, cy, r, fx, fy, units, spread, transform, stops };
        var places: std.EnumArray(Key, Place) = undefined;
        for (&places.values) |*place| place.* = self.random.enumValue(Place);
        if (g.in_box and self.random.boolean()) places.set(
            .units,
            .neither,
        ) else if (places.get(.units) == .neither)
            places.set(.units, .own);
        if (places.get(.stops) == .neither) places.set(.stops, .other);
        if (places.get(.spread) != .neither) g.spread = self.random.enumValue(Gradient.Spread);
        var numbers: std.EnumArray(Key, f64) = .initFill(0);
        const high: f64 = if (g.in_box) 1 else 20;
        // Positions do not pass between a linear and a radial one.
        const mixed = self.chance(4);
        if (mixed) for (places.values[0..9]) |*place| {
            if (place.* == .other) place.* = .own;
        };
        // Without a value in the shape's units only 0 is sure.
        const defaults = [_]struct { Key, f64 }{
            .{ .x1, 0 },
            .{ .y1, 0 },
            .{ .x2, 1 },
            .{ .y2, 0 },
            .{ .cx, 0.5 },
            .{ .cy, 0.5 },
            .{ .r, 0.5 },
        };
        for (defaults) |entry| {
            const key, const default = entry;
            if (places.get(key) == .neither and !g.in_box and default != 0) places.set(key, .own);
            const given = places.get(key) != .neither;
            numbers.set(
                key,
                if (given) self.short(if (key == .r) high / 4 else 0, high) else default,
            );
            if (key == .r and numbers.get(.r) == 0) numbers.set(.r, 1);
        }
        if (g.radial) {
            g.r = numbers.get(.r);
            g.p = .{ numbers.get(.cx), numbers.get(.cy) };
            g.q = g.p;
            for ([_]Key{ .fx, .fy }, [_]f64{ g.p[0], g.p[1] }) |key, center| {
                const from = math.clamp(self.short(-0.6, 0.6), -0.6, 0.6) * g.r;
                numbers.set(key, if (places.get(key) == .neither) center else center + from);
            }
            g.q = .{ numbers.get(.fx), numbers.get(.fy) };
        } else {
            g.p = .{ numbers.get(.x1), numbers.get(.y1) };
            g.q = .{ numbers.get(.x2), numbers.get(.y2) };
            if (@reduce(.And, g.p == g.q)) {
                numbers.set(.x2, g.p[0] + 0.5);
                if (places.get(.x2) == .neither) places.set(.x2, .own);
                g.q[0] = numbers.get(.x2);
            }
        }
        const own = [_]Place{ .own, .both };
        const other = [_]Place{ .other, .both };
        const swapped = self.random.boolean();
        for ([_]bool{ swapped, !swapped }) |is_own| {
            const name = if (g.radial == (is_own or !mixed)) "radial" else "linear";
            try self.print("<{s}Gradient id='{s}{d}'", .{ name, if (is_own) "g" else "h", index });
            if (is_own) try self.print(
                " {s}='#h{d}'",
                .{ self.one(&.{ "href", "xlink:href" }), index },
            );
            for (std.enums.values(Key)) |key| {
                const wanted: []const Place = if (is_own) &own else &other;
                if (mem.findScalar(Place, wanted, places.get(key)) == null) continue;
                // What the first element says hides this.
                const hidden = !is_own and places.get(key) == .both;
                try self.gradientAttribute(&g, @tagName(key), numbers.get(key), hidden);
            }
            const stops = places.get(.stops);
            if (stops == .both or stops == @as(Place, if (is_own) .own else .other)) {
                try self.print(">", .{});
                try self.writeStops(&g, stops == .both and !is_own);
                try self.print("</{s}Gradient>", .{name});
            } else try self.print("/>", .{});
        }
        return g;
    }

    fn gradientAttribute(
        self: *Case,
        g: *Gradient,
        key: []const u8,
        given: f64,
        hidden: bool,
    ) !void {
        if (mem.eql(u8, key, "stops")) return;
        if (mem.eql(u8, key, "transform")) {
            const matrix = try self.transformAs("gradientTransform");
            if (!hidden) g.matrix = matrix;
        } else if (mem.eql(u8, key, "units")) {
            const in_box = g.in_box != hidden;
            try self.print(
                " gradientUnits='{s}'",
                .{if (in_box) "objectBoundingBox" else "userSpaceOnUse"},
            );
        } else if (mem.eql(u8, key, "spread")) {
            const spread = if (hidden) self.random.enumValue(Gradient.Spread) else g.spread;
            try self.print(" spreadMethod='{t}'", .{spread});
        } else if (g.in_box and self.random.boolean()) {
            try self.print(" {s}='{d}%'", .{ key, 100 * (if (hidden) 0.3 else given) });
        } else try self.print(" {s}='{d}'", .{ key, if (hidden) 7 else given });
    }

    fn writeStops(self: *Case, g: *Gradient, hidden: bool) !void {
        const count = self.random.intRangeAtMost(usize, 1, g.stops.len);
        if (!hidden) g.stop_count = count;
        var least: f64 = 0;
        for (0..count) |i| {
            var buffer: [64]u8 = undefined;
            const rgb = (try self.propertyValue(&buffer, true, "color"));
            const opacity = if (self.random.boolean()) 1 else self.short(0, 1);
            const offset = self.short(-0.2, 1.2);
            if (self.random.boolean()) {
                const text = "<stop offset='{d}' stop-color='{s}' stop-opacity='{d}'/>";
                try self.print(text, .{ offset, rgb.text, opacity });
            } else {
                const text = "<stop style='stop-opacity:{d};stop-color:currentColor' " ++
                    "color='{s}' offset='{d}%'></stop>";
                try self.print(text, .{ opacity, rgb.text, offset * 100 });
            }
            if (hidden) continue;
            // An offset may not lie before the previous one.
            least = @max(least, @min(1, offset));
            g.stops[i] = .{ .offset = least, .color = channels(rgb.fill.rgb) };
            g.stops[i].color[3] = opacity;
        }
    }

    // Structure.

    fn document(self: *Case) !void {
        try self.print(
            "{s}",
            .{self.one(&.{ "", "<?xml version='1.0' encoding='UTF-8'?>\n", "\xef\xbb\xbf" })},
        );
        try self.print("<svg{s} xmlns:xlink='http://www.w3.org/1999/xlink' xmlns:inkscape='a'", .{
            self.one(&.{ "", " xmlns='http://www.w3.org/2000/svg'" }),
        });
        const w: f64 = @floatFromInt(self.width);
        const h: f64 = @floatFromInt(self.height);
        var box: [4]f64 = .{ 0, 0, self.short(4, 40), self.short(4, 40) };
        if (self.chance(3)) box[2..4].* = .{ w, h };
        // Centered, and as large as fits, but without a gap of less than a pixel.
        var s: Point = @splat(@min(w / box[2], h / box[3]));
        const gap = Point{ w, h } - s * Point{ box[2], box[3] };
        // Rounding decides about a gap of one pixel, so there is none.
        if (@abs(@reduce(.Max, gap) - 1) < 1e-3) box[2..4].* = .{ w, h };
        if (@reduce(.Max, gap) < 1.001) s = .{ w / box[2], h / box[3] };
        const view = self.chance(4);
        if (view) {
            try self.print(" width='{d}px' height='{d}'", .{ box[2], box[3] });
        } else {
            box[0..2].* = .{ self.short(-9, 9), self.short(-9, 9) };
            // The box also gives the height.
            if (self.random.boolean()) try self.print(" width='7em'", .{});
            try self.print(" viewBox='", .{});
            try self.listStart();
            for (box) |v| try self.number(v);
            try self.print("'", .{});
        }
        var style: Style = .{ .color = self.current_color, .matrix = .{ .m = .{
            s[0],                                 0,
            0,                                    s[1],
            w / 2 - s[0] * (box[0] + box[2] / 2), h / 2 - s[1] * (box[1] + box[3] / 2),
        } } };
        // Shapes may come before the gradients they name.
        var buffer: [8192]u8 = undefined;
        const writer = self.writer;
        self.writer = .fixed(&buffer);
        if (self.random.boolean()) for (&self.gradients, 0..) |*g, i| {
            g.* = try self.gradient(i);
            self.gradient_count += 1;
        };
        const definitions = self.writer.buffered();
        self.writer = writer;
        const opacity = try self.paint(&style, true);
        const below = self.beginLayer(opacity, null);
        defer self.endLayer(&below, opacity);
        try self.print(">", .{});
        const first = self.random.boolean();
        if (first) try self.print("{s}", .{definitions});
        try self.children(style, 0);
        if (!first) try self.print("{s}", .{definitions});
        try self.print("</svg>{s}", .{self.one(&.{ "", "\n", "<!-- end -->" })});
    }

    fn children(self: *Case, parent: Style, depth: usize) !void {
        for (0..self.random.intRangeAtMost(usize, 1, 3)) |_| {
            try self.print("{s}", .{self.one(&.{ "", "\n  ", "<!-- <g> -->" })});
            var style = parent;
            if (depth < 3 and self.chance(3)) {
                try self.print("<g", .{});
                try self.identify();
                const opacity = try self.paint(&style, true);
                if (self.random.boolean()) style.matrix = style.matrix.times(try self.transform());
                try self.print(">", .{});
                const below = self.beginLayer(opacity, null);
                try self.children(style, depth + 1);
                self.endLayer(&below, opacity);
                try self.print("</g>", .{});
            } else if (depth < 3 and self.chance(6)) {
                try self.reuse(style, depth);
            } else if (depth < 3 and self.chance(6)) {
                try self.clipped(style, depth);
            } else if (self.shapes < 8) try self.shape(style);
        }
    }

    /// What a clip path lets through, from 0 to 1, and how far off that may be.
    const Visible = struct {
        part: [side_max * side_max]f64,
        slack: [side_max * side_max]f64 = @splat(0),
    };

    // A clip path and a group that uses it. The clip path has the group's
    // units but inherits what holds where it stands, which is the same here.
    fn clipped(self: *Case, parent: Style, depth: usize) anyerror!void {
        self.clips += 1;
        const id = self.clips;
        const start = self.writer.end;
        try self.print("<clipPath id='c{d}'", .{id});
        var style = parent;
        if (self.random.boolean()) style.matrix = style.matrix.times(try self.transform());
        _ = try self.paint(&style, true);
        try self.print(">", .{});
        var inside: Visible = .{ .part = @splat(0) };
        for (0..self.random.uintAtMost(usize, 2)) |_| try self.clipShape(style, &inside);
        try self.print("{s}</clipPath>", .{self.one(&.{ "", "<title>a</title>" })});
        const middle = self.writer.end;
        try self.print("<g", .{});
        style = parent;
        const opacity = try self.paint(&style, true);
        try self.print(" clip-path='url(#c{d})'>", .{id});
        const below = self.beginLayer(opacity, inside);
        try self.children(style, depth + 1);
        self.endLayer(&below, opacity);
        try self.print("</g>", .{});
        if (self.random.boolean()) mem.rotate(
            u8,
            self.text[start..self.writer.end],
            middle - start,
        );
    }

    fn clipShape(self: *Case, parent: Style, inside: *Visible) !void {
        const kind = try self.open();
        var style = parent;
        if (self.chance(3)) style.matrix = style.matrix.times(try self.transform());
        _ = try self.paint(&style, false);
        try self.draw(kind);
        if (kind == .line) return;
        style.even_odd = style.clip_even_odd;
        for (0..self.height) |y| {
            const coverage = self.coverRow(style, y);
            for (coverage[0..self.width], y * self.width..) |covered, i| {
                inside.part[i] = 1 - (1 - inside.part[i]) * (1 - covered / strips);
                inside.slack[i] += 1 + self.edgeSlack(covered);
            }
        }
    }

    // A reference and its element, in either order. The element draws nothing
    // by itself, so paint it with what it gets from the reference.
    fn reuse(self: *Case, parent: Style, depth: usize) anyerror!void {
        var style = parent;
        const start = self.writer.end;
        self.references += 1;
        const id = self.references;
        try self.print(
            "<use {s}='#r{d}'",
            .{ self.one(&.{ "href", "xlink:href", "xlink:href='#no' href" }), id },
        );
        const opacity = try self.paint(&style, true);
        const below = self.beginLayer(opacity, null);
        defer self.endLayer(&below, opacity);
        if (self.random.boolean()) style.matrix = style.matrix.times(try self.transform());
        const at = self.position();
        if (self.random.boolean()) {
            try self.attribute("x", at[0]);
            style.matrix = style.matrix.times(.{ .m = .{ 1, 0, 0, 1, at[0], 0 } });
        }
        if (self.random.boolean()) {
            try self.attribute("y", at[1]);
            style.matrix = style.matrix.times(.{ .m = .{ 1, 0, 0, 1, 0, at[1] } });
        }
        try self.print("{s}", .{self.one(&.{ "/>", "></use>", "><title>a</title></use>" })});
        const middle = self.writer.end;
        try self.print("<defs>", .{});
        self.id = id;
        if (self.random.boolean()) {
            try self.shape(style);
        } else {
            try self.print("<g", .{});
            try self.identify();
            const inner = try self.paint(&style, false);
            const outside = self.beginLayer(inner, null);
            try self.print(">", .{});
            try self.children(style, depth + 1);
            try self.print("</g>", .{});
            self.endLayer(&outside, inner);
        }
        try self.print("</defs>", .{});
        if (self.random.boolean()) mem.rotate(
            u8,
            self.text[start..self.writer.end],
            middle - start,
        );
    }

    fn identify(self: *Case) !void {
        const id = self.id orelse return;
        self.id = null;
        try self.print(" id='r{d}'", .{id});
    }

    const ShapeKind = enum { rect, circle, ellipse, line, polygon, polyline, path };

    fn open(self: *Case) !ShapeKind {
        self.shapes += 1;
        self.contour_count = 0;
        self.point_count = 0;
        self.curved = false;
        const kind = if (self.random.boolean()) .path else self.random.enumValue(ShapeKind);
        try self.print("<{t}", .{kind});
        return kind;
    }

    fn draw(self: *Case, kind: ShapeKind) !void {
        switch (kind) {
            .rect => try self.rect(),
            .circle, .ellipse => try self.ellipse(kind == .circle),
            .line => try self.straight(),
            .polygon, .polyline => try self.polygon(kind == .polygon),
            .path => try self.path(),
        }
        try self.print(
            "{s}",
            .{if (self.random.boolean()) "/>" else try self.closing(@tagName(kind))},
        );
    }

    fn shape(self: *Case, parent: Style) !void {
        const kind = try self.open();
        // We refuse references to hidden elements.
        const may_hide = self.id == null;
        try self.identify();
        var style = parent;
        if (self.chance(3)) style.matrix = style.matrix.times(try self.transform());
        var opacity = try self.paint(&style, may_hide);
        try self.draw(kind);
        if (style.fill == .none or style.stroke == .none) {
            style.fill_opacity *= opacity;
            style.stroke_opacity *= opacity;
            opacity = 1;
        }
        const stroke_first = switch (style.order) {
            .normal, .markers, .@"fill stroke" => false,
            .stroke, .@"stroke markers", .@"markers stroke" => true,
        };
        const below = self.beginLayer(opacity, null);
        if (stroke_first) self.stroke(style);
        if (kind != .line) self.fill(style);
        if (!stroke_first) self.stroke(style);
        self.endLayer(&below, opacity);
    }

    /// What an element paints counts as one picture until its opacity and clip
    /// path apply.
    const Layer = struct {
        pixels: [side_max * side_max][4]f64,
        tolerances: [side_max * side_max]f64,
        clip: ?Visible,
    };

    fn beginLayer(self: *Case, opacity: f64, clip: ?Visible) ?Layer {
        if (opacity == 1 and clip == null) return null;
        defer self.pixels = @splat(@splat(0));
        defer self.tolerances = @splat(0);
        return .{ .pixels = self.pixels, .tolerances = self.tolerances, .clip = clip };
    }

    fn endLayer(self: *Case, layer: *const ?Layer, opacity: f64) void {
        const below = if (layer.*) |*below| below else return;
        for (&self.pixels, below.pixels, 0..) |*pixel, under, i| {
            const tolerance = &self.tolerances[i];
            const part = opacity * if (below.clip) |*clip| clip.part[i] else 1;
            const unsure = if (below.clip) |*clip| clip.slack[i] else 0;
            const rest = 1 - pixel[3] / 255 * part;
            for (pixel, under) |*channel, value| channel.* = channel.* * part + value * rest;
            // An error in alpha also counts for what is below.
            const own = tolerance.* * part + unsure * opacity;
            tolerance.* = below.tolerances[i] + (if (under[3] == 0) own else own * 2) + 1;
        }
    }

    fn closing(self: *Case, name: []const u8) ![]const u8 {
        try self.print("></{s}", .{name});
        return ">";
    }

    fn begin(self: *Case) void {
        self.contours[self.contour_count] = .{ .start = self.point_count, .len = 0 };
        self.contour_count += 1;
    }

    fn add(self: *Case, p: Point) void {
        self.points[self.point_count] = p;
        self.bends[self.point_count] = .{};
        self.point_count += 1;
        self.contours[self.contour_count - 1].len += 1;
    }

    fn rect(self: *Case) !void {
        const at: Point = .{ self.short(-4, 20), self.short(-4, 20) };
        const size: Point = .{ self.visibleLength(20), self.visibleLength(20) };
        if (at[0] != 0 or self.random.boolean()) try self.attribute("x", at[0]);
        if (at[1] != 0 or self.random.boolean()) try self.attribute("y", at[1]);
        try self.attribute("width", size[0]);
        try self.attribute("height", size[1]);
        const radii: Point = .{ self.visibleLength(12), self.visibleLength(12) };
        const given = self.random.int(u2);
        if (given & 1 != 0) try self.attribute("rx", radii[0]);
        if (given & 2 != 0) try self.attribute("ry", radii[1]);
        const wanted: Point = switch (given) {
            0 => .{ 0, 0 },
            1 => @splat(radii[0]),
            2 => @splat(radii[1]),
            3 => radii,
        };
        if (size[0] == 0 or size[1] == 0) return;
        const r = @min(wanted, size / @as(Point, @splat(2)));
        self.curved = r[0] != 0 and r[1] != 0;
        self.begin();
        defer self.contours[0].closed = true;
        // Dashes start at the left end of the upper side.
        self.add(if (self.curved) at + Point{ r[0], 0 } else at);
        for ([_]usize{ 3, 0, 1, 2 }) |i| {
            // Clockwise from the upper right corner. The angle starts at the lower one.
            const right = i == 0 or i == 3;
            const lower = i < 2;
            const center: Point = .{
                if (right) at[0] + size[0] - r[0] else at[0] + r[0],
                if (lower) at[1] + size[1] - r[1] else at[1] + r[1],
            };
            if (self.curved) {
                self.turn(center, r, 0, @as(f64, @floatFromInt(i)) * math.pi / 2.0, math.pi / 2.0);
            } else if (i != 2) self.add(.{
                if (right) at[0] + size[0] else at[0],
                if (lower) at[1] + size[1] else at[1],
            });
        }
    }

    fn ellipse(self: *Case, circle: bool) !void {
        const center: Point = .{ self.short(0, 20), self.short(0, 20) };
        var r: Point = .{ self.visibleLength(12), self.visibleLength(12) };
        try self.attribute("cx", center[0]);
        try self.attribute("cy", center[1]);
        const given = self.random.intRangeAtMost(u2, 1, 3);
        if (circle) {
            r[1] = r[0];
            try self.attribute("r", r[0]);
        } else {
            if (given & 1 != 0) try self.attribute("rx", r[0]) else r[0] = r[1];
            if (given & 2 != 0) try self.attribute("ry", r[1]) else r[1] = r[0];
        }
        if (r[0] == 0 or r[1] == 0) return;
        self.curved = true;
        self.begin();
        self.turn(center, r, 0, 0, 2 * math.pi);
        self.contours[0].closed = true;
    }

    fn straight(self: *Case) !void {
        self.begin();
        for ([_][2][]const u8{ .{ "x1", "y1" }, .{ "x2", "y2" } }) |names| {
            const p = self.position();
            for (names, @as([2]f64, p)) |name, value| {
                if (value != 0 or self.random.boolean()) try self.attribute(name, value);
            }
            self.add(p);
        }
    }

    fn polygon(self: *Case, closed: bool) !void {
        try self.print(" points='", .{});
        try self.listStart();
        const count = self.random.uintAtMost(usize, 7);
        // One point draws nothing, not even caps.
        if (count > 1) self.begin();
        for (0..count) |_| {
            const p = self.position();
            try self.pair(p);
            if (count > 1) self.add(p);
        }
        if (count > 1) self.contours[0].closed = closed;
        try self.print("{s}'", .{self.one(&.{ "", " " })});
    }

    fn position(self: *Case) Point {
        return .{ self.short(-4, 24), self.short(-4, 24) };
    }

    // Paths. The letter may be left out when a command repeats.

    fn path(self: *Case) !void {
        try self.print(" d='{s}", .{self.one(&.{ "", " " })});
        var at: Point = @splat(0);
        for (0..self.random.uintAtMost(usize, 3)) |_| at = try self.contour(at);
        try self.print("{s}'", .{self.one(&.{ "", " " })});
    }

    fn contour(self: *Case, from: Point) !Point {
        const start = self.position();
        var last = try self.letter('M', 0);
        try self.target(last, start, from);
        self.begin();
        self.add(start);
        last = if (last == 'M') 'L' else 'l';
        var at = start;
        var cubic: ?Point = null;
        var quad: ?Point = null;
        for (0..self.random.uintAtMost(usize, 6)) |_| {
            const kind = "LHVCSQTA"[self.random.uintLessThan(usize, 8)];
            const to: Point = switch (kind) {
                'H' => .{ self.position()[0], at[1] },
                'V' => .{ at[0], self.position()[1] },
                else => self.position(),
            };
            last = try self.letter(kind, last);
            const origin: Point = if (std.ascii.isLower(last)) at else @splat(0);
            const old_cubic = cubic orelse at;
            const old_quad = quad orelse at;
            cubic = null;
            quad = null;
            switch (kind) {
                'L' => try self.pair(to - origin),
                'H' => try self.number(to[0] - origin[0]),
                'V' => try self.number(to[1] - origin[1]),
                'C', 'S' => {
                    const first = if (kind == 'C') self.position() else at + at - old_cubic;
                    cubic = self.position();
                    if (kind == 'C') try self.pair(first - origin);
                    try self.pair(cubic.? - origin);
                    try self.pair(to - origin);
                    self.bezier(&.{ at, first, cubic.?, to });
                },
                'Q', 'T' => {
                    quad = if (kind == 'Q') self.position() else at + at - old_quad;
                    if (kind == 'Q') try self.pair(quad.? - origin);
                    try self.pair(to - origin);
                    self.bezier(&.{ at, quad.?, to });
                },
                else => {
                    at = try self.arc(at, origin);
                    continue;
                },
            }
            at = to;
            self.add(at);
            self.bends[self.point_count - 1].in = self.arrival;
            self.arrival = null;
        }
        const written = &self.contours[self.contour_count - 1];
        if (self.random.boolean()) {
            written.closed = true;
            try self.print("{s}", .{self.one(&.{ "z", "Z", " z", "Z " })});
            return start;
        }
        return at;
    }

    fn letter(self: *Case, kind: u8, last: u8) !u8 {
        const next = if (self.random.boolean()) kind else std.ascii.toLower(kind);
        if (next == last and self.random.boolean()) return next;
        try self.print("{s}{c}", .{ self.one(&.{ "", "", " " }), next });
        try self.listStart();
        return next;
    }

    fn target(self: *Case, command: u8, to: Point, from: Point) !void {
        try self.pair(if (std.ascii.isLower(command)) to - from else to);
    }

    // Pick the center and angles, so that the path text has to lead back to them.
    fn arc(self: *Case, from: Point, origin: Point) !Point {
        const r: Point = .{ self.short(1, 12), self.short(1, 12) };
        const degrees = self.short(-200, 200);
        const start = self.random.float(f64) * 2 * math.pi;
        // Half a turn and a whole one have more than one center.
        const quarter = 0.1 + self.random.float(f64) * (math.pi - 0.2);
        const large = self.random.boolean();
        const sweep = self.random.boolean();
        const size = if (large) math.pi + quarter else quarter;
        const span = if (sweep) size else -size;
        const center = from - onEllipse(@splat(0), r, degrees, start);
        const to = onEllipse(center, r, degrees, start + span);
        try self.pair(r);
        try self.number(degrees);
        for ([_]bool{ large, sweep }, 0..) |on, i| {
            const gaps: []const []const u8 = if (i == 0) &.{ " ", "," } else &.{ "", " ", "," };
            try self.print("{s}{c}", .{ self.one(gaps), @as(u8, if (on) '1' else '0') });
        }
        self.quiet = false;
        if (self.random.boolean()) {
            // A flag is one digit, so the next number may follow at once.
            self.quiet = true;
        }
        try self.pair(to - origin);
        self.curved = true;
        self.turn(center, r, degrees, start, span);
        return to;
    }

    fn onEllipse(center: Point, r: Point, degrees: f64, angle: f64) Point {
        const x = r[0] * @cos(angle);
        const y = r[1] * @sin(angle);
        const s = @sin(degrees * math.pi / 180.0);
        const c = @cos(degrees * math.pi / 180.0);
        return center + Point{ c * x - s * y, s * x + c * y };
    }

    const pieces = 96;

    fn turn(self: *Case, center: Point, r: Point, degrees: f64, start: f64, span: f64) void {
        for (0..pieces + 1) |i| {
            const at = start + span * @as(f64, @floatFromInt(i)) / pieces;
            self.add(onEllipse(center, r, degrees, at));
            // A quarter turn ahead on the same ellipse.
            const ahead = onEllipse(
                @splat(0),
                r,
                degrees,
                at + math.copysign(@as(f64, math.pi / 2.0), span),
            );
            self.bends[self.point_count - 1] = .{
                .in = if (i != 0) ahead else null,
                .out = if (i != pieces) ahead else null,
                .smooth = i % pieces != 0,
            };
        }
    }

    // De Casteljau's construction.
    fn bezier(self: *Case, controls: []const Point) void {
        self.curved = true;
        const n = controls.len;
        for (1..n) |i| {
            if (self.bends[self.point_count - 1].out == null) {
                self.bends[self.point_count - 1].out = apart(controls[0], controls[i]);
            }
            self.arrival = self.arrival orelse apart(controls[n - 1 - i], controls[n - 1]);
        }
        for (1..pieces) |i| {
            const t = @as(f64, @floatFromInt(i)) / pieces;
            var hull: [4]Point = undefined;
            @memcpy(hull[0..controls.len], controls);
            var count = n;
            var ahead: ?Point = null;
            while (count > 1) : (count -= 1) {
                ahead = apart(hull[0], hull[1]);
                for (0..count - 1) |k| hull[k] += (hull[k + 1] - hull[k]) * @as(Point, @splat(t));
            }
            self.add(hull[0]);
            self.bends[self.point_count - 1] = .{ .in = ahead, .out = ahead, .smooth = true };
        }
    }

    fn apart(a: Point, b: Point) ?Point {
        return if (@reduce(.Max, @abs(b - a)) < 1e-9) null else b - a;
    }

    // Painting.

    fn fill(self: *Case, style: Style) void {
        const source = self.inkOf(style, style.fill, style.fill_opacity) orelse return;
        for (0..self.height) |y| {
            const coverage = self.coverRow(style, y);
            for (coverage[0..self.width], y * self.width..) |covered, i|
                self.blend(i, source, covered / strips, self.edgeSlack(covered));
        }
    }

    /// How many strips of each pixel lie inside.
    fn coverRow(self: *Case, style: Style, y: usize) [side_max]f64 {
        var coverage: [side_max]f64 = @splat(0);
        for (0..strips) |strip| {
            const at = @as(f64, @floatFromInt(y)) + (@as(f64, @floatFromInt(strip)) + 0.5) / strips;
            self.cross(style, at, coverage[0..self.width]);
        }
        return coverage;
    }

    // Flattening moves curves a little, which can add or drop one strip where
    // an edge passes its middle. A chord lies up to 1/144 pixel outside its curve,
    // so one beside a pixel can cover or uncover up to 1.8 levels of it.
    fn edgeSlack(self: *const Case, covered: f64) f64 {
        const edge = covered > 0 and covered < strips - 1e-9;
        if (!self.curved) return 0;
        return if (edge) 9 else 2;
    }

    /// What fills a shape, with the gradient's units in pixels.
    const Source = struct {
        color: [4]f64,
        opacity: f64,
        gradient: ?*const Gradient = null,
        matrix: Matrix = .{},
        /// How far off a position may be, by the box around a curve.
        slack: f64 = 1e-4,
    };

    fn inkOf(self: *const Case, style: Style, paint_of: Style.Fill, opacity: f64) ?Source {
        if (paint_of != .gradient) {
            const argb = style.paint(paint_of) orelse return null;
            const alpha = @as(f64, @floatFromInt(argb >> 24)) / 255;
            return .{ .color = channels(argb), .opacity = opacity * alpha };
        }
        const g = &self.gradients[paint_of.gradient];
        if (g.stop_count == 1) {
            // A color of its own, with or without a box or an area.
            const color = g.stops[0].color;
            return .{
                .color = .{ color[0], color[1], color[2], 255 },
                .opacity = opacity * color[3],
            };
        }
        var matrix = style.matrix;
        if (g.in_box) {
            var low: Point = @splat(math.inf(f64));
            var high: Point = @splat(-math.inf(f64));
            for (self.contours[0..self.contour_count]) |c| {
                if (c.len == 1 and !c.closed) continue;
                for (self.points[c.start..][0..c.len]) |p| {
                    low = @min(low, p);
                    high = @max(high, p);
                }
            }
            const size = high - low;
            if (!(size[0] > 0 and size[1] > 0)) return null;
            matrix = matrix.times(.{ .m = .{ size[0], 0, 0, size[1], low[0], low[1] } });
        }
        // One without any extent along an axis of its own counts as none.
        const m = g.matrix.m;
        if (@min(math.hypot(m[0], m[1]), math.hypot(m[2], m[3])) > 1e-7)
            matrix = matrix.times(g.matrix);
        // Rounding can leave a trace of area where a transform leaves none.
        var norm: f64 = 0;
        for (matrix.m[0..4]) |v| norm += v * v;
        if (@abs(matrix.area()) <= 1e-11 * norm) return null;
        return .{
            // Of the pixels outside, which take none of it.
            .color = @splat(0),
            .opacity = opacity,
            .gradient = g,
            .matrix = matrix,
            .slack = if (g.in_box and self.curved) 1e-3 else 1e-6,
        };
    }

    fn blend(self: *Case, i: usize, source: Source, covered: f64, edge_slack: f64) void {
        var color = source.color;
        var spread: f64 = 0;
        var alpha = covered * source.opacity;
        if (source.gradient) |g| if (covered > 0) {
            const x: f64 = @floatFromInt(i % self.width);
            const y: f64 = @floatFromInt(i / self.width);
            const t = g.position(source.matrix.undo(.{ x + 0.5, y + 0.5 }));
            const nudge = source.slack * (1 + @abs(t));
            color = g.color(t);
            // Where a spread turns back, stops at 1 only show at the very point.
            const peak = math.clamp(@round(t), t - nudge, t + nudge);
            for ([_]f64{ t - nudge, peak, t + nudge }) |near| {
                const other = g.color(near);
                for (color, other, 0..) |a, b, channel| {
                    const weight: f64 = if (channel == 3) 255 else 1;
                    spread = @max(spread, @abs(a - b) * weight);
                }
            }
            alpha *= color[3];
        };
        for (&self.pixels[i], [4]f64{ color[0], color[1], color[2], 255 }) |*channel, value| {
            channel.* = value * alpha + channel.* * (1 - alpha);
        }
        // Rounding takes a step.
        self.tolerances[i] += 1 + edge_slack * source.opacity +
            2 * spread * covered * source.opacity;
    }

    fn channels(argb: u32) [4]f64 {
        return .{
            @floatFromInt(argb & 255),
            @floatFromInt(argb >> 8 & 255),
            @floatFromInt(argb >> 16 & 255),
            255,
        };
    }

    // Flattening may move an edge by this much, in pixels.
    const slack = 0.03;

    /// An edge may lie within half a dot of a pixel's side, where only its
    /// neighbor shows that there is one.
    fn grain(self: *const Case, x: usize, y: usize) f64 {
        for (y * strips..(y + 1) * strips) |strip| {
            const row = self.ink[strip][0..self.width];
            const left: Dots = if (x == 0) 0 else row[x - 1];
            const right: Dots = if (x + 1 == row.len) 0 else row[x + 1];
            if (row[x] != 0 and (left & right) != math.maxInt(Dots))
                return 255.0 / (2.0 * @bitSizeOf(Dots));
        }
        return 0;
    }

    fn stroke(self: *Case, style: Style) void {
        const source = self.inkOf(style, style.stroke, style.stroke_opacity) orelse return;
        self.ink = @splat(@splat(0));
        self.reach = @splat(@splat(0));
        self.doubtful = @splat(false);
        self.stroke_matrix = style.matrix;
        const contours = self.contours[0..if (style.width == 0) 0 else self.contour_count];
        for (contours) |c| self.trace(style, c.start, c.len, c.closed);
        const dots: f64 = strips * @bitSizeOf(Dots);
        for (0..self.height) |y| for (0..self.width) |x| {
            var ink: f64 = 0;
            var reach: f64 = 0;
            for (y * strips..(y + 1) * strips) |strip| {
                ink += @popCount(self.ink[strip][x]);
                reach += @popCount(self.reach[strip][x]);
            }
            // An edge may lie to either side by the slack.
            var slackened = 1.5 * 255 * (reach - ink) / dots + self.grain(x, y);
            // The length of a flattened curve is a little short, so dashes shift.
            if (style.dash_count != 0 and self.curved and reach != 0 and ink != dots)
                slackened += 9;
            if (self.doubtful[y * self.width + x]) slackened = 255;
            self.blend(y * self.width + x, source, ink / dots, slackened);
        };
    }

    // The definition in SVG 2, chapter 13.5: a rectangle along each segment, a
    // shape at each corner between two of them and one at each end.
    fn trace(self: *Case, style: Style, start: usize, len: usize, closed: bool) void {
        var dash: Dash = .init(style);
        var first: ?Point = null;
        var last: ?Point = null;
        for (0..if (closed) len else len - 1) |i| {
            const a = start + i;
            const b = start + (i + 1) % len;
            const p = self.points[a];
            const q = self.points[b];
            // Closing ends where the contour began, on a line.
            const line = closed and i == len - 1;
            const chord = apart(p, q) orelse continue;
            const out = normalize(if (line) chord else self.bends[a].out orelse chord);
            const in = normalize(if (line) chord else self.bends[b].in orelse chord);
            const join: Style.Join = if (self.bends[a].smooth) .round else style.join;
            if (last != null and !self.bends[a].smooth) self.doubt(dash, style, p);
            if (dash.inked) if (last) |before| self.corner(join, style, p, before, out);
            if (style.dash_count != 0) {
                dash.along(self, style, p, chord, out, in);
            } else self.sweepNib(style, p, q, out, in);
            if (first == null) first = out;
            last = in;
        }
        const origin = self.points[start];
        const direction = first orelse {
            // Without length only the caps remain, if the path draws anything.
            if ((len == 1 and !closed) or !dash.inked) return;
            self.end(style, origin, .{ 1, 0 });
            self.end(style, origin, .{ -1, 0 });
            return;
        };
        const start_inked = Dash.init(style).inked;
        self.doubt(dash, style, if (closed) origin else self.points[start + len - 1]);
        if (closed and dash.inked and start_inked) return self.corner(
            style.join,
            style,
            origin,
            last.?,
            direction,
        );
        if (start_inked) self.end(style, origin, -direction);
        if (dash.inked) self.end(
            style,
            if (closed) origin else self.points[start + len - 1],
            last.?,
        );
    }

    // Whether there is ink at a corner or an end depends on the length of the
    // curves before it when a dash or a gap begins or ends nearby.
    fn doubt(self: *Case, dash: Dash, style: Style, p: Point) void {
        if (style.dash_count == 0 or !self.curved) return;
        const m = style.matrix.m;
        const extents: Point = .{ math.hypot(m[0], m[2]), math.hypot(m[1], m[3]) };
        const distance = @min(dash.left, style.dashes[dash.index] - dash.left);
        if (distance * @reduce(.Max, extents) > 0.1) return;
        const reach = extents * @as(
            Point,
            @splat(style.width / 2 * @max(@sqrt(2.0), style.miter_limit)),
        );
        const center = style.matrix.apply(p);
        for (0..self.height) |y| for (0..self.width) |x| {
            const middle: Point = .{
                @as(f64, @floatFromInt(x)) + 0.5,
                @as(f64, @floatFromInt(y)) + 0.5,
            };
            if (@reduce(.And, @abs(middle - center) <= reach + @as(Point, @splat(1))))
                self.doubtful[y * self.width + x] = true;
        };
    }

    /// Where a contour is in the pattern.
    const Dash = struct {
        inked: bool = true,
        index: usize = 0,
        left: f64 = 0,

        fn init(style: Style) Dash {
            if (style.dash_count == 0) return .{};
            var dash: Dash = .{ .left = style.dashes[0] };
            var sum: f64 = 0;
            for (style.dashes[0..style.dash_count]) |length| sum += length;
            var skip = @mod(style.dash_offset, 2 * sum);
            while (skip > dash.left) {
                skip -= dash.left;
                dash.turn(style);
            }
            dash.left -= skip;
            return dash;
        }

        fn turn(dash: *Dash, style: Style) void {
            dash.index = (dash.index + 1) % style.dash_count;
            dash.left = style.dashes[dash.index];
            dash.inked = !dash.inked;
        }

        fn along(
            dash: *Dash,
            case: *Case,
            style: Style,
            p: Point,
            chord: Point,
            out: Point,
            in: Point,
        ) void {
            const length = math.hypot(chord[0], chord[1]);
            var at: f64 = 0;
            var before = out;
            while (true) {
                const next = @min(length, at + dash.left);
                const turned = next < length;
                const part: Point = @splat(next / length);
                const direction = if (turned) normalize(out + (in - out) * part) else in;
                const from = p + chord * @as(Point, @splat(at / length));
                const to = p + chord * part;
                if (dash.inked) case.sweepNib(style, from, to, before, direction);
                dash.left -= next - at;
                if (!turned) return;
                case.end(style, to, if (dash.inked) direction else -direction);
                dash.turn(style);
                before = direction;
                at = next;
            }
        }
    };

    /// Where the nib passes from p to q while it turns.
    fn sweepNib(self: *Case, style: Style, p: Point, q: Point, out: Point, in: Point) void {
        const chord = apart(p, q) orelse return;
        const half: Point = @splat(style.width / 2);
        if (@reduce(.Add, out * in) > 0.5) {
            const count = 1 + @as(usize, @intFromFloat(@abs(turnOf(out, in)) * 60));
            var from = p;
            var side = half * aside(out);
            for (1..count + 1) |i| {
                const part: Point = @splat(@as(
                    f64,
                    @floatFromInt(i),
                ) / @as(f64, @floatFromInt(count)));
                const to = p + chord * part;
                const other = half * aside(normalize(out + (in - out) * part));
                // Its ends can move apart while it crosses itself, so take each
                // half on its own.
                self.blot(&.{ from, from + side, to, to + other });
                self.blot(&.{ from, from - side, to, to - other });
                from = to;
                side = other;
            }
            return;
        }
        // Around a cusp both ends can point away from the chord.
        const along = normalize(chord);
        const across = half * aside(along);
        self.blot(&.{ p + across, p - across, q + across, q - across });
        for ([_]Point{ p, q }, [_]Point{ out, along }, [_]Point{ along, in }) |at, before, after| {
            self.sector(at, half * aside(before), turnOf(before, after));
            self.sector(at, -half * aside(before), turnOf(before, after));
        }
    }

    fn turnOf(before: Point, after: Point) f64 {
        return math.atan2(
            before[0] * after[1] - before[1] * after[0],
            @reduce(.Add, before * after),
        );
    }

    fn end(self: *Case, style: Style, p: Point, direction: Point) void {
        const along = direction * @as(Point, @splat(style.width / 2));
        const side = aside(along);
        switch (style.cap) {
            .butt => {},
            .square => self.blot(&.{ p + side, p - side, p + side + along, p - side + along }),
            .round => self.sector(p, side, -math.pi),
        }
    }

    fn corner(
        self: *Case,
        join: Style.Join,
        style: Style,
        p: Point,
        before: Point,
        after: Point,
    ) void {
        const r: Point = @splat(style.width / 2);
        const angle = turnOf(before, after);
        if (angle == 0) return;
        // The outside lies opposite to the turn.
        const outside: Point = @splat(if (angle > 0) -1 else 1);
        const a = aside(before) * r * outside;
        const b = aside(after) * r * outside;
        switch (join) {
            .bevel => self.blot(&.{ p, p + a, p + b }),
            .round => self.sector(p, a, angle),
            .miter => {
                const half_angle = (math.pi - @abs(angle)) / 2;
                const ratio = 1 / @sin(half_angle);
                if (ratio > style.miter_limit) return self.blot(&.{ p, p + a, p + b });
                const tip = normalize(a + b) * r * @as(Point, @splat(ratio));
                self.blot(&.{ p, p + a, p + b, p + tip });
            },
        }
    }

    fn sector(self: *Case, p: Point, from: Point, angle: f64) void {
        const count = 1 + @as(usize, @intFromFloat(@abs(angle) * 24));
        for (0..count) |i| {
            var tips: [2]Point = undefined;
            for (&tips, i..) |*tip, at| {
                const t = angle * @as(f64, @floatFromInt(at)) / @as(f64, @floatFromInt(count));
                tip.* = p + from * @as(
                    Point,
                    @splat(@cos(t)),
                ) + aside(from) * @as(Point, @splat(@sin(t)));
            }
            self.blot(&.{ p, tips[0], tips[1] });
        }
    }

    fn normalize(p: Point) Point {
        return p / @as(Point, @splat(math.hypot(p[0], p[1])));
    }

    fn aside(p: Point) Point {
        return .{ -p[1], p[0] };
    }

    // Ink on the convex hull of a few points in user space.
    fn blot(self: *Case, corners: []const Point) void {
        var hull: [4]Point = undefined;
        var top = math.inf(f64);
        var bottom = -math.inf(f64);
        for (hull[0..corners.len], corners) |*p, corner_point| {
            p.* = self.stroke_matrix.apply(corner_point);
            top = @min(top, p[1]);
            bottom = @max(bottom, p[1]);
        }
        const limit: f64 = @floatFromInt(self.height * strips);
        const first: usize = @intFromFloat(math.clamp((top - slack) * strips - 1, 0, limit));
        const last: usize = @intFromFloat(math.clamp((bottom + slack) * strips + 1, 0, limit));
        for (first..last) |strip| {
            const y = (@as(f64, @floatFromInt(strip)) + 0.5) / strips;
            // Move off the edges that lie on a strip, which count at one end only.
            if (extent(hull[0..corners.len], y + 1e-9, y + 1e-9)) |x| mark(
                self.ink[strip][0..self.width],
                x,
            );
            if (extent(hull[0..corners.len], y - slack, y + slack)) |x| {
                mark(self.reach[strip][0..self.width], .{ x[0] - slack, x[1] + slack });
            }
        }
    }

    // Leftmost and rightmost x of a hull between two heights.
    fn extent(hull: []const Point, top: f64, bottom: f64) ?Point {
        var x: Point = .{ math.inf(f64), -math.inf(f64) };
        for (hull, 0..) |a, i| for (hull[0..i]) |b| {
            const low = @max(top, @min(a[1], b[1]));
            const high = @min(bottom, @max(a[1], b[1]));
            if (low > high) continue;
            for ([_]f64{ low, high }) |y| {
                const t = if (a[1] == b[1]) 0 else (y - a[1]) / (b[1] - a[1]);
                const at = a[0] + t * (b[0] - a[0]);
                x = .{ @min(x[0], at), @max(x[1], at) };
            }
            if (a[1] == b[1]) x = .{ @min(x[0], b[0]), @max(x[1], b[0]) };
        };
        return if (x[0] > x[1]) null else x;
    }

    fn mark(row: []Dots, x: Point) void {
        for (row, 0..) |*pixel, column| {
            const bits: f64 = @bitSizeOf(Dots);
            const from: f64 = @floatFromInt(column);
            const a: u7 = @intFromFloat(@round(math.clamp(x[0] - from, 0, 1) * bits));
            const b: u7 = @intFromFloat(@round(math.clamp(x[1] - from, 0, 1) * bits));
            const all: u128 = 1;
            pixel.* |= @truncate((all << b) - (all << a));
        }
    }

    const Crossing = struct {
        x: f64,
        winding: i32,

        fn before(_: void, a: Crossing, b: Crossing) bool {
            return a.x < b.x;
        }
    };

    fn cross(self: *Case, style: Style, y: f64, coverage: []f64) void {
        const crossings = &self.crossings;
        var count: usize = 0;
        for (self.contours[0..self.contour_count]) |c| {
            const points = self.points[c.start..][0..c.len];
            for (points, 0..) |p, i| {
                const a = style.matrix.apply(p);
                const b = style.matrix.apply(points[(i + 1) % points.len]);
                if ((a[1] <= y) == (b[1] <= y)) continue;
                crossings[count] = .{
                    .x = a[0] + (y - a[1]) / (b[1] - a[1]) * (b[0] - a[0]),
                    .winding = if (a[1] < b[1]) 1 else -1,
                };
                count += 1;
            }
        }
        mem.sort(Crossing, crossings[0..count], {}, Crossing.before);
        var winding: i32 = 0;
        for (0..count -| 1) |i| {
            winding += crossings[i].winding;
            const inside = if (style.even_odd) @mod(winding, 2) != 0 else winding != 0;
            if (!inside) continue;
            for (coverage, 0..) |*pixel, x| {
                const left: f64 = @floatFromInt(x);
                pixel.* += @max(0, @min(left + 1, crossings[i + 1].x) - @max(left, crossings[i].x));
            }
        }
    }
};

fn damage(case: *Case, bytes: []u8) []u8 {
    const random = case.random;
    for (0..random.intRangeAtMost(usize, 1, 3)) |_| {
        const at = random.uintLessThan(usize, bytes.len);
        const piece = case.one(&.{
            "1e38",
            "-1e-38",
            "1e308",
            "9999999999999",
            "0",
            "-",
            ".",
            "e",
            ",",
            "'",
            ">",
            "/>",
            "<g>",
            "</g>",
            "nan",
            "0x10",
            "1_0",
            "\x00",
            "z",
            "M",
            "A",
            "(",
            ")",
            "\"",
            "<",
            "&",
            "--",
            "\xff",
        });
        const len = @min(piece.len, bytes.len - at);
        switch (random.uintLessThan(u8, 3)) {
            0 => bytes[at] = random.int(u8),
            1 => @memcpy(bytes[at..][0..len], piece[0..len]),
            else => {
                const from = random.uintLessThan(usize, bytes.len);
                const count = @min(random.intRangeAtMost(usize, 1, 24), bytes.len - @max(at, from));
                @memmove(bytes[at..][0..count], bytes[from..][0..count]);
            },
        }
    }
    return bytes;
}

const Output = struct {
    bytes: [side_max * side_max * 4]u8 = @splat(0xa5),

    fn draw(self: *Output, gpa: Allocator, case: *const Case, text: []const u8, options: struct {
        color: u32,
        format: Document.Format = .bgra8_premul,
    }) ![]const u8 {
        var document: Document = try .parse(gpa, text, .{ .current_color = options.color });
        defer document.deinit(gpa);
        const len = case.width * case.height * options.format.bytesPerPixel();
        const pixels = self.bytes[0..len];
        try document.render(gpa, .{
            .pixels = pixels,
            .width = case.width,
            .height = case.height,
            .format = options.format,
        });
        return pixels;
    }
};

fn walkOne(gpa: Allocator, seed: u64) !void {
    var prng: std.Random.DefaultPrng = .init(seed);
    var case: Case = undefined;
    try case.init(prng.random());
    const text = case.writer.buffered();
    errdefer print("svg walk {d} failed at {d} × {d}, color {x}:\n{s}\n", .{
        seed, case.width, case.height, case.current_color, text,
    });
    var output: Output = .{};
    const pixels = try output.draw(gpa, &case, text, .{ .color = case.current_color });
    for (case.pixels[0 .. case.width * case.height], 0..) |expected, i| {
        for (expected, pixels[i * 4 ..][0..4]) |value, actual| {
            if (@abs(value - @as(f64, @floatFromInt(actual))) <= case.tolerances[i]) continue;
            print("({d}, {d}): expected {any}, found {any}, within {d}\n", .{
                i % case.width,
                i / case.width,
                expected,
                pixels[i * 4 ..][0..4],
                case.tolerances[i],
            });
            return error.WrongPixel;
        }
    }

    // Alpha alone is the same as with colors.
    var other: Output = .{};
    const levels = try other.draw(gpa, &case, text, .{
        .color = case.current_color,
        .format = .a8,
    });
    for (levels, 0..) |alpha, i| try testing.expectEqual(pixels[i * 4 + 3], alpha);

    output = .{};
    const last = mem.findScalarLast(u8, text, '>').?;
    const end = if (mem.endsWith(u8, text, "-->")) mem.find(u8, text, "</svg").? else last;
    const cut = text[0..case.random.uintAtMost(usize, end)];
    if (output.draw(gpa, &case, cut, .{ .color = 0 })) |_|
        return error.AcceptedTruncation
    else |_| {}
    var copy: [case.text.len]u8 = undefined;
    @memcpy(copy[0..text.len], text);
    const damaged = damage(&case, copy[0..text.len]);
    errdefer print("damaged: {s}\n", .{damaged});
    _ = output.draw(gpa, &case, damaged, .{ .color = case.current_color }) catch
        try testing.expect(mem.allEqual(u8, &output.bytes, 0xa5));
}

test "campaign-svg: documents match their geometry, and damaged ones leave the output alone" {
    const campaign = testing.environ.getPosix("SVG_CAMPAIGN");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    if (campaign) |value| if (std.fmt.parseInt(u64, value, 10)) |seed| {
        return walkOne(arena.allocator(), seed);
    } else |_| {};
    for (0..if (campaign == null) walks else campaign_walks) |seed| {
        try walkOne(arena.allocator(), seed);
        _ = arena.reset(.retain_capacity);
    }
}
