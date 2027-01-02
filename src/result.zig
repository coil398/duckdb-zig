const std = @import("std");
const c = @import("c.zig").c;
const err = @import("error.zig");
const Error = err.Error;
const ErrorType = err.ErrorType;
const ErrorDetail = err.ErrorDetail;
const types = @import("types.zig");
const TypeId = types.TypeId;
const LogicalType = types.LogicalType;
const ReturnType = types.ReturnType;
const StatementType = types.StatementType;
const chunk_mod = @import("chunk.zig");
const DataChunk = chunk_mod.DataChunk;
const ChunkView = chunk_mod.ChunkView;
const Row = chunk_mod.Row;

/// Owning wrapper over `duckdb_result`.
/// Uses the chunk-based DuckDB C API (`duckdb_fetch_chunk`) rather than deprecated result accessors.
pub const Result = struct {
    raw: ?c.duckdb_result,
    current_chunk: ?DataChunk = null,
    row_cursor: usize = 0,
    col_count: usize = 0,
    chunk_size: usize = 0,
    inline_types: [chunk_mod.inline_type_cache_len]TypeId = @splat(.invalid),
    inline_vectors: [chunk_mod.inline_type_cache_len]c.duckdb_vector = @splat(null),
    cached_cols: usize = 0,

    pub fn fromOwnedRaw(raw: c.duckdb_result) Result {
        var r = raw;
        const col_count: usize = @intCast(c.duckdb_column_count(&r));
        var inline_types: [chunk_mod.inline_type_cache_len]TypeId = @splat(.invalid);
        const max_cached = @min(col_count, chunk_mod.inline_type_cache_len);
        var cached_cols: usize = 0;
        for (0..max_cached) |i| {
            const tid = TypeId.fromRaw(c.duckdb_column_type(&r, i));
            if (tid == .invalid) break;
            inline_types[i] = tid;
            cached_cols += 1;
        }
        return .{
            .raw = r,
            .col_count = col_count,
            .inline_types = inline_types,
            .cached_cols = cached_cols,
        };
    }

    pub fn deinit(self: *Result) void {
        self.clearCurrentChunk();
        if (self.raw) |*raw| {
            c.duckdb_destroy_result(raw);
            self.raw = null;
        }
        self.col_count = 0;
        self.cached_cols = 0;
        self.chunk_size = 0;
    }

    pub fn columnCount(self: *Result) usize {
        return self.col_count;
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
    /// Clears any chunk previously borrowed via `nextChunk`/`nextRow`.
    /// When `duckdb_fetch_chunk` returns `null`, inspects `duckdb_result_error` so
    /// mid-stream errors are captured into `diag` and surfaced as `error.QueryFailed`.
    pub fn fetchChunk(self: *Result, diag: ?*ErrorDetail) Error!?DataChunk {
        self.clearCurrentChunk();
        return self.fetchChunkRaw(diag);
    }

    /// Advances to the next non-empty chunk and returns a borrowed `ChunkView`,
    /// or `null` at EOF. Empty (0-row) chunks are destroyed and skipped.
    /// Marks the yielded chunk as consumed so a subsequent `nextRow` advances
    /// to the next chunk instead of re-reading row 0.
    /// The returned view is invalidated by the next `nextChunk`, `nextRow` (on
    /// advancing), `fetchChunk`, or `deinit` call.
    pub fn nextChunk(self: *Result, diag: ?*ErrorDetail) Error!?ChunkView {
        if (!try self.loadNextNonEmptyChunk(diag)) return null;
        const n = self.chunk_size;
        self.row_cursor = n;
        return .{
            .chunk = &self.current_chunk.?,
            .row_count = n,
            .col_vectors = self.inline_vectors[0..self.cached_cols],
            .col_types = self.inline_types[0..self.cached_cols],
        };
    }

    /// Advances to the next row across chunks and returns a borrowed `Row`,
    /// or `null` at EOF. Empty (0-row) chunks are destroyed and skipped.
    /// The returned row is invalidated by the next `nextRow` (when it crosses
    /// a chunk boundary), `nextChunk`, `fetchChunk`, or `deinit` call.
    pub fn nextRow(self: *Result, diag: ?*ErrorDetail) Error!?Row {
        if (self.row_cursor >= self.chunk_size) {
            if (!try self.loadNextNonEmptyChunk(diag)) return null;
        }
        const n = self.chunk_size;
        const r = self.row_cursor;
        self.row_cursor = r + 1;
        return .{
            .chunk = .{
                .chunk = &self.current_chunk.?,
                .row_count = n,
                .col_vectors = self.inline_vectors[0..self.cached_cols],
                .col_types = self.inline_types[0..self.cached_cols],
            },
            .row_idx = r,
        };
    }

    fn clearCurrentChunk(self: *Result) void {
        if (self.current_chunk) |*chunk| {
            chunk.deinit();
            self.current_chunk = null;
        }
        self.chunk_size = 0;
        self.row_cursor = 0;
        @memset(self.inline_vectors[0..self.cached_cols], null);
    }

    fn fetchChunkRaw(self: *Result, diag: ?*ErrorDetail) Error!?DataChunk {
        const raw = if (self.raw) |*r| r else {
            ErrorDetail.setFallback(diag, .invalid, null, "result handle is closed");
            return error.InvalidArgument;
        };
        const raw_chunk = c.duckdb_fetch_chunk(raw.*);
        if (raw_chunk == null) {
            const raw_err: ?[*:0]const u8 = c.duckdb_result_error(raw);
            if (raw_err != null) {
                ErrorDetail.setFallback(
                    diag,
                    ErrorType.fromRaw(c.duckdb_result_error_type(raw)),
                    raw_err,
                    "duckdb_fetch_chunk failed",
                );
                return error.QueryFailed;
            }
            return null;
        }
        return DataChunk.fromOwnedRaw(raw_chunk);
    }

    fn loadNextNonEmptyChunk(self: *Result, diag: ?*ErrorDetail) Error!bool {
        self.clearCurrentChunk();
        while (try self.fetchChunkRaw(diag)) |chunk_val| {
            var chunk = chunk_val;
            const n = chunk.size();
            if (n == 0) {
                chunk.deinit();
                continue;
            }
            const raw_chunk = chunk.raw.?;
            for (0..self.cached_cols) |i| {
                const raw_vec = c.duckdb_data_chunk_get_vector(raw_chunk, i);
                if (raw_vec == null) {
                    @memset(self.inline_vectors[0..self.cached_cols], null);
                    break;
                }
                self.inline_vectors[i] = raw_vec;
            }
            self.current_chunk = chunk;
            self.chunk_size = n;
            self.row_cursor = 0;
            return true;
        }
        return false;
    }
};

const TestSession = @import("test_support.zig").TestSession;

test "Result reads multiple chunks including partial trailing chunk and column metadata" {
    var tc = try TestSession.open();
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
    var tc = try TestSession.open();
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
    var tc = try TestSession.open();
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
    try std.testing.expectError(error.InvalidArgument, res.nextChunk(null));
    try std.testing.expectError(error.InvalidArgument, res.nextRow(null));
}

test "Result.nextChunk and nextRow iterate across multiple chunks and support mixed traversal" {
    var tc = try TestSession.open();
    defer tc.deinit();

    var diag: ErrorDetail = .empty;
    const cap = DataChunk.vectorSize();

    // nextChunk across > 2 chunks (4500 rows).
    {
        var res = try tc.query("SELECT i AS id, ('v' || i::VARCHAR) AS label FROM generate_series(1, 4500) AS t(i)");
        defer res.deinit();

        var total: usize = 0;
        var chunks: usize = 0;
        while (try res.nextChunk(&diag)) |cv| {
            try std.testing.expect(cv.size() > 0 and cv.size() <= cap);
            const ids = try cv.sliceConst(i64, 0);
            const labels = try cv.strings(1);
            for (ids, 0..) |id, r| {
                total += 1;
                try std.testing.expectEqual(@as(i64, @intCast(total)), id);
                if (total == 1) try std.testing.expectEqualStrings("v1", try labels.get(r));
                if (total == 4500) try std.testing.expectEqualStrings("v4500", try labels.get(r));
            }
            chunks += 1;
        }
        try std.testing.expectEqual(@as(usize, 4500), total);
        try std.testing.expectEqual(@as(usize, 3), chunks);
    }

    // nextRow across > 2 chunks (4500 rows).
    {
        var res = try tc.query("SELECT i AS id FROM generate_series(1, 4500) AS t(i)");
        defer res.deinit();

        var total: usize = 0;
        while (try res.nextRow(&diag)) |row| {
            total += 1;
            try std.testing.expectEqual(@as(i64, @intCast(total)), try row.get(i64, 0));
        }
        try std.testing.expectEqual(@as(usize, 4500), total);
        try std.testing.expect((try res.nextRow(&diag)) == null);
    }

    // Mixed nextChunk -> nextRow -> fetchChunk: nextChunk marks chunk 0 consumed so nextRow reads chunk 1 row 0.
    {
        var res = try tc.query("SELECT i AS id FROM generate_series(1, 5000) AS t(i)");
        defer res.deinit();

        const cv0 = (try res.nextChunk(&diag)).?;
        try std.testing.expectEqual(cap, cv0.size());
        try std.testing.expectEqual(@as(i64, 1), try cv0.get(i64, 0, 0));

        const next_r = (try res.nextRow(&diag)).?;
        try std.testing.expectEqual(@as(i64, @intCast(cap + 1)), try next_r.get(i64, 0));

        var owned_last = (try res.fetchChunk(&diag)).?;
        defer owned_last.deinit();
        try std.testing.expectEqual(@as(usize, 5000 - (2 * cap)), owned_last.size());
        try std.testing.expectEqual(@as(i64, @intCast(2 * cap + 1)), try owned_last.get(i64, 0, 0));
        try std.testing.expect((try res.fetchChunk(&diag)) == null);
    }

    // deinit while current_chunk is active is safe.
    {
        var res = try tc.query("SELECT i FROM generate_series(1, 10) AS t(i)");
        _ = (try res.nextRow(&diag)).?;
        try std.testing.expect(res.current_chunk != null);
        res.deinit();
        try std.testing.expect(res.current_chunk == null);
        try std.testing.expectEqual(@as(usize, 0), res.row_cursor);
    }

    // Empty result yields null cleanly for both nextChunk and nextRow.
    {
        var res = try tc.query("SELECT 1 WHERE false");
        defer res.deinit();
        try std.testing.expect((try res.nextChunk(&diag)) == null);
        try std.testing.expect((try res.nextRow(&diag)) == null);
    }
}

test "Result.nextRow surfaces mid-stream query error into ErrorDetail and clears current_chunk" {
    var tc = try TestSession.open();
    defer tc.deinit();

    var stmt: c.duckdb_prepared_statement = null;
    try std.testing.expect(c.duckdb_prepare(
        tc.conn,
        "SELECT (CASE WHEN i = 3000 THEN CAST('boom' AS INTEGER) ELSE i::INTEGER END) FROM generate_series(1, 4000) AS t(i)",
        &stmt,
    ) == c.DuckDBSuccess);
    defer c.duckdb_destroy_prepare(&stmt);

    var raw_res = std.mem.zeroes(c.duckdb_result);
    try std.testing.expect(c.duckdb_execute_prepared_streaming(stmt, &raw_res) == c.DuckDBSuccess);
    var res = Result.fromOwnedRaw(raw_res);
    defer res.deinit();

    var diag: ErrorDetail = .empty;
    diag.set(.constraint, "stale");

    var saw_err = false;
    while (true) {
        const maybe_row = res.nextRow(&diag) catch |e| {
            try std.testing.expectEqual(error.QueryFailed, e);
            try std.testing.expect(diag.hasError());
            try std.testing.expect(diag.slice().len > 0);
            try std.testing.expect(!std.mem.eql(u8, "stale", diag.slice()));
            try std.testing.expect(res.current_chunk == null);
            try std.testing.expectEqual(@as(usize, 0), res.row_cursor);
            saw_err = true;
            break;
        };
        const row = maybe_row orelse break;
        _ = try row.get(i32, 0);
    }
    try std.testing.expect(saw_err);
}

test "Result wide 70-column query exercises cached and fallback paths" {
    var tc = try TestSession.open();
    defer tc.deinit();

    const num_cols: usize = 70;
    var sql_buf: [8192]u8 = undefined;
    var pos: usize = 0;
    const prefix = "SELECT ";
    @memcpy(sql_buf[pos .. pos + prefix.len], prefix);
    pos += prefix.len;

    for (0..num_cols) |i| {
        if (i > 0) {
            sql_buf[pos] = ',';
            sql_buf[pos + 1] = ' ';
            pos += 2;
        }
        const expr = switch (i) {
            0 => try std.mem.print(sql_buf[pos..], "CASE WHEN r = 2 THEN NULL ELSE r END AS c0", .{}),
            63 => try std.mem.print(sql_buf[pos..], "CASE WHEN r = 1 THEN NULL ELSE 's' || r::VARCHAR END AS c63", .{}),
            64 => try std.mem.print(sql_buf[pos..], "CASE WHEN r = 2 THEN NULL ELSE (r + 64)::BIGINT END AS c64", .{}),
            69 => try std.mem.print(sql_buf[pos..], "CASE WHEN r = 1 THEN NULL ELSE 'w' || r::VARCHAR END AS c69", .{}),
            else => try std.mem.print(sql_buf[pos..], "(r + {d})::BIGINT AS c{d}", .{ i, i }),
        };
        pos += expr.len;
    }
    const suffix = " FROM generate_series(1, 3) AS t(r) ORDER BY r";
    @memcpy(sql_buf[pos .. pos + suffix.len], suffix);
    pos += suffix.len;
    sql_buf[pos] = 0;
    const sql: [:0]const u8 = sql_buf[0..pos :0];

    var diag: ErrorDetail = .empty;

    // Exercise nextRow() across cached (col < 64) and fallback (col >= 64) columns.
    {
        var res = try tc.query(sql);
        defer res.deinit();

        try std.testing.expectEqual(num_cols, res.columnCount());
        try std.testing.expectEqual(chunk_mod.inline_type_cache_len, res.cached_cols);

        var row_num: i64 = 0;
        while (try res.nextRow(&diag)) |row| {
            row_num += 1;
            try std.testing.expectEqual(num_cols, row.columnCount());

            if (row_num == 2) {
                try std.testing.expect(try row.isNull(0));
                try std.testing.expectError(error.NullValue, row.get(i64, 0));
                try std.testing.expectEqual(@as(?i64, null), try row.get(?i64, 0));
                try std.testing.expect(try row.isNull(64));
                try std.testing.expectError(error.NullValue, row.get(i64, 64));
                try std.testing.expectEqual(@as(?i64, null), try row.get(?i64, 64));
            } else {
                try std.testing.expect(!(try row.isNull(0)));
                try std.testing.expectEqual(row_num, try row.get(i64, 0));
                try std.testing.expect(!(try row.isNull(64)));
                try std.testing.expectEqual(row_num + 64, try row.get(i64, 64));
            }

            if (row_num == 1) {
                try std.testing.expect(try row.isNull(63));
                try std.testing.expectError(error.NullValue, row.get([]const u8, 63));
                try std.testing.expect(try row.isNull(69));
                try std.testing.expectError(error.NullValue, row.get([]const u8, 69));
            } else {
                const expected_s = if (row_num == 2) "s2" else "s3";
                const expected_w = if (row_num == 2) "w2" else "w3";
                try std.testing.expect(!(try row.isNull(63)));
                try std.testing.expectEqualStrings(expected_s, try row.get([]const u8, 63));
                try std.testing.expect(!(try row.isNull(69)));
                try std.testing.expectEqualStrings(expected_w, try row.get([]const u8, 69));
            }

            try std.testing.expectEqual(row_num + 10, try row.get(i64, 10));
            try std.testing.expectEqual(row_num + 65, try row.get(i64, 65));
            try std.testing.expectError(error.IndexOutOfBounds, row.get(i64, num_cols));
            try std.testing.expectError(error.IndexOutOfBounds, row.isNull(num_cols));
        }
        try std.testing.expectEqual(@as(i64, 3), row_num);
    }

    // Exercise nextChunk() across cached and fallback columns including bounds checks.
    {
        var res = try tc.query(sql);
        defer res.deinit();

        const cv = (try res.nextChunk(&diag)).?;
        try std.testing.expectEqual(num_cols, cv.columnCount());
        try std.testing.expectEqual(@as(usize, 3), cv.size());
        try std.testing.expectEqual(@as(i64, 1), try cv.get(i64, 0, 0));
        try std.testing.expect(try cv.isNull(0, 1));
        try std.testing.expect(try cv.isNull(63, 0));
        try std.testing.expectEqualStrings("s3", try cv.get([]const u8, 63, 2));
        try std.testing.expect(try cv.isNull(64, 1));
        try std.testing.expectEqual(@as(i64, 67), try cv.get(i64, 64, 2));
        try std.testing.expect(try cv.isNull(69, 0));
        try std.testing.expectEqualStrings("w2", try cv.get([]const u8, 69, 1));
        try std.testing.expectError(error.IndexOutOfBounds, cv.get(i64, num_cols, 0));
        try std.testing.expectError(error.IndexOutOfBounds, cv.isNull(num_cols, 0));
        try std.testing.expect((try res.nextChunk(&diag)) == null);
    }
}
