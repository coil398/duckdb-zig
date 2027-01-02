const std = @import("std");
const c_internal = @import("c.zig");
const c = c_internal.c;
const err_mod = @import("error.zig");
const Error = err_mod.Error;
const ErrorDetail = err_mod.ErrorDetail;
const types = @import("types.zig");
const LogicalType = types.LogicalType;
const Value = types.Value;
const chunk_mod = @import("chunk.zig");
const DataChunk = chunk_mod.DataChunk;

fn captureAppenderError(raw: c.duckdb_appender, diag: ?*ErrorDetail, fallback: []const u8) void {
    var err_data = c.duckdb_appender_error_data(raw);
    if (!ErrorDetail.captureAndDestroyErrorData(diag, &err_data)) {
        ErrorDetail.setFallback(diag, .invalid, null, fallback);
    } else if (diag) |out| {
        if (out.slice().len == 0) out.set(out.error_type, fallback);
    }
}

fn checkState(
    app: c.duckdb_appender,
    state: c.duckdb_state,
    err: Error,
    diag: ?*ErrorDetail,
    fallback: []const u8,
) Error!void {
    if (state == c.DuckDBError) {
        captureAppenderError(app, diag, fallback);
        return err;
    }
}

fn setClosedError(diag: ?*ErrorDetail) Error {
    ErrorDetail.setFallback(diag, .invalid, null, "appender handle is closed");
    return error.InvalidArgument;
}

/// Package-internal constructor targeting `(catalog, schema, table)` on a raw connection.
/// When creation fails, captures error details into `diag` (with fallback) and destroys
/// the handle DuckDB allocates on failure before returning.
pub fn initRaw(
    conn: c.duckdb_connection,
    catalog: ?[:0]const u8,
    schema: ?[:0]const u8,
    table: [:0]const u8,
    diag: ?*ErrorDetail,
) Error!Appender {
    if (conn == null) {
        ErrorDetail.setFallback(diag, .invalid, null, "connection handle is null");
        return error.InvalidArgument;
    }
    if (catalog) |s| {
        c_internal.checkNoInteriorNul(s) catch {
            ErrorDetail.setFallback(diag, .invalid, null, "catalog name contains interior NUL byte");
            return error.InvalidArgument;
        };
    }
    if (schema) |s| {
        c_internal.checkNoInteriorNul(s) catch {
            ErrorDetail.setFallback(diag, .invalid, null, "schema name contains interior NUL byte");
            return error.InvalidArgument;
        };
    }
    c_internal.checkNoInteriorNul(table) catch {
        ErrorDetail.setFallback(diag, .invalid, null, "table name contains interior NUL byte");
        return error.InvalidArgument;
    };

    var raw: c.duckdb_appender = null;
    const state = c.duckdb_appender_create_ext(
        conn,
        if (catalog) |s| s.ptr else null,
        if (schema) |s| s.ptr else null,
        table.ptr,
        &raw,
    );
    if (state == c.DuckDBError) {
        if (raw != null) {
            captureAppenderError(raw, diag, "duckdb_appender_create_ext failed");
            _ = c.duckdb_appender_destroy(&raw);
        } else {
            ErrorDetail.setFallback(diag, .invalid, null, "duckdb_appender_create_ext failed");
        }
        return error.AppenderFailed;
    }
    if (raw == null) {
        ErrorDetail.setFallback(diag, .invalid, null, "duckdb_appender_create_ext returned null appender");
        return error.AppenderFailed;
    }
    return .{ .raw = raw };
}

