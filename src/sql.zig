const std = @import("std");
const c_internal = @import("c.zig");
const Error = @import("error.zig").Error;

/// Writes `value` as a single-quoted SQL string literal, doubling embedded `'`.
/// Rejects interior NUL bytes with `error.InvalidArgument`.
pub fn writeQuotedLiteral(writer: *std.Io.Writer, value: []const u8) (Error || std.Io.Writer.Error)!void {
    try writeQuoted(writer, value, '\'');
}

/// Writes `value` as a double-quoted SQL identifier, doubling embedded `"`.
/// Rejects interior NUL bytes with `error.InvalidArgument`.
pub fn writeQuotedIdentifier(writer: *std.Io.Writer, value: []const u8) (Error || std.Io.Writer.Error)!void {
    try writeQuoted(writer, value, '"');
}

/// Allocates a single-quoted SQL string literal, doubling embedded `'`.
/// Caller owns the returned slice. Rejects interior NUL bytes.
pub fn quoteLiteral(gpa: std.mem.Allocator, value: []const u8) Error![]u8 {
    return quoteAlloc(gpa, value, '\'');
}

/// Allocates a double-quoted SQL identifier, doubling embedded `"`.
/// Caller owns the returned slice. Rejects interior NUL bytes.
pub fn quoteIdentifier(gpa: std.mem.Allocator, value: []const u8) Error![]u8 {
    return quoteAlloc(gpa, value, '"');
}

/// Duplicates `value` as a NUL-terminated slice after rejecting interior NUL bytes.
/// Caller owns the returned slice.
pub fn dupeZ(gpa: std.mem.Allocator, value: []const u8) Error![:0]u8 {
    try c_internal.checkNoInteriorNul(value);
    return try gpa.dupeSentinel(u8, value, 0);
}

fn writeQuoted(writer: *std.Io.Writer, value: []const u8, quote: u8) (Error || std.Io.Writer.Error)!void {
    try c_internal.checkNoInteriorNul(value);
    try writer.writeByte(quote);
    var start: usize = 0;
    while (std.mem.findScalarPos(u8, value, start, quote)) |pos| {
        try writer.writeAll(value[start .. pos + 1]);
        try writer.writeByte(quote);
        start = pos + 1;
    }
    try writer.writeAll(value[start..]);
    try writer.writeByte(quote);
}

fn quoteAlloc(gpa: std.mem.Allocator, value: []const u8, quote: u8) Error![]u8 {
    try c_internal.checkNoInteriorNul(value);
    var extra: usize = 0;
    for (value) |byte| {
        if (byte == quote) extra += 1;
    }
    const base_len = std.math.add(usize, value.len, extra) catch return error.OutOfMemory;
    const out_len = std.math.add(usize, base_len, 2) catch return error.OutOfMemory;
    const buf = try gpa.alloc(u8, out_len);
    var w: std.Io.Writer = .fixed(buf);
    writeQuoted(&w, value, quote) catch unreachable;
    return buf;
}

test "writeQuotedLiteral and quoteLiteral escape single quotes and UTF-8" {
    const gpa = std.testing.allocator;

    const empty = try quoteLiteral(gpa, "");
    defer gpa.free(empty);
    try std.testing.expectEqualStrings("''", empty);

    const plain = try quoteLiteral(gpa, "/tmp/out.parquet");
    defer gpa.free(plain);
    try std.testing.expectEqualStrings("'/tmp/out.parquet'", plain);

    const escaped = try quoteLiteral(gpa, "'it''s 日本語'");
    defer gpa.free(escaped);
    try std.testing.expectEqualStrings("'''it''''s 日本語'''", escaped);

    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeQuotedLiteral(&w, "a'b");
    try std.testing.expectEqualStrings("'a''b'", w.buffered());
}

test "writeQuotedIdentifier and quoteIdentifier escape double quotes and UTF-8" {
    const gpa = std.testing.allocator;

    const empty = try quoteIdentifier(gpa, "");
    defer gpa.free(empty);
    try std.testing.expectEqualStrings("\"\"", empty);

    const plain = try quoteIdentifier(gpa, "table_name");
    defer gpa.free(plain);
    try std.testing.expectEqualStrings("\"table_name\"", plain);

    const escaped = try quoteIdentifier(gpa, "\"col\"東京");
    defer gpa.free(escaped);
    try std.testing.expectEqualStrings("\"\"\"col\"\"東京\"", escaped);

    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeQuotedIdentifier(&w, "a\"b");
    try std.testing.expectEqualStrings("\"a\"\"b\"", w.buffered());
}

test "sql helpers reject interior NUL bytes and dupeZ terminates cleanly" {
    const gpa = std.testing.allocator;
    var buf: [32]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    try std.testing.expectError(error.InvalidArgument, writeQuotedLiteral(&w, "a\x00b"));
    try std.testing.expectError(error.InvalidArgument, writeQuotedIdentifier(&w, "a\x00b"));
    try std.testing.expectEqual(@as(usize, 0), w.buffered().len);

    try std.testing.expectError(error.InvalidArgument, quoteLiteral(gpa, "a\x00b"));
    try std.testing.expectError(error.InvalidArgument, quoteIdentifier(gpa, "\x00"));
    try std.testing.expectError(error.InvalidArgument, dupeZ(gpa, "SELECT 1\x00DROP"));

    const z = try dupeZ(gpa, "SELECT 1");
    defer gpa.free(z);
    try std.testing.expectEqualStrings("SELECT 1", z);
    try std.testing.expectEqual(@as(u8, 0), z.ptr[z.len]);
}
