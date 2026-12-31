const std = @import("std");
const c_internal = @import("c.zig");
const c = c_internal.c;
const Error = @import("error.zig").Error;
const types = @import("types.zig");
const TypeId = types.TypeId;
const LogicalType = types.LogicalType;
const Value = types.Value;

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

/// Non-owning borrowed view over a single column vector inside a `DataChunk`.
/// Invalidated when the parent `DataChunk` calls `reset()` or `deinit()`.
pub const Vector = struct {
    raw: c.duckdb_vector,

    pub fn typeId(self: Vector) TypeId {
        var lt = c.duckdb_vector_get_column_type(self.raw);
        defer c.duckdb_destroy_logical_type(&lt);
        return TypeId.fromRaw(c.duckdb_get_type_id(lt));
    }

    pub fn logicalType(self: Vector) Error!LogicalType {
        const lt = c.duckdb_vector_get_column_type(self.raw);
        if (lt == null) return error.InvalidArgument;
        return LogicalType.fromOwnedRaw(lt);
    }

    pub fn rawData(self: Vector) [*]u8 {
        return @ptrCast(c.duckdb_vector_get_data(self.raw).?);
    }

    pub fn rawValidity(self: Vector) ?[*]u64 {
        return c.duckdb_vector_get_validity(self.raw);
    }

    pub fn ensureValidity(self: Vector) ValidityMask {
        c.duckdb_vector_ensure_validity_writable(self.raw);
        return .{ .words = c.duckdb_vector_get_validity(self.raw).? };
    }

    pub inline fn isValid(self: Vector, row: usize) bool {
        const words = self.rawValidity() orelse return true;
        return (ValidityMask{ .words = words }).isValid(row);
    }

    pub fn setNull(self: Vector, row: usize) void {
        self.ensureValidity().setNull(row);
    }

    pub fn setValid(self: Vector, row: usize) void {
        if (self.rawValidity()) |words| {
            (ValidityMask{ .words = words }).setValid(row);
        }
    }

    pub fn setValidity(self: Vector, row: usize, valid: bool) void {
        if (valid) {
            self.setValid(row);
        } else {
            self.setNull(row);
        }
    }

    pub fn sliceMut(self: Vector, comptime T: type, len: usize) Error![]T {
        if (self.typeId() != TypeId.fromZigType(T)) return error.TypeMismatch;
        if (len > DataChunk.vectorSize()) return error.ChunkCapacityExceeded;
        const base: [*]T = @ptrCast(@alignCast(c.duckdb_vector_get_data(self.raw).?));
        return base[0..len];
    }

    /// Returns a read-only zero-copy slice over the vector's backing buffer.
    /// For `bool`, callers should check `isValid(row)` before dereferencing or use
    /// `getScalar(bool, row)` so uninitialized NULL slots cannot trigger non-0/1 `bool` UB.
    pub fn sliceConst(self: Vector, comptime T: type, len: usize) Error![]const T {
        if (self.typeId() != TypeId.fromZigType(T)) return error.TypeMismatch;
        if (len > DataChunk.vectorSize()) return error.ChunkCapacityExceeded;
        const base: [*]const T = @ptrCast(@alignCast(c.duckdb_vector_get_data(self.raw).?));
        return base[0..len];
    }

    pub fn writeSlice(self: Vector, comptime T: type, values: []const T) Error!void {
        const dst = try self.sliceMut(T, values.len);
        if (values.len > 0) {
            @memcpy(dst, values);
            if (self.rawValidity()) |words| {
                (ValidityMask{ .words = words }).setAllValid(values.len);
            }
        }
    }

    pub fn writeOptionals(self: Vector, comptime T: type, values: []const ?T) Error!void {
        const dst = try self.sliceMut(T, values.len);
        var mask: ?ValidityMask = if (self.rawValidity()) |words| .{ .words = words } else null;
        for (values, 0..) |maybe_val, row| {
            if (maybe_val) |val| {
                dst[row] = val;
                if (mask) |m| m.setValid(row);
            } else {
                dst[row] = defaultScalar(T);
                if (mask == null) {
                    mask = self.ensureValidity();
                }
                mask.?.setNull(row);
            }
        }
    }

    pub fn setScalar(self: Vector, comptime T: type, row: usize, value: ?T) Error!void {
        if (self.typeId() != TypeId.fromZigType(T)) return error.TypeMismatch;
        if (row >= DataChunk.vectorSize()) return error.ChunkCapacityExceeded;
        const base: [*]T = @ptrCast(@alignCast(c.duckdb_vector_get_data(self.raw).?));
        if (value) |v| {
            base[row] = v;
            self.setValid(row);
        } else {
            base[row] = defaultScalar(T);
            self.setNull(row);
        }
    }

    pub fn getScalar(self: Vector, comptime T: type, row: usize) Error!?T {
        if (self.typeId() != TypeId.fromZigType(T)) return error.TypeMismatch;
        if (row >= DataChunk.vectorSize()) return error.ChunkCapacityExceeded;
        if (!self.isValid(row)) return null;
        if (T == bool) {
            const base: [*]const u8 = @ptrCast(c.duckdb_vector_get_data(self.raw).?);
            return base[row] != 0;
        }
        const base: [*]const T = @ptrCast(@alignCast(c.duckdb_vector_get_data(self.raw).?));
        return base[row];
    }

    pub fn setString(self: Vector, row: usize, bytes: []const u8) Error!void {
        try self.setBytesChecked(.varchar, row, bytes);
    }

    pub fn setOptionalString(self: Vector, row: usize, maybe_bytes: ?[]const u8) Error!void {
        if (self.typeId() != .varchar) return error.TypeMismatch;
        if (row >= DataChunk.vectorSize()) return error.ChunkCapacityExceeded;
        if (maybe_bytes) |bytes| {
            try validateUtf8(bytes);
            c.duckdb_unsafe_vector_assign_string_element_len(
                self.raw,
                row,
                c_internal.emptySafePtr(bytes),
                bytes.len,
            );
            self.setValid(row);
        } else {
            self.setNull(row);
        }
    }

    pub fn writeStrings(self: Vector, values: []const []const u8) Error!void {
        if (self.typeId() != .varchar) return error.TypeMismatch;
        if (values.len > DataChunk.vectorSize()) return error.ChunkCapacityExceeded;
        for (values) |bytes| {
            try validateUtf8(bytes);
        }
        for (values, 0..) |bytes, row| {
            c.duckdb_unsafe_vector_assign_string_element_len(
                self.raw,
                row,
                c_internal.emptySafePtr(bytes),
                bytes.len,
            );
        }
        if (self.rawValidity()) |words| {
            (ValidityMask{ .words = words }).setAllValid(values.len);
        }
    }

    pub fn writeOptionalStrings(self: Vector, values: []const ?[]const u8) Error!void {
        if (self.typeId() != .varchar) return error.TypeMismatch;
        if (values.len > DataChunk.vectorSize()) return error.ChunkCapacityExceeded;
        for (values) |maybe_bytes| {
            if (maybe_bytes) |bytes| {
                try validateUtf8(bytes);
            }
        }
        var mask: ?ValidityMask = if (self.rawValidity()) |words| .{ .words = words } else null;
        for (values, 0..) |maybe_bytes, row| {
            if (maybe_bytes) |bytes| {
                c.duckdb_unsafe_vector_assign_string_element_len(
                    self.raw,
                    row,
                    c_internal.emptySafePtr(bytes),
                    bytes.len,
                );
                if (mask) |m| m.setValid(row);
            } else {
                if (mask == null) {
                    mask = self.ensureValidity();
                }
                mask.?.setNull(row);
            }
        }
    }

    /// Returns a borrowed slice valid until the parent `DataChunk` calls `reset()` or `deinit()`.
    pub fn getString(self: Vector, row: usize) Error!?[]const u8 {
        return self.getBytesChecked(.varchar, row);
    }

    pub fn setBlob(self: Vector, row: usize, bytes: []const u8) Error!void {
        try self.setBytesChecked(.blob, row, bytes);
    }

    pub fn setOptionalBlob(self: Vector, row: usize, maybe_bytes: ?[]const u8) Error!void {
        if (self.typeId() != .blob) return error.TypeMismatch;
        if (row >= DataChunk.vectorSize()) return error.ChunkCapacityExceeded;
        if (maybe_bytes) |bytes| {
            c.duckdb_vector_assign_string_element_len(
                self.raw,
                row,
                c_internal.emptySafePtr(bytes),
                bytes.len,
            );
            self.setValid(row);
        } else {
            self.setNull(row);
        }
    }

    /// Returns a borrowed slice valid until the parent `DataChunk` calls `reset()` or `deinit()`.
    pub fn getBlob(self: Vector, row: usize) Error!?[]const u8 {
        return self.getBytesChecked(.blob, row);
    }

    pub fn setValue(self: Vector, row: usize, value: Value) Error!void {
        if (row >= DataChunk.vectorSize()) return error.ChunkCapacityExceeded;
        switch (value) {
            .null_val => {
                if (self.typeId() == .boolean) {
                    const base: [*]u8 = @ptrCast(c.duckdb_vector_get_data(self.raw).?);
                    base[row] = 0;
                }
                self.setNull(row);
            },
            .boolean => |v| try self.setScalar(bool, row, v),
            .int8 => |v| try self.setScalar(i8, row, v),
            .int16 => |v| try self.setScalar(i16, row, v),
            .int32 => |v| try self.setScalar(i32, row, v),
            .int64 => |v| try self.setScalar(i64, row, v),
            .uint8 => |v| try self.setScalar(u8, row, v),
            .uint16 => |v| try self.setScalar(u16, row, v),
            .uint32 => |v| try self.setScalar(u32, row, v),
            .uint64 => |v| try self.setScalar(u64, row, v),
            .float32 => |v| try self.setScalar(f32, row, v),
            .float64 => |v| try self.setScalar(f64, row, v),
            .varchar => |v| try self.setString(row, v),
            .blob => |v| try self.setBlob(row, v),
        }
    }

    pub fn getValue(self: Vector, row: usize) Error!Value {
        if (row >= DataChunk.vectorSize()) return error.ChunkCapacityExceeded;
        if (!self.isValid(row)) return .null_val;
        return switch (self.typeId()) {
            .boolean => .{ .boolean = (try self.getScalar(bool, row)).? },
            .tinyint => .{ .int8 = (try self.getScalar(i8, row)).? },
            .smallint => .{ .int16 = (try self.getScalar(i16, row)).? },
            .integer => .{ .int32 = (try self.getScalar(i32, row)).? },
            .bigint => .{ .int64 = (try self.getScalar(i64, row)).? },
            .utinyint => .{ .uint8 = (try self.getScalar(u8, row)).? },
            .usmallint => .{ .uint16 = (try self.getScalar(u16, row)).? },
            .uinteger => .{ .uint32 = (try self.getScalar(u32, row)).? },
            .ubigint => .{ .uint64 = (try self.getScalar(u64, row)).? },
            .float => .{ .float32 = (try self.getScalar(f32, row)).? },
            .double => .{ .float64 = (try self.getScalar(f64, row)).? },
            .varchar => .{ .varchar = (try self.getString(row)).? },
            .blob => .{ .blob = (try self.getBlob(row)).? },
            else => error.TypeMismatch,
        };
    }

    fn validateUtf8(bytes: []const u8) Error!void {
        if (bytes.len == 0) return;
        var err_data = c.duckdb_valid_utf8_check(c_internal.emptySafePtr(bytes), bytes.len);
        if (err_data != null) {
            c.duckdb_destroy_error_data(&err_data);
            return error.InvalidArgument;
        }
    }

    fn setBytesChecked(self: Vector, expected_type: TypeId, row: usize, bytes: []const u8) Error!void {
        if (self.typeId() != expected_type) return error.TypeMismatch;
        if (row >= DataChunk.vectorSize()) return error.ChunkCapacityExceeded;
        if (expected_type == .varchar) {
            try validateUtf8(bytes);
            c.duckdb_unsafe_vector_assign_string_element_len(
                self.raw,
                row,
                c_internal.emptySafePtr(bytes),
                bytes.len,
            );
        } else {
            c.duckdb_vector_assign_string_element_len(
                self.raw,
                row,
                c_internal.emptySafePtr(bytes),
                bytes.len,
            );
        }
        self.setValid(row);
    }

    fn getBytesChecked(self: Vector, expected_type: TypeId, row: usize) Error!?[]const u8 {
        if (self.typeId() != expected_type) return error.TypeMismatch;
        if (row >= DataChunk.vectorSize()) return error.ChunkCapacityExceeded;
        if (!self.isValid(row)) return null;
        // Index in-place: inlined duckdb_string_t (<=12B) lives inside the vector buffer.
        const base: [*]c.duckdb_string_t = @ptrCast(@alignCast(c.duckdb_vector_get_data(self.raw).?));
        const elem = &base[row];
        const len = c.duckdb_string_t_length(elem.*);
        if (len == 0) return "";
        const ptr: [*]const u8 = @ptrCast(c.duckdb_string_t_data(elem));
        return ptr[0..len];
    }

    fn defaultScalar(comptime T: type) T {
        return if (T == bool) false else 0;
    }
};