/// Owning wrapper over `duckdb_appender` supporting both vectorized `DataChunk`
/// bulk appends and the row-by-row DuckDB C appender API.
pub const Appender = struct {
    raw: ?c.duckdb_appender,

    /// Safety-net cleanup intended for `defer`. Call `close(diag)` explicitly
    /// before `deinit()` to observe final flush or constraint errors.
    pub fn deinit(self: *Appender) void {
        if (self.raw) |*ptr| {
            _ = c.duckdb_appender_destroy(ptr);
            self.raw = null;
        }
    }

    /// Flushes and closes the appender, capturing any final error into `diag`
    /// before destroying the underlying handle. Idempotent once closed.
    pub fn close(self: *Appender, diag: ?*ErrorDetail) Error!void {
        var ptr = self.raw orelse return;
        defer {
            _ = c.duckdb_appender_destroy(&ptr);
            self.raw = null;
        }
        try checkState(ptr, c.duckdb_appender_close(ptr), error.CloseFailed, diag, "duckdb_appender_close failed");
    }

    /// Flushes buffered rows to the target table.
    /// Per DuckDB's C API contract, a failed flush invalidates all appender data
    /// and destroys the underlying handle before returning `error.FlushFailed`.
    /// Subsequent `flush`/`append*` calls return `error.InvalidArgument`; `close`/`deinit` become no-ops.
    pub fn flush(self: *Appender, diag: ?*ErrorDetail) Error!void {
        var ptr = self.raw orelse return setClosedError(diag);
        if (c.duckdb_appender_flush(ptr) == c.DuckDBError) {
            captureAppenderError(ptr, diag, "duckdb_appender_flush failed");
            _ = c.duckdb_appender_destroy(&ptr);
            self.raw = null;
            return error.FlushFailed;
        }
    }

    pub fn columnCount(self: *const Appender) usize {
        const ptr = self.raw orelse return 0;
        return @intCast(c.duckdb_appender_column_count(ptr));
    }

    pub fn columnType(self: *const Appender, col_idx: usize) Error!LogicalType {
        const ptr = self.raw orelse return error.InvalidArgument;
        if (col_idx >= self.columnCount()) return error.IndexOutOfBounds;
        const lt = c.duckdb_appender_column_type(ptr, col_idx);
        if (lt == null) return error.InvalidArgument;
        return LogicalType.fromOwnedRaw(lt);
    }

    pub fn addColumn(self: *Appender, name: [:0]const u8, diag: ?*ErrorDetail) Error!void {
        const ptr = self.raw orelse return setClosedError(diag);
        c_internal.checkNoInteriorNul(name) catch {
            ErrorDetail.setFallback(diag, .invalid, null, "column name contains interior NUL byte");
            return error.InvalidArgument;
        };
        try checkState(ptr, c.duckdb_appender_add_column(ptr, name.ptr), error.AppenderFailed, diag, "duckdb_appender_add_column failed");
    }

    pub fn clearColumns(self: *Appender, diag: ?*ErrorDetail) Error!void {
        const ptr = self.raw orelse return setClosedError(diag);
        try checkState(ptr, c.duckdb_appender_clear_columns(ptr), error.AppenderFailed, diag, "duckdb_appender_clear_columns failed");
    }

    /// Allocates a `DataChunk` matching the appender's current runtime column schema.
    /// `gpa` is used only for the temporary logical-type array during creation.
    pub fn createDataChunk(self: *const Appender, gpa: std.mem.Allocator) Error!DataChunk {
        const ptr = self.raw orelse return error.InvalidArgument;
        const count = self.columnCount();
        if (count == 0) return error.InvalidArgument;

        const raw_types = try gpa.alloc(c.duckdb_logical_type, count);
        defer gpa.free(raw_types);

        var fetched: usize = 0;
        defer {
            for (raw_types[0..fetched]) |*lt| {
                c.duckdb_destroy_logical_type(lt);
            }
        }

        for (0..count) |i| {
            const lt = c.duckdb_appender_column_type(ptr, i);
            if (lt == null) return error.AppenderFailed;
            raw_types[i] = lt;
            fetched += 1;
        }

        return chunk_mod.initFromRawLogicalTypes(raw_types);
    }

    /// Appends a `DataChunk` to the table.
    /// DuckDB does not reset `chunk`; callers must call `chunk.reset()` before reusing it.
    pub fn appendChunk(self: *Appender, chunk: *const DataChunk, diag: ?*ErrorDetail) Error!void {
        const app = self.raw orelse return setClosedError(diag);
        const chunk_raw = chunk.raw orelse {
            ErrorDetail.setFallback(diag, .invalid, null, "data chunk handle is closed");
            return error.InvalidArgument;
        };
        try checkState(app, c.duckdb_append_data_chunk(app, chunk_raw), error.AppenderFailed, diag, "duckdb_append_data_chunk failed");
    }

    pub fn beginRow(self: *Appender, diag: ?*ErrorDetail) Error!void {
        return self.appendNoArg(c.duckdb_appender_begin_row, diag, "duckdb_appender_begin_row failed");
    }

    pub fn endRow(self: *Appender, diag: ?*ErrorDetail) Error!void {
        return self.appendNoArg(c.duckdb_appender_end_row, diag, "duckdb_appender_end_row failed");
    }

    pub fn appendNull(self: *Appender, diag: ?*ErrorDetail) Error!void {
        return self.appendNoArg(c.duckdb_append_null, diag, "duckdb_append_null failed");
    }

    pub fn appendDefault(self: *Appender, diag: ?*ErrorDetail) Error!void {
        return self.appendNoArg(c.duckdb_append_default, diag, "duckdb_append_default failed");
    }

    pub fn appendBool(self: *Appender, value: bool, diag: ?*ErrorDetail) Error!void {
        return self.appendScalar(c.duckdb_append_bool, value, diag, "duckdb_append_bool failed");
    }

    pub fn appendInt8(self: *Appender, value: i8, diag: ?*ErrorDetail) Error!void {
        return self.appendScalar(c.duckdb_append_int8, value, diag, "duckdb_append_int8 failed");
    }

    pub fn appendInt16(self: *Appender, value: i16, diag: ?*ErrorDetail) Error!void {
        return self.appendScalar(c.duckdb_append_int16, value, diag, "duckdb_append_int16 failed");
    }

    pub fn appendInt32(self: *Appender, value: i32, diag: ?*ErrorDetail) Error!void {
        return self.appendScalar(c.duckdb_append_int32, value, diag, "duckdb_append_int32 failed");
    }

    pub fn appendInt64(self: *Appender, value: i64, diag: ?*ErrorDetail) Error!void {
        return self.appendScalar(c.duckdb_append_int64, value, diag, "duckdb_append_int64 failed");
    }

    pub fn appendUInt8(self: *Appender, value: u8, diag: ?*ErrorDetail) Error!void {
        return self.appendScalar(c.duckdb_append_uint8, value, diag, "duckdb_append_uint8 failed");
    }

    pub fn appendUInt16(self: *Appender, value: u16, diag: ?*ErrorDetail) Error!void {
        return self.appendScalar(c.duckdb_append_uint16, value, diag, "duckdb_append_uint16 failed");
    }

    pub fn appendUInt32(self: *Appender, value: u32, diag: ?*ErrorDetail) Error!void {
        return self.appendScalar(c.duckdb_append_uint32, value, diag, "duckdb_append_uint32 failed");
    }

    pub fn appendUInt64(self: *Appender, value: u64, diag: ?*ErrorDetail) Error!void {
        return self.appendScalar(c.duckdb_append_uint64, value, diag, "duckdb_append_uint64 failed");
    }

    pub fn appendFloat32(self: *Appender, value: f32, diag: ?*ErrorDetail) Error!void {
        return self.appendScalar(c.duckdb_append_float, value, diag, "duckdb_append_float failed");
    }

    pub fn appendFloat64(self: *Appender, value: f64, diag: ?*ErrorDetail) Error!void {
        return self.appendScalar(c.duckdb_append_double, value, diag, "duckdb_append_double failed");
    }

    pub fn appendString(self: *Appender, bytes: []const u8, diag: ?*ErrorDetail) Error!void {
        return self.appendBytes(c.duckdb_append_varchar_length, bytes, diag, "duckdb_append_varchar_length failed");
    }

    pub fn appendBlob(self: *Appender, bytes: []const u8, diag: ?*ErrorDetail) Error!void {
        return self.appendBytes(c.duckdb_append_blob, bytes, diag, "duckdb_append_blob failed");
    }

    pub fn appendValue(self: *Appender, value: Value, diag: ?*ErrorDetail) Error!void {
        return switch (value) {
            .null_val => self.appendNull(diag),
            .boolean => |v| self.appendBool(v, diag),
            .int8 => |v| self.appendInt8(v, diag),
            .int16 => |v| self.appendInt16(v, diag),
            .int32 => |v| self.appendInt32(v, diag),
            .int64 => |v| self.appendInt64(v, diag),
            .uint8 => |v| self.appendUInt8(v, diag),
            .uint16 => |v| self.appendUInt16(v, diag),
            .uint32 => |v| self.appendUInt32(v, diag),
            .uint64 => |v| self.appendUInt64(v, diag),
            .float32 => |v| self.appendFloat32(v, diag),
            .float64 => |v| self.appendFloat64(v, diag),
            .varchar => |v| self.appendString(v, diag),
            .blob => |v| self.appendBlob(v, diag),
        };
    }

    inline fn appendNoArg(
        self: *Appender,
        comptime c_fn: anytype,
        diag: ?*ErrorDetail,
        fallback: []const u8,
    ) Error!void {
        const ptr = self.raw orelse return setClosedError(diag);
        try checkState(ptr, c_fn(ptr), error.AppenderFailed, diag, fallback);
    }

    inline fn appendScalar(
        self: *Appender,
        comptime c_fn: anytype,
        value: anytype,
        diag: ?*ErrorDetail,
        fallback: []const u8,
    ) Error!void {
        const ptr = self.raw orelse return setClosedError(diag);
        try checkState(ptr, c_fn(ptr, value), error.AppenderFailed, diag, fallback);
    }

    inline fn appendBytes(
        self: *Appender,
        comptime c_fn: anytype,
        bytes: []const u8,
        diag: ?*ErrorDetail,
        fallback: []const u8,
    ) Error!void {
        const ptr = self.raw orelse return setClosedError(diag);
        try checkState(
            ptr,
            c_fn(ptr, c_internal.emptySafePtr(bytes), bytes.len),
            error.AppenderFailed,
            diag,
            fallback,
        );
    }
};

