//! The XML tree of a document after the cascade. Each element keeps one value
//! per property: an attribute, what a style sheet says instead, or what its
//! style attribute does. Values stay text, and Builder.zig reads and inherits them,
//! because an element that `<use>` repeats inherits something else each time.

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;

const raster = @import("raster");

const css = @import("css.zig");
const Limits = @import("Document.zig").Limits;
const FontStyle = @import("FontStyle.zig");
const xml = @import("xml.zig");

const Elements = @This();

root: *Element,
/// Of elements with the same id, the first one counts.
ids: std.StringHashMapUnmanaged(*Element),

/// Elements that Builder.zig knows. The rest draw nothing, and neither does what is in them.
pub const Tag = enum {
    a,
    circle,
    clipPath,
    defs,
    ellipse,
    feBlend,
    feColorMatrix,
    feComponentTransfer,
    feComposite,
    feConvolveMatrix,
    feDiffuseLighting,
    feDisplacementMap,
    feDistantLight,
    feDropShadow,
    feFlood,
    feFuncA,
    feFuncB,
    feFuncG,
    feFuncR,
    feGaussianBlur,
    feImage,
    feMerge,
    feMergeNode,
    feMorphology,
    feOffset,
    fePointLight,
    feSpecularLighting,
    feSpotLight,
    feTile,
    feTurbulence,
    foreignObject,
    g,
    image,
    line,
    linearGradient,
    marker,
    mask,
    path,
    pattern,
    polygon,
    polyline,
    radialGradient,
    rect,
    stop,
    style,
    svg,
    @"switch",
    symbol,
    text,
    textPath,
    tref,
    tspan,
    use,
    filter,
    unknown,
};

/// Attributes and properties that Builder.zig reads.
pub const Key = enum {
    // Only attributes.
    clipPathUnits,
    cx,
    cy,
    d,
    dx,
    dy,
    filterUnits,
    fr,
    fx,
    fy,
    gradientTransform,
    gradientUnits,
    height,
    href,
    lengthAdjust,
    markerHeight,
    markerUnits,
    markerWidth,
    maskContentUnits,
    maskUnits,
    offset,
    orient,
    path,
    pathLength,
    patternContentUnits,
    patternTransform,
    patternUnits,
    points,
    preserveAspectRatio,
    primitiveUnits,
    r,
    refX,
    refY,
    requiredExtensions,
    requiredFeatures,
    rotate,
    rx,
    ry,
    space,
    spreadMethod,
    startOffset,
    systemLanguage,
    textLength,
    viewBox,
    width,
    x,
    x1,
    x2,
    y,
    y1,
    y2,
    // Only in style sheets and style attributes.
    @"font-kerning",
    isolation,
    @"mix-blend-mode",
    // In both.
    @"alignment-baseline",
    @"background-color",
    @"baseline-shift",
    @"clip-path",
    @"clip-rule",
    color,
    @"color-interpolation",
    @"color-interpolation-filters",
    display,
    @"dominant-baseline",
    fill,
    @"fill-opacity",
    @"fill-rule",
    filter,
    @"flood-color",
    @"flood-opacity",
    @"font-family",
    @"font-optical-sizing",
    @"font-size",
    @"font-stretch",
    @"font-style",
    @"font-variant",
    @"font-variation-settings",
    @"font-weight",
    kerning,
    @"letter-spacing",
    @"lighting-color",
    @"image-rendering",
    @"marker-end",
    @"marker-mid",
    @"marker-start",
    mask,
    @"mask-type",
    opacity,
    overflow,
    @"paint-order",
    @"shape-rendering",
    @"stop-color",
    @"stop-opacity",
    stroke,
    @"stroke-dasharray",
    @"stroke-dashoffset",
    @"stroke-linecap",
    @"stroke-linejoin",
    @"stroke-miterlimit",
    @"stroke-opacity",
    @"stroke-width",
    @"text-anchor",
    @"text-decoration",
    @"text-rendering",
    transform,
    @"transform-origin",
    @"vector-effect",
    visibility,
    @"word-spacing",
    @"writing-mode",

    fn isAttribute(key: Key) bool {
        return key != .@"font-kerning" and key != .isolation and key != .@"mix-blend-mode";
    }

    fn isProperty(key: Key) bool {
        return @backingInt(key) >= @backingInt(Key.@"font-kerning");
    }
};