/// Owning wrapper over `duckdb_data_chunk`.
pub const DataChunk = struct {
    raw: ?c.duckdb_data_chunk,

    pub fn vectorSize() usize {
        return @intCast(c.duckdb_vector_size());
    }

    pub fn initTypes(gpa: std.mem.Allocator, type_ids: []const TypeId) Error!DataChunk {
        if (type_ids.len == 0) return error.InvalidArgument;
        const raw_types = try gpa.alloc(c.duckdb_logical_type, type_ids.len);
        defer gpa.free(raw_types);

        var created: usize = 0;
        defer {
            for (raw_types[0..created]) |*lt| {
                c.duckdb_destroy_logical_type(lt);
            }
        }

        for (type_ids, 0..) |tid, i| {
            if (tid == .any) return error.InvalidArgument;
            const lt = try LogicalType.init(tid);
            raw_types[i] = lt.raw.?;
            created += 1;
        }

        const raw_chunk = c.duckdb_create_data_chunk(raw_types.ptr, raw_types.len);
        if (raw_chunk == null) return error.OutOfMemory;
        return .{ .raw = raw_chunk };
    }

    /// Creates a `DataChunk` from caller-owned `LogicalType` handles without destroying them.
    pub fn initLogicalTypes(gpa: std.mem.Allocator, logical_types: []const LogicalType) Error!DataChunk {
        if (logical_types.len == 0) return error.InvalidArgument;
        const raw_types = try gpa.alloc(c.duckdb_logical_type, logical_types.len);
        defer gpa.free(raw_types);

        for (logical_types, 0..) |lt, i| {
            const tid = lt.typeId();
            if (tid == .invalid or tid == .any) return error.InvalidArgument;
            raw_types[i] = lt.raw.?;
        }

        const raw_chunk = c.duckdb_create_data_chunk(raw_types.ptr, raw_types.len);
        if (raw_chunk == null) return error.OutOfMemory;
        return .{ .raw = raw_chunk };
    }

    pub fn fromOwnedRaw(raw: c.duckdb_data_chunk) DataChunk {
        return .{ .raw = raw };
    }

    pub fn deinit(self: *DataChunk) void {
        if (self.raw) |*ptr| {
            c.duckdb_destroy_data_chunk(ptr);
            self.raw = null;
        }
    }

    pub fn reset(self: *DataChunk) void {
        if (self.raw) |r| c.duckdb_data_chunk_reset(r);
    }

    pub fn columnCount(self: *const DataChunk) usize {
        const r = self.raw orelse return 0;
        return @intCast(c.duckdb_data_chunk_get_column_count(r));
    }

    pub fn size(self: *const DataChunk) usize {
        const r = self.raw orelse return 0;
        return @intCast(c.duckdb_data_chunk_get_size(r));
    }

    pub fn setSize(self: *DataChunk, new_size: usize) Error!void {
        const r = self.raw orelse return error.InvalidArgument;
        if (new_size > vectorSize()) return error.ChunkCapacityExceeded;
        c.duckdb_data_chunk_set_size(r, new_size);
    }

    pub fn capacity(self: *const DataChunk) usize {
        _ = self;
        return vectorSize();
    }

    pub fn vector(self: *const DataChunk, col_idx: usize) Error!Vector {
        const r = self.raw orelse return error.InvalidArgument;
        if (col_idx >= self.columnCount()) return error.IndexOutOfBounds;
        return .{ .raw = c.duckdb_data_chunk_get_vector(r, col_idx) };
    }
};

