//! Document parsing and rendering benchmarks with no external files or features.

const svg = @import("svg");
const Document = svg.Document;
const testingx = @import("testingx");

pub fn benchmarkMain(b: *testingx.B) !void {
    try b.add("Document/Parse", benchmarkDocumentParse);
    try b.add("Document/Render", benchmarkDocumentRender);
}

const source =
    "<svg xmlns='http://www.w3.org/2000/svg' width='64' height='64' viewBox='0 0 64 64'>" ++
    "<defs><linearGradient id='g'><stop stop-color='#123456'/>" ++
    "<stop offset='1' stop-color='#abcdef'/></linearGradient></defs>" ++
    "<rect x='2' y='2' width='60' height='60' fill='url(#g)'/>" ++
    "<circle cx='32' cy='32' r='20' fill='#33669988' stroke='white' stroke-width='2'/>" ++
    "<path d='M8 52C20 20 44 20 56 52Z' fill='#cc442288'/></svg>";

pub fn benchmarkDocumentParse(b: *testingx.B) !void {
    var sink: u64 = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        var document: Document = try .parse(b.allocator, b.blackBox(source), .{});
        sink +%= @intFromFloat(document.width);
        document.deinit(b.allocator);
    }
}

pub fn benchmarkDocumentRender(b: *testingx.B) !void {
    var document: Document = try .parse(b.allocator, source, .{});
    defer document.deinit(b.allocator);
    var pixels: [64 * 64 * 4]u8 = undefined;
    var sink: u64 = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        try document.render(b.allocator, .{
            .pixels = &pixels,
            .width = 64,
            .height = 64,
        });
        sink +%= pixels[pixels.len - 1];
    }
}
