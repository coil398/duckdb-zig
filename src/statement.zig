const std = @import("std");
const c_internal = @import("c.zig");
const c = c_internal.c;
const err = @import("error.zig");
const Error = err.Error;
const ErrorDetail = err.ErrorDetail;
const types = @import("types.zig");
const TypeId = types.TypeId;
const Value = types.Value;
const Result = @import("result.zig").Result;

/// Owning wrapper over `duckdb_prepared_statement`.
/// Parameter indices are 1-based (`1..=paramCount()`), matching SQL `$1..$N` and DuckDB's C API.
pub const Statement = struct {
    raw: ?c.duckdb_prepared_statement,

    pub fn initRaw(conn: c.duckdb_connection, sql: [:0]const u8, diag: ?*ErrorDetail) Error!Statement {
        var stmt: c.duckdb_prepared_statement = null;
        if (c.duckdb_prepare(conn, sql.ptr, &stmt) == c.DuckDBError) {
            defer if (stmt != null) c.duckdb_destroy_prepare(&stmt);
            if (diag) |out| {
                const raw_err: ?[*:0]const u8 = if (stmt != null) c.duckdb_prepare_error(stmt) else null;
                if (raw_err) |ptr| {
                    const span = std.mem.span(ptr);
                    if (span.len > 0) {
                        out.set(.invalid, span);
                    } else {
                        out.set(.invalid, "duckdb_prepare failed");
                    }
                } else {
                    out.set(.invalid, "duckdb_prepare failed");
                }
            }
            return error.PrepareFailed;
        }
        if (stmt == null) {
            if (diag) |out| out.set(.invalid, "duckdb_prepare returned null statement");
            return error.PrepareFailed;
        }
        return .{ .raw = stmt };
    }

    pub fn deinit(self: *Statement) void {
        if (self.raw) |*ptr| {
            c.duckdb_destroy_prepare(ptr);
            self.raw = null;
        }
    }

    pub fn paramCount(self: *const Statement) usize {
        const ptr = self.raw orelse return 0;
        return @intCast(c.duckdb_nparams(ptr));
    }

    /// Duplicates the 1-based parameter name into `gpa` and frees DuckDB's copy.
    /// Caller owns the returned slice.
    pub fn paramName(self: *const Statement, gpa: std.mem.Allocator, index_1based: usize) Error![]u8 {
        const ptr = try self.validateParam(index_1based);
        const raw_name: ?[*:0]const u8 = c.duckdb_parameter_name(ptr, index_1based);
        const name_ptr = raw_name orelse return error.IndexOutOfBounds;
        defer c.duckdb_free(@ptrCast(@constCast(name_ptr)));
        return try gpa.dupe(u8, std.mem.span(name_ptr));
    }

    pub fn paramType(self: *const Statement, index_1based: usize) Error!TypeId {
        const ptr = try self.validateParam(index_1based);
        return TypeId.fromRaw(c.duckdb_param_type(ptr, index_1based));
    }

    pub fn clearBindings(self: *Statement) Error!void {
        const ptr = self.raw orelse return error.InvalidArgument;
        if (c.duckdb_clear_bindings(ptr) == c.DuckDBError) return error.BindFailed;
    }

    pub fn bindNull(self: *Statement, index_1based: usize) Error!void {
        const ptr = try self.validateParam(index_1based);
        return checkBind(c.duckdb_bind_null(ptr, index_1based));
    }

    pub fn bindBool(self: *Statement, index_1based: usize, value: bool) Error!void {
        const ptr = try self.validateParam(index_1based);
        return checkBind(c.duckdb_bind_boolean(ptr, index_1based, value));
    }

    pub fn bindInt8(self: *Statement, index_1based: usize, value: i8) Error!void {
        const ptr = try self.validateParam(index_1based);
        return checkBind(c.duckdb_bind_int8(ptr, index_1based, value));
    }

    pub fn bindInt16(self: *Statement, index_1based: usize, value: i16) Error!void {
        const ptr = try self.validateParam(index_1based);
        return checkBind(c.duckdb_bind_int16(ptr, index_1based, value));
    }

    pub fn bindInt32(self: *Statement, index_1based: usize, value: i32) Error!void {
        const ptr = try self.validateParam(index_1based);
        return checkBind(c.duckdb_bind_int32(ptr, index_1based, value));
    }

    pub fn bindInt64(self: *Statement, index_1based: usize, value: i64) Error!void {
        const ptr = try self.validateParam(index_1based);
        return checkBind(c.duckdb_bind_int64(ptr, index_1based, value));
    }

    pub fn bindUInt8(self: *Statement, index_1based: usize, value: u8) Error!void {
        const ptr = try self.validateParam(index_1based);
        return checkBind(c.duckdb_bind_uint8(ptr, index_1based, value));
    }

    pub fn bindUInt16(self: *Statement, index_1based: usize, value: u16) Error!void {
        const ptr = try self.validateParam(index_1based);
        return checkBind(c.duckdb_bind_uint16(ptr, index_1based, value));
    }

    pub fn bindUInt32(self: *Statement, index_1based: usize, value: u32) Error!void {
        const ptr = try self.validateParam(index_1based);
        return checkBind(c.duckdb_bind_uint32(ptr, index_1based, value));
    }

    pub fn bindUInt64(self: *Statement, index_1based: usize, value: u64) Error!void {
        const ptr = try self.validateParam(index_1based);
        return checkBind(c.duckdb_bind_uint64(ptr, index_1based, value));
    }

    pub fn bindFloat32(self: *Statement, index_1based: usize, value: f32) Error!void {
        const ptr = try self.validateParam(index_1based);
        return checkBind(c.duckdb_bind_float(ptr, index_1based, value));
    }

    pub fn bindFloat64(self: *Statement, index_1based: usize, value: f64) Error!void {
        const ptr = try self.validateParam(index_1based);
        return checkBind(c.duckdb_bind_double(ptr, index_1based, value));
    }

    pub fn bindString(self: *Statement, index_1based: usize, bytes: []const u8) Error!void {
        const ptr = try self.validateParam(index_1based);
        return checkBind(c.duckdb_bind_varchar_length(
            ptr,
            index_1based,
            c_internal.emptySafePtr(bytes),
            bytes.len,
        ));
    }

    pub fn bindBlob(self: *Statement, index_1based: usize, bytes: []const u8) Error!void {
        const ptr = try self.validateParam(index_1based);
        return checkBind(c.duckdb_bind_blob(
            ptr,
            index_1based,
            c_internal.emptySafePtr(bytes),
            bytes.len,
        ));
    }

    pub fn bindValue(self: *Statement, index_1based: usize, value: Value) Error!void {
        return switch (value) {
            .null_val => self.bindNull(index_1based),
            .boolean => |v| self.bindBool(index_1based, v),
            .int8 => |v| self.bindInt8(index_1based, v),
            .int16 => |v| self.bindInt16(index_1based, v),
            .int32 => |v| self.bindInt32(index_1based, v),
            .int64 => |v| self.bindInt64(index_1based, v),
            .uint8 => |v| self.bindUInt8(index_1based, v),
            .uint16 => |v| self.bindUInt16(index_1based, v),
            .uint32 => |v| self.bindUInt32(index_1based, v),
            .uint64 => |v| self.bindUInt64(index_1based, v),
            .float32 => |v| self.bindFloat32(index_1based, v),
            .float64 => |v| self.bindFloat64(index_1based, v),
            .varchar => |v| self.bindString(index_1based, v),
            .blob => |v| self.bindBlob(index_1based, v),
        };
    }

    pub fn execute(self: *Statement, diag: ?*ErrorDetail) Error!Result {
        const ptr = self.raw orelse return error.InvalidArgument;
        var res = std.mem.zeroes(c.duckdb_result);
        if (c.duckdb_execute_prepared(ptr, &res) == c.DuckDBError) {
            defer c.duckdb_destroy_result(&res);
            ErrorDetail.captureResult(diag, &res);
            if (diag) |out| {
                if (!out.hasError()) out.set(.invalid, "duckdb_execute_prepared failed");
            }
            return error.ExecutionFailed;
        }
        return Result.fromOwnedRaw(res);
    }

    pub fn exec(self: *Statement, diag: ?*ErrorDetail) Error!u64 {
        var res = try self.execute(diag);
        defer res.deinit();
        return res.rowsChanged();
    }

    fn validateParam(self: *const Statement, index_1based: usize) Error!c.duckdb_prepared_statement {
        const ptr = self.raw orelse return error.InvalidArgument;
        if (index_1based == 0 or index_1based > @as(usize, @intCast(c.duckdb_nparams(ptr)))) {
            return error.IndexOutOfBounds;
        }
        return ptr;
    }

    inline fn checkBind(state: c.duckdb_state) Error!void {
        if (state == c.DuckDBError) return error.BindFailed;
    }
};