test "ValidityMask bit boundaries and bulk operations" {
    const cap = DataChunk.vectorSize();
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

test "DataChunk wide schema round-trips all scalar types, strings, and blobs" {
    const schema = [_]TypeId{
        .boolean,
        .tinyint,
        .smallint,
        .integer,
        .bigint,
        .utinyint,
        .usmallint,
        .uinteger,
        .ubigint,
        .float,
        .double,
        .varchar,
        .blob,
    };

    var chunk = try DataChunk.initTypes(std.testing.allocator, &schema);
    defer chunk.deinit();

    try std.testing.expectEqual(schema.len, chunk.columnCount());
    try std.testing.expectEqual(@as(usize, 0), chunk.size());
    try std.testing.expectEqual(DataChunk.vectorSize(), chunk.capacity());

    const v_bool = try chunk.vector(0);
    const v_i8 = try chunk.vector(1);
    const v_i16 = try chunk.vector(2);
    const v_i32 = try chunk.vector(3);
    const v_i64 = try chunk.vector(4);
    const v_u8 = try chunk.vector(5);
    const v_u16 = try chunk.vector(6);
    const v_u32 = try chunk.vector(7);
    const v_u64 = try chunk.vector(8);
    const v_f32 = try chunk.vector(9);
    const v_f64 = try chunk.vector(10);
    const v_str = try chunk.vector(11);
    const v_blob = try chunk.vector(12);

    var lt_owned = try v_i64.logicalType();
    defer lt_owned.deinit();
    try std.testing.expectEqual(TypeId.bigint, lt_owned.typeId());

    try v_bool.setValue(0, .{ .boolean = true });
    try v_i8.setValue(0, .{ .int8 = -42 });
    try v_i16.setValue(0, .{ .int16 = -1234 });
    try v_i32.setValue(0, .{ .int32 = -100_000 });
    try v_i64.setValue(0, .{ .int64 = -9_000_000_000 });
    try v_u8.setValue(0, .{ .uint8 = 250 });
    try v_u16.setValue(0, .{ .uint16 = 60_000 });
    try v_u32.setValue(0, .{ .uint32 = 4_000_000_000 });
    try v_u64.setValue(0, .{ .uint64 = 18_000_000_000_000 });
    try v_f32.setValue(0, .{ .float32 = 1.5 });
    try v_f64.setValue(0, .{ .float64 = 3.141592653589793 });
    try v_str.setValue(0, .{ .varchar = "hello" });
    try v_blob.setValue(0, .{ .blob = "\x00\x01\xfe\xff" });

    try chunk.setSize(1);
    try std.testing.expectEqual(@as(usize, 1), chunk.size());

    try std.testing.expectEqual(Value{ .boolean = true }, try v_bool.getValue(0));
    try std.testing.expectEqual(Value{ .int8 = -42 }, try v_i8.getValue(0));
    try std.testing.expectEqual(Value{ .int16 = -1234 }, try v_i16.getValue(0));
    try std.testing.expectEqual(Value{ .int32 = -100_000 }, try v_i32.getValue(0));
    try std.testing.expectEqual(Value{ .int64 = -9_000_000_000 }, try v_i64.getValue(0));
    try std.testing.expectEqual(Value{ .uint8 = 250 }, try v_u8.getValue(0));
    try std.testing.expectEqual(Value{ .uint16 = 60_000 }, try v_u16.getValue(0));
    try std.testing.expectEqual(Value{ .uint32 = 4_000_000_000 }, try v_u32.getValue(0));
    try std.testing.expectEqual(Value{ .uint64 = 18_000_000_000_000 }, try v_u64.getValue(0));
    try std.testing.expectEqual(Value{ .float32 = 1.5 }, try v_f32.getValue(0));
    try std.testing.expectEqual(Value{ .float64 = 3.141592653589793 }, try v_f64.getValue(0));
    try std.testing.expectEqualStrings("hello", (try v_str.getValue(0)).varchar);
    try std.testing.expectEqualSlices(u8, "\x00\x01\xfe\xff", (try v_blob.getValue(0)).blob);

    // Setting null via setValue works on any vector type.
    try v_i32.setValue(0, .null_val);
    try std.testing.expectEqual(Value.null_val, try v_i32.getValue(0));
    try std.testing.expect((try v_i32.getScalar(i32, 0)) == null);
}

test "DataChunk.initLogicalTypes borrows caller logical types" {
    var lt_a = try LogicalType.init(.integer);
    defer lt_a.deinit();
    var lt_b = try LogicalType.init(.varchar);
    defer lt_b.deinit();

    var chunk = try DataChunk.initLogicalTypes(std.testing.allocator, &.{ lt_a, lt_b });
    defer chunk.deinit();

    try std.testing.expectEqual(@as(usize, 2), chunk.columnCount());
    try std.testing.expectEqual(TypeId.integer, (try chunk.vector(0)).typeId());
    try std.testing.expectEqual(TypeId.varchar, (try chunk.vector(1)).typeId());

    // Caller's LogicalTypes remain valid after chunk creation.
    try std.testing.expectEqual(TypeId.integer, lt_a.typeId());
    try std.testing.expectEqual(TypeId.varchar, lt_b.typeId());

    var invalid_lt = LogicalType{ .raw = null };
    defer invalid_lt.deinit();
    try std.testing.expectError(
        error.InvalidArgument,
        DataChunk.initLogicalTypes(std.testing.allocator, &.{ lt_a, invalid_lt }),
    );
}

test "Vector sliceMut, writeSlice, writeOptionals, and lazy validity allocation" {
    var chunk = try DataChunk.initTypes(std.testing.allocator, &.{.bigint});
    defer chunk.deinit();

    const vec = try chunk.vector(0);
    try std.testing.expect(vec.rawValidity() == null);

    // sliceMut direct write keeps validity null.
    const raw_dst = try vec.sliceMut(i64, 4);
    raw_dst[0] = 10;
    raw_dst[1] = 20;
    raw_dst[2] = 30;
    raw_dst[3] = 40;
    try std.testing.expect(vec.rawValidity() == null);
    try std.testing.expectEqualSlices(i64, &.{ 10, 20, 30, 40 }, try vec.sliceConst(i64, 4));

    // writeSlice leaves validity null when none was allocated.
    try vec.writeSlice(i64, &.{ 1, 2, 3, 4 });
    try std.testing.expect(vec.rawValidity() == null);
    try std.testing.expectEqualSlices(i64, &.{ 1, 2, 3, 4 }, try vec.sliceConst(i64, 4));

    // writeOptionals without nulls leaves validity null.
    try vec.writeOptionals(i64, &.{ 5, 6, 7, 8 });
    try std.testing.expect(vec.rawValidity() == null);
    try std.testing.expectEqual(@as(?i64, 7), try vec.getScalar(i64, 2));

    // writeOptionals with a null allocates validity lazily.
    try vec.writeOptionals(i64, &.{ 9, null, 11, null });
    try std.testing.expect(vec.rawValidity() != null);
    try std.testing.expectEqual(@as(?i64, 9), try vec.getScalar(i64, 0));
    try std.testing.expectEqual(@as(?i64, null), try vec.getScalar(i64, 1));
    try std.testing.expectEqual(@as(?i64, 11), try vec.getScalar(i64, 2));
    try std.testing.expectEqual(@as(?i64, null), try vec.getScalar(i64, 3));

    // Subsequent writeOptionals updates previously allocated validity bits accurately.
    try vec.writeOptionals(i64, &.{ null, 22, null, 44 });
    try std.testing.expectEqual(@as(?i64, null), try vec.getScalar(i64, 0));
    try std.testing.expectEqual(@as(?i64, 22), try vec.getScalar(i64, 1));
    try std.testing.expectEqual(@as(?i64, null), try vec.getScalar(i64, 2));
    try std.testing.expectEqual(@as(?i64, 44), try vec.getScalar(i64, 3));

    // Subsequent writeSlice marks previously allocated validity bits all-valid.
    try vec.writeSlice(i64, &.{ 100, 200, 300, 400 });
    try std.testing.expectEqual(@as(?i64, 100), try vec.getScalar(i64, 0));
    try std.testing.expectEqual(@as(?i64, 200), try vec.getScalar(i64, 1));
    try std.testing.expectEqual(@as(?i64, 300), try vec.getScalar(i64, 2));
    try std.testing.expectEqual(@as(?i64, 400), try vec.getScalar(i64, 3));

    // reset() clears chunk size and drops validity mask back to null.
    try chunk.setSize(4);
    chunk.reset();
    try std.testing.expectEqual(@as(usize, 0), chunk.size());
    try std.testing.expect(vec.rawValidity() == null);
    try std.testing.expect(vec.isValid(0));
}

test "Vector strings and blobs across inline/heap boundaries, UTF-8, embedded NUL, and NULL" {
    var chunk = try DataChunk.initTypes(std.testing.allocator, &.{ .varchar, .blob });
    defer chunk.deinit();

    const v_str = try chunk.vector(0);
    const v_blob = try chunk.vector(1);

    const long_ascii_buf: [128]u8 = @splat('a');
    const long_ascii: []const u8 = &long_ascii_buf;
    const long_jp = "東京都渋谷区でDuckDBのテスト"; // > 12 UTF-8 bytes
    const embedded_nul = "a\x00b";

    const samples = [_]?[]const u8{
        "",
        "abc",
        "東京", // 6 UTF-8 bytes (inlined)
        "0123456789ab", // exact 12B inline boundary
        "0123456789abc", // exact 13B heap boundary
        long_ascii,
        long_jp,
        null,
        embedded_nul,
    };

    try v_str.writeOptionalStrings(&samples);
    try std.testing.expect(v_str.rawValidity() != null);

    for (samples, 0..) |expected, row| {
        const actual = try v_str.getString(row);
        if (expected) |exp| {
            try std.testing.expect(actual != null);
            try std.testing.expectEqualSlices(u8, exp, actual.?);
        } else {
            try std.testing.expect(actual == null);
        }
    }

    // writeStrings without nulls after reset keeps validity null.
    chunk.reset();
    try std.testing.expect(v_str.rawValidity() == null);
    const non_null_strings = [_][]const u8{ "", "hi", "0123456789ab", "0123456789abc" };
    try v_str.writeStrings(&non_null_strings);
    try std.testing.expect(v_str.rawValidity() == null);
    for (non_null_strings, 0..) |exp, row| {
        try std.testing.expectEqualStrings(exp, (try v_str.getString(row)).?);
    }

    // setOptionalString toggles null and non-null.
    try v_str.setOptionalString(1, null);
    try std.testing.expect((try v_str.getString(1)) == null);
    try v_str.setOptionalString(1, "restored");
    try std.testing.expectEqualStrings("restored", (try v_str.getString(1)).?);

    // BLOB with arbitrary binary bytes, empty, and null.
    const blob_data = "\x00\x01\x02\x7f\x80\xfe\xff\x00";
    try v_blob.setBlob(0, "");
    try v_blob.setBlob(1, blob_data);
    try v_blob.setOptionalBlob(2, null);
    try v_blob.setOptionalBlob(3, "0123456789abcdef");

    try std.testing.expectEqualSlices(u8, "", (try v_blob.getBlob(0)).?);
    try std.testing.expectEqualSlices(u8, blob_data, (try v_blob.getBlob(1)).?);
    try std.testing.expect((try v_blob.getBlob(2)) == null);
    try std.testing.expectEqualSlices(u8, "0123456789abcdef", (try v_blob.getBlob(3)).?);
}

test "Vector bool getScalar safely handles 0xFF in NULL slot and non-zero valid byte" {
    var chunk = try DataChunk.initTypes(std.testing.allocator, &.{.boolean});
    defer chunk.deinit();

    const vec = try chunk.vector(0);
    const bytes = vec.rawData();

    bytes[0] = 0xFF;
    vec.setNull(0);
    try std.testing.expectEqual(@as(?bool, null), try vec.getScalar(bool, 0));
    try std.testing.expectEqual(Value.null_val, try vec.getValue(0));

    bytes[1] = 0x42;
    vec.setValid(1);
    try std.testing.expectEqual(@as(?bool, true), try vec.getScalar(bool, 1));

    bytes[2] = 0x00;
    vec.setValid(2);
    try std.testing.expectEqual(@as(?bool, false), try vec.getScalar(bool, 2));
}

test "Vector VARCHAR rejects invalid UTF-8 atomically without UAF and BLOB allows raw bytes" {
    const invalid_bytes = "\xff\xfe";
    const truncated_mb = "\xe3\x81";
    const heap_str = "0123456789abcdef_heap_string";
    const raw_blob = "\xff\xfe\x00\x80";

    var chunk = try DataChunk.initTypes(std.testing.allocator, &.{ .varchar, .blob });
    defer chunk.deinit();

    const v_str = try chunk.vector(0);
    const v_blob = try chunk.vector(1);

    // Fresh vector rejects invalid UTF-8 without touching validity.
    try std.testing.expectError(error.InvalidArgument, v_str.setString(0, invalid_bytes));
    try std.testing.expect(v_str.rawValidity() == null);

    // Write >12B heap string, reset (frees StringHeap), then retry all VARCHAR write paths.
    try v_str.setString(0, heap_str);
    try chunk.setSize(1);
    try std.testing.expectEqualStrings(heap_str, (try v_str.getString(0)).?);
    chunk.reset();
    try std.testing.expect(v_str.rawValidity() == null);

    try std.testing.expectError(error.InvalidArgument, v_str.setString(0, invalid_bytes));
    try std.testing.expectError(error.InvalidArgument, v_str.setString(0, truncated_mb));
    try std.testing.expectError(error.InvalidArgument, v_str.setOptionalString(0, invalid_bytes));
    try std.testing.expectError(error.InvalidArgument, v_str.setOptionalString(0, truncated_mb));
    try std.testing.expectError(error.InvalidArgument, v_str.setValue(0, .{ .varchar = invalid_bytes }));
    try std.testing.expectError(error.InvalidArgument, v_str.setValue(0, .{ .varchar = truncated_mb }));
    try std.testing.expect(v_str.rawValidity() == null);

    // Atomic batch checks: valid element at index 0 must not overwrite existing data on failure,
    // and writeOptionalStrings must not allocate or mutate validity on failure.
    try v_str.setString(0, "sentinel_value");
    try std.testing.expectError(error.InvalidArgument, v_str.writeStrings(&.{ "overwrite", invalid_bytes }));
    try std.testing.expectError(error.InvalidArgument, v_str.writeStrings(&.{ "overwrite", truncated_mb }));
    try std.testing.expectEqualStrings("sentinel_value", (try v_str.getString(0)).?);

    try std.testing.expect(v_str.rawValidity() == null);
    try std.testing.expectError(
        error.InvalidArgument,
        v_str.writeOptionalStrings(&.{ "overwrite", null, invalid_bytes }),
    );
    try std.testing.expectError(
        error.InvalidArgument,
        v_str.writeOptionalStrings(&.{ "overwrite", null, truncated_mb }),
    );
    try std.testing.expect(v_str.rawValidity() == null);
    try std.testing.expectEqualStrings("sentinel_value", (try v_str.getString(0)).?);

    // Existing validity mask is also preserved untouched on writeOptionalStrings failure.
    try v_str.setOptionalString(1, null);
    try std.testing.expect(v_str.rawValidity() != null);
    try std.testing.expectError(
        error.InvalidArgument,
        v_str.writeOptionalStrings(&.{ "overwrite", "now_valid", invalid_bytes }),
    );
    try std.testing.expectEqualStrings("sentinel_value", (try v_str.getString(0)).?);
    try std.testing.expect((try v_str.getString(1)) == null);

    // Subsequent valid writes and reads succeed cleanly across all write paths.
    try v_str.setString(0, "after_err");
    try std.testing.expectEqualStrings("after_err", (try v_str.getString(0)).?);
    try v_str.setOptionalString(1, "opt_valid");
    try std.testing.expectEqualStrings("opt_valid", (try v_str.getString(1)).?);
    try v_str.writeStrings(&.{ "batch_0", heap_str });
    try std.testing.expectEqualStrings("batch_0", (try v_str.getString(0)).?);
    try std.testing.expectEqualStrings(heap_str, (try v_str.getString(1)).?);
    try v_str.writeOptionalStrings(&.{ "opt_0", null, "opt_2" });
    try std.testing.expectEqualStrings("opt_0", (try v_str.getString(0)).?);
    try std.testing.expect((try v_str.getString(1)) == null);
    try std.testing.expectEqualStrings("opt_2", (try v_str.getString(2)).?);
    try v_str.setValue(0, .{ .varchar = "via_value" });
    try std.testing.expectEqualStrings("via_value", (try v_str.getString(0)).?);

    // BLOB vectors continue to accept arbitrary non-UTF-8 binary bytes.
    try v_blob.setBlob(0, raw_blob);
    try std.testing.expectEqualSlices(u8, raw_blob, (try v_blob.getBlob(0)).?);
    try v_blob.setValue(1, .{ .blob = raw_blob });
    try std.testing.expectEqualSlices(u8, raw_blob, (try v_blob.getValue(1)).blob);
}

test "DataChunk and Vector error handling and idempotent deinit" {
    try std.testing.expectError(error.InvalidArgument, DataChunk.initTypes(std.testing.allocator, &.{}));
    try std.testing.expectError(error.InvalidArgument, DataChunk.initTypes(std.testing.allocator, &.{ .integer, .invalid }));
    try std.testing.expectError(error.InvalidArgument, DataChunk.initTypes(std.testing.allocator, &.{.list}));
    try std.testing.expectError(error.InvalidArgument, DataChunk.initTypes(std.testing.allocator, &.{ .integer, .list }));
    try std.testing.expectError(error.InvalidArgument, DataChunk.initTypes(std.testing.allocator, &.{.any}));
    try std.testing.expectError(error.InvalidArgument, DataChunk.initLogicalTypes(std.testing.allocator, &.{}));

    var lt_any = try LogicalType.init(.any);
    defer lt_any.deinit();
    try std.testing.expectError(
        error.InvalidArgument,
        DataChunk.initLogicalTypes(std.testing.allocator, &.{lt_any}),
    );

    var chunk = try DataChunk.initTypes(std.testing.allocator, &.{ .integer, .varchar, .date });
    defer chunk.deinit();

    const cap = DataChunk.vectorSize();
    try std.testing.expectError(error.IndexOutOfBounds, chunk.vector(3));
    try std.testing.expectError(error.ChunkCapacityExceeded, chunk.setSize(cap + 1));

    const v_int = try chunk.vector(0);
    const v_str = try chunk.vector(1);
    const v_date = try chunk.vector(2);

    try std.testing.expectError(error.TypeMismatch, v_int.sliceMut(i64, 1));
    try std.testing.expectError(error.TypeMismatch, v_int.sliceConst(f64, 1));
    try std.testing.expectError(error.TypeMismatch, v_int.getScalar(i64, 0));
    try std.testing.expectError(error.TypeMismatch, v_int.setScalar(i64, 0, 1));
    try std.testing.expectError(error.TypeMismatch, v_int.getString(0));
    try std.testing.expectError(error.TypeMismatch, v_int.setString(0, "x"));
    try std.testing.expectError(error.TypeMismatch, v_str.getBlob(0));
    try std.testing.expectError(error.TypeMismatch, v_str.setBlob(0, "x"));
    try std.testing.expectError(error.TypeMismatch, v_date.getValue(0));

    try std.testing.expectError(error.ChunkCapacityExceeded, v_int.sliceMut(i32, cap + 1));
    try std.testing.expectError(error.ChunkCapacityExceeded, v_int.getScalar(i32, cap));
    try std.testing.expectError(error.ChunkCapacityExceeded, v_int.setScalar(i32, cap, 1));
    try std.testing.expectError(error.ChunkCapacityExceeded, v_str.setString(cap, "x"));
    try std.testing.expectError(error.ChunkCapacityExceeded, v_str.getString(cap));
    try std.testing.expectError(error.ChunkCapacityExceeded, v_str.setOptionalString(cap, null));
    const oversized = try std.testing.allocator.alloc([]const u8, cap + 1);
    defer std.testing.allocator.free(oversized);
    @memset(oversized, "");
    try std.testing.expectError(error.ChunkCapacityExceeded, v_str.writeStrings(oversized));

    chunk.deinit();
    try std.testing.expectEqual(@as(usize, 0), chunk.columnCount());
    try std.testing.expectEqual(@as(usize, 0), chunk.size());
    try std.testing.expectError(error.InvalidArgument, chunk.setSize(0));
    try std.testing.expectError(error.InvalidArgument, chunk.vector(0));
    chunk.deinit();
}
