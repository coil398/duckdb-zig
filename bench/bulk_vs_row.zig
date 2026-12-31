const std = @import("std");
const builtin = @import("builtin");
const duckdb = @import("duckdb");

const Io = std.Io;

const identity_col_count: usize = 5;
const metric_col_count: usize = 693;
const total_col_count: usize = identity_col_count + metric_col_count;
const mid_metric_col: usize = metric_col_count / 2; // 346
const last_metric_col: usize = metric_col_count - 1; // 692

const default_rows: usize = 4500; // 2048 * 2 + 404
const default_runs: usize = 3;
const default_threads: usize = 1;

const short_jp = "東京"; // 6 UTF-8 bytes (<= 12)
const short_jp_alt = "大阪"; // 6 UTF-8 bytes (<= 12)
const long_jp = "日本語ベンチマーク検証・ワイドテーブル一括書込"; // > 12 UTF-8 bytes
const long_jp_alt = "東京都渋谷区ベンチマーク用合成データ・長文テスト文字列"; // > 12 UTF-8 bytes
const long_jp_code = "日本語エンティティ検証コード"; // > 12 UTF-8 bytes
const short_ascii_note = "note_ok"; // 7 bytes (<= 12)
const exact_12_ascii = "0123456789ab"; // 12 bytes (inline boundary)
const exact_13_ascii = "0123456789abc"; // 13 bytes (heap boundary)
const long_ascii = "synthetic-wide-table-benchmark-long-ascii-payload-value-0123456789"; // 66 bytes (> 12)

const Mode = enum {
    driver,
    chunk,
    row,
};

const Options = struct {
    mode: Mode = .driver,
    rows: usize = default_rows,
    runs: usize = default_runs,
    threads: usize = default_threads,
};

const ProcMem = struct {
    vm_rss_kib: u64 = 0,
    vm_hwm_kib: u64 = 0,
};

const Hasher = struct {
    state: u64 = 0xcbf29ce484222325,

    fn updateBytes(self: *Hasher, bytes: []const u8) void {
        for (bytes) |b| {
            self.state ^= b;
            self.state *%= 0x100000001b3;
        }
    }

    fn updateU64(self: *Hasher, value: u64) void {
        const bytes: [8]u8 = @bitCast(value);
        self.updateBytes(&bytes);
    }

    fn updateOptString(self: *Hasher, maybe_bytes: ?[]const u8) void {
        if (maybe_bytes) |bytes| {
            self.updateU64(1);
            self.updateU64(bytes.len);
            self.updateBytes(bytes);
        } else {
            self.updateU64(0);
        }
    }

    fn updateOptBool(self: *Hasher, maybe_val: ?bool) void {
        if (maybe_val) |val| {
            self.updateU64(if (val) 2 else 1);
        } else {
            self.updateU64(0);
        }
    }

    fn updateOptF64(self: *Hasher, maybe_val: ?f64) void {
        if (maybe_val) |val| {
            self.updateU64(1);
            self.updateU64(@bitCast(val));
        } else {
            self.updateU64(0);
        }
    }
};

const VerificationSummary = struct {
    rows: i64 = 0,
    nn_entity: i64 = 0,
    nn_short: i64 = 0,
    nn_detail: i64 = 0,
    nn_active: i64 = 0,
    nn_m000: i64 = 0,
    nn_m346: i64 = 0,
    nn_m692: i64 = 0,
    sum_m000_bits: u64 = 0,
    sum_m346_bits: u64 = 0,
    sum_m692_bits: u64 = 0,
    empty_detail: i64 = 0,
    short_jp: i64 = 0,
    long_jp: i64 = 0,
    long_str: i64 = 0,
    checksum: u64 = 0,

    fn eql(a: VerificationSummary, b: VerificationSummary) bool {
        return std.meta.eql(a, b);
    }
};

const RunSample = struct {
    mode: Mode,
    elapsed_ns: u64,
    rss_before_kib: u64,
    rss_after_kib: u64,
    vm_hwm_kib: u64,
    verify: VerificationSummary,
};

