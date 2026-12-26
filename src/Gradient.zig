//! Linear and radial gradients. Collect the attributes from the element a shape
//! names and from those it takes the rest from, then ask for one color per pixel.

const std = @import("std");
const math = std.math;
const mem = std.mem;
const testing = std.testing;

const raster = @import("raster");

const Tag = @import("icon_xml.zig").Tag;
const Transform = @import("Transform.zig");

const Gradient = @This();

pub const stops_max = 64;
/// Blue, green, red and alpha from 0 to 1, not premultiplied.
pub const Color = @Vector(4, f32);
pub const Stop = struct { offset: f32, color: Color };

const Spread = enum { pad, reflect, repeat };
const Name = enum { x1, y1, x2, y2, cx, cy, r, fx, fy };
const Kind = enum { linear, radial };
/// Fractions of the box, or lengths where the units are the shape's own.
const Value = struct { number: f64, percent: bool = false };

kind: Kind,
in_box: ?bool = null,
transform: ?Transform = null,
spread: ?Spread = null,
values: std.EnumArray(Name, ?Value) = .initFill(null),
stops_buffer: [stops_max]Stop = undefined,
stop_count: usize = 0,
// Known after place. A linear gradient runs along x from 0 to 1. A radial one
// grows from a point at the origin to a circle by 1 around the center.
inverse: Transform = undefined,
center: [2]f64 = undefined,

pub fn init(tag: Tag) !Gradient {
    var self: Gradient = .{ .kind = try kindOf(tag) };
    try self.merge(tag);
    return self;
}

fn kindOf(tag: Tag) !Kind {
    if (mem.eql(u8, tag.name, "linearGradient")) return .linear;
    return if (mem.eql(u8, tag.name, "radialGradient")) .radial else error.UnsupportedGradient;
}

/// Take what no earlier element specified. Positions only pass between the same kind.
pub fn merge(self: *Gradient, tag: Tag) !void {
    const kind = try kindOf(tag);
    for (tag.attributes) |attr| {
        if (std.meta.stringToEnum(Name, attr.name)) |name| {
            if (kind == self.kind and self.values.get(name) == null) self.values.set(
                name,
                try parseValue(attr.value),
            );
        } else if (mem.eql(u8, attr.name, "gradientUnits")) {
            const Units = enum { userSpaceOnUse, objectBoundingBox };
            const units = std.meta.stringToEnum(
                Units,
                attr.value,
            ) orelse return error.UnsupportedGradient;
            self.in_box = self.in_box orelse (units == .objectBoundingBox);
        } else if (mem.eql(u8, attr.name, "gradientTransform")) {
            self.transform = self.transform orelse try Transform.parse(attr.value);
        } else if (mem.eql(u8, attr.name, "spreadMethod")) {
            const spread = std.meta.stringToEnum(
                Spread,
                attr.value,
            ) orelse return error.UnsupportedGradient;
            self.spread = self.spread orelse spread;
        } else if (mem.eql(u8, attr.name, "fr")) return error.UnsupportedGradient;
    }
}

/// An offset may not lie before the previous one. It moves there if it does.
pub fn addStop(self: *Gradient, offset: []const u8, color: Color) !void {
    if (self.stop_count == stops_max) return error.SvgCapacity;
    const given = try parseValue(offset);
    const previous = if (self.stop_count == 0) 0 else self.stops_buffer[self.stop_count - 1].offset;
    const own: f32 = @floatCast(math.clamp(given.number, 0, 1));
    self.stops_buffer[self.stop_count] = .{ .offset = @max(own, previous), .color = color };
    self.stop_count += 1;
}

pub fn needsBox(self: *const Gradient) bool {
    return self.in_box orelse true;
}

/// Pass the shape's transform, and its box if the gradient needs it: x, y,
/// width and height in the shape's units. False if a transform leaves no area.
pub fn place(self: *Gradient, transform: Transform, box: [4]f64) !bool {
    var t = transform;
    if (self.needsBox()) t = try t.compose(.{ .a = box[2], .d = box[3], .e = box[0], .f = box[1] });
    if (self.transform) |own| t = try t.compose(own);
    switch (self.kind) {
        .linear => {
            const x = try self.value(.x1, 0);
            const y = try self.value(.y1, 0);
            const dx = try self.value(.x2, 1) - x;
            const dy = try self.value(.y2, 0) - y;
            // Renderers disagree on the color.
            if (dx == 0 and dy == 0) return error.UnsupportedGradient;
            t = try t.compose(.{ .a = dx, .b = dy, .c = -dy, .d = dx, .e = x, .f = y });
        },
        .radial => {
            const x = try self.value(.cx, 0.5);
            const y = try self.value(.cy, 0.5);
            const r = try self.value(.r, 0.5);
            const fx = if (self.values.get(.fx) == null) x else try self.value(.fx, 0);
            const fy = if (self.values.get(.fy) == null) y else try self.value(.fy, 0);
            if (r <= 0) return error.UnsupportedGradient;
            self.center = .{ (x - fx) / r, (y - fy) / r };
            // From there on not every point lies on one of the circles.
            if (math.hypot(
                self.center[0],
                self.center[1],
            ) > 0.999) return error.UnsupportedGradient;
            t = try t.compose(.{ .a = r, .d = r, .e = fx, .f = fy });
        },
    }
    self.inverse = t.invert() orelse return false;
    return true;
}