const TestSession = @import("test_support.zig").TestSession;

test "appender.initRaw captures error, rejects interior NUL, and cleans up handle" {
    var session = try TestSession.open();
    defer session.deinit();

    var diag: ErrorDetail = .empty;
    diag.set(.constraint, "stale");
    try std.testing.expectError(
        error.InvalidArgument,
        initRaw(null, null, null, "t", &diag),
    );
    try std.testing.expectEqual(err_mod.ErrorType.invalid, diag.error_type);
    try std.testing.expect(!std.mem.eql(u8, "stale", diag.slice()));

    diag.set(.constraint, "stale");
    try std.testing.expectError(
        error.InvalidArgument,
        initRaw(session.conn, "cat\x00x", null, "t", &diag),
    );
    try std.testing.expectEqual(err_mod.ErrorType.invalid, diag.error_type);
    try std.testing.expect(!std.mem.eql(u8, "stale", diag.slice()));

    diag.set(.constraint, "stale");
    try std.testing.expectError(
        error.InvalidArgument,
        initRaw(session.conn, null, "sch\x00x", "t", &diag),
    );
    try std.testing.expectEqual(err_mod.ErrorType.invalid, diag.error_type);

    diag.set(.constraint, "stale");
    try std.testing.expectError(
        error.InvalidArgument,
        initRaw(session.conn, null, null, "tab\x00x", &diag),
    );
    try std.testing.expectEqual(err_mod.ErrorType.invalid, diag.error_type);

    diag.set(.constraint, "stale");
    try std.testing.expectError(
        error.AppenderFailed,
        initRaw(session.conn, null, null, "missing_table", &diag),
    );
    try std.testing.expect(diag.hasError());
    try std.testing.expect(diag.slice().len > 0);
    try std.testing.expectEqual(err_mod.ErrorType.catalog, diag.error_type);
}

