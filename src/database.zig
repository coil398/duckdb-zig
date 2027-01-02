const std = @import("std");
const c_internal = @import("c.zig");
const c = c_internal.c;
const err = @import("error.zig");
const Error = err.Error;
const ErrorType = err.ErrorType;
const ErrorDetail = err.ErrorDetail;
const TypeId = @import("types.zig").TypeId;
const Result = @import("result.zig").Result;
const statement = @import("statement.zig");
const Statement = statement.Statement;
const appender_mod = @import("appender.zig");
const Appender = appender_mod.Appender;
const sql_mod = @import("sql.zig");

/// Owning wrapper over `duckdb_config` used when opening a `Database`.
pub const Config = struct {
    raw: ?c.duckdb_config,

    pub fn init() Error!Config {
        var raw: c.duckdb_config = null;
        if (c.duckdb_create_config(&raw) == c.DuckDBError or raw == null) {
            if (raw != null) c.duckdb_destroy_config(&raw);
            return error.ConfigFailed;
        }
        return .{ .raw = raw };
    }

    pub fn set(self: *Config, name: [:0]const u8, value: [:0]const u8, diag: ?*ErrorDetail) Error!void {
        const ptr = self.raw orelse {
            ErrorDetail.setFallback(diag, .invalid, null, "config handle is closed");
            return error.InvalidArgument;
        };
        c_internal.checkNoInteriorNul(name) catch {
            ErrorDetail.setFallback(diag, .invalid, null, "config name contains interior NUL byte");
            return error.InvalidArgument;
        };
        c_internal.checkNoInteriorNul(value) catch {
            ErrorDetail.setFallback(diag, .invalid, null, "config value contains interior NUL byte");
            return error.InvalidArgument;
        };
        if (c.duckdb_set_config(ptr, name.ptr, value.ptr) == c.DuckDBError) {
            ErrorDetail.setFallback(diag, .settings, null, "duckdb_set_config failed");
            return error.ConfigFailed;
        }
    }

    pub fn deinit(self: *Config) void {
        if (self.raw) |*ptr| {
            c.duckdb_destroy_config(ptr);
            self.raw = null;
        }
    }
};

/// Owning wrapper over `duckdb_database`.
pub const Database = struct {
    raw: ?c.duckdb_database,

    pub fn open(path: ?[:0]const u8, config: ?*const Config, diag: ?*ErrorDetail) Error!Database {
        var c_cfg: c.duckdb_config = null;
        if (config) |cfg| {
            c_cfg = cfg.raw orelse {
                ErrorDetail.setFallback(diag, .invalid, null, "config handle is closed");
                return error.InvalidArgument;
            };
        }
        if (path) |p| {
            c_internal.checkNoInteriorNul(p) catch {
                ErrorDetail.setFallback(diag, .invalid, null, "database path contains interior NUL byte");
                return error.InvalidArgument;
            };
        }

        const c_path: [*c]const u8 = if (path) |p| p.ptr else null;
        var raw: c.duckdb_database = null;
        var err_msg: [*c]u8 = null;
        defer if (err_msg != null) c.duckdb_free(@ptrCast(err_msg));

        if (c.duckdb_open_ext(c_path, &raw, c_cfg, &err_msg) == c.DuckDBError) {
            const msg_z: ?[*:0]const u8 = if (err_msg != null) @ptrCast(err_msg) else null;
            ErrorDetail.setFallback(diag, .invalid, msg_z, "duckdb_open_ext failed");
            if (raw != null) c.duckdb_close(&raw);
            return error.OpenFailed;
        }

        if (raw == null) {
            ErrorDetail.setFallback(diag, .invalid, null, "duckdb_open_ext returned null database");
            return error.OpenFailed;
        }

        return .{ .raw = raw };
    }

    pub fn openInMemory(config: ?*const Config, diag: ?*ErrorDetail) Error!Database {
        return open(null, config, diag);
    }

    pub fn deinit(self: *Database) void {
        if (self.raw) |*ptr| {
            c.duckdb_close(ptr);
            self.raw = null;
        }
    }

    pub fn connect(self: *Database, diag: ?*ErrorDetail) Error!Connection {
        const db = self.raw orelse {
            ErrorDetail.setFallback(diag, .invalid, null, "database handle is closed");
            return error.InvalidArgument;
        };
        var conn: c.duckdb_connection = null;
        if (c.duckdb_connect(db, &conn) == c.DuckDBError) {
            if (conn != null) c.duckdb_disconnect(&conn);
            ErrorDetail.setFallback(diag, .connection, null, "duckdb_connect failed");
            return error.ConnectFailed;
        }
        if (conn == null) {
            ErrorDetail.setFallback(diag, .connection, null, "duckdb_connect returned null connection");
            return error.ConnectFailed;
        }
        return .{ .raw = conn };
    }
};

