//! An SVG renderer in Zig that draws what resvg draws to caller-owned pixels, with no C.

const options = @import("options");

pub const Document = @import("Document.zig");

test {
    _ = Document;
    _ = @import("css.zig");
    _ = @import("filter.zig");
    _ = @import("search_test.zig");
    if (options.text) _ = @import("text_test.zig");
    _ = @import("value.zig");
    _ = @import("xml.zig");
}
