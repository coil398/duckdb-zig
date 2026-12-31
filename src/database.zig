const std = @import("std");
const c = @import("c.zig").c;
const err = @import("error.zig");
const Error = err.Error;
const ErrorDetail = err.ErrorDetail;
const Result = @import("result.zig").Result;
const Statement = @import("statement.zig").Statement;
const Appender = @import("appender.zig").Appender;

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
        const ptr = self.raw orelse return error.InvalidArgument;
        if (c.duckdb_set_config(ptr, name.ptr, value.ptr) == c.DuckDBError) {
            if (diag) |out| {
                out.set(.settings, "duckdb_set_config failed");
            }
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
            c_cfg = cfg.raw orelse return error.InvalidArgument;
        }

        const c_path: [*c]const u8 = if (path) |p| p.ptr else null;
        var raw: c.duckdb_database = null;
        var err_msg: [*c]u8 = null;
        defer if (err_msg != null) c.duckdb_free(@ptrCast(err_msg));

        if (c.duckdb_open_ext(c_path, &raw, c_cfg, &err_msg) == c.DuckDBError) {
            if (diag) |out| {
                if (err_msg != null) {
                    const span = std.mem.span(@as([*:0]const u8, @ptrCast(err_msg)));
                    if (span.len > 0) {
                        out.set(.invalid, span);
                    } else {
                        out.set(.invalid, "duckdb_open_ext failed");
                    }
                } else {
                    out.set(.invalid, "duckdb_open_ext failed");
                }
            }
            if (raw != null) c.duckdb_close(&raw);
            return error.OpenFailed;
        }

        if (raw == null) {
            if (diag) |out| out.set(.invalid, "duckdb_open_ext returned null database");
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
        const db = self.raw orelse return error.InvalidArgument;
        var conn: c.duckdb_connection = null;
        if (c.duckdb_connect(db, &conn) == c.DuckDBError) {
            if (conn != null) c.duckdb_disconnect(&conn);
            if (diag) |out| out.set(.connection, "duckdb_connect failed");
            return error.ConnectFailed;
        }
        if (conn == null) {
            if (diag) |out| out.set(.connection, "duckdb_connect returned null connection");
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
        const conn = self.raw orelse return error.InvalidArgument;
        var res = std.mem.zeroes(c.duckdb_result);
        if (c.duckdb_query(conn, sql.ptr, &res) == c.DuckDBError) {
            defer c.duckdb_destroy_result(&res);
            ErrorDetail.captureResult(diag, &res);
            if (diag) |out| {
                if (!out.hasError()) out.set(.invalid, "duckdb_query failed");
            }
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
        const conn = self.raw orelse return error.InvalidArgument;
        return Statement.initRaw(conn, sql, diag);
    }

    pub fn appender(
        self: *Connection,
        catalog: ?[:0]const u8,
        schema: ?[:0]const u8,
        table: [:0]const u8,
        diag: ?*ErrorDetail,
    ) Error!Appender {
        const conn = self.raw orelse return error.InvalidArgument;
        return Appender.initRaw(conn, catalog, schema, table, diag);
    }

    pub fn tableAppender(self: *Connection, table: [:0]const u8, diag: ?*ErrorDetail) Error!Appender {
        return self.appender(null, null, table, diag);
    }
};

test "Config valid option, invalid option ErrorDetail, idempotent deinit, and post-deinit rejection" {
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

    // DuckDB 2.0 accepts unknown option names as deferred extension settings in
    // duckdb_set_config, while invalid values for known options fail immediately.
    try std.testing.expectError(error.ConfigFailed, cfg.set("threads", "not_a_number", &diag));
    try std.testing.expect(diag.hasError());
    try std.testing.expectEqual(err.ErrorType.settings, diag.error_type);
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

test "Database.open invalid path populates ErrorDetail" {
    var diag: ErrorDetail = .empty;
    try std.testing.expectError(
        error.OpenFailed,
        Database.open("/nonexistent_duckdb_zig_dir/missing/test.duckdb", null, &diag),
    );
    try std.testing.expect(diag.hasError());
    try std.testing.expect(diag.slice().len > 0);
}

test "Connection exec, query, prepare, tableAppender, syntax error ErrorDetail, and post-deinit guards" {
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

    diag.reset();
    try std.testing.expectError(error.QueryFailed, conn.query("SELEC * FROM broken", &diag));
    try std.testing.expect(diag.hasError());
    try std.testing.expect(diag.slice().len > 0);
    try std.testing.expectEqual(err.ErrorType.parser, diag.error_type);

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