const Dataset = struct {
    rows: usize,
    row_ids: []i64,
    entity_codes: []?[]const u8,
    short_tags: []?[]const u8,
    detail_texts: []?[]const u8,
    is_active: []?bool,
    /// Row-major storage (`row * metric_col_count + col`) for all 693 runtime DOUBLE columns.
    metric_values: []f64,
    metric_valid: []bool,
    str_arena: std.heap.ArenaAllocator,

    fn init(gpa: std.mem.Allocator, rows: usize) !Dataset {
        var str_arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer str_arena.deinit();
        const arena = str_arena.allocator();

        const row_ids = try gpa.alloc(i64, rows);
        errdefer gpa.free(row_ids);
        const entity_codes = try gpa.alloc(?[]const u8, rows);
        errdefer gpa.free(entity_codes);
        const short_tags = try gpa.alloc(?[]const u8, rows);
        errdefer gpa.free(short_tags);
        const detail_texts = try gpa.alloc(?[]const u8, rows);
        errdefer gpa.free(detail_texts);
        const is_active = try gpa.alloc(?bool, rows);
        errdefer gpa.free(is_active);

        const total_metrics = try std.math.mul(usize, rows, metric_col_count);
        const metric_values = try gpa.alloc(f64, total_metrics);
        errdefer gpa.free(metric_values);
        const metric_valid = try gpa.alloc(bool, total_metrics);
        errdefer gpa.free(metric_valid);

        for (0..rows) |r| {
            row_ids[r] = @intCast(r + 1);

            entity_codes[r] = switch (r % 10) {
                0 => null,
                1 => "",
                2, 5 => try arena.print("ENT-{d:0>4}", .{r % 10000}),
                3, 6 => try arena.print("ENTITY-WIDE-TABLE-{d:0>6}", .{r}),
                4, 8 => short_jp,
                7 => short_jp_alt,
                else => long_jp_code,
            };

            short_tags[r] = switch ((r + 3) % 10) {
                0 => null,
                1 => "",
                2, 5 => "ok",
                3, 6 => "tag_a",
                4, 8 => short_jp,
                7 => short_jp_alt,
                else => "k12",
            };

            detail_texts[r] = switch ((r + 7) % 10) {
                0 => null,
                1 => "",
                2 => short_ascii_note,
                3 => exact_12_ascii,
                4 => exact_13_ascii,
                5, 8 => long_ascii,
                6 => short_jp,
                7 => long_jp,
                else => long_jp_alt,
            };

            is_active[r] = if ((r + 5) % 10 == 0) null else (r & 1) == 0;

            const base = r * metric_col_count;
            for (0..metric_col_count) |c| {
                const valid = ((r *% 31 +% c *% 17) % 10) != 0;
                metric_valid[base + c] = valid;
                if (valid) {
                    // Exact multiples of 0.125 keep SUM() exact in IEEE-754 f64 regardless of order.
                    const raw_i: i64 = @intCast((r *% 131 +% c *% 977) % 10000);
                    metric_values[base + c] = @as(f64, @floatFromInt(raw_i - 5000)) * 0.125;
                } else {
                    metric_values[base + c] = 0.0;
                }
            }
        }

        return .{
            .rows = rows,
            .row_ids = row_ids,
            .entity_codes = entity_codes,
            .short_tags = short_tags,
            .detail_texts = detail_texts,
            .is_active = is_active,
            .metric_values = metric_values,
            .metric_valid = metric_valid,
            .str_arena = str_arena,
        };
    }

    fn deinit(self: *Dataset, gpa: std.mem.Allocator) void {
        gpa.free(self.metric_valid);
        gpa.free(self.metric_values);
        gpa.free(self.is_active);
        gpa.free(self.detail_texts);
        gpa.free(self.short_tags);
        gpa.free(self.entity_codes);
        gpa.free(self.row_ids);
        self.str_arena.deinit();
    }

    fn expectedSummary(self: *const Dataset) VerificationSummary {
        var s: VerificationSummary = .{ .rows = @intCast(self.rows) };
        var sum_m000: f64 = 0.0;
        var sum_m346: f64 = 0.0;
        var sum_m692: f64 = 0.0;
        var hasher: Hasher = .{};

        for (0..self.rows) |r| {
            const base = r * metric_col_count;
            if (self.entity_codes[r] != null) s.nn_entity += 1;
            if (self.short_tags[r] != null) s.nn_short += 1;
            if (self.detail_texts[r]) |dt| {
                s.nn_detail += 1;
                if (dt.len == 0) s.empty_detail += 1;
                if (std.mem.eql(u8, dt, short_jp)) s.short_jp += 1;
                if (std.mem.eql(u8, dt, long_jp)) s.long_jp += 1;
                if (dt.len > 12) s.long_str += 1;
            }
            if (self.is_active[r] != null) s.nn_active += 1;

            const m0: ?f64 = if (self.metric_valid[base + 0]) self.metric_values[base + 0] else null;
            const m_mid: ?f64 = if (self.metric_valid[base + mid_metric_col]) self.metric_values[base + mid_metric_col] else null;
            const m_last: ?f64 = if (self.metric_valid[base + last_metric_col]) self.metric_values[base + last_metric_col] else null;

            if (m0) |v| {
                s.nn_m000 += 1;
                sum_m000 += v;
            }
            if (m_mid) |v| {
                s.nn_m346 += 1;
                sum_m346 += v;
            }
            if (m_last) |v| {
                s.nn_m692 += 1;
                sum_m692 += v;
            }

            hasher.updateU64(@bitCast(self.row_ids[r]));
            hasher.updateOptString(self.entity_codes[r]);
            hasher.updateOptString(self.short_tags[r]);
            hasher.updateOptString(self.detail_texts[r]);
            hasher.updateOptBool(self.is_active[r]);
            hasher.updateOptF64(m0);
            hasher.updateOptF64(m_mid);
            hasher.updateOptF64(m_last);
        }

        s.sum_m000_bits = @bitCast(sum_m000);
        s.sum_m346_bits = @bitCast(sum_m346);
        s.sum_m692_bits = @bitCast(sum_m692);
        s.checksum = hasher.state;
        return s;
    }
};

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const io = init.io;

    const args = try init.minimal.args.toSlice(arena);
    const opts = parseArgs(args) catch |err| {
        if (err == error.HelpRequested) {
            try writeUsage(io);
            return 0;
        }
        var err_buf: [512]u8 = undefined;
        var err_w = Io.File.stderr().writerStreaming(io, &err_buf);
        try err_w.interface.print("error: invalid arguments ({t})\n", .{err});
        try err_w.interface.flush();
        try writeUsage(io);
        return 1;
    };

    var out_buf: [4096]u8 = undefined;
    var out = Io.File.stdout().writerStreaming(io, &out_buf);
    const w = &out.interface;

    switch (opts.mode) {
        .driver => {
            const ok = try runDriver(gpa, arena, io, opts, w);
            try w.flush();
            return if (ok) 0 else 1;
        },
        .chunk, .row => {
            const ok = try runWorker(gpa, io, opts, w);
            try w.flush();
            return if (ok) 0 else 1;
        },
    }
}

