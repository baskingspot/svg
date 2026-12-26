const std = @import("std");
const Io = std.Io;

const svg = @import("svg");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3 and args.len != 4) return error.InvalidArguments;
    const size = try std.fmt.parseInt(u16, args[1], 10);
    if (size == 0 or size > 256) return error.InvalidSize;
    const bytes = try Io.Dir.cwd().readFileAlloc(init.io, args[2], arena, .limited(16 << 20));
    const pixels = try arena.alloc(u8, @as(usize, size) * size * 4);
    @memset(pixels, 0);
    var scratch: svg.Scratch = undefined;
    svg.render(bytes, &scratch, size, size, pixels, 0xff000000) catch |err| {
        std.debug.print("{s}\n", .{@errorName(err)});
        std.process.exit(2);
    };
    if (args.len == 4) {
        const iterations = try std.fmt.parseInt(u32, args[3], 10);
        const expected = try arena.dupe(u8, pixels);
        const start = Io.Clock.cpu_process.now(init.io);
        for (0..iterations) |_| {
            try svg.render(bytes, &scratch, size, size, pixels, 0xff000000);
            std.mem.doNotOptimizeAway(pixels.ptr);
        }
        const elapsed = start.durationTo(Io.Clock.cpu_process.now(init.io)).nanoseconds;
        if (!std.mem.eql(u8, pixels, expected)) return error.InconsistentOutput;
        std.debug.print("{d} {d}\n", .{ elapsed, @sizeOf(svg.Scratch) });
    }
    try Io.File.stdout().writeStreamingAll(init.io, pixels);
}
