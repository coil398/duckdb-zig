const std = @import("std");

pub const c = @import("duckdb_c");

comptime {
    if (@sizeOf(c.duckdb_string_t) != 16) {
        @compileError("expected duckdb_string_t size to be 16 bytes");
    }
    if (@alignOf(c.duckdb_string_t) != 8) {
        @compileError("expected duckdb_string_t alignment to be 8 bytes");
    }
    if (@sizeOf(c.duckdb_result) != 48) {
        @compileError("expected duckdb_result size to be 48 bytes");
    }
}

var cached_vector_size: std.atomic.Value(usize) = .init(0);

/// Returns DuckDB's standard vector capacity, memoized on first call.
pub fn vectorSize() usize {
    const cached = cached_vector_size.load(.acquire);
    if (cached != 0) return cached;
    const actual: usize = @intCast(c.duckdb_vector_size());
    cached_vector_size.store(actual, .release);
    return actual;
}

/// Rejects byte slices containing interior NUL bytes before crossing C-string boundaries.
pub fn checkNoInteriorNul(bytes: []const u8) error{InvalidArgument}!void {
    if (std.mem.findScalar(u8, bytes, 0) != null) return error.InvalidArgument;
}

/// Returns a non-null pointer suitable for C API length-delimited byte parameters.
pub inline fn emptySafePtr(bytes: []const u8) [*]const u8 {
    return if (bytes.len == 0) "" else bytes.ptr;
}

/// Returns the version string reported by the linked DuckDB shared library.
pub fn libraryVersion() [:0]const u8 {
    const raw: ?[*:0]const u8 = c.duckdb_library_version();
    return if (raw) |ptr| std.mem.span(ptr) else "";
}

test "libraryVersion reports DuckDB v2.0.1" {
    const ver = libraryVersion();
    try std.testing.expect(std.mem.startsWith(u8, ver, "v2.0.1"));
}

test "vectorSize caches DuckDB standard vector size" {
    const expected: usize = @intCast(c.duckdb_vector_size());
    try std.testing.expect(expected > 0);
    try std.testing.expectEqual(expected, vectorSize());
    try std.testing.expectEqual(expected, vectorSize());
}

test "checkNoInteriorNul accepts clean slices and rejects embedded NUL" {
    try checkNoInteriorNul("");
    try checkNoInteriorNul("SELECT 1");
    try std.testing.expectError(error.InvalidArgument, checkNoInteriorNul("\x00"));
    try std.testing.expectError(error.InvalidArgument, checkNoInteriorNul("abc\x00def"));
    try std.testing.expectError(error.InvalidArgument, checkNoInteriorNul("abc\x00"));
}

test "emptySafePtr returns non-null for empty slice" {
    const empty: []const u8 = "";
    const ptr = emptySafePtr(empty);
    try std.testing.expect(@intFromPtr(ptr) != 0);

    const data: []const u8 = "abc";
    try std.testing.expectEqual(data.ptr, emptySafePtr(data));
}
