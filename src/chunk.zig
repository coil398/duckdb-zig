const std = @import("std");
const c_internal = @import("c.zig");
const c = c_internal.c;
const Error = @import("error.zig").Error;
const types = @import("types.zig");
const TypeId = types.TypeId;
const LogicalType = types.LogicalType;
const Value = types.Value;
const Vector = @import("vector.zig").Vector;
const ValidityMask = @import("validity.zig").ValidityMask;

/// Number of leading columns whose `TypeId` (and, on `ChunkView`, raw vector handle)
/// are cached inline without allocating.
pub const inline_type_cache_len: usize = 64;

/// Creates a `DataChunk` from raw `duckdb_logical_type` handles without taking ownership.
/// Rejects empty schemas as well as `.invalid` and `.any` column types.
pub fn initFromRawLogicalTypes(raw_types: []const c.duckdb_logical_type) Error!DataChunk {
    if (raw_types.len == 0) return error.InvalidArgument;
    var inline_types: [inline_type_cache_len]TypeId = @splat(.invalid);
    for (raw_types, 0..) |lt, i| {
        if (lt == null) return error.InvalidArgument;
        const tid = TypeId.fromRaw(c.duckdb_get_type_id(lt));
        if (tid == .invalid or tid == .any) return error.InvalidArgument;
        if (i < inline_type_cache_len) inline_types[i] = tid;
    }
    const raw_chunk = c.duckdb_create_data_chunk(@constCast(raw_types.ptr), raw_types.len);
    if (raw_chunk == null) return error.OutOfMemory;
    return .{
        .raw = raw_chunk,
        .col_count = raw_types.len,
        .inline_types = inline_types,
    };
}

/// Borrowed typed view over a `VARCHAR` column vector inside a `DataChunk`.
/// Invalidated when the parent `DataChunk` calls `reset()` or `deinit()`.
pub const StringColumn = struct {
    vec: Vector,
    row_count: usize,

    pub fn get(self: StringColumn, row_idx: usize) Error![]const u8 {
        if (row_idx >= self.row_count) return error.IndexOutOfBounds;
        return (try self.vec.getString(row_idx)) orelse error.NullValue;
    }

    pub fn getOptional(self: StringColumn, row_idx: usize) Error!?[]const u8 {
        if (row_idx >= self.row_count) return error.IndexOutOfBounds;
        return self.vec.getString(row_idx);
    }
};

/// Non-owning read-only view over a `DataChunk` with a captured row count.
/// Stores `*const DataChunk` so mutating/owning operations cannot be called on a view.
/// Invalidated when the underlying `DataChunk` calls `reset()` or `deinit()`,
/// or when the owning `Result` advances or calls `deinit()`.
pub const ChunkView = struct {
    chunk: *const DataChunk,
    row_count: usize,
    col_vectors: []const c.duckdb_vector = &.{},
    col_types: []const TypeId = &.{},

    pub fn size(self: ChunkView) usize {
        return self.row_count;
    }

    pub fn columnCount(self: ChunkView) usize {
        return self.chunk.columnCount();
    }

    pub fn vector(self: ChunkView, col_idx: usize) Error!Vector {
        if (col_idx < self.col_vectors.len and col_idx < self.col_types.len) {
            if (self.chunk.raw == null) return error.InvalidArgument;
            const raw_vec = self.col_vectors[col_idx];
            const tid = self.col_types[col_idx];
            if (raw_vec != null and tid != .invalid) {
                return Vector.fromRawTyped(raw_vec, tid, DataChunk.vectorSize());
            }
        }
        return self.chunk.vector(col_idx);
    }

    pub fn get(self: ChunkView, comptime T: type, col_idx: usize, row_idx: usize) Error!T {
        const vec = try self.vector(col_idx);
        if (row_idx >= self.row_count) return error.IndexOutOfBounds;
        return readVectorCell(T, vec, row_idx);
    }

    pub fn isNull(self: ChunkView, col_idx: usize, row_idx: usize) Error!bool {
        const r = self.chunk.raw orelse return error.InvalidArgument;
        if (col_idx < self.col_vectors.len) {
            if (row_idx >= self.row_count) return error.IndexOutOfBounds;
            const raw_vec = self.col_vectors[col_idx];
            if (raw_vec != null) {
                const words = c.duckdb_vector_get_validity(raw_vec) orelse return false;
                return !(ValidityMask{ .words = words }).isValid(row_idx);
            }
        }
        if (col_idx >= self.chunk.col_count) return error.IndexOutOfBounds;
        if (row_idx >= self.row_count) return error.IndexOutOfBounds;
        const raw_vec = c.duckdb_data_chunk_get_vector(r, col_idx);
        if (raw_vec == null) return error.InvalidArgument;
        const words = c.duckdb_vector_get_validity(raw_vec) orelse return false;
        return !(ValidityMask{ .words = words }).isValid(row_idx);
    }

    pub fn sliceConst(self: ChunkView, comptime T: type, col_idx: usize) Error![]const T {
        return (try self.vector(col_idx)).sliceConst(T, self.row_count);
    }

    pub fn strings(self: ChunkView, col_idx: usize) Error!StringColumn {
        const vec = try self.vector(col_idx);
        if (vec.typeId() != .varchar) return error.TypeMismatch;
        return .{ .vec = vec, .row_count = self.row_count };
    }
};

