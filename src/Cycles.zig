//! Finds the references between definitions that lead back to one of them, such
//! as a pattern that fills its own content. As in resvg, such a reference does
//! nothing, wherever the definition is drawn. Which one of a circle that is
//! depends only on the order of the document, not on what is drawn first.

const std = @import("std");

const Builder = @import("Builder.zig");
const Scope = Builder.Scope;
const Elements = @import("Elements.zig");
const Element = Elements.Element;
const Tag = Elements.Tag;
const value = @import("value.zig");

const Cycles = @This();

/// From the definition whose content has the reference to the other one.
const Link = struct { from: *const Element, to: *const Element };
const Targets = std.array_hash_map.Auto(*Element, void);

links: std.AutoHashMapUnmanaged(Link, void),
/// Definitions seen, and whether the search is still inside of them.
visits: std.AutoHashMapUnmanaged(*const Element, bool),
is_done: bool,

pub const empty: Cycles = .{ .links = .empty, .visits = .empty, .is_done = false };

/// Few files refer to a definition from another one, so search when the first does.
pub fn has(self: *Cycles, builder: *Builder, from: *const Element, to: *Element) !bool {
    if (!self.is_done) {
        // How deep it goes says nothing about what is being drawn.
        const depth, const deepest = .{ builder.depth, builder.deepest };
        defer {
            builder.depth = depth;
            builder.deepest = deepest;
        }
        builder.depth = 0;
        var next: ?*Element = builder.elements.root;
        while (next) |e| : (next = e.first orelse Elements.after(e))
            if (isDefinition(e.tag)) try self.visit(builder, e);
        self.is_done = true;
    }
    return self.links.contains(.{ .from = from, .to = try contentOf(builder, to) });
}

fn visit(self: *Cycles, builder: *Builder, start: *Element) !void {
    const Step = struct { from: *Element, targets: []const *Element };
    var stack: std.ArrayList(Step) = .empty;
    var next: ?*Element = try contentOf(builder, start);
    if (self.visits.contains(next.?)) return;
    while (true) {
        if (next) |e| {
            try self.visits.put(builder.scratch, e, true);
            var targets: Targets = .empty;
            try self.collect(builder, e, &targets);
            try stack.append(builder.scratch, .{ .from = e, .targets = targets.keys() });
            next = null;
        }
        const step = if (stack.items.len != 0) &stack.items[stack.items.len - 1] else return;
        if (step.targets.len == 0) {
            try self.visits.put(builder.scratch, step.from, false);
            _ = stack.pop();
            continue;
        }
        const target = step.targets[0];
        step.targets = step.targets[1..];
        if (self.visits.get(target)) |is_open| {
            if (is_open)
                try self.links.put(builder.scratch, .{ .from = step.from, .to = target }, {});
        } else next = target;
    }
}

/// The definitions that the content of one refers to, in order.
fn collect(self: *Cycles, builder: *Builder, e: *Element, targets: *Targets) !void {
    const scope = try builder.place(e);
    switch (e.tag) {
        .clipPath => try add(builder, scope, .@"clip-path", .clipPath, targets),
        .mask => try add(builder, scope, .mask, .mask, targets),
        // FilterBuilder.zig looks for circles through the images in a filter.
        .filter => return,
        else => {},
    }
    try self.children(builder, scope, e.tag == .clipPath, targets);
}

fn children(
    self: *Cycles,
    builder: *Builder,
    scope: *const Scope,
    is_clip: bool,
    targets: *Targets,
) Builder.Error!void {
    var it = scope.element.first;
    while (it) |child| : (it = child.next) switch (child.tag) {
        .symbol, .defs, .unknown => {},
        else => if (!isDefinition(child.tag))
            try self.element(builder, &.init(builder, child, scope), is_clip, targets),
    };
}

fn element(
    self: *Cycles,
    builder: *Builder,
    scope: *const Scope,
    is_clip: bool,
    targets: *Targets,
) Builder.Error!void {
    try builder.count(scope.element.cost);
    try builder.enter();
    defer builder.depth -= 1;
    try add(builder, scope, .@"clip-path", .clipPath, targets);
    if (!is_clip) {
        try add(builder, scope, .mask, .mask, targets);
        for ([_]value.Paint{ scope.style.fill, scope.style.stroke }) |paint| {
            if (paint == .server) if (builder.elements.ids.get(paint.server.id)) |target|
                if (target.tag == .pattern) try put(builder, target, targets);
        }
        switch (scope.element.tag) {
            .circle, .ellipse, .line, .path, .polygon, .polyline, .rect => {
                for (scope.style.markers) |target| if (target) |marker|
                    if (marker.tag == .marker) try put(builder, marker, targets);
            },
            else => {},
        }
    }
    if (scope.element.tag != .use) return self.children(builder, scope, is_clip, targets);
    const target = builder.useTarget(scope) orelse return;
    if (target.tag != .defs and !isDefinition(target.tag))
        try self.element(builder, &.init(builder, target, scope), is_clip, targets);
}

fn add(
    builder: *Builder,
    scope: *const Scope,
    key: Elements.Key,
    tag: Tag,
    targets: *Targets,
) !void {
    const target = builder.linked(scope.get(key)) orelse return;
    if (target.tag == tag) try put(builder, target, targets);
}

fn put(builder: *Builder, target: *Element, targets: *Targets) !void {
    try targets.put(builder.scratch, try contentOf(builder, target), {});
}

/// A pattern without content takes that of another one.
pub fn contentOf(builder: *Builder, e: *Element) !*Element {
    if (e.tag != .pattern) return e;
    var buffer: [64]*Element = undefined;
    for (try builder.templates(e, &buffer)) |link| {
        if (link.tag != .pattern) break;
        if (link.hasContent()) return link;
    }
    return e;
}

fn isDefinition(tag: Tag) bool {
    return switch (tag) {
        .clipPath, .filter, .marker, .mask, .pattern => true,
        else => false,
    };
}