fn writeUsage(io: Io) !void {
    var buf: [1024]u8 = undefined;
    var out = Io.File.stdout().writerStreaming(io, &buf);
    const w = &out.interface;
    try w.print(
        \\Usage: bulk_vs_row [options]
        \\  --mode=driver|chunk|row   Execution mode (default: driver)
        \\  --rows=N                  Number of synthetic rows (default: {d})
        \\  --runs=N                  Isolated child runs per mode in driver (default: {d})
        \\  --threads=N               DuckDB threads setting (default: {d})
        \\  --help, -h                Show this help
        \\
    , .{ default_rows, default_runs, default_threads });
    try w.flush();
}

fn parseArgs(args: []const [:0]const u8) !Options {
    var opts: Options = .{};
    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            return error.HelpRequested;
        } else if (std.mem.startsWith(u8, arg, "--mode=")) {
            const val = arg["--mode=".len..];
            if (std.mem.eql(u8, val, "driver")) {
                opts.mode = .driver;
            } else if (std.mem.eql(u8, val, "chunk")) {
                opts.mode = .chunk;
            } else if (std.mem.eql(u8, val, "row")) {
                opts.mode = .row;
            } else {
                return error.InvalidMode;
            }
        } else if (std.mem.startsWith(u8, arg, "--rows=")) {
            opts.rows = try std.fmt.parseInt(usize, arg["--rows=".len..], 10);
            if (opts.rows == 0) return error.InvalidRows;
        } else if (std.mem.startsWith(u8, arg, "--runs=")) {
            opts.runs = try std.fmt.parseInt(usize, arg["--runs=".len..], 10);
            if (opts.runs == 0) return error.InvalidRuns;
        } else if (std.mem.startsWith(u8, arg, "--threads=")) {
            opts.threads = try std.fmt.parseInt(usize, arg["--threads=".len..], 10);
            if (opts.threads == 0) return error.InvalidThreads;
        } else {
            return error.UnknownOption;
        }
    }
    return opts;
}

fn readProcMem(io: Io) !ProcMem {
    const file = try Io.Dir.openFileAbsolute(io, "/proc/self/status", .{});
    defer file.close(io);

    var buf: [4096]u8 = undefined;
    var reader = file.readerStreaming(io, &buf);
    var mem: ProcMem = .{};
    while (try reader.interface.takeDelimiter('\n')) |line| {
        if (std.mem.startsWith(u8, line, "VmRSS:")) {
            mem.vm_rss_kib = try parseStatusKiB(line["VmRSS:".len..]);
        } else if (std.mem.startsWith(u8, line, "VmHWM:")) {
            mem.vm_hwm_kib = try parseStatusKiB(line["VmHWM:".len..]);
        }
    }
    return mem;
}

fn parseStatusKiB(raw: []const u8) !u64 {
    const trimmed = std.mem.trim(u8, raw, " \t\r");
    var it = std.mem.tokenizeAny(u8, trimmed, " \t");
    const num = it.next() orelse return error.InvalidProcStatus;
    return std.fmt.parseInt(u64, num, 10);
}

fn buildCreateTableSql(gpa: std.mem.Allocator) ![:0]u8 {
    var aw: Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    const w = &aw.writer;
    try w.writeAll(
        "CREATE TABLE wide_bench (" ++
            "row_id BIGINT, " ++
            "entity_code VARCHAR, " ++
            "short_tag VARCHAR, " ++
            "detail_text VARCHAR, " ++
            "is_active BOOLEAN",
    );
    for (0..metric_col_count) |c| {
        try w.print(", m_{d:0>3} DOUBLE", .{c});
    }
    try w.writeAll(")");
    return gpa.dupeSentinel(u8, aw.written(), 0);
}

fn logDiagError(label: []const u8, err: anyerror, diag: *const duckdb.ErrorDetail) void {
    if (diag.hasError()) {
        std.debug.print("{s}: {t} ({t}): {s}\n", .{ label, err, diag.error_type, diag.slice() });
    } else {
        std.debug.print("{s}: {t}\n", .{ label, err });
    }
}