const TestConn = struct {
    db: c.duckdb_database = null,
    conn: c.duckdb_connection = null,

    fn open() !TestConn {
        var self: TestConn = .{};
        if (c.duckdb_open(null, &self.db) == c.DuckDBError) return error.OpenFailed;
        errdefer c.duckdb_close(&self.db);
        if (c.duckdb_connect(self.db, &self.conn) == c.DuckDBError) return error.ConnectFailed;
        return self;
    }

    fn deinit(self: *TestConn) void {
        if (self.conn != null) c.duckdb_disconnect(&self.conn);
        if (self.db != null) c.duckdb_close(&self.db);
    }

    fn execSql(self: *TestConn, sql: [:0]const u8) !void {
        var raw = std.mem.zeroes(c.duckdb_result);
        defer c.duckdb_destroy_result(&raw);
        if (c.duckdb_query(self.conn, sql.ptr, &raw) == c.DuckDBError) {
            return error.QueryFailed;
        }
    }
};

test "Statement initRaw captures prepare error into ErrorDetail" {
    var tc = try TestConn.open();
    defer tc.deinit();

    var diag: ErrorDetail = .empty;
    try std.testing.expectError(
        error.PrepareFailed,
        Statement.initRaw(tc.conn, "SELECT FROM WHERE ???", &diag),
    );
    try std.testing.expect(diag.hasError());
    try std.testing.expect(diag.slice().len > 0);
}

