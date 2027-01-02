const std = @import("std");
const duckdb = @import("duckdb");
const fixtures = @import("fixtures.zig");

test "integration: prepared statements, 1-based parameter binding, filtering, and all scalar types" {
    const gpa = std.testing.allocator;
    var diag: duckdb.ErrorDetail = .empty;

    var db = try duckdb.Database.openInMemory(null, &diag);
    defer db.deinit();
    var conn = try db.connect(&diag);
    defer conn.deinit();

    _ = try conn.exec(
        \\CREATE TABLE scalar_items (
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
        \\  c_str VARCHAR,
        \\  c_blob BLOB,
        \\  c_opt INTEGER
        \\)
    , &diag);

    const blob_a = "\x00\x01\x7f\x80\xfe\xff";
    const blob_b = "binary\x00data";

    {
        var ins = try conn.prepare(
            "INSERT INTO scalar_items VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12,$13,$14)",
            &diag,
        );
        defer ins.deinit();
        try std.testing.expectEqual(@as(usize, 14), ins.paramCount());

        // Row 1: Japanese UTF-8, true, negative ints, max-ish uints, blob, NULL.
        try ins.bindBool(1, true);
        try ins.bindInt8(2, -120);
        try ins.bindInt16(3, -30_000);
        try ins.bindInt32(4, -2_000_000_000);
        try ins.bindInt64(5, -9_000_000_000_000);
        try ins.bindUInt8(6, 250);
        try ins.bindUInt16(7, 65_000);
        try ins.bindUInt32(8, 4_000_000_000);
        try ins.bindUInt64(9, 18_000_000_000_000);
        try ins.bindFloat32(10, 1.5);
        try ins.bindFloat64(11, 3.25);
        try ins.bindString(12, fixtures.long_jp_text);
        try ins.bindBlob(13, blob_a);
        try ins.bindNull(14);
        try std.testing.expectEqual(@as(u64, 1), try ins.exec(&diag));

        // Re-bind via clearBindings + bindValue for Row 2.
        try ins.clearBindings();
        try ins.bindValue(1, .{ .boolean = false });
        try ins.bindValue(2, .{ .int8 = 7 });
        try ins.bindValue(3, .{ .int16 = 700 });
        try ins.bindValue(4, .{ .int32 = 70_000 });
        try ins.bindValue(5, .{ .int64 = 7_000_000_000 });
        try ins.bindValue(6, .{ .uint8 = 8 });
        try ins.bindValue(7, .{ .uint16 = 800 });
        try ins.bindValue(8, .{ .uint32 = 80_000 });
        try ins.bindValue(9, .{ .uint64 = 8_000_000_000 });
        try ins.bindValue(10, .{ .float32 = -2.25 });
        try ins.bindValue(11, .{ .float64 = -4.5 });
        try ins.bindValue(12, .{ .varchar = fixtures.short_jp_tokyo });
        try ins.bindValue(13, .{ .blob = blob_b });
        try ins.bindValue(14, .{ .int32 = 99 });
        try std.testing.expectEqual(@as(u64, 1), try ins.exec(&diag));
    }

    // Named parameters, paramName (owned by std.testing.allocator), paramType, and re-execution.
    {
        var filter_stmt = try conn.prepare(
            "SELECT c_i64, c_f64, c_str, c_blob, c_opt FROM scalar_items " ++
                "WHERE c_str = $label AND c_bool = $flag AND c_i32 = $num " ++
                "AND c_f64 = $flt AND c_blob = $raw AND c_opt IS NOT DISTINCT FROM $opt",
            &diag,
        );
        defer filter_stmt.deinit();

        try std.testing.expectEqual(@as(usize, 6), filter_stmt.paramCount());
        const expected_names = [_][]const u8{ "label", "flag", "num", "flt", "raw", "opt" };
        for (expected_names, 1..) |exp_name, idx_1| {
            const actual_name = try filter_stmt.paramName(gpa, idx_1);
            defer gpa.free(actual_name);
            try std.testing.expectEqualStrings(exp_name, actual_name);
        }
        try std.testing.expectEqual(duckdb.TypeId.varchar, try filter_stmt.paramType(1));
        try std.testing.expectEqual(duckdb.TypeId.boolean, try filter_stmt.paramType(2));
        try std.testing.expectEqual(duckdb.TypeId.integer, try filter_stmt.paramType(3));
        try std.testing.expectEqual(duckdb.TypeId.double, try filter_stmt.paramType(4));
        try std.testing.expectEqual(duckdb.TypeId.blob, try filter_stmt.paramType(5));

        // First execution matches Row 1 (Japanese long string + NULL opt).
        try filter_stmt.bindString(1, fixtures.long_jp_text);
        try filter_stmt.bindBool(2, true);
        try filter_stmt.bindInt32(3, -2_000_000_000);
        try filter_stmt.bindFloat64(4, 3.25);
        try filter_stmt.bindBlob(5, blob_a);
        try filter_stmt.bindNull(6);
        {
            var res = try filter_stmt.execute(&diag);
            defer res.deinit();
            var chunk = (try res.fetchChunk(&diag)).?;
            defer chunk.deinit();
            try std.testing.expectEqual(@as(usize, 1), chunk.size());
            try std.testing.expectEqual(@as(?i64, -9_000_000_000_000), try (try chunk.vector(0)).getScalar(i64, 0));
            try std.testing.expectEqual(@as(?f64, 3.25), try (try chunk.vector(1)).getScalar(f64, 0));
            try std.testing.expectEqualStrings(fixtures.long_jp_text, (try (try chunk.vector(2)).getString(0)).?);
            try std.testing.expectEqualSlices(u8, blob_a, (try (try chunk.vector(3)).getBlob(0)).?);
            try std.testing.expectEqual(@as(?i32, null), try (try chunk.vector(4)).getScalar(i32, 0));
        }

        // Clear bindings and re-execute to match Row 2.
        try filter_stmt.clearBindings();
        try filter_stmt.bindString(1, fixtures.short_jp_tokyo);
        try filter_stmt.bindBool(2, false);
        try filter_stmt.bindInt32(3, 70_000);
        try filter_stmt.bindFloat64(4, -4.5);
        try filter_stmt.bindBlob(5, blob_b);
        try filter_stmt.bindInt32(6, 99);
        {
            var res = try filter_stmt.execute(&diag);
            defer res.deinit();
            var chunk = (try res.fetchChunk(&diag)).?;
            defer chunk.deinit();
            try std.testing.expectEqual(@as(usize, 1), chunk.size());
            try std.testing.expectEqual(@as(?i64, 7_000_000_000), try (try chunk.vector(0)).getScalar(i64, 0));
            try std.testing.expectEqual(@as(?f64, -4.5), try (try chunk.vector(1)).getScalar(f64, 0));
            try std.testing.expectEqualStrings(fixtures.short_jp_tokyo, (try (try chunk.vector(2)).getString(0)).?);
            try std.testing.expectEqualSlices(u8, blob_b, (try (try chunk.vector(3)).getBlob(0)).?);
            try std.testing.expectEqual(@as(?i32, 99), try (try chunk.vector(4)).getScalar(i32, 0));
        }
    }

    // Verify all 14 scalar types round-trip cleanly via SELECT *.
    {
        var res = try conn.query("SELECT * FROM scalar_items ORDER BY c_i32", &diag);
        defer res.deinit();
        var chunk = (try res.fetchChunk(&diag)).?;
        defer chunk.deinit();
        try std.testing.expectEqual(@as(usize, 2), chunk.size());

        try std.testing.expectEqual(@as(?bool, true), try (try chunk.vector(0)).getScalar(bool, 0));
        try std.testing.expectEqual(@as(?i8, -120), try (try chunk.vector(1)).getScalar(i8, 0));
        try std.testing.expectEqual(@as(?i16, -30_000), try (try chunk.vector(2)).getScalar(i16, 0));
        try std.testing.expectEqual(@as(?i32, -2_000_000_000), try (try chunk.vector(3)).getScalar(i32, 0));
        try std.testing.expectEqual(@as(?i64, -9_000_000_000_000), try (try chunk.vector(4)).getScalar(i64, 0));
        try std.testing.expectEqual(@as(?u8, 250), try (try chunk.vector(5)).getScalar(u8, 0));
        try std.testing.expectEqual(@as(?u16, 65_000), try (try chunk.vector(6)).getScalar(u16, 0));
        try std.testing.expectEqual(@as(?u32, 4_000_000_000), try (try chunk.vector(7)).getScalar(u32, 0));
        try std.testing.expectEqual(@as(?u64, 18_000_000_000_000), try (try chunk.vector(8)).getScalar(u64, 0));
        try std.testing.expectEqual(@as(?f32, 1.5), try (try chunk.vector(9)).getScalar(f32, 0));
        try std.testing.expectEqual(@as(?f64, 3.25), try (try chunk.vector(10)).getScalar(f64, 0));
        try std.testing.expectEqualStrings(fixtures.long_jp_text, (try (try chunk.vector(11)).getString(0)).?);
        try std.testing.expectEqualSlices(u8, blob_a, (try (try chunk.vector(12)).getBlob(0)).?);
        try std.testing.expectEqual(@as(?i32, null), try (try chunk.vector(13)).getScalar(i32, 0));

        try std.testing.expectEqual(@as(?bool, false), try (try chunk.vector(0)).getScalar(bool, 1));
        try std.testing.expectEqual(@as(?i8, 7), try (try chunk.vector(1)).getScalar(i8, 1));
        try std.testing.expectEqual(@as(?i16, 700), try (try chunk.vector(2)).getScalar(i16, 1));
        try std.testing.expectEqual(@as(?i32, 70_000), try (try chunk.vector(3)).getScalar(i32, 1));
        try std.testing.expectEqual(@as(?i64, 7_000_000_000), try (try chunk.vector(4)).getScalar(i64, 1));
        try std.testing.expectEqual(@as(?u8, 8), try (try chunk.vector(5)).getScalar(u8, 1));
        try std.testing.expectEqual(@as(?u16, 800), try (try chunk.vector(6)).getScalar(u16, 1));
        try std.testing.expectEqual(@as(?u32, 80_000), try (try chunk.vector(7)).getScalar(u32, 1));
        try std.testing.expectEqual(@as(?u64, 8_000_000_000), try (try chunk.vector(8)).getScalar(u64, 1));
        try std.testing.expectEqual(@as(?f32, -2.25), try (try chunk.vector(9)).getScalar(f32, 1));
        try std.testing.expectEqual(@as(?f64, -4.5), try (try chunk.vector(10)).getScalar(f64, 1));
        try std.testing.expectEqualStrings(fixtures.short_jp_tokyo, (try (try chunk.vector(11)).getString(1)).?);
        try std.testing.expectEqualSlices(u8, blob_b, (try (try chunk.vector(12)).getBlob(1)).?);
        try std.testing.expectEqual(@as(?i32, 99), try (try chunk.vector(13)).getScalar(i32, 1));
    }
}

