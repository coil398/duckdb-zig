const std = @import("std");
const c_internal = @import("c.zig");
const c = c_internal.c;
const err_mod = @import("error.zig");
const Error = err_mod.Error;
const ErrorDetail = err_mod.ErrorDetail;
const types = @import("types.zig");
const LogicalType = types.LogicalType;
const Value = types.Value;
const DataChunk = @import("chunk.zig").DataChunk;

fn captureAppenderError(raw: c.duckdb_appender, diag: ?*ErrorDetail) void {
    var err_data = c.duckdb_appender_error_data(raw);
    _ = ErrorDetail.captureAndDestroyErrorData(diag, &err_data);
}

fn checkState(app: c.duckdb_appender, state: c.duckdb_state, err: Error, diag: ?*ErrorDetail) Error!void {
    if (state == c.DuckDBError) {
        captureAppenderError(app, diag);
        return err;
    }
}

/// Owning wrapper over `duckdb_appender` supporting both vectorized `DataChunk`
/// bulk appends and the row-by-row DuckDB C appender API.
pub const Appender = struct {
    raw: ?c.duckdb_appender,

    /// Opens an appender targeting `(catalog, schema, table)` on a raw connection.
    /// When creation fails, any error details are captured into `diag` and the
    /// handle DuckDB allocates on failure is destroyed before returning.
    pub fn initRaw(
        conn: c.duckdb_connection,
        catalog: ?[:0]const u8,
        schema: ?[:0]const u8,
        table: [:0]const u8,
        diag: ?*ErrorDetail,
    ) Error!Appender {
        if (conn == null) return error.InvalidArgument;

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
                captureAppenderError(raw, diag);
                _ = c.duckdb_appender_destroy(&raw);
            }
            return error.AppenderFailed;
        }
        if (raw == null) return error.AppenderFailed;
        return .{ .raw = raw };
    }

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
        try checkState(ptr, c.duckdb_appender_close(ptr), error.CloseFailed, diag);
    }

    /// Flushes buffered rows to the target table.
    pub fn flush(self: *Appender, diag: ?*ErrorDetail) Error!void {
        const ptr = self.raw orelse return error.InvalidArgument;
        try checkState(ptr, c.duckdb_appender_flush(ptr), error.FlushFailed, diag);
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
        const ptr = self.raw orelse return error.InvalidArgument;
        try checkState(ptr, c.duckdb_appender_add_column(ptr, name.ptr), error.AppenderFailed, diag);
    }

    pub fn clearColumns(self: *Appender, diag: ?*ErrorDetail) Error!void {
        const ptr = self.raw orelse return error.InvalidArgument;
        try checkState(ptr, c.duckdb_appender_clear_columns(ptr), error.AppenderFailed, diag);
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

        const raw_chunk = c.duckdb_create_data_chunk(raw_types.ptr, raw_types.len);
        if (raw_chunk == null) return error.OutOfMemory;
        return DataChunk.fromOwnedRaw(raw_chunk);
    }

    /// Appends a `DataChunk` to the table.
    /// DuckDB does not reset `chunk`; callers must call `chunk.reset()` before reusing it.
    pub fn appendChunk(self: *Appender, chunk: *const DataChunk, diag: ?*ErrorDetail) Error!void {
        const app = self.raw orelse return error.InvalidArgument;
        const chunk_raw = chunk.raw orelse return error.InvalidArgument;
        try checkState(app, c.duckdb_append_data_chunk(app, chunk_raw), error.AppenderFailed, diag);
    }

    pub fn beginRow(self: *Appender, diag: ?*ErrorDetail) Error!void {
        const ptr = self.raw orelse return error.InvalidArgument;
        try checkState(ptr, c.duckdb_appender_begin_row(ptr), error.AppenderFailed, diag);
    }

    pub fn endRow(self: *Appender, diag: ?*ErrorDetail) Error!void {
        const ptr = self.raw orelse return error.InvalidArgument;
        try checkState(ptr, c.duckdb_appender_end_row(ptr), error.AppenderFailed, diag);
    }

    pub fn appendNull(self: *Appender, diag: ?*ErrorDetail) Error!void {
        const ptr = self.raw orelse return error.InvalidArgument;
        try checkState(ptr, c.duckdb_append_null(ptr), error.AppenderFailed, diag);
    }

    pub fn appendDefault(self: *Appender, diag: ?*ErrorDetail) Error!void {
        const ptr = self.raw orelse return error.InvalidArgument;
        try checkState(ptr, c.duckdb_append_default(ptr), error.AppenderFailed, diag);
    }

    pub fn appendBool(self: *Appender, value: bool, diag: ?*ErrorDetail) Error!void {
        const ptr = self.raw orelse return error.InvalidArgument;
        try checkState(ptr, c.duckdb_append_bool(ptr, value), error.AppenderFailed, diag);
    }

    pub fn appendInt8(self: *Appender, value: i8, diag: ?*ErrorDetail) Error!void {
        const ptr = self.raw orelse return error.InvalidArgument;
        try checkState(ptr, c.duckdb_append_int8(ptr, value), error.AppenderFailed, diag);
    }

    pub fn appendInt16(self: *Appender, value: i16, diag: ?*ErrorDetail) Error!void {
        const ptr = self.raw orelse return error.InvalidArgument;
        try checkState(ptr, c.duckdb_append_int16(ptr, value), error.AppenderFailed, diag);
    }

    pub fn appendInt32(self: *Appender, value: i32, diag: ?*ErrorDetail) Error!void {
        const ptr = self.raw orelse return error.InvalidArgument;
        try checkState(ptr, c.duckdb_append_int32(ptr, value), error.AppenderFailed, diag);
    }

    pub fn appendInt64(self: *Appender, value: i64, diag: ?*ErrorDetail) Error!void {
        const ptr = self.raw orelse return error.InvalidArgument;
        try checkState(ptr, c.duckdb_append_int64(ptr, value), error.AppenderFailed, diag);
    }

    pub fn appendUInt8(self: *Appender, value: u8, diag: ?*ErrorDetail) Error!void {
        const ptr = self.raw orelse return error.InvalidArgument;
        try checkState(ptr, c.duckdb_append_uint8(ptr, value), error.AppenderFailed, diag);
    }

    pub fn appendUInt16(self: *Appender, value: u16, diag: ?*ErrorDetail) Error!void {
        const ptr = self.raw orelse return error.InvalidArgument;
        try checkState(ptr, c.duckdb_append_uint16(ptr, value), error.AppenderFailed, diag);
    }

    pub fn appendUInt32(self: *Appender, value: u32, diag: ?*ErrorDetail) Error!void {
        const ptr = self.raw orelse return error.InvalidArgument;
        try checkState(ptr, c.duckdb_append_uint32(ptr, value), error.AppenderFailed, diag);
    }

    pub fn appendUInt64(self: *Appender, value: u64, diag: ?*ErrorDetail) Error!void {
        const ptr = self.raw orelse return error.InvalidArgument;
        try checkState(ptr, c.duckdb_append_uint64(ptr, value), error.AppenderFailed, diag);
    }

    pub fn appendFloat32(self: *Appender, value: f32, diag: ?*ErrorDetail) Error!void {
        const ptr = self.raw orelse return error.InvalidArgument;
        try checkState(ptr, c.duckdb_append_float(ptr, value), error.AppenderFailed, diag);
    }

    pub fn appendFloat64(self: *Appender, value: f64, diag: ?*ErrorDetail) Error!void {
        const ptr = self.raw orelse return error.InvalidArgument;
        try checkState(ptr, c.duckdb_append_double(ptr, value), error.AppenderFailed, diag);
    }

    pub fn appendString(self: *Appender, bytes: []const u8, diag: ?*ErrorDetail) Error!void {
        const ptr = self.raw orelse return error.InvalidArgument;
        try checkState(
            ptr,
            c.duckdb_append_varchar_length(ptr, c_internal.emptySafePtr(bytes), bytes.len),
            error.AppenderFailed,
            diag,
        );
    }

    pub fn appendBlob(self: *Appender, bytes: []const u8, diag: ?*ErrorDetail) Error!void {
        const ptr = self.raw orelse return error.InvalidArgument;
        try checkState(
            ptr,
            c.duckdb_append_blob(ptr, c_internal.emptySafePtr(bytes), bytes.len),
            error.AppenderFailed,
            diag,
        );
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
};