test "Statement parameter metadata, 1-based bounds checks, and zero-leak paramName" {
    var tc = try TestConn.open();
    defer tc.deinit();

    var diag: ErrorDetail = .empty;
    var stmt = try Statement.initRaw(tc.conn, "SELECT $alpha::INTEGER, $beta::VARCHAR", &diag);
    defer stmt.deinit();

    try std.testing.expectEqual(@as(usize, 2), stmt.paramCount());

    const name1 = try stmt.paramName(std.testing.allocator, 1);
    defer std.testing.allocator.free(name1);
    try std.testing.expectEqualStrings("alpha", name1);

    const name2 = try stmt.paramName(std.testing.allocator, 2);
    defer std.testing.allocator.free(name2);
    try std.testing.expectEqualStrings("beta", name2);

    try std.testing.expectEqual(TypeId.integer, try stmt.paramType(1));
    try std.testing.expectEqual(TypeId.varchar, try stmt.paramType(2));

    try std.testing.expectError(error.IndexOutOfBounds, stmt.paramName(std.testing.allocator, 0));
    try std.testing.expectError(error.IndexOutOfBounds, stmt.paramName(std.testing.allocator, 3));
    try std.testing.expectError(error.IndexOutOfBounds, stmt.paramType(0));
    try std.testing.expectError(error.IndexOutOfBounds, stmt.paramType(3));
    try std.testing.expectError(error.IndexOutOfBounds, stmt.bindInt32(0, 1));
    try std.testing.expectError(error.IndexOutOfBounds, stmt.bindInt32(3, 1));
    try std.testing.expectError(error.IndexOutOfBounds, stmt.bindNull(0));
    try std.testing.expectError(error.IndexOutOfBounds, stmt.bindString(0, "x"));
    try std.testing.expectError(error.IndexOutOfBounds, stmt.bindBlob(0, "x"));
}

