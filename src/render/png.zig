//! PNG, both ways. `decode` reads icon-sized artwork into RGBA8. `encodeRgba`
//! writes uncompressed deflate, for screenshots and golden-image debugging.

const std = @import("std");
pub const Image = @import("backend.zig").Image;

fn chunk(out: *std.ArrayListUnmanaged(u8), gpa: std.mem.Allocator, kind: *const [4]u8, data: []const u8) !void {
    var len: [4]u8 = undefined;
    std.mem.writeInt(u32, &len, @intCast(data.len), .big);
    try out.appendSlice(gpa, &len);
    try out.appendSlice(gpa, kind);
    try out.appendSlice(gpa, data);
    var crc = std.hash.Crc32.init();
    crc.update(kind);
    crc.update(data);
    var c: [4]u8 = undefined;
    std.mem.writeInt(u32, &c, crc.final(), .big);
    try out.appendSlice(gpa, &c);
}

/// Encode tightly packed RGBA8 pixels. Caller frees the result.
pub fn encodeRgba(gpa: std.mem.Allocator, rgba: []const u8, width: u32, height: u32) ![]u8 {
    std.debug.assert(rgba.len == @as(usize, width) * height * 4);

    // Raw scanlines, each prefixed by filter type 0.
    const row_bytes = @as(usize, width) * 4;
    const raw = try gpa.alloc(u8, (row_bytes + 1) * height);
    defer gpa.free(raw);
    for (0..height) |y| {
        raw[y * (row_bytes + 1)] = 0;
        @memcpy(raw[y * (row_bytes + 1) + 1 ..][0..row_bytes], rgba[y * row_bytes ..][0..row_bytes]);
    }

    // zlib stream of stored blocks.
    var z: std.ArrayListUnmanaged(u8) = .empty;
    defer z.deinit(gpa);
    try z.appendSlice(gpa, &.{ 0x78, 0x01 });
    var off: usize = 0;
    while (off < raw.len or off == 0) {
        const n = @min(raw.len - off, 65535);
        const final: u8 = if (off + n >= raw.len) 1 else 0;
        var hdr: [5]u8 = undefined;
        hdr[0] = final;
        std.mem.writeInt(u16, hdr[1..3], @intCast(n), .little);
        std.mem.writeInt(u16, hdr[3..5], ~@as(u16, @intCast(n)), .little);
        try z.appendSlice(gpa, &hdr);
        try z.appendSlice(gpa, raw[off..][0..n]);
        off += n;
        if (final == 1) break;
    }
    var adler: [4]u8 = undefined;
    std.mem.writeInt(u32, &adler, std.hash.Adler32.hash(raw), .big);
    try z.appendSlice(gpa, &adler);

    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, &.{ 0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A });
    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], width, .big);
    std.mem.writeInt(u32, ihdr[4..8], height, .big);
    ihdr[8] = 8; // bit depth
    ihdr[9] = 6; // RGBA
    ihdr[10] = 0;
    ihdr[11] = 0;
    ihdr[12] = 0;
    try chunk(&out, gpa, "IHDR", &ihdr);
    try chunk(&out, gpa, "IDAT", z.items);
    try chunk(&out, gpa, "IEND", &.{});
    return out.toOwnedSlice(gpa);
}

pub const DecodeError = error{
    NotPng,
    /// Cut short, or the fields contradict each other.
    BadPng,
    /// A form `decode` does not read: interlaced, or 16 bits per channel.
    UnsupportedPng,
    ImageTooLarge,
    OutOfMemory,
};

/// Widest and tallest image `decode` accepts.
pub const max_decode_side = 8192;

const signature = [_]u8{ 0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A };