/// Owning wrapper over `duckdb_connection`.
pub const Connection = struct {
    raw: ?c.duckdb_connection,

    pub fn deinit(self: *Connection) void {
        if (self.raw) |*ptr| {
            c.duckdb_disconnect(ptr);
            self.raw = null;
        }
    }

    pub fn query(self: *Connection, sql: [:0]const u8, diag: ?*ErrorDetail) Error!Result {
        const conn = self.raw orelse {
            ErrorDetail.setFallback(diag, .invalid, null, "connection handle is closed");
            return error.InvalidArgument;
        };
        c_internal.checkNoInteriorNul(sql) catch {
            ErrorDetail.setFallback(diag, .invalid, null, "SQL contains interior NUL byte");
            return error.InvalidArgument;
        };
        var res = std.mem.zeroes(c.duckdb_result);
        if (c.duckdb_query(conn, sql.ptr, &res) == c.DuckDBError) {
            defer c.duckdb_destroy_result(&res);
            ErrorDetail.setFallback(
                diag,
                ErrorType.fromRaw(c.duckdb_result_error_type(&res)),
                c.duckdb_result_error(&res),
                "duckdb_query failed",
            );
            return error.QueryFailed;
        }
        return Result.fromOwnedRaw(res);
    }

    pub fn exec(self: *Connection, sql: [:0]const u8, diag: ?*ErrorDetail) Error!u64 {
        var res = try self.query(sql, diag);
        defer res.deinit();
        return res.rowsChanged();
    }

    pub fn prepare(self: *Connection, sql: [:0]const u8, diag: ?*ErrorDetail) Error!Statement {
        const conn = self.raw orelse {
            ErrorDetail.setFallback(diag, .invalid, null, "connection handle is closed");
            return error.InvalidArgument;
        };
        return statement.initRaw(conn, sql, diag);
    }

    pub fn appender(
        self: *Connection,
        catalog: ?[:0]const u8,
        schema: ?[:0]const u8,
        table: [:0]const u8,
        diag: ?*ErrorDetail,
    ) Error!Appender {
        const conn = self.raw orelse {
            ErrorDetail.setFallback(diag, .invalid, null, "connection handle is closed");
            return error.InvalidArgument;
        };
        return appender_mod.initRaw(conn, catalog, schema, table, diag);
    }

    pub fn tableAppender(self: *Connection, table: [:0]const u8, diag: ?*ErrorDetail) Error!Appender {
        return self.appender(null, null, table, diag);
    }

    pub fn tableAppenderSlice(
        self: *Connection,
        gpa: std.mem.Allocator,
        table: []const u8,
        diag: ?*ErrorDetail,
    ) Error!Appender {
        if (self.raw == null) {
            ErrorDetail.setFallback(diag, .invalid, null, "connection handle is closed");
            return error.InvalidArgument;
        }
        const table_z = try dupeZWithDiag(gpa, table, diag, "table name contains interior NUL byte");
        defer gpa.free(table_z);
        return self.tableAppender(table_z, diag);
    }

    /// Executes a SQL slice with tuple parameters and returns an owning `Result`.
    /// When `params` is empty (`.{}`), delegates directly to `query` so multi-statement
    /// SQL is supported and syntax errors surface as `error.QueryFailed`.
    pub fn queryParams(
        self: *Connection,
        gpa: std.mem.Allocator,
        sql_text: []const u8,
        params: anytype,
        diag: ?*ErrorDetail,
    ) Error!Result {
        const P = @TypeOf(params);
        const info = @typeInfo(P);
        if (info != .@"struct" or !info.@"struct".is_tuple) {
            @compileError("Connection.queryParams expects a tuple of parameters, got: " ++ @typeName(P));
        }
        if (self.raw == null) {
            ErrorDetail.setFallback(diag, .invalid, null, "connection handle is closed");
            return error.InvalidArgument;
        }

        const sql_z = try dupeZWithDiag(gpa, sql_text, diag, "SQL contains interior NUL byte");
        defer gpa.free(sql_z);

        if (info.@"struct".field_names.len == 0) {
            return self.query(sql_z, diag);
        }

        var stmt = try self.prepare(sql_z, diag);
        defer stmt.deinit();

        stmt.bindAll(params) catch |e| {
            ErrorDetail.setFallback(diag, .binder, null, "duckdb parameter bind failed");
            return e;
        };

        return stmt.execute(diag);
    }

    /// Executes a SQL slice with tuple parameters and returns the changed row count.
    pub fn execParams(
        self: *Connection,
        gpa: std.mem.Allocator,
        sql_text: []const u8,
        params: anytype,
        diag: ?*ErrorDetail,
    ) Error!u64 {
        var res = try self.queryParams(gpa, sql_text, params, diag);
        defer res.deinit();
        return res.rowsChanged();
    }

    /// Executes a SQL slice with tuple parameters and returns column 0 of the first row
    /// as `?T`, or `null` when the result is empty or the value is SQL NULL.
    /// Accepts strictly by-value scalar types mapped by `TypeId.fromZigType`.
    pub fn scalar(
        self: *Connection,
        comptime T: type,
        gpa: std.mem.Allocator,
        sql_text: []const u8,
        params: anytype,
        diag: ?*ErrorDetail,
    ) Error!?T {
        comptime {
            _ = TypeId.fromZigType(T);
        }
        var res = try self.queryParams(gpa, sql_text, params, diag);
        defer res.deinit();

        const row = (try res.nextRow(diag)) orelse return null;
        return row.get(?T, 0) catch |e| {
            ErrorDetail.setFallback(
                diag,
                if (e == error.TypeMismatch) .mismatch_type else .invalid,
                null,
                "duckdb scalar read failed",
            );
            return e;
        };
    }

    fn dupeZWithDiag(
        gpa: std.mem.Allocator,
        text: []const u8,
        diag: ?*ErrorDetail,
        nul_fallback: []const u8,
    ) Error![:0]u8 {
        return sql_mod.dupeZ(gpa, text) catch |e| {
            if (e == error.OutOfMemory) {
                ErrorDetail.setFallback(diag, .out_of_memory, null, "out of memory");
            } else {
                ErrorDetail.setFallback(diag, .invalid, null, nul_fallback);
            }
            return e;
        };
    }
};

