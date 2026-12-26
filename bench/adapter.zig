const std = @import("std");
const Io = std.Io;

const Document = @import("svg").Document;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3 and args.len != 4) return error.InvalidArguments;
    const size = try std.fmt.parseInt(u16, args[1], 10);
    const bytes = try Io.Dir.cwd().readFileAlloc(init.io, args[2], arena, .limited(16 << 20));
    const pixels = try arena.alloc(u8, @as(usize, size) * size * 4);
    // As an app would that draws one icon after another.
    var memory: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer memory.deinit();
    const unsupported = draw(&memory, bytes, size, pixels) catch |err| {
        std.debug.print("{t}\n", .{err});
        std.process.exit(2);
    };
    if (unsupported.count() != 0) {
        var features = unsupported.iterator();
        while (features.next()) |feature| std.debug.print("{t} ", .{feature});
        std.debug.print("\n", .{});
        std.process.exit(2);
    }
    if (args.len == 4) {
        const iterations = try std.fmt.parseInt(u32, args[3], 10);
        const expected = try arena.dupe(u8, pixels);
        const start = Io.Clock.cpu_process.now(init.io);
        for (0..iterations) |_| {
            _ = try draw(&memory, bytes, size, pixels);
            std.mem.doNotOptimizeAway(pixels.ptr);
        }
        const elapsed = start.durationTo(Io.Clock.cpu_process.now(init.io)).nanoseconds;
        if (!std.mem.eql(u8, pixels, expected)) return error.InconsistentOutput;
        std.debug.print("{d} {d}\n", .{ elapsed, memory.queryCapacity() });
    }
    try Io.File.stdout().writeStreamingAll(init.io, pixels);
}

fn draw(
    memory: *std.heap.ArenaAllocator,
    bytes: []const u8,
    size: usize,
    pixels: []u8,
) !Document.Features {
    _ = memory.reset(.retain_capacity);
    const gpa = memory.allocator();
    const document: Document = try .parse(gpa, bytes, .{});
    try document.render(gpa, .{
        .pixels = pixels,
        .width = size,
        .height = size,
        .format = .bgra8_premul,
    });
    return document.unsupported;
}
