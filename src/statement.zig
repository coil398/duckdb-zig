const std = @import("std");
const c_internal = @import("c.zig");
const c = c_internal.c;
const err = @import("error.zig");
const Error = err.Error;
const ErrorType = err.ErrorType;
const ErrorDetail = err.ErrorDetail;
const types = @import("types.zig");
const TypeId = types.TypeId;
const Value = types.Value;
const Result = @import("result.zig").Result;

/// Package-internal constructor over a raw `duckdb_connection`.
pub fn initRaw(conn: c.duckdb_connection, sql: [:0]const u8, diag: ?*ErrorDetail) Error!Statement {
    if (conn == null) {
        ErrorDetail.setFallback(diag, .invalid, null, "connection handle is null");
        return error.InvalidArgument;
    }
    c_internal.checkNoInteriorNul(sql) catch {
        ErrorDetail.setFallback(diag, .invalid, null, "SQL contains interior NUL byte");
        return error.InvalidArgument;
    };

    var stmt: c.duckdb_prepared_statement = null;
    if (c.duckdb_prepare(conn, sql.ptr, &stmt) == c.DuckDBError) {
        defer if (stmt != null) c.duckdb_destroy_prepare(&stmt);
        const raw_err: ?[*:0]const u8 = if (stmt != null) c.duckdb_prepare_error(stmt) else null;
        ErrorDetail.setFallback(diag, .invalid, raw_err, "duckdb_prepare failed");
        return error.PrepareFailed;
    }
    if (stmt == null) {
        ErrorDetail.setFallback(diag, .invalid, null, "duckdb_prepare returned null statement");
        return error.PrepareFailed;
    }
    return .{ .raw = stmt };
}