test "Config valid option, invalid option ErrorDetail, interior NUL rejection, and post-deinit rejection" {
    var cfg = try Config.init();
    defer cfg.deinit();

    var diag: ErrorDetail = .empty;
    try cfg.set("threads", "2", &diag);
    try std.testing.expect(!diag.hasError());

    {
        var db = try Database.openInMemory(&cfg, &diag);
        defer db.deinit();
        var conn = try db.connect(&diag);
        defer conn.deinit();

        var res = try conn.query("SELECT current_setting('threads')::BIGINT", &diag);
        defer res.deinit();
        var chunk = (try res.fetchChunk(&diag)).?;
        defer chunk.deinit();
        try std.testing.expectEqual(@as(?i64, 2), try (try chunk.vector(0)).getScalar(i64, 0));
    }

    diag.set(.constraint, "stale");
    try std.testing.expectError(error.InvalidArgument, cfg.set("thr\x00eads", "1", &diag));
    try std.testing.expectEqual(ErrorType.invalid, diag.error_type);
    try std.testing.expect(!std.mem.eql(u8, "stale", diag.slice()));

    diag.set(.constraint, "stale");
    try std.testing.expectError(error.InvalidArgument, cfg.set("threads", "1\x002", &diag));
    try std.testing.expectEqual(ErrorType.invalid, diag.error_type);

    try std.testing.expectError(error.ConfigFailed, cfg.set("threads", "not_a_number", &diag));
    try std.testing.expect(diag.hasError());
    try std.testing.expectEqual(ErrorType.settings, diag.error_type);
    try std.testing.expect(diag.slice().len > 0);

    cfg.deinit();
    cfg.deinit();
    try std.testing.expectError(error.InvalidArgument, cfg.set("threads", "1", &diag));
    try std.testing.expectError(error.InvalidArgument, Database.openInMemory(&cfg, &diag));
}