const TestSession = struct {
    db: c.duckdb_database = null,
    conn: c.duckdb_connection = null,

    fn open() !TestSession {
        var session: TestSession = .{};
        if (c.duckdb_open(null, &session.db) == c.DuckDBError) {
            if (session.db != null) c.duckdb_close(&session.db);
            return error.OpenFailed;
        }
        errdefer c.duckdb_close(&session.db);

        if (c.duckdb_connect(session.db, &session.conn) == c.DuckDBError) {
            if (session.conn != null) c.duckdb_disconnect(&session.conn);
            return error.ConnectFailed;
        }
        return session;
    }

    fn deinit(self: *TestSession) void {
        if (self.conn != null) c.duckdb_disconnect(&self.conn);
        if (self.db != null) c.duckdb_close(&self.db);
    }

    fn exec(self: *const TestSession, sql: [:0]const u8) !void {
        var res: c.duckdb_result = undefined;
        defer c.duckdb_destroy_result(&res);
        if (c.duckdb_query(self.conn, sql.ptr, &res) == c.DuckDBError) {
            return error.QueryFailed;
        }
    }

    fn query(self: *const TestSession, sql: [:0]const u8) !c.duckdb_result {
        var res: c.duckdb_result = undefined;
        if (c.duckdb_query(self.conn, sql.ptr, &res) == c.DuckDBError) {
            c.duckdb_destroy_result(&res);
            return error.QueryFailed;
        }
        return res;
    }

    fn fetchChunk(res: *c.duckdb_result) !?DataChunk {
        const raw_chunk = c.duckdb_fetch_chunk(res.*);
        if (raw_chunk == null) {
            if (c.duckdb_result_error(res) != null) return error.QueryFailed;
            return null;
        }
        return DataChunk.fromOwnedRaw(raw_chunk);
    }

    fn queryScalarI64(self: *const TestSession, sql: [:0]const u8) !i64 {
        var res = try self.query(sql);
        defer c.duckdb_destroy_result(&res);
        var chunk = (try fetchChunk(&res)) orelse return error.QueryFailed;
        defer chunk.deinit();
        try std.testing.expectEqual(@as(usize, 1), chunk.size());
        return (try (try chunk.vector(0)).getScalar(i64, 0)).?;
    }
};

