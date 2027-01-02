const std = @import("std");
const c = @import("c.zig").c;
const Result = @import("result.zig").Result;
const DataChunk = @import("chunk.zig").DataChunk;

/// Shared raw-C test harness for unit tests in `result`, `statement`, and `appender`.
pub const TestSession = struct {
    db: c.duckdb_database = null,
    conn: c.duckdb_connection = null,

    pub fn open() !TestSession {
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

    pub fn deinit(self: *TestSession) void {
        if (self.conn != null) c.duckdb_disconnect(&self.conn);
        if (self.db != null) c.duckdb_close(&self.db);
    }

    pub fn exec(self: *const TestSession, sql: [:0]const u8) !void {
        var res = std.mem.zeroes(c.duckdb_result);
        defer c.duckdb_destroy_result(&res);
        if (c.duckdb_query(self.conn, sql.ptr, &res) == c.DuckDBError) {
            return error.QueryFailed;
        }
    }

    pub fn query(self: *const TestSession, sql: [:0]const u8) !Result {
        return Result.fromOwnedRaw(try self.queryResult(sql));
    }

    pub fn queryResult(self: *const TestSession, sql: [:0]const u8) !c.duckdb_result {
        var res = std.mem.zeroes(c.duckdb_result);
        if (c.duckdb_query(self.conn, sql.ptr, &res) == c.DuckDBError) {
            c.duckdb_destroy_result(&res);
            return error.QueryFailed;
        }
        return res;
    }

    pub fn fetchChunk(res: *c.duckdb_result) !?DataChunk {
        const raw_chunk = c.duckdb_fetch_chunk(res.*);
        if (raw_chunk == null) {
            if (c.duckdb_result_error(res) != null) return error.QueryFailed;
            return null;
        }
        return DataChunk.fromOwnedRaw(raw_chunk);
    }

    pub fn queryScalarI64(self: *const TestSession, sql: [:0]const u8) !i64 {
        var res = try self.queryResult(sql);
        defer c.duckdb_destroy_result(&res);
        var chunk = (try fetchChunk(&res)) orelse return error.QueryFailed;
        defer chunk.deinit();
        try std.testing.expectEqual(@as(usize, 1), chunk.size());
        return (try (try chunk.vector(0)).getScalar(i64, 0)).?;
    }
};