test "Database file-backed persistence round-trip via std.testing.tmpDir" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(std.testing.io, &dir_buf);
    const suffix = "/persist.duckdb";

    var path_buf: [std.Io.Dir.max_path_bytes + suffix.len + 1]u8 = undefined;
    @memcpy(path_buf[0..dir_len], dir_buf[0..dir_len]);
    @memcpy(path_buf[dir_len .. dir_len + suffix.len], suffix);
    path_buf[dir_len + suffix.len] = 0;
    const db_path: [:0]const u8 = path_buf[0 .. dir_len + suffix.len :0];

    var diag: ErrorDetail = .empty;
    {
        var db = try Database.open(db_path, null, &diag);
        defer db.deinit();
        var conn = try db.connect(&diag);
        defer conn.deinit();

        _ = try conn.exec("CREATE TABLE kv (k INTEGER, v VARCHAR)", &diag);
        try std.testing.expectEqual(@as(u64, 2), try conn.exec("INSERT INTO kv VALUES (1, 'one'), (2, 'two')", &diag));
    }
    {
        var db = try Database.open(db_path, null, &diag);
        defer db.deinit();
        var conn = try db.connect(&diag);
        defer conn.deinit();

        var res = try conn.query("SELECT k, v FROM kv ORDER BY k", &diag);
        defer res.deinit();
        var chunk = (try res.fetchChunk(&diag)).?;
        defer chunk.deinit();

        try std.testing.expectEqual(@as(usize, 2), chunk.size());
        const keys = try chunk.vector(0);
        const vals = try chunk.vector(1);
        try std.testing.expectEqual(@as(?i32, 1), try keys.getScalar(i32, 0));
        try std.testing.expectEqualStrings("one", (try vals.getString(0)).?);
        try std.testing.expectEqual(@as(?i32, 2), try keys.getScalar(i32, 1));
        try std.testing.expectEqualStrings("two", (try vals.getString(1)).?);
    }
}

test "Database.open invalid path populates ErrorDetail and rejects interior NUL" {
    var diag: ErrorDetail = .empty;
    diag.set(.constraint, "stale");
    try std.testing.expectError(
        error.InvalidArgument,
        Database.open("/tmp/bad\x00path.duckdb", null, &diag),
    );
    try std.testing.expectEqual(ErrorType.invalid, diag.error_type);
    try std.testing.expect(!std.mem.eql(u8, "stale", diag.slice()));

    try std.testing.expectError(
        error.OpenFailed,
        Database.open("/nonexistent_duckdb_zig_dir/missing/test.duckdb", null, &diag),
    );
    try std.testing.expect(diag.hasError());
    try std.testing.expect(diag.slice().len > 0);
}