/// Non-owning borrowed view over a single row inside a `ChunkView`.
/// Invalidated when the parent `DataChunk` calls `reset()` or `deinit()`,
/// or when the owning `Result` advances or calls `deinit()`.
pub const Row = struct {
    chunk: ChunkView,
    row_idx: usize,

    pub fn get(self: Row, comptime T: type, col_idx: usize) Error!T {
        return self.chunk.get(T, col_idx, self.row_idx);
    }

    pub fn isNull(self: Row, col_idx: usize) Error!bool {
        return self.chunk.isNull(col_idx, self.row_idx);
    }

    pub fn columnCount(self: Row) usize {
        return self.chunk.columnCount();
    }
};

fn isSupportedScalar(comptime T: type) bool {
    return switch (T) {
        bool, i8, i16, i32, i64, u8, u16, u32, u64, f32, f64 => true,
        else => false,
    };
}

fn readVectorCell(comptime T: type, vec: Vector, row_idx: usize) Error!T {
    if (T == Value) return vec.getValue(row_idx);
    if (T == []const u8) return (try vec.getString(row_idx)) orelse error.NullValue;
    if (T == ?[]const u8) return vec.getString(row_idx);
    switch (@typeInfo(T)) {
        .optional => |opt| {
            if (comptime !isSupportedScalar(opt.child)) {
                @compileError("unsupported column type for chunk cell read: " ++ @typeName(T));
            }
            return vec.getScalarWidened(opt.child, row_idx);
        },
        else => {
            if (comptime !isSupportedScalar(T)) {
                @compileError("unsupported column type for chunk cell read: " ++ @typeName(T));
            }
            return (try vec.getScalarWidened(T, row_idx)) orelse error.NullValue;
        },
    }
}