// ast-grep-ignore: public-struct-field-default -- CSS schema: important defaults false
pub const Property = struct { key: Key, important: bool = false, value: []const u8 };

pub const Element = struct {
    tag: Tag,
    /// Without its prefix.
    local: []const u8,
    up: ?*Element,
    first: ?*Element,
    last: ?*Element,
    next: ?*Element,
    previous: ?*Element,
    attributes: []const xml.Attribute,
    /// The characters in it before the first child, and those after it.
    text: []const u8,
    tail: []const u8,
    properties: []const Property,
    /// How often reading them again counts as an element.
    cost: usize,
    /// What Builder.zig made of path data or points, so that references share it.
    commands: ?[]const raster.Command,

    pub fn get(element: *const Element, key: Key) ?[]const u8 {
        for (element.properties) |property| if (property.key == key) return property.value;
        return null;
    }

    pub fn has(element: *const Element, key: Key) bool {
        return element.get(key) != null;
    }

    /// Whether anything is in it that Builder.zig knows.
    pub fn hasContent(element: *const Element) bool {
        var it = element.first;
        while (it) |child| : (it = child.next) if (child.tag != .unknown) return true;
        return false;
    }

    // What css.matches asks.

    pub fn name(element: *const Element) []const u8 {
        return element.local;
    }

    pub fn attribute(element: *const Element, local: []const u8) ?[]const u8 {
        for (element.attributes) |attr| if (mem.eql(u8, attr.name, local)) return attr.value;
        return null;
    }

    pub fn parent(element: *const Element) ?*const Element {
        return element.up;
    }

    pub fn previousSibling(element: *const Element) ?*const Element {
        return element.previous;
    }
};

/// Strings borrow the arena or the document. The limits lose what this uses.
pub fn parse(arena: Allocator, bytes: []const u8, limits: *Limits) !Elements {
    var reader: xml.Reader = try .init(arena, bytes, .{
        .max_attributes = limits.attributes,
        .max_expansion = limits.entities,
    });
    defer limits.entities = reader.expansion;
    var root: ?*Element = null;
    var current: ?*Element = null;
    var ids: std.StringHashMapUnmanaged(*Element) = .empty;
    var rules: std.ArrayList(css.Rule) = .empty;
    var sheet: std.ArrayList(u8) = .empty;
    while (try reader.next()) |event| switch (event) {
        .start => |start| {
            limits.elements = std.math.sub(usize, limits.elements, 1) catch
                return error.LimitExceeded;
            const element = try arena.create(Element);
            element.* = .{
                .tag = tagOf(start),
                .local = start.name,
                .up = current,
                .first = null,
                .last = null,
                .next = null,
                .previous = null,
                .attributes = try arena.dupe(xml.Attribute, start.attributes),
                .text = "",
                .tail = "",
                .properties = &.{},
                .cost = 1,
                .commands = null,
            };
            if (current) |up| {
                element.previous = up.last;
                if (up.last) |last| last.next = element else up.first = element;
                up.last = element;
            } else root = element;
            if (start.get("id")) |id| {
                const entry = try ids.getOrPut(arena, id);
                if (!entry.found_existing) entry.value_ptr.* = element;
            }
            current = element;
        },
        .end => {
            const element = current.?;
            if (element.tag == .style and sheet.items.len != 0) {
                if (isSheet(element)) {
                    const parsed: css.Sheet = try .parse(arena, try sheet.toOwnedSlice(arena));
                    try rules.appendSlice(arena, parsed.rules);
                }
                sheet.clearRetainingCapacity();
            }
            current = element.up;
        },
        .text => |text| if (current) |element| {
            if (element.tag == .style) try sheet.appendSlice(arena, text);
            if (element.last) |last| last.tail = text else element.text = text;
        },
    };
    if (root == null or root.?.tag != .svg) return error.InvalidSvg;
    mem.sort(css.Rule, rules.items, {}, css.Rule.lessThan);
    var cascade: Cascade = .{
        .arena = arena,
        .rules = rules.items,
        .classes = try css.ClassIndex.init(arena, rules.items),
        .work = limits.style,
    };
    var next = root;
    while (next) |element| {
        try cascade.apply(element);
        next = element.first orelse after(element);
    }
    limits.style = cascade.work;
    return .{ .root = root.?, .ids = ids };
}