fn writeChunkMode(
    gpa: std.mem.Allocator,
    conn: *duckdb.Connection,
    dataset: *const Dataset,
    diag: *duckdb.ErrorDetail,
) !void {
    var app = try conn.tableAppender("wide_bench", diag);
    defer app.deinit();

    var chunk = try app.createDataChunk(gpa);
    defer chunk.deinit();

    if (chunk.columnCount() != total_col_count) return error.ColumnCountMismatch;

    const metric_vecs = try gpa.alloc(duckdb.Vector, metric_col_count);
    defer gpa.free(metric_vecs);
    const metric_dsts = try gpa.alloc([]f64, metric_col_count);
    defer gpa.free(metric_dsts);
    const metric_masks = try gpa.alloc(?duckdb.ValidityMask, metric_col_count);
    defer gpa.free(metric_masks);

    const cap = chunk.capacity();
    var offset: usize = 0;
    while (offset < dataset.rows) {
        const batch_len = @min(cap, dataset.rows - offset);

        // Identity col 0: row_id (BIGINT, non-null)
        {
            const v_id = try chunk.vector(0);
            const dst = try v_id.sliceMut(i64, batch_len);
            @memcpy(dst, dataset.row_ids[offset .. offset + batch_len]);
        }
        // Identity cols 1..3: VARCHAR with NULLs, empty, short/long ASCII & Japanese UTF-8
        {
            const v_entity = try chunk.vector(1);
            try v_entity.writeOptionalStrings(dataset.entity_codes[offset .. offset + batch_len]);
        }
        {
            const v_short = try chunk.vector(2);
            try v_short.writeOptionalStrings(dataset.short_tags[offset .. offset + batch_len]);
        }
        {
            const v_detail = try chunk.vector(3);
            try v_detail.writeOptionalStrings(dataset.detail_texts[offset .. offset + batch_len]);
        }
        // Identity col 4: is_active (BOOLEAN with lazy ValidityMask)
        {
            const v_active = try chunk.vector(4);
            const dst = try v_active.sliceMut(bool, batch_len);
            var mask: ?duckdb.ValidityMask = null;
            for (0..batch_len) |r| {
                if (dataset.is_active[offset + r]) |val| {
                    dst[r] = val;
                } else {
                    dst[r] = false;
                    if (mask == null) mask = v_active.ensureValidity();
                    mask.?.setNull(r);
                }
            }
        }
        // 693 runtime DOUBLE columns: fetch fresh per-chunk handles, then fill row-outer
        // so dataset.metric_values/metric_valid are read sequentially like writeRowMode.
        for (0..metric_col_count) |c| {
            metric_vecs[c] = try chunk.vector(identity_col_count + c);
            metric_dsts[c] = try metric_vecs[c].sliceMut(f64, batch_len);
            metric_masks[c] = null;
        }
        for (0..batch_len) |r| {
            const base = (offset + r) * metric_col_count;
            for (0..metric_col_count) |c| {
                if (dataset.metric_valid[base + c]) {
                    metric_dsts[c][r] = dataset.metric_values[base + c];
                } else {
                    metric_dsts[c][r] = 0.0;
                    if (metric_masks[c] == null) {
                        metric_masks[c] = metric_vecs[c].ensureValidity();
                    }
                    metric_masks[c].?.setNull(r);
                }
            }
        }

        try chunk.setSize(batch_len);
        try app.appendChunk(&chunk, diag);
        chunk.reset();
        offset += batch_len;
    }

    try app.close(diag);
}

fn writeRowMode(
    conn: *duckdb.Connection,
    dataset: *const Dataset,
    diag: *duckdb.ErrorDetail,
) !void {
    var app = try conn.tableAppender("wide_bench", diag);
    defer app.deinit();

    for (0..dataset.rows) |r| {
        try app.beginRow(diag);
        try app.appendInt64(dataset.row_ids[r], diag);

        if (dataset.entity_codes[r]) |s| {
            try app.appendString(s, diag);
        } else {
            try app.appendNull(diag);
        }
        if (dataset.short_tags[r]) |s| {
            try app.appendString(s, diag);
        } else {
            try app.appendNull(diag);
        }
        if (dataset.detail_texts[r]) |s| {
            try app.appendString(s, diag);
        } else {
            try app.appendNull(diag);
        }
        if (dataset.is_active[r]) |b| {
            try app.appendBool(b, diag);
        } else {
            try app.appendNull(diag);
        }

        const base = r * metric_col_count;
        for (0..metric_col_count) |c| {
            if (dataset.metric_valid[base + c]) {
                try app.appendFloat64(dataset.metric_values[base + c], diag);
            } else {
                try app.appendNull(diag);
            }
        }

        try app.endRow(diag);
    }

    try app.close(diag);
}