/// Owning wrapper over `duckdb_data_chunk`.
pub const DataChunk = struct {
    raw: ?c.duckdb_data_chunk,
    col_count: usize = 0,
    inline_types: [inline_type_cache_len]TypeId = @splat(.invalid),

    pub fn vectorSize() usize {
        return c_internal.vectorSize();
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

        return initFromRawLogicalTypes(raw_types);
    }

    /// Creates a `DataChunk` from caller-owned `LogicalType` handles without destroying them.
    pub fn initLogicalTypes(gpa: std.mem.Allocator, logical_types: []const LogicalType) Error!DataChunk {
        if (logical_types.len == 0) return error.InvalidArgument;
        const raw_types = try gpa.alloc(c.duckdb_logical_type, logical_types.len);
        defer gpa.free(raw_types);

        for (logical_types, 0..) |lt, i| {
            raw_types[i] = lt.raw orelse return error.InvalidArgument;
        }

        return initFromRawLogicalTypes(raw_types);
    }

    pub fn fromOwnedRaw(raw: c.duckdb_data_chunk) DataChunk {
        return .{
            .raw = raw,
            .col_count = @intCast(c.duckdb_data_chunk_get_column_count(raw)),
        };
    }

    pub fn deinit(self: *DataChunk) void {
        if (self.raw) |*ptr| {
            c.duckdb_destroy_data_chunk(ptr);
            self.raw = null;
        }
        self.col_count = 0;
        @memset(&self.inline_types, .invalid);
    }

    pub fn reset(self: *DataChunk) void {
        if (self.raw) |r| c.duckdb_data_chunk_reset(r);
    }

    pub fn columnCount(self: *const DataChunk) usize {
        return self.col_count;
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
        if (col_idx >= self.col_count) return error.IndexOutOfBounds;
        const raw_vec = c.duckdb_data_chunk_get_vector(r, col_idx);
        if (raw_vec == null) return error.InvalidArgument;
        if (col_idx < inline_type_cache_len and self.inline_types[col_idx] != .invalid) {
            return Vector.fromRawTyped(raw_vec, self.inline_types[col_idx], vectorSize());
        }
        return Vector.fromRaw(raw_vec, vectorSize());
    }

    pub fn view(self: *const DataChunk) ChunkView {
        return .{ .chunk = self, .row_count = self.size() };
    }

    pub fn get(self: *const DataChunk, comptime T: type, col_idx: usize, row_idx: usize) Error!T {
        return self.view().get(T, col_idx, row_idx);
    }

    pub fn isNull(self: *const DataChunk, col_idx: usize, row_idx: usize) Error!bool {
        const r = self.raw orelse return error.InvalidArgument;
        if (col_idx >= self.col_count) return error.IndexOutOfBounds;
        if (row_idx >= self.size()) return error.IndexOutOfBounds;
        const raw_vec = c.duckdb_data_chunk_get_vector(r, col_idx);
        if (raw_vec == null) return error.InvalidArgument;
        const words = c.duckdb_vector_get_validity(raw_vec) orelse return false;
        return !(ValidityMask{ .words = words }).isValid(row_idx);
    }

    pub fn sliceConst(self: *const DataChunk, comptime T: type, col_idx: usize) Error![]const T {
        return self.view().sliceConst(T, col_idx);
    }

    pub fn strings(self: *const DataChunk, col_idx: usize) Error!StringColumn {
        return self.view().strings(col_idx);
    }
};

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

    // Setting null via setValue zeros scalar slots consistently across scalar types.
    try v_i32.setValue(0, .null_val);
    try std.testing.expectEqual(Value.null_val, try v_i32.getValue(0));
    try std.testing.expect((try v_i32.getScalar(i32, 0)) == null);
    try std.testing.expectEqual(@as(i32, 0), (try v_i32.sliceConst(i32, 1))[0]);

    try v_bool.setValue(0, .null_val);
    try std.testing.expectEqual(@as(u8, 0), v_bool.rawData()[0]);
    try v_f64.setValue(0, .null_val);
    try std.testing.expectEqual(@as(f64, 0.0), (try v_f64.sliceConst(f64, 1))[0]);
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

