const std = @import("std");
const duckdb = @import("duckdb");
const fixtures = @import("fixtures.zig");

test "integration: wide 698-column runtime table bulk write and full cell verification" {
    const gpa = std.testing.allocator;
    const total_rows: usize = 2048 * 2 + 373; // 4469 = 2 full chunks + 373 trailing rows

    var schema = try fixtures.RuntimeSchema.init(gpa);
    defer schema.deinit(gpa);

    const create_sql = try schema.buildCreateSql(gpa, "wide_table");
    defer gpa.free(create_sql);

    var diag: duckdb.ErrorDetail = .empty;
    var db = try duckdb.Database.openInMemory(null, &diag);
    defer db.deinit();
    var conn = try db.connect(&diag);
    defer conn.deinit();

    _ = try conn.exec(create_sql, &diag);
    try fixtures.writeWideChunkBulk(gpa, &conn, "wide_table", &schema, total_rows, true);

    try fixtures.verifyWideTableAllCells(
        &conn,
        "SELECT * FROM wide_table ORDER BY row_id",
        &schema,
        total_rows,
        3,
        true,
    );

    try std.testing.expectEqual(@as(i64, @intCast(total_rows)), try fixtures.queryScalarI64(&conn, "SELECT COUNT(*) FROM wide_table"));
    try std.testing.expectEqual(
        fixtures.countExpectedNonNullNumeric(total_rows, 0),
        try fixtures.queryScalarI64(&conn, "SELECT COUNT(num_000) FROM wide_table"),
    );
    try std.testing.expectEqual(
        fixtures.countExpectedNonNullNumeric(total_rows, 346),
        try fixtures.queryScalarI64(&conn, "SELECT COUNT(num_346) FROM wide_table"),
    );
    try std.testing.expectEqual(
        fixtures.countExpectedNonNullNumeric(total_rows, 692),
        try fixtures.queryScalarI64(&conn, "SELECT COUNT(num_692) FROM wide_table"),
    );
}

