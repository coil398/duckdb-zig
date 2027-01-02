const std = @import("std");
const c_internal = @import("c.zig");

/// Direct bit-level wrapper over a DuckDB vector's validity mask (`u64` words).
/// Bit `row & 63` in `words[row >> 6]` is `1` when valid and `0` when NULL.
/// Borrowed from the parent `DataChunk` and invalidated on `reset()` or `deinit()`.
pub const ValidityMask = struct {
    words: [*]u64,

    pub inline fn isValid(self: ValidityMask, row: usize) bool {
        return (self.words[row >> 6] & (@as(u64, 1) << @as(u6, @intCast(row & 63)))) != 0;
    }

    pub inline fn setValid(self: ValidityMask, row: usize) void {
        self.words[row >> 6] |= @as(u64, 1) << @as(u6, @intCast(row & 63));
    }

    pub inline fn setNull(self: ValidityMask, row: usize) void {
        self.words[row >> 6] &= ~(@as(u64, 1) << @as(u6, @intCast(row & 63)));
    }

    pub inline fn set(self: ValidityMask, row: usize, valid: bool) void {
        if (valid) {
            self.setValid(row);
        } else {
            self.setNull(row);
        }
    }

    pub fn setAllValid(self: ValidityMask, row_count: usize) void {
        if (row_count == 0) return;
        const full_words = row_count >> 6;
        @memset(self.words[0..full_words], std.math.maxInt(u64));
        const rem: u6 = @intCast(row_count & 63);
        if (rem != 0) {
            self.words[full_words] |= (@as(u64, 1) << rem) - 1;
        }
    }

    pub fn setAllNull(self: ValidityMask, row_count: usize) void {
        if (row_count == 0) return;
        const full_words = row_count >> 6;
        @memset(self.words[0..full_words], 0);
        const rem: u6 = @intCast(row_count & 63);
        if (rem != 0) {
            self.words[full_words] &= ~((@as(u64, 1) << rem) - 1);
        }
    }
};

test "ValidityMask bit boundaries and bulk operations" {
    const cap = c_internal.vectorSize();
    const num_words = (cap + 63) >> 6;
    const words = try std.testing.allocator.alloc(u64, num_words);
    defer std.testing.allocator.free(words);
    @memset(words, 0);

    const mask = ValidityMask{ .words = words.ptr };
    const boundary_rows = [_]usize{ 0, 63, 64, 65, cap - 1 };

    for (boundary_rows) |row| {
        try std.testing.expect(!mask.isValid(row));
        mask.setValid(row);
        try std.testing.expect(mask.isValid(row));
        mask.setNull(row);
        try std.testing.expect(!mask.isValid(row));
        mask.set(row, true);
        try std.testing.expect(mask.isValid(row));
        mask.set(row, false);
        try std.testing.expect(!mask.isValid(row));
    }

    mask.setAllValid(70);
    try std.testing.expect(mask.isValid(0));
    try std.testing.expect(mask.isValid(63));
    try std.testing.expect(mask.isValid(64));
    try std.testing.expect(mask.isValid(69));
    try std.testing.expect(!mask.isValid(70));

    mask.setAllNull(65);
    try std.testing.expect(!mask.isValid(0));
    try std.testing.expect(!mask.isValid(63));
    try std.testing.expect(!mask.isValid(64));
    try std.testing.expect(mask.isValid(65));
    try std.testing.expect(mask.isValid(69));
}
