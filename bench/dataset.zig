const std = @import("std");
const Io = std.Io;

pub const identity_col_count: usize = 5;
pub const metric_col_count: usize = 693;
pub const total_col_count: usize = identity_col_count + metric_col_count;
pub const mid_metric_col: usize = metric_col_count / 2; // 346
pub const last_metric_col: usize = metric_col_count - 1; // 692

pub const short_jp = "東京"; // 6 UTF-8 bytes (<= 12)
pub const short_jp_alt = "大阪"; // 6 UTF-8 bytes (<= 12)
pub const long_jp = "日本語ベンチマーク検証・ワイドテーブル一括書込"; // > 12 UTF-8 bytes
pub const long_jp_alt = "東京都渋谷区ベンチマーク用合成データ・長文テスト文字列"; // > 12 UTF-8 bytes
pub const long_jp_code = "日本語エンティティ検証コード"; // > 12 UTF-8 bytes
pub const short_ascii_note = "note_ok"; // 7 bytes (<= 12)
pub const exact_12_ascii = "0123456789ab"; // 12 bytes (inline boundary)
pub const exact_13_ascii = "0123456789abc"; // 13 bytes (heap boundary)
pub const long_ascii = "synthetic-wide-table-benchmark-long-ascii-payload-value-0123456789"; // 66 bytes (> 12)

/// Streaming FNV-1a 64-bit hasher for deterministic verification checksums.
pub const Hasher = struct {
    state: u64 = 0xcbf29ce484222325,

    pub fn updateBytes(self: *Hasher, bytes: []const u8) void {
        for (bytes) |b| {
            self.state ^= b;
            self.state *%= 0x100000001b3;
        }
    }

    pub fn updateU64(self: *Hasher, value: u64) void {
        const bytes: [8]u8 = @bitCast(value);
        self.updateBytes(&bytes);
    }

    pub fn updateOptString(self: *Hasher, maybe_bytes: ?[]const u8) void {
        if (maybe_bytes) |bytes| {
            self.updateU64(1);
            self.updateU64(bytes.len);
            self.updateBytes(bytes);
        } else {
            self.updateU64(0);
        }
    }

    pub fn updateOptBool(self: *Hasher, maybe_val: ?bool) void {
        if (maybe_val) |val| {
            self.updateU64(if (val) 2 else 1);
        } else {
            self.updateU64(0);
        }
    }

    pub fn updateOptF64(self: *Hasher, maybe_val: ?f64) void {
        if (maybe_val) |val| {
            self.updateU64(1);
            self.updateU64(@bitCast(val));
        } else {
            self.updateU64(0);
        }
    }
};

pub const VerificationSummary = struct {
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

    pub fn eql(a: VerificationSummary, b: VerificationSummary) bool {
        return std.meta.eql(a, b);
    }
};

pub const Dataset = struct {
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

    pub fn init(gpa: std.mem.Allocator, rows: usize) !Dataset {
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

    pub fn deinit(self: *Dataset, gpa: std.mem.Allocator) void {
        gpa.free(self.metric_valid);
        gpa.free(self.metric_values);
        gpa.free(self.is_active);
        gpa.free(self.detail_texts);
        gpa.free(self.short_tags);
        gpa.free(self.entity_codes);
        gpa.free(self.row_ids);
        self.str_arena.deinit();
    }

    pub fn expectedSummary(self: *const Dataset) VerificationSummary {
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

pub fn buildCreateSql(gpa: std.mem.Allocator) ![:0]u8 {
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