test "Appender.createDataChunk bulk appends multi-chunk and partial trailing rows" {
    var session = try TestSession.open();
    defer session.deinit();
    try session.exec(
        \\CREATE TABLE bulk_t (
        \\  flag BOOLEAN,
        \\  id BIGINT,
        \\  val DOUBLE,
        \\  label VARCHAR,
        \\  payload BLOB
        \\)
    );

    var diag: ErrorDetail = .empty;
    var app = try initRaw(session.conn, null, null, "bulk_t", &diag);
    defer app.deinit();

    try std.testing.expectEqual(@as(usize, 5), app.columnCount());
    var lt_label = try app.columnType(3);
    defer lt_label.deinit();
    try std.testing.expectEqual(types.TypeId.varchar, lt_label.typeId());
    try std.testing.expectError(error.IndexOutOfBounds, app.columnType(5));

    var chunk = try app.createDataChunk(std.testing.allocator);
    defer chunk.deinit();

    const cap = chunk.capacity();
    const total_rows: usize = cap + 52;
    const long_ascii: [64]u8 = @splat('z');
    const long_jp = "東京都渋谷区でDuckDBのテストデータ";

    var offset: usize = 0;
    while (offset < total_rows) {
        const batch_len = @min(cap, total_rows - offset);

        const v_flag = try chunk.vector(0);
        const v_id = try chunk.vector(1);
        const v_val = try chunk.vector(2);
        const v_label = try chunk.vector(3);
        const v_payload = try chunk.vector(4);

        const flags = try v_flag.sliceMut(bool, batch_len);
        const ids = try v_id.sliceMut(i64, batch_len);
        const vals = try v_val.sliceMut(f64, batch_len);

        for (0..batch_len) |row| {
            const global = offset + row;
            flags[row] = (global % 2) == 0;
            ids[row] = @intCast(global);
            vals[row] = @as(f64, @floatFromInt(global)) * 0.5;

            if (global % 10 == 0) {
                v_label.setNull(row);
                v_payload.setNull(row);
            } else {
                const text: []const u8 = switch (global % 5) {
                    1 => "",
                    2 => "short",
                    3 => "東京",
                    4 => &long_ascii,
                    else => long_jp,
                };
                try v_label.setString(row, text);
                try v_payload.setBlob(row, if (global % 3 == 0) "\x00\x7f\xfe\xff" else text);
            }
        }

        try chunk.setSize(batch_len);
        try app.appendChunk(&chunk, &diag);
        chunk.reset();
        offset += batch_len;
    }

    try app.flush(&diag);
    try app.close(&diag);

    try std.testing.expectEqual(@as(i64, @intCast(total_rows)), try session.queryScalarI64("SELECT COUNT(*) FROM bulk_t"));
    try std.testing.expectEqual(@as(i64, 1890), try session.queryScalarI64("SELECT COUNT(label) FROM bulk_t"));
    try std.testing.expectEqual(@as(i64, 210), try session.queryScalarI64("SELECT COUNT(*) FROM bulk_t WHERE label IS NULL"));
    try std.testing.expectEqual(@as(i64, 210), try session.queryScalarI64("SELECT COUNT(*) FROM bulk_t WHERE payload IS NULL"));

    var res = try session.queryResult(
        "SELECT flag, id, label, payload FROM bulk_t WHERE id IN (0, 5, 2049, 2099) ORDER BY id",
    );
    defer c.duckdb_destroy_result(&res);
    var out = (try TestSession.fetchChunk(&res)).?;
    defer out.deinit();
    try std.testing.expectEqual(@as(usize, 4), out.size());

    const o_flag = try out.vector(0);
    const o_id = try out.vector(1);
    const o_label = try out.vector(2);
    const o_payload = try out.vector(3);

    try std.testing.expectEqual(@as(?bool, true), try o_flag.getScalar(bool, 0));
    try std.testing.expectEqual(@as(?i64, 0), try o_id.getScalar(i64, 0));
    try std.testing.expect((try o_label.getString(0)) == null);

    try std.testing.expectEqual(@as(?i64, 5), try o_id.getScalar(i64, 1));
    try std.testing.expectEqualStrings(long_jp, (try o_label.getString(1)).?);

    try std.testing.expectEqual(@as(?i64, 2049), try o_id.getScalar(i64, 2));
    try std.testing.expectEqualStrings(&long_ascii, (try o_label.getString(2)).?);
    try std.testing.expectEqualSlices(u8, "\x00\x7f\xfe\xff", (try o_payload.getBlob(2)).?);

    try std.testing.expectEqual(@as(?bool, false), try o_flag.getScalar(bool, 3));
    try std.testing.expectEqual(@as(?i64, 2099), try o_id.getScalar(i64, 3));
    try std.testing.expectEqualStrings(&long_ascii, (try o_label.getString(3)).?);
}