/// Decode a PNG into straight-alpha RGBA8 (free with `Image.deinit`). Reads
/// grey, RGB, palette and alpha images of up to 8 bits per channel, with
/// `tRNS` transparency for palettes. Checksums are not verified.
pub fn decode(gpa: std.mem.Allocator, bytes: []const u8) DecodeError!Image {
    if (bytes.len < signature.len or !std.mem.eql(u8, bytes[0..signature.len], &signature)) return error.NotPng;
    var width: u32 = 0;
    var height: u32 = 0;
    var depth: u8 = 0;
    var color: u8 = 0;
    var palette: []const u8 = "";
    var alpha: []const u8 = "";
    var data: std.ArrayListUnmanaged(u8) = .empty;
    defer data.deinit(gpa);

    var at: usize = signature.len;
    while (true) {
        if (bytes.len - at < 12) return error.BadPng;
        const len: usize = std.mem.readInt(u32, bytes[at..][0..4], .big);
        if (len > bytes.len - at - 12) return error.BadPng;
        const kind = bytes[at + 4 ..][0..4];
        const body = bytes[at + 8 ..][0..len];
        at += 12 + len;
        if (std.mem.eql(u8, kind, "IHDR")) {
            if (len != 13 or width != 0) return error.BadPng;
            width = std.mem.readInt(u32, body[0..4], .big);
            height = std.mem.readInt(u32, body[4..8], .big);
            depth = body[8];
            color = body[9];
            if (width == 0 or height == 0) return error.BadPng;
            if (width > max_decode_side or height > max_decode_side) return error.ImageTooLarge;
            if (body[10] != 0 or body[11] != 0) return error.BadPng;
            if (body[12] != 0) return error.UnsupportedPng;
        } else if (std.mem.eql(u8, kind, "PLTE")) {
            if (len % 3 != 0 or len > 768) return error.BadPng;
            palette = body;
        } else if (std.mem.eql(u8, kind, "tRNS")) {
            alpha = body;
        } else if (std.mem.eql(u8, kind, "IDAT")) {
            try data.appendSlice(gpa, body);
        } else if (std.mem.eql(u8, kind, "IEND")) break;
    }
    if (width == 0) return error.BadPng;

    const channels: usize = switch (color) {
        0, 3 => 1,
        2 => 3,
        4 => 2,
        6 => 4,
        else => return error.BadPng,
    };
    const small = color == 0 or color == 3;
    if (depth != 8 and !(small and (depth == 1 or depth == 2 or depth == 4))) return error.UnsupportedPng;
    if (color == 3 and palette.len == 0) return error.BadPng;

    const row_bytes = (@as(usize, width) * channels * depth + 7) / 8;
    const step = @max(1, channels * depth / 8); // bytes back to the pixel on the left
    const raw = try gpa.alloc(u8, (row_bytes + 1) * height);
    defer gpa.free(raw);
    {
        const window = try gpa.alloc(u8, std.compress.flate.max_window_len);
        defer gpa.free(window);
        var in: std.Io.Reader = .fixed(data.items);
        var z: std.compress.flate.Decompress = .init(&in, .zlib, window);
        z.reader.readSliceAll(raw) catch return error.BadPng;
    }

    // Undo the per-row filters in place.
    for (0..height) |y| {
        const start = y * (row_bytes + 1);
        const filter = raw[start];
        const row = raw[start + 1 ..][0..row_bytes];
        const up: ?[]const u8 = if (y == 0) null else raw[start - row_bytes ..][0..row_bytes];
        for (row, 0..) |*v, x| {
            const a: u8 = if (x >= step) row[x - step] else 0;
            const b: u8 = if (up) |u| u[x] else 0;
            const c: u8 = if (x >= step) (if (up) |u| u[x - step] else 0) else 0;
            v.* +%= switch (filter) {
                0 => 0,
                1 => a,
                2 => b,
                3 => @intCast((@as(u16, a) + b) / 2),
                4 => paeth(a, b, c),
                else => return error.BadPng,
            };
        }
    }

    const rgba = try gpa.alloc(u8, @as(usize, width) * height * 4);
    errdefer gpa.free(rgba);
    const levels: u16 = (@as(u16, 1) << @intCast(depth)) - 1;
    for (0..height) |y| {
        const row = raw[y * (row_bytes + 1) + 1 ..][0..row_bytes];
        for (0..width) |x| {
            const out = rgba[(y * width + x) * 4 ..][0..4];
            switch (color) {
                0, 3 => {
                    const bit = x * depth;
                    const shift: u3 = @intCast(8 - depth - (bit % 8));
                    const v: u8 = (row[bit / 8] >> shift) & @as(u8, @intCast(levels));
                    if (color == 0) {
                        const g: u8 = @intCast(@as(u16, v) * 255 / levels);
                        out.* = .{ g, g, g, 255 };
                    } else {
                        if (@as(usize, v) * 3 >= palette.len) return error.BadPng;
                        const e = palette[@as(usize, v) * 3 ..][0..3];
                        out.* = .{ e[0], e[1], e[2], if (v < alpha.len) alpha[v] else 255 };
                    }
                },
                2 => out.* = .{ row[x * 3], row[x * 3 + 1], row[x * 3 + 2], 255 },
                4 => out.* = .{ row[x * 2], row[x * 2], row[x * 2], row[x * 2 + 1] },
                else => out.* = row[x * 4 ..][0..4].*,
            }
        }
    }
    return .{ .width = width, .height = height, .rgba = rgba };
}

