const std = @import("std");
const duckdb = @import("duckdb");

const table_name: [:0]const u8 = "synthetic_wide";
const identity_col_count: usize = 5;
const metric_col_count: usize = 693;
const total_col_count: usize = identity_col_count + metric_col_count;
const total_rows: usize = 2048 * 2 + 123; // 4219: two full chunks plus a partial trailing chunk

const min_filter_row_id: i64 = 0;
const filter_is_active: bool = true;

const sample_jp_tokyo = "東京"; // 6 UTF-8 bytes (inlined in duckdb_string_t)
const sample_jp_osaka = "大阪"; // 6 UTF-8 bytes (inlined in duckdb_string_t)
const sample_jp_long_a = "東京都渋谷区の合成テストデータ行"; // > 12 UTF-8 bytes (heap)
const sample_jp_long_b = "大阪府梅田の合成ワイドテーブル検証"; // > 12 UTF-8 bytes (heap)
const sample_ascii_short = "SYN-ALPHA"; // <= 12 bytes (inlined)
const sample_ascii_long = "SYN-BETA-LONG-0001"; // > 12 bytes (heap)
const sample_desc_ascii_long = "synthetic-long-ascii-description-payload";
const sample_desc_ascii_short = "ascii";

const ExpectedStats = struct {
    chunks_written: usize = 0,
    entity_nulls: usize = 0,
    tag_nulls: usize = 0,
    desc_nulls: usize = 0,
    metric_nulls: usize = 0,
    filtered_rows: usize = 0,
    filtered_checksum: f64 = 0.0,
};