fn verifyTable(
    conn: *duckdb.Connection,
    diag: *duckdb.ErrorDetail,
) !VerificationSummary {
    var s: VerificationSummary = .{};

    // Aggregate counts, numeric sums, and UTF-8 / long-string checks in SQL.
    {
        const sql: [:0]const u8 =
            "SELECT " ++
            "COUNT(*)::BIGINT, " ++
            "COUNT(entity_code)::BIGINT, " ++
            "COUNT(short_tag)::BIGINT, " ++
            "COUNT(detail_text)::BIGINT, " ++
            "COUNT(is_active)::BIGINT, " ++
            "COUNT(m_000)::BIGINT, " ++
            "COUNT(m_346)::BIGINT, " ++
            "COUNT(m_692)::BIGINT, " ++
            "SUM(m_000)::DOUBLE, " ++
            "SUM(m_346)::DOUBLE, " ++
            "SUM(m_692)::DOUBLE, " ++
            "COUNT(*) FILTER (WHERE detail_text = '')::BIGINT, " ++
            "COUNT(*) FILTER (WHERE detail_text = '" ++ short_jp ++ "')::BIGINT, " ++
            "COUNT(*) FILTER (WHERE detail_text = '" ++ long_jp ++ "')::BIGINT, " ++
            "COUNT(*) FILTER (WHERE strlen(detail_text) > 12)::BIGINT " ++
            "FROM wide_bench";

        var res = try conn.query(sql, diag);
        defer res.deinit();

        var chunk = (try res.fetchChunk(diag)) orelse return error.MissingAggregateRow;
        defer chunk.deinit();
        if (chunk.size() != 1) return error.UnexpectedAggregateRows;

        s.rows = (try (try chunk.vector(0)).getScalar(i64, 0)).?;
        s.nn_entity = (try (try chunk.vector(1)).getScalar(i64, 0)).?;
        s.nn_short = (try (try chunk.vector(2)).getScalar(i64, 0)).?;
        s.nn_detail = (try (try chunk.vector(3)).getScalar(i64, 0)).?;
        s.nn_active = (try (try chunk.vector(4)).getScalar(i64, 0)).?;
        s.nn_m000 = (try (try chunk.vector(5)).getScalar(i64, 0)).?;
        s.nn_m346 = (try (try chunk.vector(6)).getScalar(i64, 0)).?;
        s.nn_m692 = (try (try chunk.vector(7)).getScalar(i64, 0)).?;
        s.sum_m000_bits = @bitCast((try (try chunk.vector(8)).getScalar(f64, 0)) orelse 0.0);
        s.sum_m346_bits = @bitCast((try (try chunk.vector(9)).getScalar(f64, 0)) orelse 0.0);
        s.sum_m692_bits = @bitCast((try (try chunk.vector(10)).getScalar(f64, 0)) orelse 0.0);
        s.empty_detail = (try (try chunk.vector(11)).getScalar(i64, 0)).?;
        s.short_jp = (try (try chunk.vector(12)).getScalar(i64, 0)).?;
        s.long_jp = (try (try chunk.vector(13)).getScalar(i64, 0)).?;
        s.long_str = (try (try chunk.vector(14)).getScalar(i64, 0)).?;
    }

    // Order-verified full identity + sampled metric checksum across every stored row.
    {
        const sql: [:0]const u8 =
            "SELECT row_id, entity_code, short_tag, detail_text, is_active, m_000, m_346, m_692 " ++
            "FROM wide_bench ORDER BY row_id";

        var res = try conn.query(sql, diag);
        defer res.deinit();

        var hasher: Hasher = .{};
        while (try res.fetchChunk(diag)) |chunk_val| {
            var chunk = chunk_val;
            defer chunk.deinit();

            const n = chunk.size();
            const v_id = try chunk.vector(0);
            const v_entity = try chunk.vector(1);
            const v_short = try chunk.vector(2);
            const v_detail = try chunk.vector(3);
            const v_active = try chunk.vector(4);
            const v_m0 = try chunk.vector(5);
            const v_mid = try chunk.vector(6);
            const v_last = try chunk.vector(7);

            for (0..n) |r| {
                const row_id = (try v_id.getScalar(i64, r)) orelse return error.NullRowId;
                hasher.updateU64(@bitCast(row_id));
                hasher.updateOptString(try v_entity.getString(r));
                hasher.updateOptString(try v_short.getString(r));
                hasher.updateOptString(try v_detail.getString(r));
                hasher.updateOptBool(try v_active.getScalar(bool, r));
                hasher.updateOptF64(try v_m0.getScalar(f64, r));
                hasher.updateOptF64(try v_mid.getScalar(f64, r));
                hasher.updateOptF64(try v_last.getScalar(f64, r));
            }
        }
        s.checksum = hasher.state;
    }

    return s;
}

fn runWorker(
    gpa: std.mem.Allocator,
    io: Io,
    opts: Options,
    w: *Io.Writer,
) !bool {
    var dataset = try Dataset.init(gpa, opts.rows);
    defer dataset.deinit(gpa);
    const expected = dataset.expectedSummary();

    const mem_before = try readProcMem(io);

    var diag: duckdb.ErrorDetail = .empty;
    var cfg = try duckdb.Config.init();
    defer cfg.deinit();

    var threads_buf: [32]u8 = undefined;
    const threads_raw = try std.mem.print(&threads_buf, "{d}\x00", .{opts.threads});
    const threads_z: [:0]const u8 = threads_raw[0 .. threads_raw.len - 1 :0];
    cfg.set("threads", threads_z, &diag) catch |err| {
        logDiagError("Config.set(threads)", err, &diag);
        return err;
    };

    var db = duckdb.Database.openInMemory(&cfg, &diag) catch |err| {
        logDiagError("Database.openInMemory", err, &diag);
        return err;
    };
    defer db.deinit();

    var conn = db.connect(&diag) catch |err| {
        logDiagError("Database.connect", err, &diag);
        return err;
    };
    defer conn.deinit();

    const ddl = try buildCreateTableSql(gpa);
    defer gpa.free(ddl);
    _ = conn.exec(ddl, &diag) catch |err| {
        logDiagError("CREATE TABLE wide_bench", err, &diag);
        return err;
    };

    const start = Io.Timestamp.now(io, .awake);
    switch (opts.mode) {
        .chunk => writeChunkMode(gpa, &conn, &dataset, &diag) catch |err| {
            logDiagError("writeChunkMode", err, &diag);
            return err;
        },
        .row => writeRowMode(&conn, &dataset, &diag) catch |err| {
            logDiagError("writeRowMode", err, &diag);
            return err;
        },
        .driver => unreachable,
    }
    const elapsed_i96 = start.untilNow(io, .awake).toNanoseconds();
    const elapsed_ns: u64 = if (elapsed_i96 > 0) @intCast(elapsed_i96) else 0;

    const mem_after = try readProcMem(io);

    const actual = verifyTable(&conn, &diag) catch |err| {
        logDiagError("verifyTable", err, &diag);
        return err;
    };

    if (!expected.eql(actual)) {
        std.debug.print(
            "verification mismatch in mode={t}: expected checksum=0x{x:0>16}, got checksum=0x{x:0>16}\n",
            .{ opts.mode, expected.checksum, actual.checksum },
        );
        return false;
    }

    try w.print(
        "RESULT mode={t} elapsed_ns={d} rss_before_kib={d} rss_after_kib={d} vm_hwm_kib={d} " ++
            "rows={d} nn_entity={d} nn_short={d} nn_detail={d} nn_active={d} " ++
            "nn_m000={d} nn_m346={d} nn_m692={d} " ++
            "sum_m000_bits=0x{x:0>16} sum_m346_bits=0x{x:0>16} sum_m692_bits=0x{x:0>16} " ++
            "empty_detail={d} short_jp={d} long_jp={d} long_str={d} checksum=0x{x:0>16}\n",
        .{
            opts.mode,
            elapsed_ns,
            mem_before.vm_rss_kib,
            mem_after.vm_rss_kib,
            mem_after.vm_hwm_kib,
            actual.rows,
            actual.nn_entity,
            actual.nn_short,
            actual.nn_detail,
            actual.nn_active,
            actual.nn_m000,
            actual.nn_m346,
            actual.nn_m692,
            actual.sum_m000_bits,
            actual.sum_m346_bits,
            actual.sum_m692_bits,
            actual.empty_detail,
            actual.short_jp,
            actual.long_jp,
            actual.long_str,
            actual.checksum,
        },
    );
    return true;
}