test "Appender.initRaw captures error and cleans up handle for missing table" {
    var session = try TestSession.open();
    defer session.deinit();

    var diag: ErrorDetail = .empty;
    try std.testing.expectError(
        error.InvalidArgument,
        Appender.initRaw(null, null, null, "t", &diag),
    );
    try std.testing.expectError(
        error.AppenderFailed,
        Appender.initRaw(session.conn, null, null, "missing_table", &diag),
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
    var app = try Appender.initRaw(session.conn, null, null, "bulk_t", &diag);
    defer app.deinit();

    try std.testing.expectEqual(@as(usize, 5), app.columnCount());
    var lt_label = try app.columnType(3);
    defer lt_label.deinit();
    try std.testing.expectEqual(types.TypeId.varchar, lt_label.typeId());
    try std.testing.expectError(error.IndexOutOfBounds, app.columnType(5));

    var chunk = try app.createDataChunk(std.testing.allocator);
    defer chunk.deinit();

    const cap = chunk.capacity();
    const total_rows: usize = cap + 52; // 2100 = 2048 + 52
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

    var res = try session.query(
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

test "Appender.addColumn and clearColumns support partial column appends" {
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
    var app = try Appender.initRaw(session.conn, null, null, "partial_t", &diag);
    defer app.deinit();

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

    var res = try session.query("SELECT id, note, tag FROM partial_t ORDER BY id");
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
    var app = try Appender.initRaw(session.conn, null, null, "row_t", &diag);
    defer app.deinit();

    const long_jp = "日本語の長い文字列テストでDuckDBアペンダーを確認";

    // Row 0: typed append* methods with long Japanese UTF-8 and binary blob.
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

    // Row 1: empty string/blob, default, and NULL.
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

    // Row 2: appendDefault and appendNull.
    try app.beginRow(&diag);
    for (0..11) |_| try app.appendNull(&diag);
    try app.appendDefault(&diag);
    try app.appendNull(&diag);
    try app.endRow(&diag);

    // Row 3: short UTF-8 string via appendValue.
    try app.beginRow(&diag);
    for (0..11) |_| try app.appendValue(.null_val, &diag);
    try app.appendValue(.{ .varchar = "東京" }, &diag);
    try app.appendValue(.{ .blob = "ab\x00cd" }, &diag);
    try app.endRow(&diag);

    try app.close(&diag);

    try std.testing.expectEqual(@as(i64, 4), try session.queryScalarI64("SELECT COUNT(*) FROM row_t"));

    var res = try session.query("SELECT c_bool, c_i64, c_u64, c_f64, c_str, c_blob FROM row_t");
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

test "Appender constraint violation populates ErrorDetail on flush or close" {
    var session = try TestSession.open();
    defer session.deinit();
    try session.exec("CREATE TABLE pk_t (id BIGINT PRIMARY KEY)");

    var diag: ErrorDetail = .empty;
    var app = try Appender.initRaw(session.conn, null, null, "pk_t", &diag);
    defer app.deinit();

    try app.beginRow(&diag);
    try app.appendInt64(1, &diag);
    try app.endRow(&diag);

    try app.beginRow(&diag);
    try app.appendInt64(1, &diag);
    try app.endRow(&diag);

    var saw_err = false;
    if (app.flush(&diag)) |_| {
        if (app.close(&diag)) |_| {} else |e| {
            try std.testing.expectEqual(error.CloseFailed, e);
            saw_err = true;
        }
    } else |e| {
        try std.testing.expectEqual(error.FlushFailed, e);
        saw_err = true;
    }

    try std.testing.expect(saw_err);
    try std.testing.expect(diag.hasError());
    try std.testing.expect(diag.slice().len > 0);
    try std.testing.expectEqual(err_mod.ErrorType.constraint, diag.error_type);
}

test "Appender close and deinit are idempotent" {
    var session = try TestSession.open();
    defer session.deinit();
    try session.exec("CREATE TABLE idem_t (id BIGINT)");

    var diag: ErrorDetail = .empty;
    var app = try Appender.initRaw(session.conn, null, null, "idem_t", &diag);
    defer app.deinit();

    try app.close(&diag);
    try app.close(&diag);
    try std.testing.expectEqual(@as(usize, 0), app.columnCount());
    try std.testing.expectError(error.InvalidArgument, app.flush(&diag));
    try std.testing.expectError(error.InvalidArgument, app.createDataChunk(std.testing.allocator));
    app.deinit();
    app.deinit();
}