test "integration: duckdb.sql quoteIdentifier and quoteLiteral in dynamic DDL and query" {
    const gpa = std.testing.allocator;
    var diag: duckdb.ErrorDetail = .empty;

    var db = try duckdb.Database.openInMemory(null, &diag);
    defer db.deinit();
    var conn = try db.connect(&diag);
    defer conn.deinit();

    const raw_table = "dyn\"tbl 東京";
    const raw_col = "label\"col";
    const raw_value = "it's a ''quoted'' 日本語 value";

    const q_table = try duckdb.sql.quoteIdentifier(gpa, raw_table);
    defer gpa.free(q_table);
    const q_col = try duckdb.sql.quoteIdentifier(gpa, raw_col);
    defer gpa.free(q_col);
    const q_value = try duckdb.sql.quoteLiteral(gpa, raw_value);
    defer gpa.free(q_value);

    const create_raw = try gpa.print("CREATE TABLE {s} (id BIGINT, {s} VARCHAR)", .{ q_table, q_col });
    defer gpa.free(create_raw);
    const create_sql = try duckdb.sql.dupeZ(gpa, create_raw);
    defer gpa.free(create_sql);
    _ = try conn.exec(create_sql, &diag);

    const insert_raw = try gpa.print("INSERT INTO {s} (id, {s}) VALUES (1, {s})", .{ q_table, q_col, q_value });
    defer gpa.free(insert_raw);
    const insert_sql = try duckdb.sql.dupeZ(gpa, insert_raw);
    defer gpa.free(insert_sql);
    try std.testing.expectEqual(@as(u64, 1), try conn.exec(insert_sql, &diag));

    const select_raw = try gpa.print(
        "SELECT id, {s} FROM {s} WHERE {s} = {s}",
        .{ q_col, q_table, q_col, q_value },
    );
    defer gpa.free(select_raw);
    const select_sql = try duckdb.sql.dupeZ(gpa, select_raw);
    defer gpa.free(select_sql);

    var res = try conn.query(select_sql, &diag);
    defer res.deinit();
    try std.testing.expectEqualStrings(raw_col, try res.columnName(1));

    var chunk = (try res.fetchChunk(&diag)).?;
    defer chunk.deinit();
    try std.testing.expectEqual(@as(usize, 1), chunk.size());
    try std.testing.expectEqual(@as(?i64, 1), try (try chunk.vector(0)).getScalar(i64, 0));
    try std.testing.expectEqualStrings(raw_value, (try (try chunk.vector(1)).getString(0)).?);
}