test "Appender.addColumn and clearColumns support partial column appends and reject interior NUL" {
    var session = try TestSession.open();
    defer session.deinit();
    try session.exec(
        \\CREATE TABLE partial_t (
        \\  id BIGINT,
        \\  note VARCHAR DEFAULT 'default_note',
        \\  tag VARCHAR
        \\)
    );

    var diag: ErrorDetail = .empty;
    var app = try initRaw(session.conn, null, null, "partial_t", &diag);
    defer app.deinit();

    diag.set(.constraint, "stale");
    try std.testing.expectError(error.InvalidArgument, app.addColumn("id\x00extra", &diag));
    try std.testing.expectEqual(err_mod.ErrorType.invalid, diag.error_type);
    try std.testing.expect(!std.mem.eql(u8, "stale", diag.slice()));

    try app.addColumn("id", &diag);
    try std.testing.expectEqual(@as(usize, 1), app.columnCount());

    var lt0 = try app.columnType(0);
    defer lt0.deinit();
    try std.testing.expectEqual(types.TypeId.bigint, lt0.typeId());

    try app.beginRow(&diag);
    try app.appendInt64(42, &diag);
    try app.endRow(&diag);

    try app.clearColumns(&diag);
    try std.testing.expectEqual(@as(usize, 3), app.columnCount());

    try app.beginRow(&diag);
    try app.appendInt64(99, &diag);
    try app.appendString("explicit", &diag);
    try app.appendString("tagged", &diag);
    try app.endRow(&diag);

    try app.close(&diag);

    var res = try session.queryResult("SELECT id, note, tag FROM partial_t ORDER BY id");
    defer c.duckdb_destroy_result(&res);
    var out = (try TestSession.fetchChunk(&res)).?;
    defer out.deinit();
    try std.testing.expectEqual(@as(usize, 2), out.size());

    const o_id = try out.vector(0);
    const o_note = try out.vector(1);
    const o_tag = try out.vector(2);

    try std.testing.expectEqual(@as(?i64, 42), try o_id.getScalar(i64, 0));
    try std.testing.expectEqualStrings("default_note", (try o_note.getString(0)).?);
    try std.testing.expect((try o_tag.getString(0)) == null);

    try std.testing.expectEqual(@as(?i64, 99), try o_id.getScalar(i64, 1));
    try std.testing.expectEqualStrings("explicit", (try o_note.getString(1)).?);
    try std.testing.expectEqualStrings("tagged", (try o_tag.getString(1)).?);
}