/// The next element in the document that is not inside this one.
pub fn after(start: *Element) ?*Element {
    var element = start;
    while (element.next == null) element = element.up orelse return null;
    return element.next;
}

fn tagOf(element: xml.Element) Tag {
    return switch (element.namespace) {
        .svg, .none => std.meta.stringToEnum(Tag, element.name) orelse .unknown,
        else => .unknown,
    };
}

fn isSheet(element: *const Element) bool {
    const kind = element.attribute("type") orelse return true;
    return kind.len == 0 or std.ascii.eqlIgnoreCase(kind, "text/css");
}

const Cascade = struct {
    arena: Allocator,
    rules: []const css.Rule,
    classes: ?css.ClassIndex,
    work: u64,
    properties: std.ArrayList(Property) = .empty,

    fn apply(self: *Cascade, element: *Element) !void {
        self.properties.clearRetainingCapacity();
        var link: ?xml.Namespace = null;
        for (element.attributes) |attr| {
            if (attr.namespace == .other) continue;
            const key = std.meta.stringToEnum(Key, attr.name) orelse continue;
            if (!key.isAttribute()) continue;
            if (key == .href) {
                // The one without a prefix counts, in either order.
                if (attr.namespace != .none and (attr.namespace != .xlink or link != null))
                    continue;
                if (link != null) for (self.properties.items) |*property| {
                    if (property.key == .href) property.value = attr.value;
                };
                if (link != null) continue;
                link = attr.namespace;
            }
            try self.properties.append(self.arena, .{ .key = key, .value = attr.value });
        }
        if (self.classes) |*index| {
            const list = element.attribute("class") orelse "";
            var it = try index.candidates(list, &self.work);
            while (it.next()) |i| try self.applyRule(element, self.rules[i]);
        } else for (self.rules) |rule| try self.applyRule(element, rule);
        if (element.attribute("style")) |style| {
            var declarations: css.Declarations = .init(style);
            while (declarations.next()) |declaration| try self.declare(declaration);
        }
        element.properties = try self.arena.dupe(Property, self.properties.items);
        // References read all but the outlines and pictures each time.
        var text: usize = 0;
        for (element.properties) |property| {
            if (property.key == .href and element.tag == .image) continue;
            switch (property.key) {
                .d, .path, .points => {},
                else => text += property.value.len,
            }
        }
        element.cost = 1 + text / 256;
    }

    fn applyRule(self: *Cascade, element: *const Element, rule: css.Rule) !void {
        if (!try css.matches(rule.selector, element, &self.work)) return;
        self.work = std.math.sub(u64, self.work, 4 * rule.declarations.len) catch
            return error.LimitExceeded;
        for (rule.declarations) |declaration| try self.declare(declaration);
    }

    fn declare(self: *Cascade, declaration: css.Declaration) !void {
        if (mem.eql(u8, declaration.name, "marker")) {
            for ([_]Key{ .@"marker-start", .@"marker-mid", .@"marker-end" }) |key|
                try self.set(key, declaration);
            return;
        }
        if (mem.eql(u8, declaration.name, "font")) {
            const font = FontStyle.Shorthand.parse(declaration.value) orelse return;
            for ([_]Key{
                .@"font-style", .@"font-variant", .@"font-weight",  .@"font-stretch",
                .@"font-size",  .@"font-family",  .@"font-kerning",
            }, [_]?[]const u8{
                font.style, font.variant, font.weight, font.stretch, font.size, font.family, null,
            }) |key, text| {
                var own = declaration;
                own.value = text orelse "normal";
                try self.set(key, own);
            }
            return;
        }
        const key = std.meta.stringToEnum(Key, declaration.name) orelse return;
        if (key.isProperty()) try self.set(key, declaration);
    }

    // As in resvg, the first important value stays.
    fn set(self: *Cascade, key: Key, declaration: css.Declaration) !void {
        const value: Property = .{
            .key = key,
            .important = declaration.important,
            .value = declaration.value,
        };
        for (self.properties.items) |*property| if (property.key == key) {
            if (!property.important) property.* = value;
            return;
        };
        try self.properties.append(self.arena, value);
    }
};