test "Connection exec, query, prepare, tableAppender, interior NUL rejection, and post-deinit guards" {
    var diag: ErrorDetail = .empty;
    var db = try Database.openInMemory(null, &diag);
    defer db.deinit();
    var conn = try db.connect(&diag);
    defer conn.deinit();

    _ = try conn.exec("CREATE TABLE items (id INTEGER, name VARCHAR)", &diag);
    try std.testing.expectEqual(@as(u64, 1), try conn.exec("INSERT INTO items VALUES (1, 'exec')", &diag));

    {
        var stmt = try conn.prepare("INSERT INTO items VALUES ($1, $2)", &diag);
        defer stmt.deinit();
        try stmt.bindInt32(1, 2);
        try stmt.bindString(2, "stmt");
        try std.testing.expectEqual(@as(u64, 1), try stmt.exec(&diag));
    }
    {
        var app = try conn.tableAppender("items", &diag);
        defer app.deinit();
        try app.beginRow(&diag);
        try app.appendInt32(3, &diag);
        try app.appendString("appender", &diag);
        try app.endRow(&diag);
        try app.close(&diag);
    }
    {
        var res = try conn.query("SELECT id, name FROM items ORDER BY id", &diag);
        defer res.deinit();
        var chunk = (try res.fetchChunk(&diag)).?;
        defer chunk.deinit();

        try std.testing.expectEqual(@as(usize, 3), chunk.size());
        const ids = try chunk.vector(0);
        const names = try chunk.vector(1);
        try std.testing.expectEqual(@as(?i32, 1), try ids.getScalar(i32, 0));
        try std.testing.expectEqualStrings("exec", (try names.getString(0)).?);
        try std.testing.expectEqual(@as(?i32, 2), try ids.getScalar(i32, 1));
        try std.testing.expectEqualStrings("stmt", (try names.getString(1)).?);
        try std.testing.expectEqual(@as(?i32, 3), try ids.getScalar(i32, 2));
        try std.testing.expectEqualStrings("appender", (try names.getString(2)).?);
    }

    diag.set(.constraint, "stale");
    try std.testing.expectError(error.InvalidArgument, conn.query("SELECT 1\x00SELECT 2", &diag));
    try std.testing.expectEqual(ErrorType.invalid, diag.error_type);
    try std.testing.expect(!std.mem.eql(u8, "stale", diag.slice()));

    try std.testing.expectError(error.InvalidArgument, conn.exec("SELECT 1\x00", &diag));
    try std.testing.expectError(error.InvalidArgument, conn.prepare("SELECT $1\x00", &diag));
    try std.testing.expectError(error.InvalidArgument, conn.tableAppender("items\x00x", &diag));

    diag.reset();
    try std.testing.expectError(error.QueryFailed, conn.query("SELEC * FROM broken", &diag));
    try std.testing.expect(diag.hasError());
    try std.testing.expect(diag.slice().len > 0);
    try std.testing.expectEqual(ErrorType.parser, diag.error_type);

    conn.deinit();
    conn.deinit();
    try std.testing.expectError(error.InvalidArgument, conn.query("SELECT 1", &diag));
    try std.testing.expectError(error.InvalidArgument, conn.exec("SELECT 1", &diag));
    try std.testing.expectError(error.InvalidArgument, conn.prepare("SELECT 1", &diag));
    try std.testing.expectError(error.InvalidArgument, conn.appender(null, null, "items", &diag));
    try std.testing.expectError(error.InvalidArgument, conn.tableAppender("items", &diag));

    db.deinit();
    db.deinit();
    try std.testing.expectError(error.InvalidArgument, db.connect(&diag));
}