test "Statement binds all scalars, NULL, UTF-8 strings, blobs, clearBindings, and exec" {
    var tc = try TestConn.open();
    defer tc.deinit();

    try tc.execSql(
        \\CREATE TABLE bind_test (
        \\  b BOOLEAN,
        \\  i8 TINYINT,
        \\  i16 SMALLINT,
        \\  i32 INTEGER,
        \\  i64 BIGINT,
        \\  u8 UTINYINT,
        \\  u16 USMALLINT,
        \\  u32 UINTEGER,
        \\  u64 UBIGINT,
        \\  f32 FLOAT,
        \\  f64 DOUBLE,
        \\  s VARCHAR,
        \\  bl BLOB,
        \\  n INTEGER
        \\)
    );

    var diag: ErrorDetail = .empty;
    var insert_stmt = try Statement.initRaw(
        tc.conn,
        "INSERT INTO bind_test VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13, $14)",
        &diag,
    );
    defer insert_stmt.deinit();

    try std.testing.expectEqual(@as(usize, 14), insert_stmt.paramCount());

    const long_str = "abcdefghijklmnopqrstuvwxyz_0123456789";
    const jp_str = "東京都渋谷区DuckDBテスト文字列";
    const blob_data = "\x00\x01\x7f\x80\xfe\xff";

    // Row 1: short string + blob + all scalar types.
    try insert_stmt.bindBool(1, true);
    try insert_stmt.bindInt8(2, -12);
    try insert_stmt.bindInt16(3, -1234);
    try insert_stmt.bindInt32(4, -100_000);
    try insert_stmt.bindInt64(5, -9_000_000_000);
    try insert_stmt.bindUInt8(6, 250);
    try insert_stmt.bindUInt16(7, 60_000);
    try insert_stmt.bindUInt32(8, 4_000_000_000);
    try insert_stmt.bindUInt64(9, 18_000_000_000_000);
    try insert_stmt.bindFloat32(10, 1.5);
    try insert_stmt.bindFloat64(11, 3.25);
    try insert_stmt.bindString(12, "");
    try insert_stmt.bindBlob(13, blob_data);
    try insert_stmt.bindNull(14);
    try std.testing.expectEqual(@as(u64, 1), try insert_stmt.exec(&diag));

    // Clear bindings, verify re-binding with bindValue for short/long/Japanese strings and empty blob.
    try insert_stmt.clearBindings();
    const strings = [_][]const u8{ "hi", long_str, jp_str };
    for (strings, 0..) |s, idx| {
        try insert_stmt.bindValue(1, .{ .boolean = (idx % 2) == 0 });
        try insert_stmt.bindValue(2, .{ .int8 = @intCast(idx) });
        try insert_stmt.bindValue(3, .{ .int16 = @intCast(idx) });
        try insert_stmt.bindValue(4, .{ .int32 = @intCast(idx + 1) });
        try insert_stmt.bindValue(5, .{ .int64 = @intCast(idx + 10) });
        try insert_stmt.bindValue(6, .{ .uint8 = 1 });
        try insert_stmt.bindValue(7, .{ .uint16 = 2 });
        try insert_stmt.bindValue(8, .{ .uint32 = 3 });
        try insert_stmt.bindValue(9, .{ .uint64 = 4 });
        try insert_stmt.bindValue(10, .{ .float32 = 2.0 });
        try insert_stmt.bindValue(11, .{ .float64 = 4.0 });
        try insert_stmt.bindValue(12, .{ .varchar = s });
        try insert_stmt.bindValue(13, .{ .blob = if (idx == 0) "" else blob_data });
        try insert_stmt.bindValue(14, .null_val);
        try std.testing.expectEqual(@as(u64, 1), try insert_stmt.exec(&diag));
    }

    var sel_stmt = try Statement.initRaw(tc.conn, "SELECT * FROM bind_test", &diag);
    defer sel_stmt.deinit();

    var res = try sel_stmt.execute(&diag);
    defer res.deinit();

    var chunk = (try res.fetchChunk(&diag)).?;
    defer chunk.deinit();

    try std.testing.expectEqual(@as(usize, 4), chunk.size());

    // Row 0 assertions across all 14 columns.
    try std.testing.expectEqual(@as(?bool, true), try (try chunk.vector(0)).getScalar(bool, 0));
    try std.testing.expectEqual(@as(?i8, -12), try (try chunk.vector(1)).getScalar(i8, 0));
    try std.testing.expectEqual(@as(?i16, -1234), try (try chunk.vector(2)).getScalar(i16, 0));
    try std.testing.expectEqual(@as(?i32, -100_000), try (try chunk.vector(3)).getScalar(i32, 0));
    try std.testing.expectEqual(@as(?i64, -9_000_000_000), try (try chunk.vector(4)).getScalar(i64, 0));
    try std.testing.expectEqual(@as(?u8, 250), try (try chunk.vector(5)).getScalar(u8, 0));
    try std.testing.expectEqual(@as(?u16, 60_000), try (try chunk.vector(6)).getScalar(u16, 0));
    try std.testing.expectEqual(@as(?u32, 4_000_000_000), try (try chunk.vector(7)).getScalar(u32, 0));
    try std.testing.expectEqual(@as(?u64, 18_000_000_000_000), try (try chunk.vector(8)).getScalar(u64, 0));
    try std.testing.expectEqual(@as(?f32, 1.5), try (try chunk.vector(9)).getScalar(f32, 0));
    try std.testing.expectEqual(@as(?f64, 3.25), try (try chunk.vector(10)).getScalar(f64, 0));
    try std.testing.expectEqualStrings("", (try (try chunk.vector(11)).getString(0)).?);
    try std.testing.expectEqualSlices(u8, blob_data, (try (try chunk.vector(12)).getBlob(0)).?);
    try std.testing.expectEqual(@as(?i32, null), try (try chunk.vector(13)).getScalar(i32, 0));

    // String/blob rows 1..3.
    const v_str = try chunk.vector(11);
    const v_blob = try chunk.vector(12);
    try std.testing.expectEqualStrings("hi", (try v_str.getString(1)).?);
    try std.testing.expectEqualStrings(long_str, (try v_str.getString(2)).?);
    try std.testing.expectEqualStrings(jp_str, (try v_str.getString(3)).?);
    try std.testing.expectEqualSlices(u8, "", (try v_blob.getBlob(1)).?);
    try std.testing.expectEqualSlices(u8, blob_data, (try v_blob.getBlob(2)).?);
    try std.testing.expectEqualSlices(u8, blob_data, (try v_blob.getBlob(3)).?);
}