test "Vector getScalarWidened supports lossless category-preserving widening" {
    const schema = [_]TypeId{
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
        .boolean,
    };

    var chunk = try DataChunk.initTypes(std.testing.allocator, &schema);
    defer chunk.deinit();

    const v_i8 = try chunk.vector(0);
    const v_i16 = try chunk.vector(1);
    const v_i32 = try chunk.vector(2);
    const v_i64 = try chunk.vector(3);
    const v_u8 = try chunk.vector(4);
    const v_u16 = try chunk.vector(5);
    const v_u32 = try chunk.vector(6);
    const v_u64 = try chunk.vector(7);
    const v_f32 = try chunk.vector(8);
    const v_f64 = try chunk.vector(9);
    const v_bool = try chunk.vector(10);

    try v_i8.setScalar(i8, 0, -42);
    try v_i8.setScalar(i8, 1, null);
    try v_i16.setScalar(i16, 0, -1234);
    try v_i32.setScalar(i32, 0, -100_000);
    try v_i64.setScalar(i64, 0, -9_000_000_000);

    try v_u8.setScalar(u8, 0, 250);
    try v_u8.setScalar(u8, 1, null);
    try v_u16.setScalar(u16, 0, 60_000);
    try v_u32.setScalar(u32, 0, 4_000_000_000);
    try v_u64.setScalar(u64, 0, 18_000_000_000_000);

    try v_f32.setScalar(f32, 0, 1.5);
    try v_f32.setScalar(f32, 1, null);
    try v_f64.setScalar(f64, 0, 3.25);
    try v_bool.setScalar(bool, 0, true);

    // Signed widening and exact matches.
    try std.testing.expectEqual(@as(?i16, -42), try v_i8.getScalarWidened(i16, 0));
    try std.testing.expectEqual(@as(?i32, -42), try v_i8.getScalarWidened(i32, 0));
    try std.testing.expectEqual(@as(?i64, -42), try v_i8.getScalarWidened(i64, 0));
    try std.testing.expectEqual(@as(?i64, null), try v_i8.getScalarWidened(i64, 1));
    try std.testing.expectEqual(@as(?i32, -1234), try v_i16.getScalarWidened(i32, 0));
    try std.testing.expectEqual(@as(?i64, -1234), try v_i16.getScalarWidened(i64, 0));
    try std.testing.expectEqual(@as(?i64, -100_000), try v_i32.getScalarWidened(i64, 0));
    try std.testing.expectEqual(@as(?i64, -9_000_000_000), try v_i64.getScalarWidened(i64, 0));

    // Unsigned widening and exact matches.
    try std.testing.expectEqual(@as(?u16, 250), try v_u8.getScalarWidened(u16, 0));
    try std.testing.expectEqual(@as(?u32, 250), try v_u8.getScalarWidened(u32, 0));
    try std.testing.expectEqual(@as(?u64, 250), try v_u8.getScalarWidened(u64, 0));
    try std.testing.expectEqual(@as(?u64, null), try v_u8.getScalarWidened(u64, 1));
    try std.testing.expectEqual(@as(?u32, 60_000), try v_u16.getScalarWidened(u32, 0));
    try std.testing.expectEqual(@as(?u64, 60_000), try v_u16.getScalarWidened(u64, 0));
    try std.testing.expectEqual(@as(?u64, 4_000_000_000), try v_u32.getScalarWidened(u64, 0));
    try std.testing.expectEqual(@as(?u64, 18_000_000_000_000), try v_u64.getScalarWidened(u64, 0));

    // Floating-point widening and exact matches.
    try std.testing.expectEqual(@as(?f64, 1.5), try v_f32.getScalarWidened(f64, 0));
    try std.testing.expectEqual(@as(?f64, null), try v_f32.getScalarWidened(f64, 1));
    try std.testing.expectEqual(@as(?f64, 3.25), try v_f64.getScalarWidened(f64, 0));
    try std.testing.expectEqual(@as(?bool, true), try v_bool.getScalarWidened(bool, 0));

    // Reject narrowing and cross-category conversions (including on NULL rows).
    try std.testing.expectError(error.TypeMismatch, v_i64.getScalarWidened(i32, 0));
    try std.testing.expectError(error.TypeMismatch, v_i32.getScalarWidened(i16, 0));
    try std.testing.expectError(error.TypeMismatch, v_u32.getScalarWidened(u16, 0));
    try std.testing.expectError(error.TypeMismatch, v_f64.getScalarWidened(f32, 0));
    try std.testing.expectError(error.TypeMismatch, v_i8.getScalarWidened(f64, 0));
    try std.testing.expectError(error.TypeMismatch, v_i32.getScalarWidened(f64, 0));
    try std.testing.expectError(error.TypeMismatch, v_u8.getScalarWidened(i16, 0));
    try std.testing.expectError(error.TypeMismatch, v_i8.getScalarWidened(u16, 0));
    try std.testing.expectError(error.TypeMismatch, v_i8.getScalarWidened(f64, 1));
    try std.testing.expectError(error.TypeMismatch, v_bool.getScalarWidened(u8, 0));
    try std.testing.expectError(error.ChunkCapacityExceeded, v_i8.getScalarWidened(i64, chunk.capacity()));
}

