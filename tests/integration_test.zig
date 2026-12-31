const std = @import("std");
const duckdb = @import("duckdb");

const identity_cols: usize = 5;
const numeric_cols: usize = 693;
const total_cols: usize = identity_cols + numeric_cols;

const long_ascii_100 = "abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_synthetic_payload_012345678";
const exact_12_bytes = "0123456789ab";
const exact_13_bytes = "0123456789abc";
const short_jp_tokyo = "東京"; // 6 UTF-8 bytes (inlined <= 12B)
const short_jp_sapporo = "札幌"; // 6 UTF-8 bytes (inlined <= 12B)
const long_jp_text = "日本語ワイドテーブル検証・長文文字列テストデータ";

const RuntimeSchema = struct {
    num_types: []duckdb.TypeId,

    fn init(gpa: std.mem.Allocator) !RuntimeSchema {
        const num_types = try gpa.alloc(duckdb.TypeId, numeric_cols);
        for (num_types, 0..) |*t, k| {
            // Mix BIGINT (every 7th column) and DOUBLE across all 693 runtime columns.
            t.* = if ((k % 7) == 0) .bigint else .double;
        }
        return .{ .num_types = num_types };
    }

    fn deinit(self: *RuntimeSchema, gpa: std.mem.Allocator) void {
        gpa.free(self.num_types);
    }

    fn buildCreateSql(self: *const RuntimeSchema, gpa: std.mem.Allocator, table_name: []const u8) ![:0]u8 {
        var sql: std.ArrayList(u8) = .empty;
        errdefer sql.deinit(gpa);

        var tmp: [192]u8 = undefined;
        try sql.appendSlice(gpa, try std.mem.print(
            &tmp,
            "CREATE TABLE {s} (" ++
                "row_id BIGINT, " ++
                "entity_code VARCHAR, " ++
                "short_label VARCHAR, " ++
                "detail_text VARCHAR, " ++
                "is_active BOOLEAN",
            .{table_name},
        ));

        for (self.num_types, 0..) |tid, k| {
            const sql_type: []const u8 = switch (tid) {
                .bigint => "BIGINT",
                .double => "DOUBLE",
                else => return error.InvalidArgument,
            };
            try sql.appendSlice(gpa, try std.mem.print(&tmp, ", num_{d:0>3} {s}", .{ k, sql_type }));
        }
        try sql.append(gpa, ')');
        return try sql.toOwnedSliceSentinel(gpa, 0);
    }
};

fn expectedEntityCode(row: usize, buf: *[32]u8) ?[]const u8 {
    return switch (row % 11) {
        0 => null,
        1 => "",
        2 => exact_12_bytes,
        3 => exact_13_bytes,
        4 => short_jp_tokyo,
        else => std.mem.print(buf, "ENT-{d:0>5}", .{row}) catch unreachable,
    };
}

fn expectedShortLabel(row: usize) ?[]const u8 {
    return switch (row % 8) {
        0 => null,
        1 => "",
        2 => "a",
        3 => "tag_01",
        4 => exact_12_bytes,
        5 => exact_13_bytes,
        6 => short_jp_tokyo,
        7 => short_jp_sapporo,
        else => unreachable,
    };
}

fn expectedDetailText(row: usize) ?[]const u8 {
    return switch (row % 9) {
        0 => null,
        1 => "",
        2 => "ok",
        3 => exact_12_bytes,
        4 => exact_13_bytes,
        5 => long_ascii_100,
        6 => short_jp_sapporo,
        7 => long_jp_text,
        8 => "日本語とASCII混在_synthetic_wide_table_row_payload_0123456789",
        else => unreachable,
    };
}

fn expectedIsActive(row: usize) ?bool {
    return switch (row % 5) {
        0 => null,
        1, 3 => true,
        2, 4 => false,
        else => unreachable,
    };
}