fn buildWideTableDdl(gpa: std.mem.Allocator, metric_cols: usize) ![:0]u8 {
    var ddl: std.ArrayList(u8) = .empty;
    defer ddl.deinit(gpa);

    try ddl.print(gpa,
        \\CREATE TABLE {s} (
        \\    row_id BIGINT,
        \\    entity_code VARCHAR,
        \\    short_tag VARCHAR,
        \\    description VARCHAR,
        \\    is_active BOOLEAN
    , .{table_name});

    for (0..metric_cols) |i| {
        try ddl.print(gpa, ",\n    metric_{d:0>3} DOUBLE", .{i});
    }
    try ddl.appendSlice(gpa, "\n)");

    return try ddl.toOwnedSliceSentinel(gpa, 0);
}

fn syntheticEntityCode(global_row: usize) ?[]const u8 {
    if (global_row % 11 == 0) return null;
    return switch (global_row % 3) {
        0 => sample_ascii_short,
        1 => sample_ascii_long,
        else => "SYN-GAMMA",
    };
}

fn syntheticShortTag(global_row: usize) ?[]const u8 {
    if (global_row % 7 == 0) return null;
    return if ((global_row / 2) % 2 == 0) sample_jp_tokyo else sample_jp_osaka;
}

fn syntheticDescription(global_row: usize) ?[]const u8 {
    if (global_row % 13 == 0) return null;
    return switch ((global_row / 2) % 4) {
        0 => sample_jp_long_a,
        1 => sample_jp_long_b,
        2 => sample_desc_ascii_long,
        else => sample_desc_ascii_short,
    };
}

fn syntheticActive(global_row: usize) bool {
    return (global_row % 2) == 0;
}

fn syntheticMetric(global_row: usize, metric_idx: usize) ?f64 {
    if ((global_row + metric_idx) % 509 == 0) return null;
    // Quarter-step values are exact in IEEE-754 f64, so sums match bit-for-bit.
    return @as(f64, @floatFromInt((global_row + metric_idx) % 97)) * 0.25;
}

fn runExample(
    gpa: std.mem.Allocator,
    stdout: *std.Io.Writer,
    diag: *duckdb.ErrorDetail,
) !void {
    try stdout.print("DuckDB library version: {s}\n", .{duckdb.libraryVersion()});

    // 1. Configure and open an in-memory database with threads=2.
    var cfg = try duckdb.Config.init();
    defer cfg.deinit();
    try cfg.set("threads", "2", diag);

    var db = try duckdb.Database.openInMemory(&cfg, diag);
    defer db.deinit();

    var conn = try db.connect(diag);
    defer conn.deinit();

    // 2. Dynamically build SQL DDL for 5 identity columns + 693 DOUBLE columns (698 total).
    const ddl = try buildWideTableDdl(gpa, metric_col_count);
    defer gpa.free(ddl);
    _ = try conn.exec(ddl, diag);

    // 3. Bulk-load rows through Appender using a reusable DataChunk.
    var appender = try conn.tableAppender(table_name, diag);
    defer appender.deinit();

    const actual_cols = appender.columnCount();
    if (actual_cols != total_col_count) return error.UnexpectedColumnCount;

    var chunk = try appender.createDataChunk(gpa);
    defer chunk.deinit();

    const cap = chunk.capacity();
    var expected: ExpectedStats = .{};

    var offset: usize = 0;
    while (offset < total_rows) {
        const batch_len = @min(cap, total_rows - offset);

        const v_row_id = try chunk.vector(0);
        const v_entity = try chunk.vector(1);
        const v_tag = try chunk.vector(2);
        const v_desc = try chunk.vector(3);
        const v_active = try chunk.vector(4);

        const row_ids = try v_row_id.sliceMut(i64, batch_len);
        const actives = try v_active.sliceMut(bool, batch_len);

        for (0..batch_len) |row| {
            const global_row = offset + row;
            const entity = syntheticEntityCode(global_row);
            const tag = syntheticShortTag(global_row);
            const desc = syntheticDescription(global_row);
            const active = syntheticActive(global_row);

            row_ids[row] = @intCast(global_row);
            actives[row] = active;

            try v_entity.setOptionalString(row, entity);
            try v_tag.setOptionalString(row, tag);
            try v_desc.setOptionalString(row, desc);

            if (entity == null) expected.entity_nulls += 1;
            if (tag == null) expected.tag_nulls += 1;
            if (desc == null) expected.desc_nulls += 1;
            if (active and @as(i64, @intCast(global_row)) >= min_filter_row_id) {
                expected.filtered_rows += 1;
            }
        }

        // Fill metric_000..metric_692 column-major with lazy validity mask allocation.
        for (0..metric_col_count) |m| {
            const vec = try chunk.vector(identity_col_count + m);
            const dst = try vec.sliceMut(f64, batch_len);
            var validity: ?duckdb.ValidityMask = null;

            for (0..batch_len) |row| {
                const global_row = offset + row;
                if (syntheticMetric(global_row, m)) |val| {
                    dst[row] = val;
                    if (m == 0 or m == 346 or m == metric_col_count - 1) {
                        if (syntheticActive(global_row) and @as(i64, @intCast(global_row)) >= min_filter_row_id) {
                            expected.filtered_checksum += val;
                        }
                    }
                } else {
                    dst[row] = 0.0;
                    if (validity == null) validity = vec.ensureValidity();
                    validity.?.setNull(row);
                    expected.metric_nulls += 1;
                }
            }
        }

        try chunk.setSize(batch_len);
        try appender.appendChunk(&chunk, diag);
        chunk.reset();

        expected.chunks_written += 1;
        offset += batch_len;
    }

    // 4. Close explicitly to observe flush/constraint errors via ErrorDetail.
    try appender.close(diag);

    // 5. Verify table-wide NULL counts.
    var total_db_rows: i64 = 0;
    var db_entity_nulls: i64 = 0;
    var db_tag_nulls: i64 = 0;
    var db_desc_nulls: i64 = 0;
    {
        var agg_res = try conn.query(
            "SELECT COUNT(*), COUNT(*) - COUNT(entity_code), COUNT(*) - COUNT(short_tag), COUNT(*) - COUNT(description) FROM synthetic_wide",
            diag,
        );
        defer agg_res.deinit();

        var agg_chunk = (try agg_res.fetchChunk(diag)) orelse return error.MissingAggregateRow;
        defer agg_chunk.deinit();

        total_db_rows = (try (try agg_chunk.vector(0)).getScalar(i64, 0)).?;
        db_entity_nulls = (try (try agg_chunk.vector(1)).getScalar(i64, 0)).?;
        db_tag_nulls = (try (try agg_chunk.vector(2)).getScalar(i64, 0)).?;
        db_desc_nulls = (try (try agg_chunk.vector(3)).getScalar(i64, 0)).?;
    }

    // 6. Query filtered rows via a parameterized Statement ($1, $2) and Result.fetchChunk.
    var stmt = try conn.prepare(
        \\SELECT
        \\    row_id,
        \\    entity_code,
        \\    short_tag,
        \\    description,
        \\    metric_000,
        \\    metric_346,
        \\    metric_692
        \\FROM synthetic_wide
        \\WHERE is_active = $1 AND row_id >= $2
        \\ORDER BY row_id
    , diag);
    defer stmt.deinit();

    try stmt.bindBool(1, filter_is_active);
    try stmt.bindInt64(2, min_filter_row_id);

    var res = try stmt.execute(diag);
    defer res.deinit();

    var read_rows: usize = 0;
    var read_chunks: usize = 0;
    var actual_checksum: f64 = 0.0;
    var filtered_nulls: usize = 0;
    var sample_count: usize = 0;

    try stdout.writeAll("Sample rows (is_active = true):\n");
    while (try res.fetchChunk(diag)) |chunk_val| {
        var out_chunk = chunk_val;
        defer out_chunk.deinit();

        const n = out_chunk.size();
        const c_id = try out_chunk.vector(0);
        const c_entity = try out_chunk.vector(1);
        const c_tag = try out_chunk.vector(2);
        const c_desc = try out_chunk.vector(3);
        const c_m0 = try out_chunk.vector(4);
        const c_m346 = try out_chunk.vector(5);
        const c_m692 = try out_chunk.vector(6);

        for (0..n) |row| {
            const row_id = (try c_id.getScalar(i64, row)).?;
            const entity = try c_entity.getString(row);
            const tag = try c_tag.getString(row);
            const desc = try c_desc.getString(row);
            const m0 = try c_m0.getScalar(f64, row);
            const m346 = try c_m346.getScalar(f64, row);
            const m692 = try c_m692.getScalar(f64, row);

            if (entity == null) filtered_nulls += 1;
            if (tag == null) filtered_nulls += 1;
            if (desc == null) filtered_nulls += 1;
            if (m0) |v| actual_checksum += v else filtered_nulls += 1;
            if (m346) |v| actual_checksum += v else filtered_nulls += 1;
            if (m692) |v| actual_checksum += v else filtered_nulls += 1;

            if (sample_count < 5 or row_id == 4218) {
                try stdout.print(
                    "  row_id={d} entity={s} tag={s} desc={s}\n",
                    .{
                        row_id,
                        entity orelse "<NULL>",
                        tag orelse "<NULL>",
                        desc orelse "<NULL>",
                    },
                );
                sample_count += 1;
            }
            read_rows += 1;
        }
        read_chunks += 1;
    }

    if (total_db_rows != @as(i64, @intCast(total_rows)) or
        db_entity_nulls != @as(i64, @intCast(expected.entity_nulls)) or
        db_tag_nulls != @as(i64, @intCast(expected.tag_nulls)) or
        db_desc_nulls != @as(i64, @intCast(expected.desc_nulls)) or
        read_rows != expected.filtered_rows or
        actual_checksum != expected.filtered_checksum)
    {
        return error.VerificationFailed;
    }

    try stdout.print(
        \\Summary:
        \\  columns: {d} (5 identity + {d} metric)
        \\  rows written: {d} across {d} chunks (chunk capacity {d})
        \\  nulls written: entity_code={d}, short_tag={d}, description={d}, metrics={d}
        \\  filtered query: rows={d} across {d} chunks (is_active={}, row_id>={d})
        \\  filtered nulls (projected 6 nullable cols): {d}
        \\  verified checksum (metric_000 + metric_346 + metric_692): {d:.2} (matched)
        \\
    , .{
        actual_cols,
        metric_col_count,
        total_db_rows,
        expected.chunks_written,
        cap,
        db_entity_nulls,
        db_tag_nulls,
        db_desc_nulls,
        expected.metric_nulls,
        read_rows,
        read_chunks,
        filter_is_active,
        min_filter_row_id,
        filtered_nulls,
        actual_checksum,
    });
}

pub fn main(init: std.process.Init) !void {
    var out_buf: [4096]u8 = undefined;
    var out_writer = std.Io.File.stdout().writerStreaming(init.io, &out_buf);
    const stdout = &out_writer.interface;

    var diag: duckdb.ErrorDetail = .empty;
    runExample(init.gpa, stdout, &diag) catch |err| {
        stdout.flush() catch {};
        var err_buf: [1024]u8 = undefined;
        var err_writer = std.Io.File.stderr().writerStreaming(init.io, &err_buf);
        const stderr = &err_writer.interface;
        if (diag.hasError()) {
            stderr.print("error: {t} (duckdb {t}: {s})\n", .{
                err,
                diag.error_type,
                diag.slice(),
            }) catch {};
        } else {
            stderr.print("error: {t}\n", .{err}) catch {};
        }
        stderr.flush() catch {};
        return err;
    };

    try stdout.flush();
}
