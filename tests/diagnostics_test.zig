const std = @import("std");
const duckdb = @import("duckdb");

test "integration: ErrorDetail diagnostics, type mismatch, and out-of-bounds checks" {
    const gpa = std.testing.allocator;
    var diag: duckdb.ErrorDetail = .empty;

    // Invalid DB path.
    try std.testing.expectError(
        error.OpenFailed,
        duckdb.Database.open("/nonexistent_duckdb_zig_integration_dir/missing.duckdb", null, &diag),
    );
    try std.testing.expect(diag.hasError());
    try std.testing.expect(diag.slice().len > 0);

    var db = try duckdb.Database.openInMemory(null, &diag);
    defer db.deinit();
    var conn = try db.connect(&diag);
    defer conn.deinit();

    // SQL syntax error.
    diag.reset();
    try std.testing.expectError(error.QueryFailed, conn.query("SELEC * FROM nowhere", &diag));
    try std.testing.expect(diag.hasError());
    try std.testing.expectEqual(duckdb.ErrorType.parser, diag.error_type);
    try std.testing.expect(diag.slice().len > 0);

    // Missing table appender.
    diag.reset();
    try std.testing.expectError(error.AppenderFailed, conn.tableAppender("no_such_table", &diag));
    try std.testing.expect(diag.hasError());
    try std.testing.expectEqual(duckdb.ErrorType.catalog, diag.error_type);
    try std.testing.expect(diag.slice().len > 0);

    // Primary-key constraint error surfaced on appender.close(&diag).
    _ = try conn.exec("CREATE TABLE pk_check (id BIGINT PRIMARY KEY, val VARCHAR)", &diag);
    {
        var app = try conn.tableAppender("pk_check", &diag);
        defer app.deinit();

        try app.beginRow(&diag);
        try app.appendInt64(10, &diag);
        try app.appendString("first", &diag);
        try app.endRow(&diag);

        try app.beginRow(&diag);
        try app.appendInt64(10, &diag);
        try app.appendString("duplicate", &diag);
        try app.endRow(&diag);

        diag.reset();
        try std.testing.expectError(error.CloseFailed, app.close(&diag));
        try std.testing.expect(diag.hasError());
        try std.testing.expectEqual(duckdb.ErrorType.constraint, diag.error_type);
        try std.testing.expect(diag.slice().len > 0);
    }

    // Prepared statement syntax error and execution error.
    diag.reset();
    try std.testing.expectError(error.PrepareFailed, conn.prepare("SELECT FROM WHERE ???", &diag));
    try std.testing.expect(diag.hasError());
    try std.testing.expect(diag.slice().len > 0);

    {
        var stmt = try conn.prepare("SELECT CAST($1 AS INTEGER)", &diag);
        defer stmt.deinit();

        try std.testing.expectError(error.IndexOutOfBounds, stmt.paramName(gpa, 0));
        try std.testing.expectError(error.IndexOutOfBounds, stmt.paramName(gpa, 2));
        try std.testing.expectError(error.IndexOutOfBounds, stmt.bindInt32(0, 1));
        try std.testing.expectError(error.IndexOutOfBounds, stmt.bindInt32(2, 1));

        try stmt.bindString(1, "not_a_valid_int");
        diag.reset();
        try std.testing.expectError(error.ExecutionFailed, stmt.execute(&diag));
        try std.testing.expect(diag.hasError());
        try std.testing.expect(diag.slice().len > 0);
    }

    // Result and DataChunk/Vector type mismatch and out-of-bounds checks.
    {
        var res = try conn.query("SELECT 1::INTEGER AS a, 'txt'::VARCHAR AS b", &diag);
        defer res.deinit();
        try std.testing.expectError(error.IndexOutOfBounds, res.columnName(2));
        try std.testing.expectError(error.IndexOutOfBounds, res.columnType(2));
        try std.testing.expectError(error.IndexOutOfBounds, res.columnLogicalType(2));

        var chunk = (try res.fetchChunk(&diag)).?;
        defer chunk.deinit();
        try std.testing.expectError(error.IndexOutOfBounds, chunk.vector(2));
        try std.testing.expectError(error.ChunkCapacityExceeded, chunk.setSize(chunk.capacity() + 1));

        const v_int = try chunk.vector(0);
        const v_str = try chunk.vector(1);
        try std.testing.expectError(error.TypeMismatch, v_int.sliceConst(f64, 1));
        try std.testing.expectError(error.TypeMismatch, v_int.getScalar(i64, 0));
        try std.testing.expectError(error.TypeMismatch, v_int.getString(0));
        try std.testing.expectError(error.TypeMismatch, v_str.getBlob(0));
        try std.testing.expectError(error.ChunkCapacityExceeded, v_int.getScalar(i32, chunk.capacity()));
    }
}