/// Owning wrapper over `duckdb_prepared_statement`.
/// Parameter indices are 1-based (`1..=paramCount()`), matching SQL `$1..$N` and DuckDB's C API.
pub const Statement = struct {
    raw: ?c.duckdb_prepared_statement,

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
        return self.bindScalar(index_1based, c.duckdb_bind_boolean, value);
    }

    pub fn bindInt8(self: *Statement, index_1based: usize, value: i8) Error!void {
        return self.bindScalar(index_1based, c.duckdb_bind_int8, value);
    }

    pub fn bindInt16(self: *Statement, index_1based: usize, value: i16) Error!void {
        return self.bindScalar(index_1based, c.duckdb_bind_int16, value);
    }

    pub fn bindInt32(self: *Statement, index_1based: usize, value: i32) Error!void {
        return self.bindScalar(index_1based, c.duckdb_bind_int32, value);
    }

    pub fn bindInt64(self: *Statement, index_1based: usize, value: i64) Error!void {
        return self.bindScalar(index_1based, c.duckdb_bind_int64, value);
    }

    pub fn bindUInt8(self: *Statement, index_1based: usize, value: u8) Error!void {
        return self.bindScalar(index_1based, c.duckdb_bind_uint8, value);
    }

    pub fn bindUInt16(self: *Statement, index_1based: usize, value: u16) Error!void {
        return self.bindScalar(index_1based, c.duckdb_bind_uint16, value);
    }

    pub fn bindUInt32(self: *Statement, index_1based: usize, value: u32) Error!void {
        return self.bindScalar(index_1based, c.duckdb_bind_uint32, value);
    }

    pub fn bindUInt64(self: *Statement, index_1based: usize, value: u64) Error!void {
        return self.bindScalar(index_1based, c.duckdb_bind_uint64, value);
    }

    pub fn bindFloat32(self: *Statement, index_1based: usize, value: f32) Error!void {
        return self.bindScalar(index_1based, c.duckdb_bind_float, value);
    }

    pub fn bindFloat64(self: *Statement, index_1based: usize, value: f64) Error!void {
        return self.bindScalar(index_1based, c.duckdb_bind_double, value);
    }

    pub fn bindString(self: *Statement, index_1based: usize, bytes: []const u8) Error!void {
        return self.bindBytes(index_1based, c.duckdb_bind_varchar_length, bytes);
    }

    pub fn bindBlob(self: *Statement, index_1based: usize, bytes: []const u8) Error!void {
        return self.bindBytes(index_1based, c.duckdb_bind_blob, bytes);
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

    /// Binds a Zig value to the 1-based parameter index.
    /// Supports `Value`, `null`, `?T`, `bool`, `comptime_int` (i64/u64 range),
    /// signed/unsigned ints up to 64 bits (including `isize`/`usize`),
    /// `comptime_float`, floats up to 64 bits, and byte slices/array pointers.
    pub fn bind(self: *Statement, index_1based: usize, value: anytype) Error!void {
        const T = @TypeOf(value);
        if (T == Value) return self.bindValue(index_1based, value);
        if (T == @TypeOf(null)) return self.bindNull(index_1based);

        switch (@typeInfo(T)) {
            .optional => {
                if (value) |unwrapped| {
                    return self.bind(index_1based, unwrapped);
                }
                return self.bindNull(index_1based);
            },
            .bool => return self.bindBool(index_1based, value),
            .comptime_int => {
                if (value >= std.math.minInt(i64) and value <= std.math.maxInt(i64)) {
                    return self.bindInt64(index_1based, @as(i64, value));
                }
                if (value > std.math.maxInt(i64) and value <= std.math.maxInt(u64)) {
                    return self.bindUInt64(index_1based, @as(u64, value));
                }
                @compileError("comptime_int parameter is out of i64/u64 range");
            },
            .int => |int_info| {
                if (int_info.signedness == .signed) {
                    if (int_info.bits <= 8) return self.bindInt8(index_1based, @intCast(value));
                    if (int_info.bits <= 16) return self.bindInt16(index_1based, @intCast(value));
                    if (int_info.bits <= 32) return self.bindInt32(index_1based, @intCast(value));
                    if (int_info.bits <= 64) return self.bindInt64(index_1based, @intCast(value));
                } else {
                    if (int_info.bits <= 8) return self.bindUInt8(index_1based, @intCast(value));
                    if (int_info.bits <= 16) return self.bindUInt16(index_1based, @intCast(value));
                    if (int_info.bits <= 32) return self.bindUInt32(index_1based, @intCast(value));
                    if (int_info.bits <= 64) return self.bindUInt64(index_1based, @intCast(value));
                }
                @compileError("unsupported integer bit width for Statement.bind: " ++ @typeName(T));
            },
            .comptime_float => return self.bindFloat64(index_1based, @as(f64, value)),
            .float => |float_info| {
                if (float_info.bits <= 32) return self.bindFloat32(index_1based, value);
                if (float_info.bits <= 64) return self.bindFloat64(index_1based, value);
                @compileError("unsupported float bit width for Statement.bind: " ++ @typeName(T));
            },
            .pointer => {
                if (comptime isByteSliceOrArrayPtr(T)) {
                    return self.bindString(index_1based, value[0..]);
                }
                @compileError("unsupported pointer type for Statement.bind: " ++ @typeName(T));
            },
            else => @compileError("unsupported parameter type for Statement.bind: " ++ @typeName(T)),
        }
    }

    /// Binds every element of a tuple sequentially to 1-based parameter indices `1..=params.len`.
    /// Rejects named structs at compile time and mismatched arity at runtime.
    pub fn bindAll(self: *Statement, params: anytype) Error!void {
        const P = @TypeOf(params);
        const info = @typeInfo(P);
        if (info != .@"struct" or !info.@"struct".is_tuple) {
            @compileError("Statement.bindAll expects a tuple, got: " ++ @typeName(P));
        }
        if (self.raw == null) return error.InvalidArgument;

        const field_names = info.@"struct".field_names;
        const expected = self.paramCount();
        if (field_names.len < expected) return error.InvalidArgument;
        if (field_names.len > expected) return error.IndexOutOfBounds;

        inline for (field_names, 0..) |name, i| {
            try self.bind(i + 1, @field(params, name));
        }
    }

    pub fn execute(self: *Statement, diag: ?*ErrorDetail) Error!Result {
        const ptr = self.raw orelse {
            ErrorDetail.setFallback(diag, .invalid, null, "statement handle is closed");
            return error.InvalidArgument;
        };
        var res = std.mem.zeroes(c.duckdb_result);
        if (c.duckdb_execute_prepared(ptr, &res) == c.DuckDBError) {
            defer c.duckdb_destroy_result(&res);
            ErrorDetail.setFallback(
                diag,
                ErrorType.fromRaw(c.duckdb_result_error_type(&res)),
                c.duckdb_result_error(&res),
                "duckdb_execute_prepared failed",
            );
            return error.ExecutionFailed;
        }
        return Result.fromOwnedRaw(res);
    }

    pub fn exec(self: *Statement, diag: ?*ErrorDetail) Error!u64 {
        var res = try self.execute(diag);
        defer res.deinit();
        return res.rowsChanged();
    }

    inline fn bindScalar(
        self: *Statement,
        index_1based: usize,
        comptime c_fn: anytype,
        value: anytype,
    ) Error!void {
        const ptr = try self.validateParam(index_1based);
        return checkBind(c_fn(ptr, index_1based, value));
    }

    inline fn bindBytes(
        self: *Statement,
        index_1based: usize,
        comptime c_fn: anytype,
        bytes: []const u8,
    ) Error!void {
        const ptr = try self.validateParam(index_1based);
        return checkBind(c_fn(ptr, index_1based, c_internal.emptySafePtr(bytes), bytes.len));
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

    fn isByteSliceOrArrayPtr(comptime T: type) bool {
        const info = @typeInfo(T);
        if (info != .pointer) return false;
        const ptr_info = info.pointer;
        return switch (ptr_info.size) {
            .slice => ptr_info.child == u8,
            .one => switch (@typeInfo(ptr_info.child)) {
                .array => |arr_info| arr_info.child == u8,
                else => false,
            },
            else => false,
        };
    }
};

const TestSession = @import("test_support.zig").TestSession;

test "statement.initRaw captures prepare error, rejects interior NUL, and overwrites stale diag" {
    var tc = try TestSession.open();
    defer tc.deinit();

    var diag: ErrorDetail = .empty;
    diag.set(.constraint, "stale");
    try std.testing.expectError(
        error.InvalidArgument,
        initRaw(null, "SELECT 1", &diag),
    );
    try std.testing.expectEqual(ErrorType.invalid, diag.error_type);
    try std.testing.expect(!std.mem.eql(u8, "stale", diag.slice()));

    diag.set(.constraint, "stale");
    try std.testing.expectError(
        error.InvalidArgument,
        initRaw(tc.conn, "SELECT 1\x00DROP TABLE x", &diag),
    );
    try std.testing.expectEqual(ErrorType.invalid, diag.error_type);
    try std.testing.expect(!std.mem.eql(u8, "stale", diag.slice()));

    try std.testing.expectError(
        error.PrepareFailed,
        initRaw(tc.conn, "SELECT FROM WHERE ???", &diag),
    );
    try std.testing.expect(diag.hasError());
    try std.testing.expect(diag.slice().len > 0);
}

test "Statement parameter metadata, 1-based bounds checks, and zero-leak paramName" {
    var tc = try TestSession.open();
    defer tc.deinit();

    var diag: ErrorDetail = .empty;
    var stmt = try initRaw(tc.conn, "SELECT $alpha::INTEGER, $beta::VARCHAR", &diag);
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
    var tc = try TestSession.open();
    defer tc.deinit();

    try tc.exec(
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
    var insert_stmt = try initRaw(
        tc.conn,
        "INSERT INTO bind_test VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13, $14)",
        &diag,
    );
    defer insert_stmt.deinit();

    try std.testing.expectEqual(@as(usize, 14), insert_stmt.paramCount());

    const long_str = "abcdefghijklmnopqrstuvwxyz_0123456789";
    const jp_str = "東京都渋谷区DuckDBテスト文字列";
    const blob_data = "\x00\x01\x7f\x80\xfe\xff";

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

    var sel_stmt = try initRaw(tc.conn, "SELECT * FROM bind_test", &diag);
    defer sel_stmt.deinit();

    var res = try sel_stmt.execute(&diag);
    defer res.deinit();

    var chunk = (try res.fetchChunk(&diag)).?;
    defer chunk.deinit();

    try std.testing.expectEqual(@as(usize, 4), chunk.size());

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

    const v_str = try chunk.vector(11);
    const v_blob = try chunk.vector(12);
    try std.testing.expectEqualStrings("hi", (try v_str.getString(1)).?);
    try std.testing.expectEqualStrings(long_str, (try v_str.getString(2)).?);
    try std.testing.expectEqualStrings(jp_str, (try v_str.getString(3)).?);
    try std.testing.expectEqualSlices(u8, "", (try v_blob.getBlob(1)).?);
    try std.testing.expectEqualSlices(u8, blob_data, (try v_blob.getBlob(2)).?);
    try std.testing.expectEqualSlices(u8, blob_data, (try v_blob.getBlob(3)).?);
}

test "Statement execute captures runtime error into ErrorDetail and overwrites stale diag" {
    var tc = try TestSession.open();
    defer tc.deinit();

    var diag: ErrorDetail = .empty;
    diag.set(.constraint, "stale");

    var stmt = try initRaw(tc.conn, "SELECT CAST($1 AS INTEGER)", &diag);
    defer stmt.deinit();

    try stmt.bindString(1, "not_an_integer");
    try std.testing.expectError(error.ExecutionFailed, stmt.execute(&diag));
    try std.testing.expect(diag.hasError());
    try std.testing.expect(diag.slice().len > 0);
    try std.testing.expect(!std.mem.eql(u8, "stale", diag.slice()));
}

test "Statement deinit is idempotent and guards post-deinit calls" {
    var tc = try TestSession.open();
    defer tc.deinit();

    var stmt = try initRaw(tc.conn, "SELECT $1::INTEGER", null);
    stmt.deinit();
    stmt.deinit();

    try std.testing.expectEqual(@as(usize, 0), stmt.paramCount());
    try std.testing.expectError(error.InvalidArgument, stmt.paramName(std.testing.allocator, 1));
    try std.testing.expectError(error.InvalidArgument, stmt.paramType(1));
    try std.testing.expectError(error.InvalidArgument, stmt.clearBindings());
    try std.testing.expectError(error.InvalidArgument, stmt.bindInt32(1, 7));
    try std.testing.expectError(error.InvalidArgument, stmt.execute(null));
    try std.testing.expectError(error.InvalidArgument, stmt.exec(null));
    try std.testing.expectError(error.InvalidArgument, stmt.bind(1, 7));
    try std.testing.expectError(error.InvalidArgument, stmt.bindAll(.{7}));
}

test "Statement.bind and bindAll support ergonomic types, arity checks, and closed handle" {
    var tc = try TestSession.open();
    defer tc.deinit();

    var diag: ErrorDetail = .empty;
    var stmt = try initRaw(
        tc.conn,
        "SELECT $1::UBIGINT, $2::BIGINT, $3::UBIGINT, $4::VARCHAR, $5::VARCHAR, $6::VARCHAR, $7::BLOB, $8::INTEGER, $9::INTEGER, $10::DOUBLE, $11::BOOLEAN",
        &diag,
    );
    defer stmt.deinit();

    var mut_buf = [_]u8{ 'm', 'u', 't' };
    const mut_slice: []u8 = &mut_buf;
    const const_slice: []const u8 = "const";
    var arr_buf = [_]u8{ 'a', 'r', 'r' };
    const u_val: usize = 42;
    const i_val: isize = -99;
    const big_comptime = @as(comptime_int, std.math.maxInt(i64)) + 1;
    const opt_some: ?i32 = 123;
    const opt_none: ?i32 = null;
    const blob_val: Value = .{ .blob = "\x00\x01\xfe\xff" };

    // Arity mismatch checks.
    try std.testing.expectError(error.InvalidArgument, stmt.bindAll(.{u_val}));
    try std.testing.expectError(
        error.IndexOutOfBounds,
        stmt.bindAll(.{ u_val, i_val, big_comptime, mut_slice, const_slice, &arr_buf, blob_val, null, opt_none, 1.5, true, 0 }),
    );

    try stmt.bindAll(.{
        u_val,
        i_val,
        big_comptime,
        mut_slice,
        const_slice,
        &arr_buf,
        blob_val,
        null,
        opt_some,
        2.5,
        true,
    });

    var res = try stmt.execute(&diag);
    defer res.deinit();
    const row = (try res.nextRow(&diag)).?;
    try std.testing.expectEqual(@as(u64, 42), try row.get(u64, 0));
    try std.testing.expectEqual(@as(i64, -99), try row.get(i64, 1));
    try std.testing.expectEqual(@as(u64, @as(u64, std.math.maxInt(i64)) + 1), try row.get(u64, 2));
    try std.testing.expectEqualStrings("mut", try row.get([]const u8, 3));
    try std.testing.expectEqualStrings("const", try row.get([]const u8, 4));
    try std.testing.expectEqualStrings("arr", try row.get([]const u8, 5));
    try std.testing.expectEqualSlices(u8, "\x00\x01\xfe\xff", (try row.get(Value, 6)).blob);
    try std.testing.expect(try row.isNull(7));
    try std.testing.expectEqual(@as(i32, 123), try row.get(i32, 8));
    try std.testing.expectEqual(@as(f64, 2.5), try row.get(f64, 9));
    try std.testing.expectEqual(true, try row.get(bool, 10));

    // Sentinel-terminated slice and array literal plus opt_none.
    var s2 = try initRaw(tc.conn, "SELECT $1::VARCHAR, $2::VARCHAR, $3::INTEGER, $4::FLOAT", &diag);
    defer s2.deinit();
    const z_slice: [:0]const u8 = "hello_z";
    var z_mut = [_:0]u8{ 'z', 'm' };
    try s2.bindAll(.{ z_slice, z_mut[0..], opt_none, @as(f32, 1.25) });
    var r2 = try s2.execute(&diag);
    defer r2.deinit();
    const row2 = (try r2.nextRow(&diag)).?;
    try std.testing.expectEqualStrings("hello_z", try row2.get([]const u8, 0));
    try std.testing.expectEqualStrings("zm", try row2.get([]const u8, 1));
    try std.testing.expect(try row2.isNull(2));
    try std.testing.expectEqual(@as(f32, 1.25), try row2.get(f32, 3));
}
