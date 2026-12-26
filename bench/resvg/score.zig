//! Draw every file of resvg's test suite and compare it with the image that
//! resvg keeps next to it. See README.md.

const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const Allocator = std.mem.Allocator;

const image = @import("image");

const renderer = @import("renderer.zig");

/// How far a channel may lie outside what the other image has around that pixel.
/// No two renderers smooth edges alike, but both blend the same colors there.
const color_tolerance = 24;
const color_pixels_max = 20;
/// Edges may still not differ this much along their whole length, as they do
/// where only one image smooths them.
const edge_tolerance = 96;
const edge_pixels_max = 100;
const seconds_max = 20;

const matched_path = "matched.txt";
const excused_path = "excused.txt";

const Verdict = enum { matched, refused, wrong, excused, crashed };
const Counts = std.EnumArray(Verdict, usize);
const Result = struct { verdict: Verdict = .crashed, detail: []const u8 = "" };

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    var buffer: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writer(io, &buffer);
    const out = &stdout.interface;
    defer out.flush() catch {};
    // One file per process, so a crash costs only that file.
    if (args.len == 3 and mem.eql(u8, args[1], "--one")) {
        const result = try compare(arena, io, args[2]);
        try out.print("{t} {s}", .{ result.verdict, result.detail });
        return 0;
    }
    if (args.len < 2 or args.len > 3) return usage();
    const suite = args[1];
    const option = if (args.len == 3) args[2] else "";
    const add = mem.eql(u8, option, "--add");
    if (!add and mem.startsWith(u8, option, "-")) return usage();
    const filter = if (add) "" else option;

    const names = try find(arena, io, suite, filter);
    if (names.len == 0) {
        std.debug.print("no file of the suite starts with {s}\n", .{filter});
        return 1;
    }
    const listed = try readList(arena, io, matched_path);
    const excuses = try readList(arena, io, excused_path);
    var run: Run = .{
        .arena = arena,
        .io = io,
        .suite = suite,
        .exe = try std.process.executablePathAlloc(io, arena),
        .names = names,
        .results = try arena.alloc(Result, names.len),
    };
    var group: Io.Group = .init;
    for (0..try std.Thread.getCpuCount()) |_| group.async(io, Run.work, .{&run});
    try group.await(io);
    if (run.failure) |err| return err;

    for (names, run.results) |name, *result| {
        const reason = excuses.get(name) orelse continue;
        if (result.verdict == .wrong or result.verdict == .refused)
            result.* = .{ .verdict = .excused, .detail = reason };
    }
    if (filter.len != 0) for (names, run.results) |name, result|
        try out.print("{t:<8} {s}  {s}\n", .{ result.verdict, name, result.detail });
    try table(out, names, run.results);

    var lost: usize = 0;
    var new: std.ArrayList([]const u8) = .empty;
    for (names, run.results) |name, result| {
        const is_listed = listed.contains(name);
        if (result.verdict == .matched and !is_listed) try new.append(arena, name);
        if (result.verdict == .matched or !is_listed) continue;
        if (lost == 0) try out.writeAll("\nNo longer match:\n");
        lost += 1;
        try out.print("  {s}  {t} {s}\n", .{ name, result.verdict, result.detail });
    }
    if (filter.len == 0) for ([_]List{ listed, excuses }) |list| for (list.keys()) |name| {
        for (names) |other| {
            if (mem.eql(u8, name, other)) break;
        } else {
            lost += 1;
            try out.print("\nListed, but not in the suite: {s}\n", .{name});
        }
    };
    if (add) {
        try new.appendSlice(arena, listed.keys());
        mem.sort([]const u8, new.items, {}, before);
        const text = try mem.join(arena, "\n", new.items);
        try Io.Dir.cwd().writeFile(io, .{
            .sub_path = matched_path,
            .data = try mem.concat(arena, u8, &.{ text, "\n" }),
        });
        try out.print("\nAdded {d} to {s}.\n", .{ new.items.len - listed.count(), matched_path });
    } else if (new.items.len != 0) {
        try out.writeAll("\nNew matches, which `just score --add` lists:\n");
        for (new.items) |name| try out.print("  {s}\n", .{name});
    }
    return if (lost == 0) 0 else 1;
}

fn usage() u8 {
    std.debug.print("usage: just score [--add | the start of a path in the suite]\n", .{});
    return 1;
}

const Run = struct {
    arena: Allocator,
    io: Io,
    suite: []const u8,
    exe: []const u8,
    names: []const []const u8,
    results: []Result,
    next: std.atomic.Value(usize) = .init(0),
    failure: ?anyerror = null,

    fn work(self: *Run) void {
        while (true) {
            const i = self.next.fetchAdd(1, .monotonic);
            if (i >= self.names.len) return;
            self.results[i] = self.one(self.names[i]) catch |err| {
                self.failure = err;
                return;
            };
        }
    }

    fn one(self: *Run, name: []const u8) !Result {
        const path = try Io.Dir.path.join(self.arena, &.{ self.suite, name });
        const child = std.process.run(self.arena, self.io, .{
            .argv = &.{ self.exe, "--one", path },
            .timeout = .{ .duration = .{ .raw = .fromSeconds(seconds_max), .clock = .awake } },
        }) catch |err| switch (err) {
            error.Timeout => return .{ .detail = "took too long" },
            else => |other| return other,
        };
        if (!child.term.success()) return .{
            .detail = mem.sliceTo(child.stderr, '\n'),
        };
        const verdict, const detail = mem.cutScalar(u8, child.stdout, ' ') orelse
            return error.InvalidOutput;
        return .{
            .verdict = std.meta.stringToEnum(Verdict, verdict) orelse return error.InvalidOutput,
            .detail = detail,
        };
    }
};

