const c_internal = @import("c.zig");
const c = c_internal.c;
const Error = @import("error.zig").Error;
const types = @import("types.zig");
const TypeId = types.TypeId;
const LogicalType = types.LogicalType;
const Value = types.Value;
const ValidityMask = @import("validity.zig").ValidityMask;

/// Non-owning borrowed view over a single column vector inside a `DataChunk`.
/// Invalidated when the parent `DataChunk` calls `reset()` or `deinit()`.
/// Only immutable vector metadata (`type_id`, `capacity`) is cached; data and
/// validity pointers are always fetched live from DuckDB so `chunk.reset()`
/// does not leave stale pointers.
pub const Vector = struct {
    raw: c.duckdb_vector,
    type_id: TypeId,
    capacity: usize,

    pub fn fromRaw(raw: c.duckdb_vector, capacity: usize) Vector {
        var lt = c.duckdb_vector_get_column_type(raw);
        defer if (lt != null) c.duckdb_destroy_logical_type(&lt);
        return .{
            .raw = raw,
            .type_id = if (lt != null) TypeId.fromRaw(c.duckdb_get_type_id(lt)) else .invalid,
            .capacity = capacity,
        };
    }

    pub inline fn fromRawTyped(raw: c.duckdb_vector, type_id: TypeId, capacity: usize) Vector {
        return .{
            .raw = raw,
            .type_id = type_id,
            .capacity = capacity,
        };
    }

    pub inline fn typeId(self: Vector) TypeId {
        return self.type_id;
    }

    pub fn logicalType(self: Vector) Error!LogicalType {
        const lt = c.duckdb_vector_get_column_type(self.raw);
        if (lt == null) return error.InvalidArgument;
        return LogicalType.fromOwnedRaw(lt);
    }

    pub inline fn rawData(self: Vector) [*]u8 {
        return @ptrCast(c.duckdb_vector_get_data(self.raw).?);
    }

    pub inline fn rawValidity(self: Vector) ?[*]u64 {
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
        if (self.type_id != TypeId.fromZigType(T)) return error.TypeMismatch;
        if (len > self.capacity) return error.ChunkCapacityExceeded;
        const base = try self.typedDataPtr(T);
        return base[0..len];
    }

    /// Returns a read-only zero-copy slice over the vector's backing buffer.
    /// For `bool`, callers should check `isValid(row)` before dereferencing or use
    /// `getScalar(bool, row)` so uninitialized NULL slots cannot trigger non-0/1 `bool` UB.
    pub fn sliceConst(self: Vector, comptime T: type, len: usize) Error![]const T {
        if (self.type_id != TypeId.fromZigType(T)) return error.TypeMismatch;
        if (len > self.capacity) return error.ChunkCapacityExceeded;
        const base = try self.typedDataPtr(T);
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
        if (self.type_id != TypeId.fromZigType(T)) return error.TypeMismatch;
        if (row >= self.capacity) return error.ChunkCapacityExceeded;
        const base = try self.typedDataPtr(T);
        if (value) |v| {
            base[row] = v;
            self.setValid(row);
        } else {
            base[row] = defaultScalar(T);
            self.setNull(row);
        }
    }

    pub fn getScalar(self: Vector, comptime T: type, row: usize) Error!?T {
        if (self.type_id != TypeId.fromZigType(T)) return error.TypeMismatch;
        if (row >= self.capacity) return error.ChunkCapacityExceeded;
        if (!self.isValid(row)) return null;
        if (T == bool) {
            const base = try self.dataPtr();
            return base[row] != 0;
        }
        const base = try self.typedDataPtr(T);
        return base[row];
    }

    /// Reads a scalar value with lossless category-preserving widening:
    /// signed (`i8`->`i16`->`i32`->`i64`), unsigned (`u8`->`u16`->`u32`->`u64`),
    /// and floating-point (`f32`->`f64`). Rejects narrowing and cross-category conversions.
    pub fn getScalarWidened(self: Vector, comptime T: type, row: usize) Error!?T {
        if (self.type_id == TypeId.fromZigType(T)) return self.getScalar(T, row);
        return switch (T) {
            i16 => switch (self.type_id) {
                .tinyint => self.readWidened(i8, T, row),
                else => error.TypeMismatch,
            },
            i32 => switch (self.type_id) {
                .tinyint => self.readWidened(i8, T, row),
                .smallint => self.readWidened(i16, T, row),
                else => error.TypeMismatch,
            },
            i64 => switch (self.type_id) {
                .tinyint => self.readWidened(i8, T, row),
                .smallint => self.readWidened(i16, T, row),
                .integer => self.readWidened(i32, T, row),
                else => error.TypeMismatch,
            },
            u16 => switch (self.type_id) {
                .utinyint => self.readWidened(u8, T, row),
                else => error.TypeMismatch,
            },
            u32 => switch (self.type_id) {
                .utinyint => self.readWidened(u8, T, row),
                .usmallint => self.readWidened(u16, T, row),
                else => error.TypeMismatch,
            },
            u64 => switch (self.type_id) {
                .utinyint => self.readWidened(u8, T, row),
                .usmallint => self.readWidened(u16, T, row),
                .uinteger => self.readWidened(u32, T, row),
                else => error.TypeMismatch,
            },
            f64 => switch (self.type_id) {
                .float => self.readWidened(f32, T, row),
                else => error.TypeMismatch,
            },
            else => error.TypeMismatch,
        };
    }

    pub fn setString(self: Vector, row: usize, bytes: []const u8) Error!void {
        try self.setBytesChecked(.varchar, row, bytes);
    }

    pub fn setOptionalString(self: Vector, row: usize, maybe_bytes: ?[]const u8) Error!void {
        if (self.type_id != .varchar) return error.TypeMismatch;
        if (row >= self.capacity) return error.ChunkCapacityExceeded;
        if (maybe_bytes) |bytes| {
            try validateUtf8(bytes);
            self.assignStringBytes(row, bytes);
            self.setValid(row);
        } else {
            self.setNull(row);
        }
    }

    pub fn writeStrings(self: Vector, values: []const []const u8) Error!void {
        if (self.type_id != .varchar) return error.TypeMismatch;
        if (values.len > self.capacity) return error.ChunkCapacityExceeded;
        for (values) |bytes| {
            try validateUtf8(bytes);
        }
        for (values, 0..) |bytes, row| {
            self.assignStringBytes(row, bytes);
        }
        if (self.rawValidity()) |words| {
            (ValidityMask{ .words = words }).setAllValid(values.len);
        }
    }

    pub fn writeOptionalStrings(self: Vector, values: []const ?[]const u8) Error!void {
        if (self.type_id != .varchar) return error.TypeMismatch;
        if (values.len > self.capacity) return error.ChunkCapacityExceeded;
        for (values) |maybe_bytes| {
            if (maybe_bytes) |bytes| {
                try validateUtf8(bytes);
            }
        }
        var mask: ?ValidityMask = if (self.rawValidity()) |words| .{ .words = words } else null;
        for (values, 0..) |maybe_bytes, row| {
            if (maybe_bytes) |bytes| {
                self.assignStringBytes(row, bytes);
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
        if (self.type_id != .blob) return error.TypeMismatch;
        if (row >= self.capacity) return error.ChunkCapacityExceeded;
        if (maybe_bytes) |bytes| {
            self.assignStringBytes(row, bytes);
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
        if (row >= self.capacity) return error.ChunkCapacityExceeded;
        switch (value) {
            .null_val => {
                try self.zeroScalarSlot(row);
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
        if (row >= self.capacity) return error.ChunkCapacityExceeded;
        if (!self.isValid(row)) return .null_val;
        return switch (self.type_id) {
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

    inline fn dataPtr(self: Vector) Error![*]u8 {
        const raw = c.duckdb_vector_get_data(self.raw) orelse return error.InvalidArgument;
        return @ptrCast(raw);
    }

    inline fn typedDataPtr(self: Vector, comptime T: type) Error![*]T {
        const raw = c.duckdb_vector_get_data(self.raw) orelse return error.InvalidArgument;
        return @ptrCast(@alignCast(raw));
    }

    inline fn assignStringBytes(self: Vector, row: usize, bytes: []const u8) void {
        c.duckdb_unsafe_vector_assign_string_element_len(
            self.raw,
            row,
            c_internal.emptySafePtr(bytes),
            bytes.len,
        );
    }

    fn zeroScalarSlot(self: Vector, row: usize) Error!void {
        switch (self.type_id) {
            .boolean => (try self.dataPtr())[row] = 0,
            .tinyint => (try self.typedDataPtr(i8))[row] = 0,
            .smallint => (try self.typedDataPtr(i16))[row] = 0,
            .integer => (try self.typedDataPtr(i32))[row] = 0,
            .bigint => (try self.typedDataPtr(i64))[row] = 0,
            .utinyint => (try self.typedDataPtr(u8))[row] = 0,
            .usmallint => (try self.typedDataPtr(u16))[row] = 0,
            .uinteger => (try self.typedDataPtr(u32))[row] = 0,
            .ubigint => (try self.typedDataPtr(u64))[row] = 0,
            .float => (try self.typedDataPtr(f32))[row] = 0,
            .double => (try self.typedDataPtr(f64))[row] = 0,
            else => {},
        }
    }

    fn readWidened(self: Vector, comptime Src: type, comptime Dst: type, row: usize) Error!?Dst {
        const val = (try self.getScalar(Src, row)) orelse return null;
        return @as(Dst, val);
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
        if (self.type_id != expected_type) return error.TypeMismatch;
        if (row >= self.capacity) return error.ChunkCapacityExceeded;
        if (expected_type == .varchar) {
            try validateUtf8(bytes);
        }
        self.assignStringBytes(row, bytes);
        self.setValid(row);
    }

    fn getBytesChecked(self: Vector, expected_type: TypeId, row: usize) Error!?[]const u8 {
        if (self.type_id != expected_type) return error.TypeMismatch;
        if (row >= self.capacity) return error.ChunkCapacityExceeded;
        if (!self.isValid(row)) return null;
        // Index in-place: inlined duckdb_string_t (<=12B) lives inside the vector buffer.
        const base = try self.typedDataPtr(c.duckdb_string_t);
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