fn paeth(a: u8, b: u8, c: u8) u8 {
    const p = @as(i16, a) + b - c;
    const pa = @abs(p - a);
    const pb = @abs(p - b);
    const pc = @abs(p - c);
    if (pa <= pb and pa <= pc) return a;
    return if (pb <= pc) b else c;
}

test "decode reads back what encodeRgba wrote" {
    const gpa = std.testing.allocator;
    const px = [_]u8{ 255, 0, 0, 255, 0, 255, 0, 128, 0, 0, 255, 0, 9, 8, 7, 6 };
    const bytes = try encodeRgba(gpa, &px, 2, 2);
    defer gpa.free(bytes);
    const img = try decode(gpa, bytes);
    defer img.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 2), img.width);
    try std.testing.expectEqualSlices(u8, &px, img.rgba);
}

test "decode undoes every row filter of a compressed RGB image" {
    const gpa = std.testing.allocator;
    const bytes = [_]u8{ 137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82, 0, 0, 0, 3, 0, 0, 0, 5, 8, 2, 0, 0, 0, 15, 19, 193, 245, 0, 0, 0, 40, 73, 68, 65, 84, 120, 218, 99, 96, 208, 8, 168, 88, 112, 226, 131, 132, 3, 35, 187, 126, 120, 5, 24, 48, 177, 195, 0, 51, 159, 146, 153, 3, 16, 28, 56, 192, 2, 23, 3, 0, 66, 197, 10, 108, 54, 165, 12, 53, 0, 0, 0, 0, 73, 69, 78, 68, 174, 66, 96, 130 };
    const rgb = [_]u8{ 0, 40, 80, 120, 160, 200, 240, 24, 64, 7, 47, 87, 127, 167, 207, 247, 31, 71, 14, 54, 94, 134, 174, 214, 254, 38, 78, 21, 61, 101, 141, 181, 221, 5, 45, 85, 28, 68, 108, 148, 188, 228, 12, 52, 92 };
    const img = try decode(gpa, &bytes);
    defer img.deinit(gpa);
    for (0..15) |i| {
        try std.testing.expectEqualSlices(u8, rgb[i * 3 ..][0..3], img.rgba[i * 4 ..][0..3]);
        try std.testing.expectEqual(@as(u8, 255), img.rgba[i * 4 + 3]);
    }
}

test "decode reads a 2-bit palette with transparency, and refuses damaged input" {
    const gpa = std.testing.allocator;
    const bytes = [_]u8{ 137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82, 0, 0, 0, 4, 0, 0, 0, 2, 2, 3, 0, 0, 0, 2, 198, 149, 240, 0, 0, 0, 12, 80, 76, 84, 69, 255, 0, 0, 0, 255, 0, 0, 0, 255, 9, 9, 9, 92, 113, 126, 134, 0, 0, 0, 3, 116, 82, 78, 83, 255, 128, 0, 127, 109, 104, 120, 0, 0, 0, 12, 73, 68, 65, 84, 120, 218, 99, 144, 102, 120, 2, 0, 1, 57, 1, 0, 123, 153, 66, 55, 0, 0, 0, 0, 73, 69, 78, 68, 174, 66, 96, 130 };
    const img = try decode(gpa, &bytes);
    defer img.deinit(gpa);
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, img.rgba[0..4]);
    try std.testing.expectEqualSlices(u8, &.{ 0, 255, 0, 128 }, img.rgba[4..8]);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 255, 0 }, img.rgba[8..12]);
    try std.testing.expectEqualSlices(u8, &.{ 9, 9, 9, 255 }, img.rgba[12..16]);
    try std.testing.expectError(error.NotPng, decode(gpa, "GIF89a.."));
    try std.testing.expectError(error.BadPng, decode(gpa, bytes[0 .. bytes.len - 20]));
}

test "encodes a valid-looking PNG" {
    const px = [_]u8{ 255, 0, 0, 255, 0, 255, 0, 255 };
    const png = try encodeRgba(std.testing.allocator, &px, 2, 1);
    defer std.testing.allocator.free(png);
    try std.testing.expectEqualSlices(u8, &.{ 0x89, 'P', 'N', 'G' }, png[0..4]);
    try std.testing.expectEqualSlices(u8, "IEND", png[png.len - 8 ..][0..4]);
}