test "integration: interior-NUL rejection on C-string SQL and table calls" {
    var diag: duckdb.ErrorDetail = .empty;

    diag.set(.constraint, "stale");
    try std.testing.expectError(
        error.InvalidArgument,
        duckdb.Database.open("bad\x00path.duckdb", null, &diag),
    );
    try std.testing.expectEqual(duckdb.ErrorType.invalid, diag.error_type);
    try std.testing.expect(!std.mem.eql(u8, "stale", diag.slice()));

    var db = try duckdb.Database.openInMemory(null, &diag);
    defer db.deinit();
    var conn = try db.connect(&diag);
    defer conn.deinit();

    diag.set(.constraint, "stale");
    try std.testing.expectError(error.InvalidArgument, conn.query("SELECT 1\x00DROP", &diag));
    try std.testing.expectEqual(duckdb.ErrorType.invalid, diag.error_type);
    try std.testing.expect(!std.mem.eql(u8, "stale", diag.slice()));

    diag.set(.constraint, "stale");
    try std.testing.expectError(error.InvalidArgument, conn.exec("CREATE TABLE x (id INT)\x00", &diag));
    try std.testing.expectEqual(duckdb.ErrorType.invalid, diag.error_type);

    diag.set(.constraint, "stale");
    try std.testing.expectError(error.InvalidArgument, conn.prepare("SELECT $1\x00", &diag));
    try std.testing.expectEqual(duckdb.ErrorType.invalid, diag.error_type);

    diag.set(.constraint, "stale");
    try std.testing.expectError(error.InvalidArgument, conn.tableAppender("tbl\x00x", &diag));
    try std.testing.expectEqual(duckdb.ErrorType.invalid, diag.error_type);

    diag.set(.constraint, "stale");
    try std.testing.expectError(error.InvalidArgument, conn.appender("cat\x00x", null, "tbl", &diag));
    try std.testing.expectEqual(duckdb.ErrorType.invalid, diag.error_type);

    diag.set(.constraint, "stale");
    try std.testing.expectError(error.InvalidArgument, conn.appender(null, "sch\x00x", "tbl", &diag));
    try std.testing.expectEqual(duckdb.ErrorType.invalid, diag.error_type);

    _ = try conn.exec("CREATE TABLE nul_col_check (id BIGINT)", &diag);
    var app = try conn.tableAppender("nul_col_check", &diag);
    defer app.deinit();

    diag.set(.constraint, "stale");
    try std.testing.expectError(error.InvalidArgument, app.addColumn("id\x00extra", &diag));
    try std.testing.expectEqual(duckdb.ErrorType.invalid, diag.error_type);
    try std.testing.expect(!std.mem.eql(u8, "stale", diag.slice()));
}

test "integration: Appender.flush failure overwrites diag and invalidates handle" {
    var diag: duckdb.ErrorDetail = .empty;
    var db = try duckdb.Database.openInMemory(null, &diag);
    defer db.deinit();
    var conn = try db.connect(&diag);
    defer conn.deinit();

    _ = try conn.exec("CREATE TABLE flush_pk_check (id BIGINT PRIMARY KEY, val VARCHAR)", &diag);

    var app = try conn.tableAppender("flush_pk_check", &diag);
    defer app.deinit();

    try app.beginRow(&diag);
    try app.appendInt64(1, &diag);
    try app.appendString("first", &diag);
    try app.endRow(&diag);

    try app.beginRow(&diag);
    try app.appendInt64(1, &diag);
    try app.appendString("duplicate", &diag);
    try app.endRow(&diag);

    diag.set(.settings, "stale before flush");
    try std.testing.expectError(error.FlushFailed, app.flush(&diag));
    try std.testing.expect(diag.hasError());
    try std.testing.expectEqual(duckdb.ErrorType.constraint, diag.error_type);
    try std.testing.expect(diag.slice().len > 0);
    try std.testing.expect(!std.mem.eql(u8, "stale before flush", diag.slice()));

    // Handle is invalidated after failed flush; subsequent operations fail cleanly and close/deinit are no-ops.
    try std.testing.expectEqual(@as(usize, 0), app.columnCount());
    try std.testing.expectError(error.InvalidArgument, app.flush(&diag));
    try std.testing.expectError(error.InvalidArgument, app.appendInt64(2, &diag));
    try app.close(&diag);
    app.deinit();
}
