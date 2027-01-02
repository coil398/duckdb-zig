const std = @import("std");
const builtin = @import("builtin");
const duckdb = @import("duckdb");
const dataset_mod = @import("dataset.zig");
const protocol = @import("protocol.zig");

const Io = std.Io;
const Dataset = dataset_mod.Dataset;
const Hasher = dataset_mod.Hasher;
const VerificationSummary = dataset_mod.VerificationSummary;
const Mode = protocol.Mode;
const WorkerResult = protocol.WorkerResult;

const default_rows: usize = 4500; // 2048 * 2 + 404
const default_runs: usize = 3;
const default_threads: usize = 1;

const Options = struct {
    mode: Mode = .driver,
    rows: usize = default_rows,
    runs: usize = default_runs,
    threads: usize = default_threads,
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
    const metric_col_count = dataset_mod.metric_col_count;
    const identity_col_count = dataset_mod.identity_col_count;

    var app = try conn.tableAppender("wide_bench", diag);
    defer app.deinit();

    var chunk = try app.createDataChunk(gpa);
    defer chunk.deinit();

    if (chunk.columnCount() != dataset_mod.total_col_count) return error.ColumnCountMismatch;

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
    const metric_col_count = dataset_mod.metric_col_count;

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
            "COUNT(*) FILTER (WHERE detail_text = '" ++ dataset_mod.short_jp ++ "')::BIGINT, " ++
            "COUNT(*) FILTER (WHERE detail_text = '" ++ dataset_mod.long_jp ++ "')::BIGINT, " ++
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

    const mem_before = try protocol.readProcSelfMemory(io);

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

    const ddl = try dataset_mod.buildCreateSql(gpa);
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

    const mem_after = try protocol.readProcSelfMemory(io);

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

    try protocol.writeResultLine(w, .{
        .mode = opts.mode,
        .elapsed_ns = elapsed_ns,
        .rss_before_kib = mem_before.vm_rss_kib,
        .rss_after_kib = mem_after.vm_rss_kib,
        .vm_hwm_kib = mem_after.vm_hwm_kib,
        .verify = actual,
    });
    return true;
}

fn runChild(
    gpa: std.mem.Allocator,
    io: Io,
    exe_path: []const u8,
    mode: Mode,
    rows_arg: []const u8,
    threads_arg: []const u8,
) !WorkerResult {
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

    const sample = try protocol.parseResultLine(result.stdout);
    if (sample.mode != mode) return error.ChildModeMismatch;
    return sample;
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

fn computeStats(gpa: std.mem.Allocator, samples: []const WorkerResult) !ModeStats {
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

    std.mem.sort(u64, elapsed, {}, std.sort.asc(u64));
    std.mem.sort(u64, rss_before, {}, std.sort.asc(u64));
    std.mem.sort(u64, rss_after, {}, std.sort.asc(u64));
    std.mem.sort(u64, hwm, {}, std.sort.asc(u64));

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

    const chunk_samples = try gpa.alloc(WorkerResult, opts.runs);
    defer gpa.free(chunk_samples);
    const row_samples = try gpa.alloc(WorkerResult, opts.runs);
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

    const total_cells: u64 = @as(u64, @intCast(opts.rows)) * @as(u64, @intCast(dataset_mod.total_col_count));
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
        dataset_mod.total_col_count,
        dataset_mod.identity_col_count,
        dataset_mod.metric_col_count,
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