fn parseResultLine(stdout: []const u8) !RunSample {
    var it = std.mem.splitScalar(u8, stdout, '\n');
    while (it.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (!std.mem.startsWith(u8, line, "RESULT ")) continue;

        var sample: RunSample = .{
            .mode = .driver,
            .elapsed_ns = 0,
            .rss_before_kib = 0,
            .rss_after_kib = 0,
            .vm_hwm_kib = 0,
            .verify = .{},
        };
        var saw_mode = false;
        var saw_elapsed = false;
        var saw_checksum = false;

        var toks = std.mem.tokenizeScalar(u8, line["RESULT ".len..], ' ');
        while (toks.next()) |tok| {
            const eq = std.mem.findScalar(u8, tok, '=') orelse return error.MalformedResultToken;
            const key = tok[0..eq];
            const val = tok[eq + 1 ..];

            if (std.mem.eql(u8, key, "mode")) {
                if (std.mem.eql(u8, val, "chunk")) {
                    sample.mode = .chunk;
                } else if (std.mem.eql(u8, val, "row")) {
                    sample.mode = .row;
                } else {
                    return error.InvalidResultMode;
                }
                saw_mode = true;
            } else if (std.mem.eql(u8, key, "elapsed_ns")) {
                sample.elapsed_ns = try std.fmt.parseInt(u64, val, 10);
                saw_elapsed = true;
            } else if (std.mem.eql(u8, key, "rss_before_kib")) {
                sample.rss_before_kib = try std.fmt.parseInt(u64, val, 10);
            } else if (std.mem.eql(u8, key, "rss_after_kib")) {
                sample.rss_after_kib = try std.fmt.parseInt(u64, val, 10);
            } else if (std.mem.eql(u8, key, "vm_hwm_kib")) {
                sample.vm_hwm_kib = try std.fmt.parseInt(u64, val, 10);
            } else if (std.mem.eql(u8, key, "rows")) {
                sample.verify.rows = try std.fmt.parseInt(i64, val, 10);
            } else if (std.mem.eql(u8, key, "nn_entity")) {
                sample.verify.nn_entity = try std.fmt.parseInt(i64, val, 10);
            } else if (std.mem.eql(u8, key, "nn_short")) {
                sample.verify.nn_short = try std.fmt.parseInt(i64, val, 10);
            } else if (std.mem.eql(u8, key, "nn_detail")) {
                sample.verify.nn_detail = try std.fmt.parseInt(i64, val, 10);
            } else if (std.mem.eql(u8, key, "nn_active")) {
                sample.verify.nn_active = try std.fmt.parseInt(i64, val, 10);
            } else if (std.mem.eql(u8, key, "nn_m000")) {
                sample.verify.nn_m000 = try std.fmt.parseInt(i64, val, 10);
            } else if (std.mem.eql(u8, key, "nn_m346")) {
                sample.verify.nn_m346 = try std.fmt.parseInt(i64, val, 10);
            } else if (std.mem.eql(u8, key, "nn_m692")) {
                sample.verify.nn_m692 = try std.fmt.parseInt(i64, val, 10);
            } else if (std.mem.eql(u8, key, "sum_m000_bits")) {
                sample.verify.sum_m000_bits = try parseHexU64(val);
            } else if (std.mem.eql(u8, key, "sum_m346_bits")) {
                sample.verify.sum_m346_bits = try parseHexU64(val);
            } else if (std.mem.eql(u8, key, "sum_m692_bits")) {
                sample.verify.sum_m692_bits = try parseHexU64(val);
            } else if (std.mem.eql(u8, key, "empty_detail")) {
                sample.verify.empty_detail = try std.fmt.parseInt(i64, val, 10);
            } else if (std.mem.eql(u8, key, "short_jp")) {
                sample.verify.short_jp = try std.fmt.parseInt(i64, val, 10);
            } else if (std.mem.eql(u8, key, "long_jp")) {
                sample.verify.long_jp = try std.fmt.parseInt(i64, val, 10);
            } else if (std.mem.eql(u8, key, "long_str")) {
                sample.verify.long_str = try std.fmt.parseInt(i64, val, 10);
            } else if (std.mem.eql(u8, key, "checksum")) {
                sample.verify.checksum = try parseHexU64(val);
                saw_checksum = true;
            } else {
                return error.UnknownResultKey;
            }
        }

        if (!saw_mode or !saw_elapsed or !saw_checksum) return error.IncompleteResultLine;
        return sample;
    }
    return error.MissingResultLine;
}

