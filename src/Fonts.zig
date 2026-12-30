//! Where Document gets its fonts. svg never opens any itself, nor looks for
//! those of the system.

const std = @import("std");
const Allocator = std.mem.Allocator;

context: ?*anyopaque = null,
/// Return the face that suits a request best, or null to leave out its text.
/// The bytes must last until parse returns, as they do if they come from the arena.
select: *const fn (
    context: ?*anyopaque,
    arena: Allocator,
    request: *const Request,
) Allocator.Error!?Face,
/// Return a face for a character that those tried cannot draw, or null if there
/// is none. The first of them came from select. Without this function, a box
/// stands for the character.
fallback: ?*const fn (
    context: ?*anyopaque,
    arena: Allocator,
    request: *const Request,
    character: u21,
    tried: []const Face,
) Allocator.Error!?Face = null,

/// An OpenType font.
// ast-grep-ignore: public-struct-field-default -- OpenType schema: collection index zero
pub const Face = struct {
    bytes: []const u8,
    /// Which one of a collection.
    index: u16 = 0,

    pub fn eql(a: Face, b: Face) bool {
        return a.bytes.ptr == b.bytes.ptr and a.bytes.len == b.bytes.len and a.index == b.index;
    }
};

// ast-grep-ignore: public-struct-field-default -- options: normal font request
pub const Request = struct {
    /// The best one first. Empty if the file names none.
    families: []const Family,
    /// From 1 to 1000, where 400 is normal and 700 is bold. svg also sets this
    /// and the rest on the axes of a variable font.
    weight: u16 = 400,
    stretch: Stretch = .normal,
    slant: Slant = .normal,
};

pub const Family = union(enum) {
    serif,
    sans_serif,
    cursive,
    fantasy,
    monospace,
    name: []const u8,
};

pub const Stretch = enum {
    ultra_condensed,
    extra_condensed,
    condensed,
    semi_condensed,
    normal,
    semi_expanded,
    expanded,
    extra_expanded,
    ultra_expanded,

    /// Of the normal width.
    pub fn percent(stretch: Stretch) f32 {
        return switch (stretch) {
            .ultra_condensed => 50,
            .extra_condensed => 62.5,
            .condensed => 75,
            .semi_condensed => 87.5,
            .normal => 100,
            .semi_expanded => 112.5,
            .expanded => 125,
            .extra_expanded => 150,
            .ultra_expanded => 200,
        };
    }
};

pub const Slant = enum { normal, italic, oblique };