fn isNumericNull(row: usize, num_idx: usize) bool {
    return switch (num_idx % 5) {
        // All-valid column: validity mask stays NULL during vectorized writes.
        0 => false,
        // Sparse NULL (~5%).
        1 => ((row * 3 + num_idx) % 20) == 0,
        // Sparse NULL (~4%).
        2 => ((row + num_idx * 7) % 25) == 0,
        // Medium NULL (~50%).
        3 => ((row + num_idx) % 2) == 0,
        // High NULL (~85%: valid only when mod 20 < 3).
        4 => ((row * 7 + num_idx * 13) % 20) >= 3,
        else => unreachable,
    };
}

fn expectedNumericI64(row: usize, num_idx: usize) ?i64 {
    if (isNumericNull(row, num_idx)) return null;
    const base: i64 = @intCast(row * 31 + num_idx * 17);
    return if (((row + num_idx) % 3) == 0) -base else base;
}

fn expectedNumericF64(row: usize, num_idx: usize) ?f64 {
    if (isNumericNull(row, num_idx)) return null;
    const raw: i64 = @intCast((row * 13 + num_idx * 7) % 100_003);
    const signed: i64 = if (((row ^ num_idx) & 1) == 1) -raw else raw;
    // Multiply by an exact dyadic rational (1/8) for exact binary floating-point parity.
    return @as(f64, @floatFromInt(signed)) * 0.125;
}

fn countExpectedNonNullNumeric(total_rows: usize, num_idx: usize) i64 {
    var count: i64 = 0;
    for (0..total_rows) |row| {
        if (!isNumericNull(row, num_idx)) count += 1;
    }
    return count;
}

fn writeWideChunkBulk(
    gpa: std.mem.Allocator,
    conn: *duckdb.Connection,
    table_name: [:0]const u8,
    schema: *const RuntimeSchema,
    total_rows: usize,
    verify_all_valid_mask_null: bool,
) !void {
    var diag: duckdb.ErrorDetail = .empty;
    var app = try conn.tableAppender(table_name, &diag);
    defer app.deinit();

    try std.testing.expectEqual(total_cols, app.columnCount());

    var chunk = try app.createDataChunk(gpa);
    defer chunk.deinit();

    const cap = chunk.capacity();
    var entity_buf: [32]u8 = undefined;

    var offset: usize = 0;
    while (offset < total_rows) {
        const batch_len = @min(cap, total_rows - offset);

        // Identity columns (column-major).
        const v_row_id = try chunk.vector(0);
        const row_ids = try v_row_id.sliceMut(i64, batch_len);
        for (0..batch_len) |r| {
            row_ids[r] = @intCast(offset + r);
        }
        if (verify_all_valid_mask_null) {
            try std.testing.expect(v_row_id.rawValidity() == null);
        }

        const v_entity = try chunk.vector(1);
        const v_short = try chunk.vector(2);
        const v_detail = try chunk.vector(3);
        const v_active = try chunk.vector(4);
        const active_slice = try v_active.sliceMut(bool, batch_len);
        var active_mask: ?duckdb.ValidityMask = if (v_active.rawValidity()) |w| .{ .words = w } else null;

        for (0..batch_len) |r| {
            const global = offset + r;
            try v_entity.setOptionalString(r, expectedEntityCode(global, &entity_buf));
            try v_short.setOptionalString(r, expectedShortLabel(global));
            try v_detail.setOptionalString(r, expectedDetailText(global));
            if (expectedIsActive(global)) |flag| {
                active_slice[r] = flag;
                if (active_mask) |m| m.setValid(r);
            } else {
                active_slice[r] = false;
                if (active_mask == null) active_mask = v_active.ensureValidity();
                active_mask.?.setNull(r);
            }
        }

        // 693 runtime numeric columns (column-major).
        for (schema.num_types, 0..) |tid, k| {
            const vec = try chunk.vector(identity_cols + k);
            const all_valid_col = (k % 5) == 0;
            switch (tid) {
                .bigint => {
                    const dst = try vec.sliceMut(i64, batch_len);
                    var mask: ?duckdb.ValidityMask = if (vec.rawValidity()) |w| .{ .words = w } else null;
                    for (0..batch_len) |r| {
                        const global = offset + r;
                        if (expectedNumericI64(global, k)) |val| {
                            dst[r] = val;
                            if (mask) |m| m.setValid(r);
                        } else {
                            dst[r] = 0;
                            if (mask == null) mask = vec.ensureValidity();
                            mask.?.setNull(r);
                        }
                    }
                },
                .double => {
                    const dst = try vec.sliceMut(f64, batch_len);
                    var mask: ?duckdb.ValidityMask = if (vec.rawValidity()) |w| .{ .words = w } else null;
                    for (0..batch_len) |r| {
                        const global = offset + r;
                        if (expectedNumericF64(global, k)) |val| {
                            dst[r] = val;
                            if (mask) |m| m.setValid(r);
                        } else {
                            dst[r] = 0.0;
                            if (mask == null) mask = vec.ensureValidity();
                            mask.?.setNull(r);
                        }
                    }
                },
                else => return error.InvalidArgument,
            }
            if (verify_all_valid_mask_null and all_valid_col) {
                try std.testing.expect(vec.rawValidity() == null);
            }
        }

        try chunk.setSize(batch_len);
        try app.appendChunk(&chunk, &diag);
        chunk.reset();
        offset += batch_len;
    }

    try app.close(&diag);
}