/// Paths below the suite, sorted.
fn find(arena: Allocator, io: Io, suite: []const u8, filter: []const u8) ![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    var dir = try Io.Dir.cwd().openDir(io, suite, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(arena);
    while (try walker.next(io)) |entry| {
        if (!mem.endsWith(u8, entry.path, ".svg")) continue;
        if (mem.startsWith(u8, entry.path, filter))
            try names.append(arena, try arena.dupe(u8, entry.path));
    }
    mem.sort([]const u8, names.items, {}, before);
    return names.items;
}

fn before(_: void, a: []const u8, b: []const u8) bool {
    return mem.lessThan(u8, a, b);
}

const List = std.array_hash_map.String([]const u8);

/// One path per line, and after a space what there is to say about it.
fn readList(arena: Allocator, io: Io, path: []const u8) !List {
    var list: List = .empty;
    const bytes = try Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited);
    var lines = mem.tokenizeScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        const name, const note = mem.cutScalar(u8, line, ' ') orelse .{ line, "" };
        try list.put(arena, name, note);
    }
    return list;
}

fn table(out: *Io.Writer, names: []const []const u8, results: []const Result) !void {
    try out.print("{s:<42}", .{""});
    for (std.enums.values(Verdict)) |verdict| try out.print("{t:>8}", .{verdict});
    try out.writeAll("\n");
    var total: Counts = .initFill(0);
    var counts: Counts = .initFill(0);
    for (names, results, 1..) |name, result, end| {
        counts.getPtr(result.verdict).* += 1;
        total.getPtr(result.verdict).* += 1;
        const dir = Io.Dir.path.dirname(name).?;
        if (end < names.len and mem.eql(u8, dir, Io.Dir.path.dirname(names[end]).?)) continue;
        try row(out, dir, &counts);
        counts = .initFill(0);
    }
    try row(out, "all", &total);
}

fn row(out: *Io.Writer, name: []const u8, counts: *const Counts) !void {
    try out.print("{s:<42}", .{name});
    for (counts.values) |count| try out.print("{d:>8}", .{count});
    try out.writeAll("\n");
}

fn compare(arena: Allocator, io: Io, path: []const u8) !Result {
    const bytes = try Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited);
    const png = try mem.concat(arena, u8, &.{ mem.cutSuffix(u8, path, "svg").?, "png" });
    const theirs = try decode(arena, try Io.Dir.cwd().readFileAlloc(io, png, arena, .unlimited));
    const ours: Picture = .{
        .pixels = renderer.draw(arena, bytes, theirs.width, theirs.height) catch |err|
            return .{ .verdict = .refused, .detail = @errorName(err) },
        .width = theirs.width,
        .height = theirs.height,
    };
    var colors: usize = 0;
    var edges: usize = 0;
    for (0..ours.height) |y| for (0..ours.width) |x| {
        const a = ours.at(x, y);
        const b = theirs.at(x, y);
        if (@reduce(.Max, @abs(a - b)) > edge_tolerance) edges += 1;
        // Both ways, or a thin line that only one image has would pass.
        const distance = @max(theirs.distance(x, y, a), ours.distance(x, y, b));
        if (distance > color_tolerance) colors += 1;
    };
    return .{
        .verdict = if (colors <= color_pixels_max and edges <= edge_pixels_max)
            .matched
        else
            .wrong,
        .detail = try arena.print(
            "{d} pixels differ in color, {d} at an edge",
            .{ colors, edges },
        ),
    };
}

const Pixel = @Vector(4, i32);

const Picture = struct {
    /// Premultiplied BGRA8.
    pixels: []const u8,
    width: usize,
    height: usize,

    fn at(self: *const Picture, x: usize, y: usize) Pixel {
        return @as(@Vector(4, u8), self.pixels[(y * self.width + x) * 4 ..][0..4].*);
    }

    /// How far a color lies outside the range of the pixel and its neighbors.
    fn distance(self: *const Picture, x: usize, y: usize, color: Pixel) i32 {
        var low = self.at(x, y);
        var high = low;
        for (y -| 1..@min(y + 2, self.height)) |ny| for (x -| 1..@min(x + 2, self.width)) |nx| {
            low = @min(low, self.at(nx, ny));
            high = @max(high, self.at(nx, ny));
        };
        return @reduce(.Max, @max(low - color, color - high));
    }
};

fn decode(arena: Allocator, bytes: []const u8) !Picture {
    var reader: Io.Reader = .fixed(bytes);
    var decoder: image.png.Decoder = .init(&reader, .{});
    const config = try decoder.decodeConfig();
    const len = image.PixelBuffer.len(.bgra8_premul, config.width, config.height).?;
    const pixels = try arena.alloc(u8, len);
    const target: image.PixelBuffer = try .init(pixels, .bgra8_premul, config.width, config.height);
    const work = try arena.alloc(u8, config.work_len);
    _ = try decoder.decodeFrame(target, work) orelse return error.NoImage;
    return .{ .pixels = pixels, .width = config.width, .height = config.height };
}
