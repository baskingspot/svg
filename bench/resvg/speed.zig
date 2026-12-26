//! Time and memory of svg for each file in a list. See README.md.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const Document = @import("svg").Document;

const FontDirectory = @import("FontDirectory.zig");
const Neighbors = @import("renderer.zig").Neighbors;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 4) return error.InvalidArguments;
    const is_memory = std.mem.eql(u8, args[1], "memory");
    var directory: FontDirectory = .{ .io = io, .path = args[3] };
    const fonts = directory.fonts();
    // Read them now, where they last.
    _ = try fonts.select(fonts.context, arena, &.{ .families = &.{} });
    if (directory.failure) |err| return err;

    var buffer: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writer(io, &buffer);
    const out = &stdout.interface;
    defer out.flush() catch {};
    const malloc = std.heap.c_allocator;
    var count: Count = .{};
    const gpa = if (is_memory) count.allocator() else malloc;
    const list = try Io.Dir.cwd().readFileAlloc(io, args[2], arena, .unlimited);
    var lines = std.mem.tokenizeScalar(u8, list, '\n');
    while (lines.next()) |line| {
        const number, const path = std.mem.cutScalar(u8, line, ' ') orelse return error.InvalidList;
        const width = try std.fmt.parseInt(usize, number, 10);
        const bytes = try Io.Dir.cwd().readFileAlloc(io, path, malloc, .unlimited);
        defer malloc.free(bytes);
        var neighbors: Neighbors = .{ .io = io, .path = path };
        const options: Document.Options = .{
            .loader = .{ .context = &neighbors, .load = Neighbors.load },
            .fonts = fonts,
        };
        count.peak = 0;
        var document = Document.parse(gpa, bytes, options) catch {
            try out.writeAll("-\n");
            continue;
        };
        defer document.deinit(gpa);
        const parse_peak = count.peak;

        const across: f32 = @floatFromInt(width);
        const rounded = @max(1, @round(across * document.height / document.width));
        const height: usize = @intFromFloat(rounded);
        const pixels = try malloc.alloc(u8, width * height * 4);
        defer malloc.free(pixels);
        const target: Document.Target = .{
            .pixels = pixels,
            .width = width,
            .height = height,
            .format = .rgba8_premul,
        };
        try document.render(gpa, target);
        if (is_memory) {
            try out.print("{d} {d}\n", .{ parse_peak, count.peak });
            continue;
        }
        var parsing: Samples = .{ .io = io };
        while (parsing.wantsMore()) {
            const start = now(io);
            var other: Document = try .parse(gpa, bytes, options);
            other.deinit(gpa);
            parsing.add(start);
        }
        var drawing: Samples = .{ .io = io };
        while (drawing.wantsMore()) {
            const start = now(io);
            try document.render(gpa, target);
            drawing.add(start);
        }
        try out.print("{d} {d}\n", .{ parsing.median(), drawing.median() });
    }
}

/// CPU time of the process.
fn now(io: Io) Io.Timestamp {
    return Io.Clock.cpu_process.now(io);
}

const Samples = struct {
    io: Io,
    items: [2000]i96 = undefined,
    len: usize = 0,
    all: i96 = 0,

    fn wantsMore(self: *const Samples) bool {
        return self.len < 3 or (self.all < 20 * std.time.ns_per_ms and self.len < self.items.len);
    }

    fn add(self: *Samples, start: Io.Timestamp) void {
        const time = start.durationTo(now(self.io)).nanoseconds;
        self.items[self.len] = time;
        self.len += 1;
        self.all += time;
    }

    fn median(self: *Samples) i96 {
        std.mem.sort(i96, self.items[0..self.len], {}, std.sort.asc(i96));
        return self.items[self.len / 2];
    }
};

/// Counts the bytes that live on top of malloc.
const Count = struct {
    live: usize = 0,
    peak: usize = 0,

    const child = std.heap.c_allocator;

    fn allocator(self: *Count) Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }

    fn change(context: *anyopaque, old: usize, new: usize) void {
        const self: *Count = @ptrCast(@alignCast(context));
        self.live = self.live - old + new;
        self.peak = @max(self.peak, self.live);
    }

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, address: usize) ?[*]u8 {
        const result = child.rawAlloc(len, alignment, address) orelse return null;
        change(context, 0, len);
        return result;
    }

    fn resize(
        context: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        len: usize,
        address: usize,
    ) bool {
        if (!child.rawResize(memory, alignment, len, address)) return false;
        change(context, memory.len, len);
        return true;
    }

    fn remap(
        context: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        len: usize,
        address: usize,
    ) ?[*]u8 {
        const result = child.rawRemap(memory, alignment, len, address) orelse return null;
        change(context, memory.len, len);
        return result;
    }

    fn free(
        context: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        address: usize,
    ) void {
        child.rawFree(memory, alignment, address);
        change(context, memory.len, 0);
    }
};
