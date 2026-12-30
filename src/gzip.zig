//! Compressed files, as in `.svgz`. Reading them needs the build option `gzip`.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const compress = @import("compress");
const options = @import("options");

pub const Error = Allocator.Error || error{ InvalidGzip, UnsupportedGzip, LimitExceeded };

/// The content of a compressed file, or any other file as it is. The limit
/// loses the bytes that come out, even if they turn out to be broken.
pub fn unpack(arena: Allocator, bytes: []const u8, max: *usize) Error![]const u8 {
    if (!std.mem.startsWith(u8, bytes, "\x1f\x8b")) return bytes;
    if (!options.gzip) return error.UnsupportedGzip;
    const Reader = compress.gzip.Reader;
    // A header and a trailer.
    if (bytes.len < 18) return error.InvalidGzip;
    var out: std.ArrayList(u8) = .empty;
    const buffer = try arena.create(Reader.Buffer);
    var input: Io.Reader = .fixed(bytes);
    var reader: Reader = .init(&input, buffer);
    defer max.* -|= out.items.len;
    // One more shows that there are too many.
    reader.reader.appendRemaining(arena, &out, .limited(max.* +| 1)) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.StreamTooLong => return error.LimitExceeded,
        error.ReadFailed => return error.InvalidGzip,
    };
    return out.items;
}