fn parseHexU64(val: []const u8) !u64 {
    if (!std.mem.startsWith(u8, val, "0x")) return error.InvalidHexPrefix;
    return std.fmt.parseInt(u64, val[2..], 16);
}

fn runChild(
    gpa: std.mem.Allocator,
    io: Io,
    exe_path: []const u8,
    mode: Mode,
    rows_arg: []const u8,
    threads_arg: []const u8,
) !RunSample {
    const mode_arg: []const u8 = switch (mode) {
        .chunk => "--mode=chunk",
        .row => "--mode=row",
        .driver => unreachable,
    };

    const result = try std.process.run(gpa, io, .{
        .argv = &.{ exe_path, mode_arg, rows_arg, threads_arg },
        .stdout_limit = .limited(1 << 20),
        .stderr_limit = .limited(1 << 20),
    });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    switch (result.term) {
        .exited => |code| if (code != 0) {
            std.debug.print("child {s} failed with exit code {d}\n{s}\n", .{ mode_arg, code, result.stderr });
            return error.ChildFailed;
        },
        else => {
            std.debug.print("child {s} terminated abnormally: {}\n{s}\n", .{ mode_arg, result.term, result.stderr });
            return error.ChildFailed;
        },
    }

    const sample = try parseResultLine(result.stdout);
    if (sample.mode != mode) return error.ChildModeMismatch;
    return sample;
}

fn sortU64(values: []u64) void {
    for (1..values.len) |i| {
        const key = values[i];
        var j = i;
        while (j > 0 and values[j - 1] > key) : (j -= 1) {
            values[j] = values[j - 1];
        }
        values[j] = key;
    }
}

const ModeStats = struct {
    min_ns: u64,
    median_ns: u64,
    max_ns: u64,
    median_rss_before_kib: u64,
    median_rss_after_kib: u64,
    median_vm_hwm_kib: u64,
    max_vm_hwm_kib: u64,
};

fn computeStats(gpa: std.mem.Allocator, samples: []const RunSample) !ModeStats {
    const n = samples.len;
    const elapsed = try gpa.alloc(u64, n);
    defer gpa.free(elapsed);
    const rss_before = try gpa.alloc(u64, n);
    defer gpa.free(rss_before);
    const rss_after = try gpa.alloc(u64, n);
    defer gpa.free(rss_after);
    const hwm = try gpa.alloc(u64, n);
    defer gpa.free(hwm);

    for (samples, 0..) |s, i| {
        elapsed[i] = s.elapsed_ns;
        rss_before[i] = s.rss_before_kib;
        rss_after[i] = s.rss_after_kib;
        hwm[i] = s.vm_hwm_kib;
    }

    sortU64(elapsed);
    sortU64(rss_before);
    sortU64(rss_after);
    sortU64(hwm);

    const mid = n / 2;
    return .{
        .min_ns = elapsed[0],
        .median_ns = elapsed[mid],
        .max_ns = elapsed[n - 1],
        .median_rss_before_kib = rss_before[mid],
        .median_rss_after_kib = rss_after[mid],
        .median_vm_hwm_kib = hwm[mid],
        .max_vm_hwm_kib = hwm[n - 1],
    };
}

fn nsToMs(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1_000_000.0;
}

fn kibToMib(kib: u64) f64 {
    return @as(f64, @floatFromInt(kib)) / 1024.0;
}