fn writeWideRows(
    conn: *duckdb.Connection,
    table_name: [:0]const u8,
    schema: *const RuntimeSchema,
    total_rows: usize,
) !void {
    var diag: duckdb.ErrorDetail = .empty;
    var app = try conn.tableAppender(table_name, &diag);
    defer app.deinit();

    var entity_buf: [32]u8 = undefined;
    for (0..total_rows) |row| {
        try app.beginRow(&diag);
        try app.appendInt64(@intCast(row), &diag);

        if (expectedEntityCode(row, &entity_buf)) |s| {
            try app.appendString(s, &diag);
        } else {
            try app.appendNull(&diag);
        }
        if (expectedShortLabel(row)) |s| {
            try app.appendString(s, &diag);
        } else {
            try app.appendNull(&diag);
        }
        if (expectedDetailText(row)) |s| {
            try app.appendString(s, &diag);
        } else {
            try app.appendNull(&diag);
        }
        if (expectedIsActive(row)) |b| {
            try app.appendBool(b, &diag);
        } else {
            try app.appendNull(&diag);
        }

        for (schema.num_types, 0..) |tid, k| {
            switch (tid) {
                .bigint => {
                    if (expectedNumericI64(row, k)) |v| {
                        try app.appendInt64(v, &diag);
                    } else {
                        try app.appendNull(&diag);
                    }
                },
                .double => {
                    if (expectedNumericF64(row, k)) |v| {
                        try app.appendFloat64(v, &diag);
                    } else {
                        try app.appendNull(&diag);
                    }
                },
                else => return error.InvalidArgument,
            }
        }
        try app.endRow(&diag);
    }

    try app.close(&diag);
}

fn expectOptBytesEqual(expected: ?[]const u8, actual: ?[]const u8) !void {
    if (expected) |exp| {
        try std.testing.expect(actual != null);
        try std.testing.expectEqualSlices(u8, exp, actual.?);
    } else {
        try std.testing.expect(actual == null);
    }
}