test "integration: vectorized DataChunk vs row-by-row Appender parity across 698 columns" {
    const gpa = std.testing.allocator;
    const total_rows: usize = 2048 + 137; // 2185 = 1 full chunk + 137 trailing rows

    var schema = try fixtures.RuntimeSchema.init(gpa);
    defer schema.deinit(gpa);

    const create_chunk_sql = try schema.buildCreateSql(gpa, "wide_chunk");
    defer gpa.free(create_chunk_sql);
    const create_row_sql = try schema.buildCreateSql(gpa, "wide_row");
    defer gpa.free(create_row_sql);

    var diag: duckdb.ErrorDetail = .empty;
    var db = try duckdb.Database.openInMemory(null, &diag);
    defer db.deinit();
    var conn = try db.connect(&diag);
    defer conn.deinit();

    _ = try conn.exec(create_chunk_sql, &diag);
    _ = try conn.exec(create_row_sql, &diag);

    try fixtures.writeWideChunkBulk(gpa, &conn, "wide_chunk", &schema, total_rows, false);
    try fixtures.writeWideRowByRow(&conn, "wide_row", &schema, total_rows);

    var res_chunk = try conn.query("SELECT * FROM wide_chunk ORDER BY row_id", &diag);
    defer res_chunk.deinit();
    var res_row = try conn.query("SELECT * FROM wide_row ORDER BY row_id", &diag);
    defer res_row.deinit();

    try std.testing.expectEqual(fixtures.total_cols, res_chunk.columnCount());
    try std.testing.expectEqual(fixtures.total_cols, res_row.columnCount());

    var compared_rows: usize = 0;
    var cur_a: ?duckdb.DataChunk = null;
    defer if (cur_a) |*c| c.deinit();
    var cur_b: ?duckdb.DataChunk = null;
    defer if (cur_b) |*c| c.deinit();
    var pos_a: usize = 0;
    var pos_b: usize = 0;

    while (true) {
        if (cur_a == null or pos_a >= cur_a.?.size()) {
            if (cur_a) |*c| c.deinit();
            cur_a = try res_chunk.fetchChunk(&diag);
            pos_a = 0;
        }
        if (cur_b == null or pos_b >= cur_b.?.size()) {
            if (cur_b) |*c| c.deinit();
            cur_b = try res_row.fetchChunk(&diag);
            pos_b = 0;
        }

        if (cur_a == null and cur_b == null) break;
        try std.testing.expect(cur_a != null and cur_b != null);

        const step = @min(cur_a.?.size() - pos_a, cur_b.?.size() - pos_b);
        for (0..fixtures.total_cols) |col| {
            const va = try cur_a.?.vector(col);
            const vb = try cur_b.?.vector(col);
            try std.testing.expectEqual(va.typeId(), vb.typeId());

            switch (va.typeId()) {
                .bigint => {
                    const sa = try va.sliceConst(i64, cur_a.?.size());
                    const sb = try vb.sliceConst(i64, cur_b.?.size());
                    for (0..step) |i| {
                        const valid_a = va.isValid(pos_a + i);
                        const valid_b = vb.isValid(pos_b + i);
                        try std.testing.expectEqual(valid_a, valid_b);
                        if (valid_a) try std.testing.expectEqual(sa[pos_a + i], sb[pos_b + i]);
                    }
                },
                .double => {
                    const sa = try va.sliceConst(f64, cur_a.?.size());
                    const sb = try vb.sliceConst(f64, cur_b.?.size());
                    for (0..step) |i| {
                        const valid_a = va.isValid(pos_a + i);
                        const valid_b = vb.isValid(pos_b + i);
                        try std.testing.expectEqual(valid_a, valid_b);
                        if (valid_a) try std.testing.expectEqual(sa[pos_a + i], sb[pos_b + i]);
                    }
                },
                .boolean => {
                    for (0..step) |i| {
                        try std.testing.expectEqual(
                            try va.getScalar(bool, pos_a + i),
                            try vb.getScalar(bool, pos_b + i),
                        );
                    }
                },
                .varchar => {
                    for (0..step) |i| {
                        try fixtures.expectOptBytesEqual(
                            try va.getString(pos_a + i),
                            try vb.getString(pos_b + i),
                        );
                    }
                },
                else => return error.TypeMismatch,
            }
        }

        pos_a += step;
        pos_b += step;
        compared_rows += step;
    }

    try std.testing.expectEqual(total_rows, compared_rows);
}

test "integration: file-backed persistence round-trip of wide 698-column table" {
    const gpa = std.testing.allocator;
    const total_rows: usize = 2048 + 137; // 2185 = 1 full chunk + 137 trailing rows

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(std.testing.io, &dir_buf);
    const file_suffix = "/wide_persist.duckdb";

    var path_buf: [std.Io.Dir.max_path_bytes + file_suffix.len + 1]u8 = undefined;
    @memcpy(path_buf[0..dir_len], dir_buf[0..dir_len]);
    @memcpy(path_buf[dir_len .. dir_len + file_suffix.len], file_suffix);
    path_buf[dir_len + file_suffix.len] = 0;
    const db_path: [:0]const u8 = path_buf[0 .. dir_len + file_suffix.len :0];

    var schema = try fixtures.RuntimeSchema.init(gpa);
    defer schema.deinit(gpa);

    const create_sql = try schema.buildCreateSql(gpa, "persisted_wide");
    defer gpa.free(create_sql);

    var diag: duckdb.ErrorDetail = .empty;
    {
        var db = try duckdb.Database.open(db_path, null, &diag);
        defer db.deinit();
        var conn = try db.connect(&diag);
        defer conn.deinit();

        _ = try conn.exec(create_sql, &diag);
        try fixtures.writeWideChunkBulk(gpa, &conn, "persisted_wide", &schema, total_rows, false);
    }

    {
        var db = try duckdb.Database.open(db_path, null, &diag);
        defer db.deinit();
        var conn = try db.connect(&diag);
        defer conn.deinit();

        try fixtures.verifyWideTableAllCells(
            &conn,
            "SELECT * FROM persisted_wide ORDER BY row_id",
            &schema,
            total_rows,
            2,
            true,
        );
    }
}