test "Appender row-by-row API appends all scalar types, strings, blobs, NULL, default, and Value" {
    var session = try TestSession.open();
    defer session.deinit();
    try session.exec(
        \\CREATE TABLE row_t (
        \\  c_bool BOOLEAN,
        \\  c_i8 TINYINT,
        \\  c_i16 SMALLINT,
        \\  c_i32 INTEGER,
        \\  c_i64 BIGINT,
        \\  c_u8 UTINYINT,
        \\  c_u16 USMALLINT,
        \\  c_u32 UINTEGER,
        \\  c_u64 UBIGINT,
        \\  c_f32 FLOAT,
        \\  c_f64 DOUBLE,
        \\  c_str VARCHAR DEFAULT 'fallback',
        \\  c_blob BLOB
        \\)
    );

    var diag: ErrorDetail = .empty;
    var app = try initRaw(session.conn, null, null, "row_t", &diag);
    defer app.deinit();

    const long_jp = "日本語の長い文字列テストでDuckDBアペンダーを確認";

    try app.beginRow(&diag);
    try app.appendBool(true, &diag);
    try app.appendInt8(-8, &diag);
    try app.appendInt16(-1600, &diag);
    try app.appendInt32(-320_000, &diag);
    try app.appendInt64(-64_000_000_000, &diag);
    try app.appendUInt8(200, &diag);
    try app.appendUInt16(50_000, &diag);
    try app.appendUInt32(3_000_000_000, &diag);
    try app.appendUInt64(12_000_000_000_000, &diag);
    try app.appendFloat32(2.5, &diag);
    try app.appendFloat64(6.25, &diag);
    try app.appendString(long_jp, &diag);
    try app.appendBlob("\x00\x01\xfe\xff", &diag);
    try app.endRow(&diag);

    try app.beginRow(&diag);
    try app.appendValue(.{ .boolean = false }, &diag);
    try app.appendValue(.{ .int8 = 1 }, &diag);
    try app.appendValue(.{ .int16 = 2 }, &diag);
    try app.appendValue(.{ .int32 = 3 }, &diag);
    try app.appendValue(.{ .int64 = 4 }, &diag);
    try app.appendValue(.{ .uint8 = 5 }, &diag);
    try app.appendValue(.{ .uint16 = 6 }, &diag);
    try app.appendValue(.{ .uint32 = 7 }, &diag);
    try app.appendValue(.{ .uint64 = 8 }, &diag);
    try app.appendValue(.{ .float32 = 9.0 }, &diag);
    try app.appendValue(.{ .float64 = 10.0 }, &diag);
    try app.appendString("", &diag);
    try app.appendBlob("", &diag);
    try app.endRow(&diag);

    try app.beginRow(&diag);
    for (0..11) |_| try app.appendNull(&diag);
    try app.appendDefault(&diag);
    try app.appendNull(&diag);
    try app.endRow(&diag);

    try app.beginRow(&diag);
    for (0..11) |_| try app.appendValue(.null_val, &diag);
    try app.appendValue(.{ .varchar = "東京" }, &diag);
    try app.appendValue(.{ .blob = "ab\x00cd" }, &diag);
    try app.endRow(&diag);

    try app.close(&diag);

    try std.testing.expectEqual(@as(i64, 4), try session.queryScalarI64("SELECT COUNT(*) FROM row_t"));

    var res = try session.queryResult("SELECT c_bool, c_i64, c_u64, c_f64, c_str, c_blob FROM row_t");
    defer c.duckdb_destroy_result(&res);
    var out = (try TestSession.fetchChunk(&res)).?;
    defer out.deinit();
    try std.testing.expectEqual(@as(usize, 4), out.size());

    const o_bool = try out.vector(0);
    const o_i64 = try out.vector(1);
    const o_u64 = try out.vector(2);
    const o_f64 = try out.vector(3);
    const o_str = try out.vector(4);
    const o_blob = try out.vector(5);

    try std.testing.expectEqual(@as(?bool, true), try o_bool.getScalar(bool, 0));
    try std.testing.expectEqual(@as(?i64, -64_000_000_000), try o_i64.getScalar(i64, 0));
    try std.testing.expectEqual(@as(?u64, 12_000_000_000_000), try o_u64.getScalar(u64, 0));
    try std.testing.expectEqual(@as(?f64, 6.25), try o_f64.getScalar(f64, 0));
    try std.testing.expectEqualStrings(long_jp, (try o_str.getString(0)).?);
    try std.testing.expectEqualSlices(u8, "\x00\x01\xfe\xff", (try o_blob.getBlob(0)).?);

    try std.testing.expectEqualStrings("", (try o_str.getString(1)).?);
    try std.testing.expectEqualSlices(u8, "", (try o_blob.getBlob(1)).?);

    try std.testing.expect((try o_bool.getScalar(bool, 2)) == null);
    try std.testing.expectEqualStrings("fallback", (try o_str.getString(2)).?);
    try std.testing.expect((try o_blob.getBlob(2)) == null);

    try std.testing.expectEqualStrings("東京", (try o_str.getString(3)).?);
    try std.testing.expectEqualSlices(u8, "ab\x00cd", (try o_blob.getBlob(3)).?);
}

