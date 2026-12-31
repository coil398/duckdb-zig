const std = @import("std");
const c = @import("c.zig").c;
const Error = @import("error.zig").Error;

pub const TypeId = enum(u32) {
    invalid = 0,
    boolean = 1,
    tinyint = 2,
    smallint = 3,
    integer = 4,
    bigint = 5,
    utinyint = 6,
    usmallint = 7,
    uinteger = 8,
    ubigint = 9,
    float = 10,
    double = 11,
    timestamp = 12,
    date = 13,
    time = 14,
    interval = 15,
    hugeint = 16,
    varchar = 17,
    blob = 18,
    decimal = 19,
    timestamp_s = 20,
    timestamp_ms = 21,
    timestamp_ns = 22,
    @"enum" = 23,
    list = 24,
    @"struct" = 25,
    map = 26,
    uuid = 27,
    @"union" = 28,
    bit = 29,
    time_tz = 30,
    timestamp_tz = 31,
    uhugeint = 32,
    array = 33,
    any = 34,
    bignum = 35,
    sqlnull = 36,
    string_literal = 37,
    integer_literal = 38,
    time_ns = 39,
    geometry = 40,
    variant = 41,
    timestamp_tz_ns = 42,

    pub fn fromRaw(raw: c.duckdb_type) TypeId {
        return switch (raw) {
            c.DUCKDB_TYPE_INVALID => .invalid,
            c.DUCKDB_TYPE_BOOLEAN => .boolean,
            c.DUCKDB_TYPE_TINYINT => .tinyint,
            c.DUCKDB_TYPE_SMALLINT => .smallint,
            c.DUCKDB_TYPE_INTEGER => .integer,
            c.DUCKDB_TYPE_BIGINT => .bigint,
            c.DUCKDB_TYPE_UTINYINT => .utinyint,
            c.DUCKDB_TYPE_USMALLINT => .usmallint,
            c.DUCKDB_TYPE_UINTEGER => .uinteger,
            c.DUCKDB_TYPE_UBIGINT => .ubigint,
            c.DUCKDB_TYPE_FLOAT => .float,
            c.DUCKDB_TYPE_DOUBLE => .double,
            c.DUCKDB_TYPE_TIMESTAMP => .timestamp,
            c.DUCKDB_TYPE_DATE => .date,
            c.DUCKDB_TYPE_TIME => .time,
            c.DUCKDB_TYPE_INTERVAL => .interval,
            c.DUCKDB_TYPE_HUGEINT => .hugeint,
            c.DUCKDB_TYPE_VARCHAR => .varchar,
            c.DUCKDB_TYPE_BLOB => .blob,
            c.DUCKDB_TYPE_DECIMAL => .decimal,
            c.DUCKDB_TYPE_TIMESTAMP_S => .timestamp_s,
            c.DUCKDB_TYPE_TIMESTAMP_MS => .timestamp_ms,
            c.DUCKDB_TYPE_TIMESTAMP_NS => .timestamp_ns,
            c.DUCKDB_TYPE_ENUM => .@"enum",
            c.DUCKDB_TYPE_LIST => .list,
            c.DUCKDB_TYPE_STRUCT => .@"struct",
            c.DUCKDB_TYPE_MAP => .map,
            c.DUCKDB_TYPE_UUID => .uuid,
            c.DUCKDB_TYPE_UNION => .@"union",
            c.DUCKDB_TYPE_BIT => .bit,
            c.DUCKDB_TYPE_TIME_TZ => .time_tz,
            c.DUCKDB_TYPE_TIMESTAMP_TZ => .timestamp_tz,
            c.DUCKDB_TYPE_UHUGEINT => .uhugeint,
            c.DUCKDB_TYPE_ARRAY => .array,
            c.DUCKDB_TYPE_ANY => .any,
            c.DUCKDB_TYPE_BIGNUM => .bignum,
            c.DUCKDB_TYPE_SQLNULL => .sqlnull,
            c.DUCKDB_TYPE_STRING_LITERAL => .string_literal,
            c.DUCKDB_TYPE_INTEGER_LITERAL => .integer_literal,
            c.DUCKDB_TYPE_TIME_NS => .time_ns,
            c.DUCKDB_TYPE_GEOMETRY => .geometry,
            c.DUCKDB_TYPE_VARIANT => .variant,
            c.DUCKDB_TYPE_TIMESTAMP_TZ_NS => .timestamp_tz_ns,
            else => .invalid,
        };
    }

    pub fn toRaw(self: TypeId) c.duckdb_type {
        return @backingInt(self);
    }

    pub fn fromZigType(comptime T: type) TypeId {
        return switch (T) {
            bool => .boolean,
            i8 => .tinyint,
            i16 => .smallint,
            i32 => .integer,
            i64 => .bigint,
            u8 => .utinyint,
            u16 => .usmallint,
            u32 => .uinteger,
            u64 => .ubigint,
            f32 => .float,
            f64 => .double,
            else => @compileError("unsupported scalar Zig type for DuckDB TypeId: " ++ @typeName(T)),
        };
    }
};

