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

test "emptySafePtr returns non-null for empty slice" {
    const empty: []const u8 = "";
    const ptr = emptySafePtr(empty);
    try std.testing.expect(@intFromPtr(ptr) != 0);

    const data: []const u8 = "abc";
    try std.testing.expectEqual(data.ptr, emptySafePtr(data));
}
