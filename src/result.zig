const std = @import("std");
const c = @import("c.zig").c;
const err = @import("error.zig");
const Error = err.Error;
const ErrorDetail = err.ErrorDetail;
const types = @import("types.zig");
const TypeId = types.TypeId;
const LogicalType = types.LogicalType;
const ReturnType = types.ReturnType;
const StatementType = types.StatementType;
const DataChunk = @import("chunk.zig").DataChunk;

/// Owning wrapper over `duckdb_result`.
/// Uses the chunk-based DuckDB C API (`duckdb_fetch_chunk`) rather than deprecated result accessors.
pub const Result = struct {
    raw: ?c.duckdb_result,

    pub fn fromOwnedRaw(raw: c.duckdb_result) Result {
        return .{ .raw = raw };
    }

    pub fn deinit(self: *Result) void {
        if (self.raw) |*raw| {
            c.duckdb_destroy_result(raw);
            self.raw = null;
        }
    }

    pub fn columnCount(self: *Result) usize {
        const raw = if (self.raw) |*r| r else return 0;
        return @intCast(c.duckdb_column_count(raw));
    }

    /// Returns a borrowed slice valid until `deinit()`. Never free the returned bytes.
    pub fn columnName(self: *Result, col_idx: usize) Error![]const u8 {
        const raw = if (self.raw) |*r| r else return error.InvalidArgument;
        if (col_idx >= @as(usize, @intCast(c.duckdb_column_count(raw)))) return error.IndexOutOfBounds;
        const name: ?[*:0]const u8 = c.duckdb_column_name(raw, col_idx);
        return if (name) |ptr| std.mem.span(ptr) else "";
    }

    pub fn columnType(self: *Result, col_idx: usize) Error!TypeId {
        const raw = if (self.raw) |*r| r else return error.InvalidArgument;
        if (col_idx >= @as(usize, @intCast(c.duckdb_column_count(raw)))) return error.IndexOutOfBounds;
        return TypeId.fromRaw(c.duckdb_column_type(raw, col_idx));
    }

    /// Returns an owned `LogicalType`; caller must call `deinit()`.
    pub fn columnLogicalType(self: *Result, col_idx: usize) Error!LogicalType {
        const raw = if (self.raw) |*r| r else return error.InvalidArgument;
        if (col_idx >= @as(usize, @intCast(c.duckdb_column_count(raw)))) return error.IndexOutOfBounds;
        const lt = c.duckdb_column_logical_type(raw, col_idx);
        if (lt == null) return error.InvalidArgument;
        return LogicalType.fromOwnedRaw(lt);
    }

    pub fn rowsChanged(self: *Result) u64 {
        const raw = if (self.raw) |*r| r else return 0;
        return @intCast(c.duckdb_rows_changed(raw));
    }

    pub fn returnType(self: *Result) ReturnType {
        const raw = if (self.raw) |*r| r else return .invalid;
        return ReturnType.fromRaw(c.duckdb_result_return_type(raw.*));
    }

    pub fn statementType(self: *Result) StatementType {
        const raw = if (self.raw) |*r| r else return .invalid;
        return StatementType.fromRaw(c.duckdb_result_statement_type(raw.*));
    }

    /// Fetches the next owned `DataChunk`, or `null` at EOF.
    /// When `duckdb_fetch_chunk` returns `null`, inspects `duckdb_result_error` so
    /// mid-stream errors are captured into `diag` and surfaced as `error.QueryFailed`.
    pub fn fetchChunk(self: *Result, diag: ?*ErrorDetail) Error!?DataChunk {
        const raw = if (self.raw) |*r| r else return error.InvalidArgument;
        const raw_chunk = c.duckdb_fetch_chunk(raw.*);
        if (raw_chunk == null) {
            const raw_err: ?[*:0]const u8 = c.duckdb_result_error(raw);
            if (raw_err != null) {
                ErrorDetail.captureResult(diag, raw);
                return error.QueryFailed;
            }
            return null;
        }
        return DataChunk.fromOwnedRaw(raw_chunk);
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

    fn query(self: *TestConn, sql: [:0]const u8) !Result {
        var raw = std.mem.zeroes(c.duckdb_result);
        if (c.duckdb_query(self.conn, sql.ptr, &raw) == c.DuckDBError) {
            c.duckdb_destroy_result(&raw);
            return error.QueryFailed;
        }
        return Result.fromOwnedRaw(raw);
    }
};

test "Result reads multiple chunks including partial trailing chunk and column metadata" {
    var tc = try TestConn.open();
    defer tc.deinit();

    var res = try tc.query("SELECT i AS id, ('row_' || i::VARCHAR) AS label FROM generate_series(1, 4500) AS t(i)");
    defer res.deinit();

    try std.testing.expectEqual(@as(usize, 2), res.columnCount());
    try std.testing.expectEqualStrings("id", try res.columnName(0));
    try std.testing.expectEqualStrings("label", try res.columnName(1));
    try std.testing.expectEqual(TypeId.bigint, try res.columnType(0));
    try std.testing.expectEqual(TypeId.varchar, try res.columnType(1));
    try std.testing.expectEqual(ReturnType.query_result, res.returnType());
    try std.testing.expectEqual(StatementType.select, res.statementType());

    var lt0 = try res.columnLogicalType(0);
    defer lt0.deinit();
    try std.testing.expectEqual(TypeId.bigint, lt0.typeId());

    var lt1 = try res.columnLogicalType(1);
    defer lt1.deinit();
    try std.testing.expectEqual(TypeId.varchar, lt1.typeId());

    try std.testing.expectError(error.IndexOutOfBounds, res.columnName(2));
    try std.testing.expectError(error.IndexOutOfBounds, res.columnType(2));
    try std.testing.expectError(error.IndexOutOfBounds, res.columnLogicalType(2));

    var diag: ErrorDetail = .empty;
    var total_rows: usize = 0;
    var chunk_count: usize = 0;
    var saw_partial = false;
    const cap = DataChunk.vectorSize();

    while (try res.fetchChunk(&diag)) |chunk_val| {
        var chunk = chunk_val;
        defer chunk.deinit();

        const n = chunk.size();
        try std.testing.expect(n > 0 and n <= cap);
        if (n < cap) saw_partial = true;

        const ids = try (try chunk.vector(0)).sliceConst(i64, n);
        const labels = try chunk.vector(1);
        for (ids, 0..) |id, row| {
            total_rows += 1;
            try std.testing.expectEqual(@as(i64, @intCast(total_rows)), id);
            if (total_rows == 1) {
                try std.testing.expectEqualStrings("row_1", (try labels.getString(row)).?);
            } else if (total_rows == 4500) {
                try std.testing.expectEqualStrings("row_4500", (try labels.getString(row)).?);
            }
        }
        chunk_count += 1;
    }

    try std.testing.expect(!diag.hasError());
    try std.testing.expectEqual(@as(usize, 4500), total_rows);
    try std.testing.expectEqual(@as(usize, 3), chunk_count);
    try std.testing.expect(saw_partial);
}

test "Result reports rowsChanged and statement metadata for DML" {
    var tc = try TestConn.open();
    defer tc.deinit();

    {
        var ddl = try tc.query("CREATE TABLE items (id INTEGER)");
        defer ddl.deinit();
        try std.testing.expectEqual(StatementType.create, ddl.statementType());
    }
    {
        var ins = try tc.query("INSERT INTO items VALUES (1), (2), (3)");
        defer ins.deinit();
        try std.testing.expectEqual(@as(u64, 3), ins.rowsChanged());
        try std.testing.expectEqual(ReturnType.changed_rows, ins.returnType());
        try std.testing.expectEqual(StatementType.insert, ins.statementType());
    }
}

test "Result deinit is idempotent and guards post-deinit calls" {
    var tc = try TestConn.open();
    defer tc.deinit();

    var res = try tc.query("SELECT 42 AS answer");
    res.deinit();
    res.deinit();

    try std.testing.expectEqual(@as(usize, 0), res.columnCount());
    try std.testing.expectEqual(@as(u64, 0), res.rowsChanged());
    try std.testing.expectEqual(ReturnType.invalid, res.returnType());
    try std.testing.expectEqual(StatementType.invalid, res.statementType());
    try std.testing.expectError(error.InvalidArgument, res.columnName(0));
    try std.testing.expectError(error.InvalidArgument, res.columnType(0));
    try std.testing.expectError(error.InvalidArgument, res.columnLogicalType(0));
    try std.testing.expectError(error.InvalidArgument, res.fetchChunk(null));
}