test "Vector sliceMut, writeSlice, writeOptionals, and lazy validity allocation" {
    var chunk = try DataChunk.initTypes(std.testing.allocator, &.{.bigint});
    defer chunk.deinit();

    const vec = try chunk.vector(0);
    try std.testing.expect(vec.rawValidity() == null);

    const raw_dst = try vec.sliceMut(i64, 4);
    raw_dst[0] = 10;
    raw_dst[1] = 20;
    raw_dst[2] = 30;
    raw_dst[3] = 40;
    try std.testing.expect(vec.rawValidity() == null);
    try std.testing.expectEqualSlices(i64, &.{ 10, 20, 30, 40 }, try vec.sliceConst(i64, 4));

    try vec.writeSlice(i64, &.{ 1, 2, 3, 4 });
    try std.testing.expect(vec.rawValidity() == null);
    try std.testing.expectEqualSlices(i64, &.{ 1, 2, 3, 4 }, try vec.sliceConst(i64, 4));

    try vec.writeOptionals(i64, &.{ 5, 6, 7, 8 });
    try std.testing.expect(vec.rawValidity() == null);
    try std.testing.expectEqual(@as(?i64, 7), try vec.getScalar(i64, 2));

    try vec.writeOptionals(i64, &.{ 9, null, 11, null });
    try std.testing.expect(vec.rawValidity() != null);
    try std.testing.expectEqual(@as(?i64, 9), try vec.getScalar(i64, 0));
    try std.testing.expectEqual(@as(?i64, null), try vec.getScalar(i64, 1));
    try std.testing.expectEqual(@as(?i64, 11), try vec.getScalar(i64, 2));
    try std.testing.expectEqual(@as(?i64, null), try vec.getScalar(i64, 3));

    try vec.writeOptionals(i64, &.{ null, 22, null, 44 });
    try std.testing.expectEqual(@as(?i64, null), try vec.getScalar(i64, 0));
    try std.testing.expectEqual(@as(?i64, 22), try vec.getScalar(i64, 1));
    try std.testing.expectEqual(@as(?i64, null), try vec.getScalar(i64, 2));
    try std.testing.expectEqual(@as(?i64, 44), try vec.getScalar(i64, 3));

    try vec.writeSlice(i64, &.{ 100, 200, 300, 400 });
    try std.testing.expectEqual(@as(?i64, 100), try vec.getScalar(i64, 0));
    try std.testing.expectEqual(@as(?i64, 200), try vec.getScalar(i64, 1));
    try std.testing.expectEqual(@as(?i64, 300), try vec.getScalar(i64, 2));
    try std.testing.expectEqual(@as(?i64, 400), try vec.getScalar(i64, 3));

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
    const long_jp = "東京都渋谷区でDuckDBのテスト";
    const embedded_nul = "a\x00b";

    const samples = [_]?[]const u8{
        "",
        "abc",
        "東京",
        "0123456789ab",
        "0123456789abc",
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

    chunk.reset();
    try std.testing.expect(v_str.rawValidity() == null);
    const non_null_strings = [_][]const u8{ "", "hi", "0123456789ab", "0123456789abc" };
    try v_str.writeStrings(&non_null_strings);
    try std.testing.expect(v_str.rawValidity() == null);
    for (non_null_strings, 0..) |exp, row| {
        try std.testing.expectEqualStrings(exp, (try v_str.getString(row)).?);
    }

    try v_str.setOptionalString(1, null);
    try std.testing.expect((try v_str.getString(1)) == null);
    try v_str.setOptionalString(1, "restored");
    try std.testing.expectEqualStrings("restored", (try v_str.getString(1)).?);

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

    try std.testing.expectError(error.InvalidArgument, v_str.setString(0, invalid_bytes));
    try std.testing.expect(v_str.rawValidity() == null);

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

    try v_str.setOptionalString(1, null);
    try std.testing.expect(v_str.rawValidity() != null);
    try std.testing.expectError(
        error.InvalidArgument,
        v_str.writeOptionalStrings(&.{ "overwrite", "now_valid", invalid_bytes }),
    );
    try std.testing.expectEqualStrings("sentinel_value", (try v_str.getString(0)).?);
    try std.testing.expect((try v_str.getString(1)) == null);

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
    try std.testing.expectError(error.InvalidArgument, initFromRawLogicalTypes(&.{}));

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

test "DataChunk, ChunkView, Row, and StringColumn typed reads, null checks, widening, and bounds" {
    const schema = [_]TypeId{ .integer, .bigint, .double, .boolean, .varchar, .blob };
    var chunk = try DataChunk.initTypes(std.testing.allocator, &schema);
    defer chunk.deinit();

    const v_i32 = try chunk.vector(0);
    const v_i64 = try chunk.vector(1);
    const v_f64 = try chunk.vector(2);
    const v_bool = try chunk.vector(3);
    const v_str = try chunk.vector(4);
    const v_blob = try chunk.vector(5);

    try v_i32.setScalar(i32, 0, -7);
    try v_i32.setScalar(i32, 1, null);
    try v_i64.setScalar(i64, 0, 123456);
    try v_i64.setScalar(i64, 1, 99);
    try v_f64.setScalar(f64, 0, 2.5);
    try v_f64.setScalar(f64, 1, null);
    try v_bool.setScalar(bool, 0, true);
    try v_bool.setScalar(bool, 1, false);
    try v_str.setOptionalString(0, "hello");
    try v_str.setOptionalString(1, null);
    try v_blob.setBlob(0, "\x00\xff");
    try v_blob.setOptionalBlob(1, null);
    try chunk.setSize(2);

    const cv = chunk.view();
    try std.testing.expectEqual(@as(usize, 2), cv.size());
    try std.testing.expectEqual(@as(usize, 6), cv.columnCount());
    try std.testing.expectEqual(TypeId.integer, (try cv.vector(0)).typeId());

    // Exact and widened reads on DataChunk and ChunkView.
    try std.testing.expectEqual(@as(i32, -7), try chunk.get(i32, 0, 0));
    try std.testing.expectEqual(@as(i64, -7), try chunk.get(i64, 0, 0));
    try std.testing.expectEqual(@as(?i64, -7), try cv.get(?i64, 0, 0));
    try std.testing.expectEqual(@as(?i64, null), try cv.get(?i64, 0, 1));
    try std.testing.expectError(error.NullValue, chunk.get(i32, 0, 1));
    try std.testing.expectError(error.NullValue, cv.get(i64, 0, 1));
    try std.testing.expectEqual(@as(f64, 2.5), try cv.get(f64, 2, 0));
    try std.testing.expectEqual(@as(bool, true), try cv.get(bool, 3, 0));
    try std.testing.expectEqualStrings("hello", try chunk.get([]const u8, 4, 0));
    try std.testing.expectEqualStrings("hello", (try cv.get(?[]const u8, 4, 0)).?);
    try std.testing.expectEqual(@as(?[]const u8, null), try cv.get(?[]const u8, 4, 1));
    try std.testing.expectError(error.NullValue, cv.get([]const u8, 4, 1));

    // Value reads.
    try std.testing.expectEqual(Value{ .int32 = -7 }, try chunk.get(Value, 0, 0));
    try std.testing.expectEqual(Value.null_val, try chunk.get(Value, 0, 1));
    try std.testing.expectEqualSlices(u8, "\x00\xff", (try cv.get(Value, 5, 0)).blob);
    try std.testing.expectEqual(Value.null_val, try cv.get(Value, 5, 1));

    // isNull checks.
    try std.testing.expect(!(try chunk.isNull(0, 0)));
    try std.testing.expect(try chunk.isNull(0, 1));
    try std.testing.expect(!(try cv.isNull(4, 0)));
    try std.testing.expect(try cv.isNull(4, 1));

    // sliceConst and StringColumn.
    try std.testing.expectEqualSlices(i64, &.{ 123456, 99 }, try chunk.sliceConst(i64, 1));
    try std.testing.expectEqualSlices(i64, &.{ 123456, 99 }, try cv.sliceConst(i64, 1));
    const strs = try chunk.strings(4);
    try std.testing.expectEqualStrings("hello", try strs.get(0));
    try std.testing.expectError(error.NullValue, strs.get(1));
    try std.testing.expectEqualStrings("hello", (try strs.getOptional(0)).?);
    try std.testing.expectEqual(@as(?[]const u8, null), try strs.getOptional(1));
    try std.testing.expectError(error.IndexOutOfBounds, strs.get(2));
    try std.testing.expectError(error.IndexOutOfBounds, strs.getOptional(2));
    try std.testing.expectError(error.TypeMismatch, chunk.strings(0));
    try std.testing.expectError(error.TypeMismatch, cv.strings(5));

    // Row wrapper.
    const row0: Row = .{ .chunk = cv, .row_idx = 0 };
    const row1: Row = .{ .chunk = cv, .row_idx = 1 };
    try std.testing.expectEqual(@as(usize, 6), row0.columnCount());
    try std.testing.expectEqual(@as(i64, -7), try row0.get(i64, 0));
    try std.testing.expectEqualStrings("hello", try row0.get([]const u8, 4));
    try std.testing.expect(!(try row0.isNull(0)));
    try std.testing.expect(try row1.isNull(0));
    try std.testing.expectError(error.NullValue, row1.get(i32, 0));
    try std.testing.expectEqual(@as(?i32, null), try row1.get(?i32, 0));

    // TypeMismatch (narrowing / cross-category / non-varchar string).
    try std.testing.expectError(error.TypeMismatch, cv.get(i32, 1, 0));
    try std.testing.expectError(error.TypeMismatch, cv.get(f64, 0, 0));
    try std.testing.expectError(error.TypeMismatch, cv.get([]const u8, 0, 0));
    try std.testing.expectError(error.TypeMismatch, cv.get(?[]const u8, 5, 0));
    try std.testing.expectError(error.TypeMismatch, cv.sliceConst(i32, 1));

    // Bounds checks (col_idx checked before row_idx).
    try std.testing.expectError(error.IndexOutOfBounds, cv.get(i32, 6, 0));
    try std.testing.expectError(error.IndexOutOfBounds, cv.get(i32, 0, 2));
    try std.testing.expectError(error.IndexOutOfBounds, cv.isNull(6, 0));
    try std.testing.expectError(error.IndexOutOfBounds, cv.isNull(0, 2));
    try std.testing.expectError(error.IndexOutOfBounds, chunk.isNull(6, 99));
    try std.testing.expectError(error.IndexOutOfBounds, chunk.isNull(0, 2));

    // Closed-handle errors.
    chunk.deinit();
    try std.testing.expectError(error.InvalidArgument, chunk.get(i32, 0, 0));
    try std.testing.expectError(error.InvalidArgument, chunk.isNull(0, 0));
    try std.testing.expectError(error.InvalidArgument, chunk.sliceConst(i32, 0));
    try std.testing.expectError(error.InvalidArgument, chunk.strings(0));
}