pub const LogicalType = struct {
    raw: ?c.duckdb_logical_type,

    pub fn init(type_id: TypeId) Error!LogicalType {
        if (type_id == .invalid) return error.InvalidArgument;
        var created = c.duckdb_create_logical_type(type_id.toRaw());
        if (created == null) return error.OutOfMemory;
        if (c.duckdb_get_type_id(created) == c.DUCKDB_TYPE_INVALID) {
            c.duckdb_destroy_logical_type(&created);
            return error.InvalidArgument;
        }
        return .{ .raw = created };
    }

    pub fn fromOwnedRaw(raw: c.duckdb_logical_type) LogicalType {
        return .{ .raw = raw };
    }

    pub fn deinit(self: *LogicalType) void {
        if (self.raw) |*ptr| {
            c.duckdb_destroy_logical_type(ptr);
            self.raw = null;
        }
    }

    pub fn typeId(self: LogicalType) TypeId {
        const ptr = self.raw orelse return .invalid;
        return TypeId.fromRaw(c.duckdb_get_type_id(ptr));
    }
};

pub const Value = union(enum) {
    null_val,
    boolean: bool,
    int8: i8,
    int16: i16,
    int32: i32,
    int64: i64,
    uint8: u8,
    uint16: u16,
    uint32: u32,
    uint64: u64,
    float32: f32,
    float64: f64,
    varchar: []const u8,
    blob: []const u8,
};

pub const ReturnType = enum(u32) {
    invalid = 0,
    changed_rows = 1,
    nothing = 2,
    query_result = 3,

    pub fn fromRaw(raw: c.duckdb_result_type) ReturnType {
        return switch (raw) {
            c.DUCKDB_RESULT_TYPE_INVALID => .invalid,
            c.DUCKDB_RESULT_TYPE_CHANGED_ROWS => .changed_rows,
            c.DUCKDB_RESULT_TYPE_NOTHING => .nothing,
            c.DUCKDB_RESULT_TYPE_QUERY_RESULT => .query_result,
            else => .invalid,
        };
    }
};

pub const StatementType = enum(u32) {
    invalid = 0,
    select = 1,
    insert = 2,
    update = 3,
    explain = 4,
    delete = 5,
    prepare = 6,
    create = 7,
    execute = 8,
    alter = 9,
    transaction = 10,
    copy = 11,
    analyze = 12,
    variable_set = 13,
    create_func = 14,
    drop = 15,
    @"export" = 16,
    pragma = 17,
    vacuum = 18,
    call = 19,
    set = 20,
    load = 21,
    relation = 22,
    extension = 23,
    logical_plan = 24,
    attach = 25,
    detach = 26,
    multi = 27,
    copy_database = 28,
    update_extensions = 29,
    merge_into = 30,

    pub fn fromRaw(raw: c.duckdb_statement_type) StatementType {
        return switch (raw) {
            c.DUCKDB_STATEMENT_TYPE_INVALID => .invalid,
            c.DUCKDB_STATEMENT_TYPE_SELECT => .select,
            c.DUCKDB_STATEMENT_TYPE_INSERT => .insert,
            c.DUCKDB_STATEMENT_TYPE_UPDATE => .update,
            c.DUCKDB_STATEMENT_TYPE_EXPLAIN => .explain,
            c.DUCKDB_STATEMENT_TYPE_DELETE => .delete,
            c.DUCKDB_STATEMENT_TYPE_PREPARE => .prepare,
            c.DUCKDB_STATEMENT_TYPE_CREATE => .create,
            c.DUCKDB_STATEMENT_TYPE_EXECUTE => .execute,
            c.DUCKDB_STATEMENT_TYPE_ALTER => .alter,
            c.DUCKDB_STATEMENT_TYPE_TRANSACTION => .transaction,
            c.DUCKDB_STATEMENT_TYPE_COPY => .copy,
            c.DUCKDB_STATEMENT_TYPE_ANALYZE => .analyze,
            c.DUCKDB_STATEMENT_TYPE_VARIABLE_SET => .variable_set,
            c.DUCKDB_STATEMENT_TYPE_CREATE_FUNC => .create_func,
            c.DUCKDB_STATEMENT_TYPE_DROP => .drop,
            c.DUCKDB_STATEMENT_TYPE_EXPORT => .@"export",
            c.DUCKDB_STATEMENT_TYPE_PRAGMA => .pragma,
            c.DUCKDB_STATEMENT_TYPE_VACUUM => .vacuum,
            c.DUCKDB_STATEMENT_TYPE_CALL => .call,
            c.DUCKDB_STATEMENT_TYPE_SET => .set,
            c.DUCKDB_STATEMENT_TYPE_LOAD => .load,
            c.DUCKDB_STATEMENT_TYPE_RELATION => .relation,
            c.DUCKDB_STATEMENT_TYPE_EXTENSION => .extension,
            c.DUCKDB_STATEMENT_TYPE_LOGICAL_PLAN => .logical_plan,
            c.DUCKDB_STATEMENT_TYPE_ATTACH => .attach,
            c.DUCKDB_STATEMENT_TYPE_DETACH => .detach,
            c.DUCKDB_STATEMENT_TYPE_MULTI => .multi,
            c.DUCKDB_STATEMENT_TYPE_COPY_DATABASE => .copy_database,
            c.DUCKDB_STATEMENT_TYPE_UPDATE_EXTENSIONS => .update_extensions,
            c.DUCKDB_STATEMENT_TYPE_MERGE_INTO => .merge_into,
            else => .invalid,
        };
    }
};

