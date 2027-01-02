const std = @import("std");
const duckdb = @import("duckdb");

pub const identity_cols: usize = 5;
pub const numeric_cols: usize = 693;
pub const total_cols: usize = identity_cols + numeric_cols;

pub const long_ascii_100 = "abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_synthetic_payload_012345678";
pub const exact_12_bytes = "0123456789ab";
pub const exact_13_bytes = "0123456789abc";
pub const short_jp_tokyo = "東京"; // 6 UTF-8 bytes (inlined <= 12B)
pub const short_jp_sapporo = "札幌"; // 6 UTF-8 bytes (inlined <= 12B)
pub const long_jp_text = "日本語ワイドテーブル検証・長文文字列テストデータ";

pub const RuntimeSchema = struct {
    num_types: []duckdb.TypeId,

    pub fn init(gpa: std.mem.Allocator) !RuntimeSchema {
        const num_types = try gpa.alloc(duckdb.TypeId, numeric_cols);
        for (num_types, 0..) |*t, k| {
            // Mix BIGINT (every 7th column) and DOUBLE across all 693 runtime columns.
            t.* = if ((k % 7) == 0) .bigint else .double;
        }
        return .{ .num_types = num_types };
    }

    pub fn deinit(self: *RuntimeSchema, gpa: std.mem.Allocator) void {
        gpa.free(self.num_types);
    }

    pub fn buildCreateSql(self: *const RuntimeSchema, gpa: std.mem.Allocator, table_name: []const u8) ![:0]u8 {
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

pub fn expectedEntityCode(row: usize, buf: *[32]u8) ?[]const u8 {
    return switch (row % 11) {
        0 => null,
        1 => "",
        2 => exact_12_bytes,
        3 => exact_13_bytes,
        4 => short_jp_tokyo,
        else => std.mem.print(buf, "ENT-{d:0>5}", .{row}) catch unreachable,
    };
}

pub fn expectedShortLabel(row: usize) ?[]const u8 {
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

pub fn expectedDetailText(row: usize) ?[]const u8 {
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

pub fn expectedIsActive(row: usize) ?bool {
    return switch (row % 5) {
        0 => null,
        1, 3 => true,
        2, 4 => false,
        else => unreachable,
    };
}

pub fn isNumericNull(row: usize, num_idx: usize) bool {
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

pub fn expectedNumericI64(row: usize, num_idx: usize) ?i64 {
    if (isNumericNull(row, num_idx)) return null;
    const base: i64 = @intCast(row * 31 + num_idx * 17);
    return if (((row + num_idx) % 3) == 0) -base else base;
}

pub fn expectedNumericF64(row: usize, num_idx: usize) ?f64 {
    if (isNumericNull(row, num_idx)) return null;
    const raw: i64 = @intCast((row * 13 + num_idx * 7) % 100_003);
    const signed: i64 = if (((row ^ num_idx) & 1) == 1) -raw else raw;
    // Multiply by an exact dyadic rational (1/8) for exact binary floating-point parity.
    return @as(f64, @floatFromInt(signed)) * 0.125;
}

pub fn countExpectedNonNullNumeric(total_rows: usize, num_idx: usize) i64 {
    var count: i64 = 0;
    for (0..total_rows) |row| {
        if (!isNumericNull(row, num_idx)) count += 1;
    }
    return count;
}

pub fn writeWideChunkBulk(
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

pub fn writeWideRowByRow(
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

pub fn expectOptBytesEqual(expected: ?[]const u8, actual: ?[]const u8) !void {
    if (expected) |exp| {
        try std.testing.expect(actual != null);
        try std.testing.expectEqualSlices(u8, exp, actual.?);
    } else {
        try std.testing.expect(actual == null);
    }
}

pub fn verifyWideTableAllCells(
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

pub fn queryScalarI64(conn: *duckdb.Connection, sql: [:0]const u8) !i64 {
    var diag: duckdb.ErrorDetail = .empty;
    var res = try conn.query(sql, &diag);
    defer res.deinit();
    var chunk = (try res.fetchChunk(&diag)) orelse return error.QueryFailed;
    defer chunk.deinit();
    try std.testing.expectEqual(@as(usize, 1), chunk.size());
    return (try (try chunk.vector(0)).getScalar(i64, 0)).?;
}