fn value(self: *const Gradient, name: Name, default: f64) !f64 {
    const in_box = self.needsBox();
    const given = self.values.get(name) orelse {
        // The default is a part of the viewport, which icons never rely on.
        if (!in_box and default != 0) return error.UnsupportedGradient;
        return default;
    };
    if (given.percent and !in_box) return error.UnsupportedGradient;
    return given.number;
}

fn parseValue(text: []const u8) !Value {
    const bytes = mem.trim(u8, text, " \t\r\n");
    if (mem.cutSuffix(u8, bytes, "%")) |digits| {
        const n = Transform.number(digits) orelse return error.UnsupportedGradient;
        return .{ .number = n / 100, .percent = true };
    }
    return .{ .number = Transform.number(bytes) orelse return error.UnsupportedGradient };
}

/// The color at a point in pixels. Needs a stop.
pub fn at(self: *const Gradient, x: f64, y: f64) Color {
    const m = &self.inverse;
    const px = m.a * x + m.c * y + m.e;
    const py = m.b * x + m.d * y + m.f;
    var t = px;
    if (self.kind == .radial) {
        // Solve |p - t c| = t for the circle through p.
        const c = self.center;
        const a = 1 - c[0] * c[0] - c[1] * c[1];
        const b = px * c[0] + py * c[1];
        t = (@sqrt(b * b + a * (px * px + py * py)) - b) / a;
    }
    t = switch (self.spread orelse .pad) {
        .pad => t,
        .repeat => t - @floor(t),
        .reflect => @abs(t - 2 * @round(t / 2)),
    };
    const stops = self.stops_buffer[0..self.stop_count];
    // Two stops at 0 differ before and after it, so don't clamp.
    const position: f32 = @floatCast(t);
    var next: usize = 0;
    while (next < stops.len and stops[next].offset <= position) next += 1;
    if (next == 0) return stops[0].color;
    if (next == stops.len) return stops[next - 1].color;
    const low = stops[next - 1];
    const high = stops[next];
    const part: Color = @splat((position - low.offset) / (high.offset - low.offset));
    return low.color + (high.color - low.color) * part;
}

/// The smallest box around a path: x, y, width and height.
pub fn bounds(commands: []const raster.Command) [4]f64 {
    const Vec = @Vector(2, f64);
    var low: Vec = @splat(math.inf(f64));
    var high: Vec = @splat(-math.inf(f64));
    var from: Vec = undefined;
    for (commands) |command| {
        var hull: [3]Vec = @splat(from);
        switch (command) {
            .move, .line => |p| hull = @splat(.{ p.x, p.y }),
            .quad => |q| {
                const control: Vec = .{ q.control.x, q.control.y };
                const third: Vec = @splat(1.0 / 3.0);
                hull[2] = .{ q.to.x, q.to.y };
                hull[0] = from + (control - from) * (third + third);
                hull[1] = hull[2] + (control - hull[2]) * (third + third);
            },
            .cubic => |c| hull = .{
                .{ c.control1.x, c.control1.y },
                .{ c.control2.x, c.control2.y },
                .{ c.to.x, c.to.y },
            },
            .close => continue,
        }
        low = @min(low, hull[2]);
        high = @max(high, hull[2]);
        if (command == .quad or command == .cubic) inline for (0..2) |axis| {
            const p = [4]f64{ from[axis], hull[0][axis], hull[1][axis], hull[2][axis] };
            for (turns(p)) |t| {
                const u = 1 - t;
                const v = u * u * u * p[0] + 3 * u * t * (u * p[1] + t * p[2]) + t * t * t * p[3];
                low[axis] = @min(low[axis], v);
                high[axis] = @max(high[axis], v);
            }
        };
        from = hull[2];
    }
    if (low[0] > high[0]) return @splat(0);
    return .{ low[0], low[1], high[0] - low[0], high[1] - low[1] };
}

// Where a cubic turns back along one axis. Its ends stand for no turn.
fn turns(p: [4]f64) [2]f64 {
    const a = p[3] - 3 * p[2] + 3 * p[1] - p[0];
    const b = p[2] - 2 * p[1] + p[0];
    const c = p[1] - p[0];
    const root = b * b - a * c;
    if (!(root >= 0)) return .{ 0, 1 };
    // Avoid the difference of close numbers, and a near zero.
    const q = -(b + math.copysign(@sqrt(root), b));
    var result: [2]f64 = .{ q / a, c / q };
    for (&result) |*t| t.* = if (t.* > 0 and t.* < 1) t.* else 0;
    return result;
}