test "Connection.queryParams, execParams, scalar, and tableAppenderSlice ergonomics and diag overwrite" {
    const gpa = std.testing.allocator;
    var diag: ErrorDetail = .empty;
    var db = try Database.openInMemory(null, &diag);
    defer db.deinit();
    var conn = try db.connect(&diag);
    defer conn.deinit();

    // 0-params fast path supports multi-statement SQL.
    _ = try conn.execParams(
        gpa,
        "CREATE TABLE kv_ergo (id INTEGER, name VARCHAR); INSERT INTO kv_ergo VALUES (1, 'one');",
        .{},
        &diag,
    );

    // 0-params syntax error preserves error.QueryFailed.
    diag.set(.constraint, "stale");
    try std.testing.expectError(error.QueryFailed, conn.queryParams(gpa, "SELEC 1", .{}, &diag));
    try std.testing.expectEqual(ErrorType.parser, diag.error_type);
    try std.testing.expect(!std.mem.eql(u8, "stale", diag.slice()));

    // Multi-param execParams.
    const changed = try conn.execParams(
        gpa,
        "INSERT INTO kv_ergo VALUES ($1, $2)",
        .{ @as(i32, 2), "two" },
        &diag,
    );
    try std.testing.expectEqual(@as(u64, 1), changed);

    // tableAppenderSlice.
    {
        const table_name: []const u8 = "kv_ergo";
        var app = try conn.tableAppenderSlice(gpa, table_name, &diag);
        defer app.deinit();
        try app.beginRow(&diag);
        try app.appendInt32(3, &diag);
        try app.appendString("three", &diag);
        try app.endRow(&diag);
        try app.close(&diag);
    }

    // queryParams reading rows.
    {
        var res = try conn.queryParams(gpa, "SELECT id, name FROM kv_ergo WHERE id >= $1 ORDER BY id", .{2}, &diag);
        defer res.deinit();
        const r0 = (try res.nextRow(&diag)).?;
        try std.testing.expectEqual(@as(i32, 2), try r0.get(i32, 0));
        try std.testing.expectEqualStrings("two", try r0.get([]const u8, 1));
        const r1 = (try res.nextRow(&diag)).?;
        try std.testing.expectEqual(@as(i32, 3), try r1.get(i32, 0));
        try std.testing.expectEqualStrings("three", try r1.get([]const u8, 1));
        try std.testing.expect((try res.nextRow(&diag)) == null);
    }

    // scalar: exact, widened, empty result, SQL NULL, and TypeMismatch overwriting stale diag.
    try std.testing.expectEqual(@as(?i64, 3), try conn.scalar(i64, gpa, "SELECT count(*) FROM kv_ergo", .{}, &diag));
    try std.testing.expectEqual(@as(?i64, 2), try conn.scalar(i64, gpa, "SELECT id FROM kv_ergo WHERE name = $1", .{"two"}, &diag));
    try std.testing.expectEqual(@as(?i64, null), try conn.scalar(i64, gpa, "SELECT id FROM kv_ergo WHERE id = $1", .{999}, &diag));
    try std.testing.expectEqual(@as(?i64, null), try conn.scalar(i64, gpa, "SELECT CAST(NULL AS BIGINT)", .{}, &diag));

    diag.set(.constraint, "stale");
    try std.testing.expectError(
        error.TypeMismatch,
        conn.scalar(i64, gpa, "SELECT name FROM kv_ergo WHERE id = $1", .{1}, &diag),
    );
    try std.testing.expectEqual(ErrorType.mismatch_type, diag.error_type);
    try std.testing.expect(!std.mem.eql(u8, "stale", diag.slice()));

    // Bind error overwrites stale diag.
    diag.set(.constraint, "stale");
    try std.testing.expectError(
        error.IndexOutOfBounds,
        conn.queryParams(gpa, "SELECT $1::INTEGER", .{ 1, 2 }, &diag),
    );
    try std.testing.expectEqual(ErrorType.binder, diag.error_type);
    try std.testing.expect(!std.mem.eql(u8, "stale", diag.slice()));

    // Interior NUL overwrites stale diag.
    diag.set(.constraint, "stale");
    try std.testing.expectError(
        error.InvalidArgument,
        conn.queryParams(gpa, "SELECT 1\x00DROP", .{}, &diag),
    );
    try std.testing.expectEqual(ErrorType.invalid, diag.error_type);
    try std.testing.expect(!std.mem.eql(u8, "stale", diag.slice()));

    diag.set(.constraint, "stale");
    try std.testing.expectError(
        error.InvalidArgument,
        conn.tableAppenderSlice(gpa, "kv_ergo\x00x", &diag),
    );
    try std.testing.expectEqual(ErrorType.invalid, diag.error_type);
    try std.testing.expect(!std.mem.eql(u8, "stale", diag.slice()));

    // Closed connection overwrites stale diag.
    conn.deinit();
    diag.set(.constraint, "stale");
    try std.testing.expectError(error.InvalidArgument, conn.queryParams(gpa, "SELECT 1", .{}, &diag));
    try std.testing.expectEqual(ErrorType.invalid, diag.error_type);
    try std.testing.expect(!std.mem.eql(u8, "stale", diag.slice()));

    diag.set(.constraint, "stale");
    try std.testing.expectError(error.InvalidArgument, conn.execParams(gpa, "SELECT 1", .{}, &diag));
    try std.testing.expectEqual(ErrorType.invalid, diag.error_type);

    diag.set(.constraint, "stale");
    try std.testing.expectError(error.InvalidArgument, conn.scalar(i64, gpa, "SELECT 1", .{}, &diag));
    try std.testing.expectEqual(ErrorType.invalid, diag.error_type);

    diag.set(.constraint, "stale");
    try std.testing.expectError(error.InvalidArgument, conn.tableAppenderSlice(gpa, "kv_ergo", &diag));
    try std.testing.expectEqual(ErrorType.invalid, diag.error_type);
}