test "TypeId round-trips through raw duckdb_type" {
    const ids = [_]TypeId{
        .invalid,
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
        .timestamp_tz_ns,
    };
    for (ids) |id| {
        try std.testing.expectEqual(id, TypeId.fromRaw(id.toRaw()));
    }
    try std.testing.expectEqual(TypeId.invalid, TypeId.fromRaw(@intCast(999)));
}

test "TypeId.fromZigType maps supported scalar types" {
    try std.testing.expectEqual(TypeId.boolean, TypeId.fromZigType(bool));
    try std.testing.expectEqual(TypeId.tinyint, TypeId.fromZigType(i8));
    try std.testing.expectEqual(TypeId.smallint, TypeId.fromZigType(i16));
    try std.testing.expectEqual(TypeId.integer, TypeId.fromZigType(i32));
    try std.testing.expectEqual(TypeId.bigint, TypeId.fromZigType(i64));
    try std.testing.expectEqual(TypeId.utinyint, TypeId.fromZigType(u8));
    try std.testing.expectEqual(TypeId.usmallint, TypeId.fromZigType(u16));
    try std.testing.expectEqual(TypeId.uinteger, TypeId.fromZigType(u32));
    try std.testing.expectEqual(TypeId.ubigint, TypeId.fromZigType(u64));
    try std.testing.expectEqual(TypeId.float, TypeId.fromZigType(f32));
    try std.testing.expectEqual(TypeId.double, TypeId.fromZigType(f64));
}

test "LogicalType init, typeId, and idempotent deinit" {
    try std.testing.expectError(error.InvalidArgument, LogicalType.init(.invalid));
    const parameterized = [_]TypeId{
        .decimal,
        .@"enum",
        .list,
        .@"struct",
        .map,
        .array,
        .@"union",
    };
    for (parameterized) |tid| {
        try std.testing.expectError(error.InvalidArgument, LogicalType.init(tid));
    }

    var lt = try LogicalType.init(.bigint);
    defer lt.deinit();
    try std.testing.expectEqual(TypeId.bigint, lt.typeId());

    lt.deinit();
    try std.testing.expectEqual(TypeId.invalid, lt.typeId());
    lt.deinit();
    try std.testing.expectEqual(TypeId.invalid, lt.typeId());
}

test "ReturnType and StatementType fromRaw" {
    try std.testing.expectEqual(ReturnType.query_result, ReturnType.fromRaw(c.DUCKDB_RESULT_TYPE_QUERY_RESULT));
    try std.testing.expectEqual(ReturnType.changed_rows, ReturnType.fromRaw(c.DUCKDB_RESULT_TYPE_CHANGED_ROWS));
    try std.testing.expectEqual(ReturnType.invalid, ReturnType.fromRaw(@intCast(99)));

    try std.testing.expectEqual(StatementType.select, StatementType.fromRaw(c.DUCKDB_STATEMENT_TYPE_SELECT));
    try std.testing.expectEqual(StatementType.merge_into, StatementType.fromRaw(c.DUCKDB_STATEMENT_TYPE_MERGE_INTO));
    try std.testing.expectEqual(StatementType.invalid, StatementType.fromRaw(@intCast(99)));
}
