//! Finds the masks that would lead back to themselves. Whichever element shows
//! a circle of masks first, the same reference in it does nothing, as in resvg.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Elements = @import("Elements.zig");
const Element = Elements.Element;
const value = @import("value.zig");

/// Elements inside masks whose own mask is one that is being followed already.
pub const Closing = std.AutoHashMapUnmanaged(*const Element, void);

/// Look at each element at most once, starting from the masks in document order.
pub fn find(gpa: Allocator, elements: *const Elements) Allocator.Error!Closing {
    var search: Search = .{ .gpa = gpa, .elements = elements };
    defer search.states.deinit(gpa);
    defer search.stack.deinit(gpa);
    var it: ?*Element = elements.root;
    while (it) |e| : (it = e.first orelse Elements.after(e))
        if (e.tag == .mask) try search.follow(e);
    return search.closing;
}

const Search = struct {
    gpa: Allocator,
    elements: *const Elements,
    states: std.AutoHashMapUnmanaged(*const Element, enum { open, done }) = .empty,
    /// Elements on the way to the current one, with what is left to look at in each.
    stack: std.ArrayList(struct { element: *Element, mask_done: bool, next: ?*Element }) = .empty,
    closing: Closing = .empty,

    fn follow(self: *Search, start: *Element) !void {
        try self.push(start);
        while (self.stack.items.len != 0) {
            const top = &self.stack.items[self.stack.items.len - 1];
            const e = top.element;
            if (!top.mask_done) {
                top.mask_done = true;
                if (self.maskOf(e)) |mask| {
                    if (self.states.get(mask) == .open) {
                        try self.closing.put(self.gpa, e, {});
                    } else try self.push(mask);
                }
            } else if (top.next) |child| {
                top.next = child.next;
                switch (child.tag) {
                    // These draw only where something refers to them.
                    .clipPath, .defs, .filter, .marker, .mask, .pattern, .symbol => {},
                    else => try self.push(child),
                }
            } else {
                try self.states.put(self.gpa, e, .done);
                self.stack.items.len -= 1;
                if (e.tag == .use) if (self.elements.ids.get(
                    value.href(e.get(.href) orelse continue) orelse continue,
                )) |target| if (target.tag != .mask) try self.push(target);
            }
        }
    }

    fn push(self: *Search, e: *Element) !void {
        const entry = try self.states.getOrPut(self.gpa, e);
        if (entry.found_existing) return;
        entry.value_ptr.* = .open;
        try self.stack.append(self.gpa, .{ .element = e, .mask_done = false, .next = e.first });
    }

    fn maskOf(self: *const Search, e: *const Element) ?*Element {
        const id = value.url(e.get(.mask) orelse return null) orelse return null;
        const mask = self.elements.ids.get(id) orelse return null;
        return if (mask.tag == .mask) mask else null;
    }
};