test "Statement execute captures runtime error into ErrorDetail" {
    var tc = try TestConn.open();
    defer tc.deinit();

    var diag: ErrorDetail = .empty;
    var stmt = try Statement.initRaw(tc.conn, "SELECT CAST($1 AS INTEGER)", &diag);
    defer stmt.deinit();

    try stmt.bindString(1, "not_an_integer");
    try std.testing.expectError(error.ExecutionFailed, stmt.execute(&diag));
    try std.testing.expect(diag.hasError());
    try std.testing.expect(diag.slice().len > 0);
}

test "Statement deinit is idempotent and guards post-deinit calls" {
    var tc = try TestConn.open();
    defer tc.deinit();

    var stmt = try Statement.initRaw(tc.conn, "SELECT $1::INTEGER", null);
    stmt.deinit();
    stmt.deinit();

    try std.testing.expectEqual(@as(usize, 0), stmt.paramCount());
    try std.testing.expectError(error.InvalidArgument, stmt.paramName(std.testing.allocator, 1));
    try std.testing.expectError(error.InvalidArgument, stmt.paramType(1));
    try std.testing.expectError(error.InvalidArgument, stmt.clearBindings());
    try std.testing.expectError(error.InvalidArgument, stmt.bindInt32(1, 7));
    try std.testing.expectError(error.InvalidArgument, stmt.execute(null));
    try std.testing.expectError(error.InvalidArgument, stmt.exec(null));
}