fn runDriver(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: Io,
    opts: Options,
    w: *Io.Writer,
) !bool {
    const exe_path = try std.process.executablePathAlloc(io, arena);
    const rows_arg = try arena.print("--rows={d}", .{opts.rows});
    const threads_arg = try arena.print("--threads={d}", .{opts.threads});

    const chunk_samples = try gpa.alloc(RunSample, opts.runs);
    defer gpa.free(chunk_samples);
    const row_samples = try gpa.alloc(RunSample, opts.runs);
    defer gpa.free(row_samples);

    // Alternate isolated child processes to reduce ordering/thermal drift.
    for (0..opts.runs) |i| {
        chunk_samples[i] = try runChild(gpa, io, exe_path, .chunk, rows_arg, threads_arg);
        row_samples[i] = try runChild(gpa, io, exe_path, .row, rows_arg, threads_arg);
    }

    const baseline = chunk_samples[0].verify;
    var parity_ok = true;
    for (chunk_samples, 0..) |s, i| {
        if (!baseline.eql(s.verify)) {
            std.debug.print("parity mismatch: chunk run {d} differs from baseline\n", .{i + 1});
            parity_ok = false;
        }
    }
    for (row_samples, 0..) |s, i| {
        if (!baseline.eql(s.verify)) {
            std.debug.print("parity mismatch: row run {d} differs from baseline\n", .{i + 1});
            parity_ok = false;
        }
    }
    if (!parity_ok) return false;

    const chunk_stats = try computeStats(gpa, chunk_samples);
    const row_stats = try computeStats(gpa, row_samples);

    const total_cells: u64 = @as(u64, @intCast(opts.rows)) * @as(u64, @intCast(total_col_count));
    const chunk_s = @as(f64, @floatFromInt(chunk_stats.median_ns)) / 1_000_000_000.0;
    const row_s = @as(f64, @floatFromInt(row_stats.median_ns)) / 1_000_000_000.0;
    const chunk_rows_per_s = if (chunk_s > 0) @as(f64, @floatFromInt(opts.rows)) / chunk_s else 0.0;
    const row_rows_per_s = if (row_s > 0) @as(f64, @floatFromInt(opts.rows)) / row_s else 0.0;
    const chunk_cells_per_s = if (chunk_s > 0) @as(f64, @floatFromInt(total_cells)) / chunk_s else 0.0;
    const row_cells_per_s = if (row_s > 0) @as(f64, @floatFromInt(total_cells)) / row_s else 0.0;
    const speedup = if (chunk_stats.median_ns > 0)
        @as(f64, @floatFromInt(row_stats.median_ns)) / @as(f64, @floatFromInt(chunk_stats.median_ns))
    else
        0.0;

    const chunk_delta_kib: i64 = @as(i64, @intCast(chunk_stats.median_rss_after_kib)) -
        @as(i64, @intCast(chunk_stats.median_rss_before_kib));
    const row_delta_kib: i64 = @as(i64, @intCast(row_stats.median_rss_after_kib)) -
        @as(i64, @intCast(row_stats.median_rss_before_kib));

    const sum_m000: f64 = @bitCast(baseline.sum_m000_bits);
    const sum_m346: f64 = @bitCast(baseline.sum_m346_bits);
    const sum_m692: f64 = @bitCast(baseline.sum_m692_bits);

    try w.print(
        \\duckdb-zig bulk_vs_row benchmark
        \\  Build mode : {s}
        \\  DuckDB     : {s}
        \\  Shape      : {d} rows x {d} cols ({d} identity + {d} runtime DOUBLE) = {d} cells
        \\  Threads    : {d}
        \\  Runs       : {d} isolated child processes per mode
        \\
    , .{
        @tagName(builtin.mode),
        duckdb.libraryVersion(),
        opts.rows,
        total_col_count,
        identity_col_count,
        metric_col_count,
        total_cells,
        opts.threads,
        opts.runs,
    });
    try w.print(
        \\
        \\Throughput (timer: Appender create -> write all rows -> close):
        \\  chunk      : median {d:.2} ms (min {d:.2}, max {d:.2}) | {d:.0} rows/s | {d:.0} cells/s
        \\  row        : median {d:.2} ms (min {d:.2}, max {d:.2}) | {d:.0} rows/s | {d:.0} cells/s
        \\  speedup    : {d:.2}x (row / chunk median)
        \\
    , .{
        nsToMs(chunk_stats.median_ns),
        nsToMs(chunk_stats.min_ns),
        nsToMs(chunk_stats.max_ns),
        chunk_rows_per_s,
        chunk_cells_per_s,
        nsToMs(row_stats.median_ns),
        nsToMs(row_stats.min_ns),
        nsToMs(row_stats.max_ns),
        row_rows_per_s,
        row_cells_per_s,
        speedup,
    });
    const chunk_delta_sign: []const u8 = if (chunk_delta_kib >= 0) "+" else "";
    const row_delta_sign: []const u8 = if (row_delta_kib >= 0) "+" else "";
    try w.print(
        \\
        \\Memory (median across runs; isolated process peak VmHWM):
        \\  chunk      : VmRSS {d} KiB ({d:.2} MiB) -> {d} KiB ({d:.2} MiB), delta {s}{d} KiB ({s}{d:.2} MiB) | VmHWM {d} KiB ({d:.2} MiB, max {d} KiB)
        \\  row        : VmRSS {d} KiB ({d:.2} MiB) -> {d} KiB ({d:.2} MiB), delta {s}{d} KiB ({s}{d:.2} MiB) | VmHWM {d} KiB ({d:.2} MiB, max {d} KiB)
        \\
    , .{
        chunk_stats.median_rss_before_kib,
        kibToMib(chunk_stats.median_rss_before_kib),
        chunk_stats.median_rss_after_kib,
        kibToMib(chunk_stats.median_rss_after_kib),
        chunk_delta_sign,
        chunk_delta_kib,
        chunk_delta_sign,
        @as(f64, @floatFromInt(chunk_delta_kib)) / 1024.0,
        chunk_stats.median_vm_hwm_kib,
        kibToMib(chunk_stats.median_vm_hwm_kib),
        chunk_stats.max_vm_hwm_kib,
        row_stats.median_rss_before_kib,
        kibToMib(row_stats.median_rss_before_kib),
        row_stats.median_rss_after_kib,
        kibToMib(row_stats.median_rss_after_kib),
        row_delta_sign,
        row_delta_kib,
        row_delta_sign,
        @as(f64, @floatFromInt(row_delta_kib)) / 1024.0,
        row_stats.median_vm_hwm_kib,
        kibToMib(row_stats.median_vm_hwm_kib),
        row_stats.max_vm_hwm_kib,
    });
    try w.print(
        \\
        \\Verification parity: PASS (all {d} chunk + {d} row runs matched identically)
        \\  rows={d} nn_entity={d} nn_short={d} nn_detail={d} nn_active={d}
        \\  nn_m000={d} nn_m346={d} nn_m692={d}
        \\  sum_m000={d:.3} sum_m346={d:.3} sum_m692={d:.3}
        \\  empty_detail={d} short_jp={d} long_jp={d} long_str={d}
        \\  checksum=0x{x:0>16}
        \\
    , .{
        opts.runs,
        opts.runs,
        baseline.rows,
        baseline.nn_entity,
        baseline.nn_short,
        baseline.nn_detail,
        baseline.nn_active,
        baseline.nn_m000,
        baseline.nn_m346,
        baseline.nn_m692,
        sum_m000,
        sum_m346,
        sum_m692,
        baseline.empty_detail,
        baseline.short_jp,
        baseline.long_jp,
        baseline.long_str,
        baseline.checksum,
    });
    return true;
}