fn verifyWideTableAllCells(
    conn: *duckdb.Connection,
    sql: [:0]const u8,
    schema: *const RuntimeSchema,
    expected_rows: usize,
    require_min_chunks: usize,
    require_partial_chunk: bool,
) !void {
    var diag: duckdb.ErrorDetail = .empty;
    var res = try conn.query(sql, &diag);
    defer res.deinit();

    try std.testing.expectEqual(total_cols, res.columnCount());
    try std.testing.expectEqualStrings("row_id", try res.columnName(0));
    try std.testing.expectEqualStrings("entity_code", try res.columnName(1));
    try std.testing.expectEqualStrings("short_label", try res.columnName(2));
    try std.testing.expectEqualStrings("detail_text", try res.columnName(3));
    try std.testing.expectEqualStrings("is_active", try res.columnName(4));
    try std.testing.expectEqualStrings("num_000", try res.columnName(identity_cols));
    try std.testing.expectEqualStrings("num_692", try res.columnName(total_cols - 1));

    var entity_buf: [32]u8 = undefined;
    var total_read: usize = 0;
    var chunk_count: usize = 0;
    var saw_partial = false;

    while (try res.fetchChunk(&diag)) |chunk_val| {
        var chunk = chunk_val;
        defer chunk.deinit();

        const n = chunk.size();
        try std.testing.expect(n > 0 and n <= chunk.capacity());
        if (n < chunk.capacity()) saw_partial = true;
        try std.testing.expectEqual(total_cols, chunk.columnCount());

        const v_id = try chunk.vector(0);
        const v_entity = try chunk.vector(1);
        const v_short = try chunk.vector(2);
        const v_detail = try chunk.vector(3);
        const v_active = try chunk.vector(4);

        const ids = try v_id.sliceConst(i64, n);
        for (0..n) |r| {
            const global = total_read + r;
            try std.testing.expectEqual(@as(i64, @intCast(global)), ids[r]);
            try expectOptBytesEqual(expectedEntityCode(global, &entity_buf), try v_entity.getString(r));
            try expectOptBytesEqual(expectedShortLabel(global), try v_short.getString(r));
            try expectOptBytesEqual(expectedDetailText(global), try v_detail.getString(r));
            try std.testing.expectEqual(expectedIsActive(global), try v_active.getScalar(bool, r));
        }

        // Verify all 693 runtime numeric columns for every row in this chunk.
        for (schema.num_types, 0..) |tid, k| {
            const vec = try chunk.vector(identity_cols + k);
            try std.testing.expectEqual(tid, vec.typeId());
            switch (tid) {
                .bigint => {
                    const vals = try vec.sliceConst(i64, n);
                    for (0..n) |r| {
                        const global = total_read + r;
                        const exp = expectedNumericI64(global, k);
                        if (exp) |e| {
                            try std.testing.expect(vec.isValid(r));
                            try std.testing.expectEqual(e, vals[r]);
                        } else {
                            try std.testing.expect(!vec.isValid(r));
                        }
                    }
                },
                .double => {
                    const vals = try vec.sliceConst(f64, n);
                    for (0..n) |r| {
                        const global = total_read + r;
                        const exp = expectedNumericF64(global, k);
                        if (exp) |e| {
                            try std.testing.expect(vec.isValid(r));
                            try std.testing.expectEqual(e, vals[r]);
                        } else {
                            try std.testing.expect(!vec.isValid(r));
                        }
                    }
                },
                else => return error.InvalidArgument,
            }
        }

        total_read += n;
        chunk_count += 1;
    }

    try std.testing.expect(!diag.hasError());
    try std.testing.expectEqual(expected_rows, total_read);
    try std.testing.expect(chunk_count >= require_min_chunks);
    if (require_partial_chunk) {
        try std.testing.expect(saw_partial);
    }
}

fn queryScalarI64(conn: *duckdb.Connection, sql: [:0]const u8) !i64 {
    var diag: duckdb.ErrorDetail = .empty;
    var res = try conn.query(sql, &diag);
    defer res.deinit();
    var chunk = (try res.fetchChunk(&diag)) orelse return error.QueryFailed;
    defer chunk.deinit();
    try std.testing.expectEqual(@as(usize, 1), chunk.size());
    return (try (try chunk.vector(0)).getScalar(i64, 0)).?;
}