test "Appender failed flush overwrites stale diag, invalidates handle, and makes close/deinit no-ops" {
    var session = try TestSession.open();
    defer session.deinit();
    try session.exec("CREATE TABLE pk_t (id BIGINT PRIMARY KEY)");

    var diag: ErrorDetail = .empty;
    var app = try initRaw(session.conn, null, null, "pk_t", &diag);
    defer app.deinit();

    try app.beginRow(&diag);
    try app.appendInt64(1, &diag);
    try app.endRow(&diag);

    try app.beginRow(&diag);
    try app.appendInt64(1, &diag);
    try app.endRow(&diag);

    diag.set(.settings, "stale before flush");
    try std.testing.expectError(error.FlushFailed, app.flush(&diag));

    try std.testing.expect(diag.hasError());
    try std.testing.expect(diag.slice().len > 0);
    try std.testing.expectEqual(err_mod.ErrorType.constraint, diag.error_type);
    try std.testing.expect(!std.mem.eql(u8, "stale before flush", diag.slice()));

    // Handle must be destroyed and invalidated after failed flush.
    try std.testing.expect(app.raw == null);
    try std.testing.expectEqual(@as(usize, 0), app.columnCount());
    try std.testing.expectError(error.InvalidArgument, app.flush(&diag));
    try std.testing.expectError(error.InvalidArgument, app.appendInt64(2, &diag));
    try app.close(&diag);
    app.deinit();
}

test "Appender close and deinit are idempotent" {
    var session = try TestSession.open();
    defer session.deinit();
    try session.exec("CREATE TABLE idem_t (id BIGINT)");

    var diag: ErrorDetail = .empty;
    var app = try initRaw(session.conn, null, null, "idem_t", &diag);
    defer app.deinit();

    try app.close(&diag);
    try app.close(&diag);
    try std.testing.expectEqual(@as(usize, 0), app.columnCount());
    try std.testing.expectError(error.InvalidArgument, app.flush(&diag));
    try std.testing.expectError(error.InvalidArgument, app.createDataChunk(std.testing.allocator));
    app.deinit();
    app.deinit();
}