test "integration: Vector.getScalarWidened on real SQL queries" {
    var diag: duckdb.ErrorDetail = .empty;

    var db = try duckdb.Database.openInMemory(null, &diag);
    defer db.deinit();
    var conn = try db.connect(&diag);
    defer conn.deinit();

    // SELECT 1 yields INTEGER in DuckDB and widens cleanly to i64.
    {
        var res = try conn.query("SELECT 1", &diag);
        defer res.deinit();
        var chunk = (try res.fetchChunk(&diag)).?;
        defer chunk.deinit();
        const vec = try chunk.vector(0);
        try std.testing.expectEqual(duckdb.TypeId.integer, vec.typeId());
        try std.testing.expectEqual(@as(?i64, 1), try vec.getScalarWidened(i64, 0));
    }

    // TINYINT, SMALLINT, INTEGER -> i64 and FLOAT -> f64 (including NULL rows).
    {
        var res = try conn.query(
            \\SELECT * FROM (VALUES
            \\  ((-42)::TINYINT, (-12345)::SMALLINT, 123456789::INTEGER, 2.5::FLOAT),
            \\  (NULL::TINYINT, NULL::SMALLINT, NULL::INTEGER, NULL::FLOAT)
            \\)
        , &diag);
        defer res.deinit();
        var chunk = (try res.fetchChunk(&diag)).?;
        defer chunk.deinit();
        try std.testing.expectEqual(@as(usize, 2), chunk.size());

        const v_i8 = try chunk.vector(0);
        const v_i16 = try chunk.vector(1);
        const v_i32 = try chunk.vector(2);
        const v_f32 = try chunk.vector(3);

        try std.testing.expectEqual(@as(?i64, -42), try v_i8.getScalarWidened(i64, 0));
        try std.testing.expectEqual(@as(?i64, -12345), try v_i16.getScalarWidened(i64, 0));
        try std.testing.expectEqual(@as(?i64, 123456789), try v_i32.getScalarWidened(i64, 0));
        try std.testing.expectEqual(@as(?f64, 2.5), try v_f32.getScalarWidened(f64, 0));

        try std.testing.expectEqual(@as(?i64, null), try v_i8.getScalarWidened(i64, 1));
        try std.testing.expectEqual(@as(?i64, null), try v_i16.getScalarWidened(i64, 1));
        try std.testing.expectEqual(@as(?i64, null), try v_i32.getScalarWidened(i64, 1));
        try std.testing.expectEqual(@as(?f64, null), try v_f32.getScalarWidened(f64, 1));

        // Narrowing and cross-category conversions remain rejected.
        try std.testing.expectError(error.TypeMismatch, v_i32.getScalarWidened(i16, 0));
        try std.testing.expectError(error.TypeMismatch, v_i32.getScalarWidened(u64, 0));
        try std.testing.expectError(error.TypeMismatch, v_f32.getScalarWidened(i64, 0));
    }
}