test "integration: wide 698-column runtime table bulk write and full cell verification" {
    const gpa = std.testing.allocator;
    const total_rows: usize = 2048 * 2 + 373; // 4469 = 2 full chunks + 373 trailing rows

    var schema = try RuntimeSchema.init(gpa);
    defer schema.deinit(gpa);

    const create_sql = try schema.buildCreateSql(gpa, "wide_table");
    defer gpa.free(create_sql);

    var diag: duckdb.ErrorDetail = .empty;
    var db = try duckdb.Database.openInMemory(null, &diag);
    defer db.deinit();
    var conn = try db.connect(&diag);
    defer conn.deinit();

    _ = try conn.exec(create_sql, &diag);
    try writeWideChunkBulk(gpa, &conn, "wide_table", &schema, total_rows, true);

    try verifyWideTableAllCells(
        &conn,
        "SELECT * FROM wide_table ORDER BY row_id",
        &schema,
        total_rows,
        3,
        true,
    );

    try std.testing.expectEqual(@as(i64, @intCast(total_rows)), try queryScalarI64(&conn, "SELECT COUNT(*) FROM wide_table"));
    try std.testing.expectEqual(
        countExpectedNonNullNumeric(total_rows, 0),
        try queryScalarI64(&conn, "SELECT COUNT(num_000) FROM wide_table"),
    );
    try std.testing.expectEqual(
        countExpectedNonNullNumeric(total_rows, 346),
        try queryScalarI64(&conn, "SELECT COUNT(num_346) FROM wide_table"),
    );
    try std.testing.expectEqual(
        countExpectedNonNullNumeric(total_rows, 692),
        try queryScalarI64(&conn, "SELECT COUNT(num_692) FROM wide_table"),
    );
}

test "integration: vectorized DataChunk vs row-by-row Appender parity across 698 columns" {
    const gpa = std.testing.allocator;
    const total_rows: usize = 2048 + 137; // 2185 = 1 full chunk + 137 trailing rows

    var schema = try RuntimeSchema.init(gpa);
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

    try writeWideChunkBulk(gpa, &conn, "wide_chunk", &schema, total_rows, false);
    try writeWideRows(&conn, "wide_row", &schema, total_rows);

    var res_chunk = try conn.query("SELECT * FROM wide_chunk ORDER BY row_id", &diag);
    defer res_chunk.deinit();
    var res_row = try conn.query("SELECT * FROM wide_row ORDER BY row_id", &diag);
    defer res_row.deinit();

    try std.testing.expectEqual(total_cols, res_chunk.columnCount());
    try std.testing.expectEqual(total_cols, res_row.columnCount());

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
        for (0..total_cols) |col| {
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
                        try expectOptBytesEqual(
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
        try ins.bindString(12, long_jp_text);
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
        try ins.bindValue(12, .{ .varchar = short_jp_tokyo });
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
        try filter_stmt.bindString(1, long_jp_text);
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
            try std.testing.expectEqualStrings(long_jp_text, (try (try chunk.vector(2)).getString(0)).?);
            try std.testing.expectEqualSlices(u8, blob_a, (try (try chunk.vector(3)).getBlob(0)).?);
            try std.testing.expectEqual(@as(?i32, null), try (try chunk.vector(4)).getScalar(i32, 0));
        }

        // Clear bindings and re-execute to match Row 2.
        try filter_stmt.clearBindings();
        try filter_stmt.bindString(1, short_jp_tokyo);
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
            try std.testing.expectEqualStrings(short_jp_tokyo, (try (try chunk.vector(2)).getString(0)).?);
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
        try std.testing.expectEqualStrings(long_jp_text, (try (try chunk.vector(11)).getString(0)).?);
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
        try std.testing.expectEqualStrings(short_jp_tokyo, (try (try chunk.vector(11)).getString(1)).?);
        try std.testing.expectEqualSlices(u8, blob_b, (try (try chunk.vector(12)).getBlob(1)).?);
        try std.testing.expectEqual(@as(?i32, 99), try (try chunk.vector(13)).getScalar(i32, 1));
    }
}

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

    var schema = try RuntimeSchema.init(gpa);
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
        try writeWideChunkBulk(gpa, &conn, "persisted_wide", &schema, total_rows, false);
    }

    {
        var db = try duckdb.Database.open(db_path, null, &diag);
        defer db.deinit();
        var conn = try db.connect(&diag);
        defer conn.deinit();

        try verifyWideTableAllCells(
            &conn,
            "SELECT * FROM persisted_wide ORDER BY row_id",
            &schema,
            total_rows,
            2,
            true,
        );
    }
}
