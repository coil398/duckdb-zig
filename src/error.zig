const std = @import("std");
const c = @import("c.zig").c;

pub const Error = error{
    OpenFailed,
    ConfigFailed,
    ConnectFailed,
    QueryFailed,
    PrepareFailed,
    BindFailed,
    ExecutionFailed,
    AppenderFailed,
    FlushFailed,
    CloseFailed,
    TypeMismatch,
    IndexOutOfBounds,
    ChunkCapacityExceeded,
    InvalidArgument,
    OutOfMemory,
};

pub const ErrorType = enum(u32) {
    invalid = 0,
    out_of_range = 1,
    conversion = 2,
    unknown_type = 3,
    decimal = 4,
    mismatch_type = 5,
    divide_by_zero = 6,
    object_size = 7,
    invalid_type = 8,
    serialization = 9,
    transaction = 10,
    not_implemented = 11,
    expression = 12,
    catalog = 13,
    parser = 14,
    planner = 15,
    scheduler = 16,
    executor = 17,
    constraint = 18,
    index = 19,
    stat = 20,
    connection = 21,
    syntax = 22,
    settings = 23,
    binder = 24,
    network = 25,
    optimizer = 26,
    null_pointer = 27,
    io = 28,
    interrupt = 29,
    fatal = 30,
    internal = 31,
    invalid_input = 32,
    out_of_memory = 33,
    permission = 34,
    parameter_not_resolved = 35,
    parameter_not_allowed = 36,
    dependency = 37,
    http = 38,
    missing_extension = 39,
    autoload = 40,
    sequence = 41,
    invalid_configuration = 42,
    data_corruption = 43,
    resource_in_use = 44,
    unknown = std.math.maxInt(u32),

    pub fn fromRaw(raw: c.duckdb_error_type) ErrorType {
        return switch (raw) {
            c.DUCKDB_ERROR_INVALID => .invalid,
            c.DUCKDB_ERROR_OUT_OF_RANGE => .out_of_range,
            c.DUCKDB_ERROR_CONVERSION => .conversion,
            c.DUCKDB_ERROR_UNKNOWN_TYPE => .unknown_type,
            c.DUCKDB_ERROR_DECIMAL => .decimal,
            c.DUCKDB_ERROR_MISMATCH_TYPE => .mismatch_type,
            c.DUCKDB_ERROR_DIVIDE_BY_ZERO => .divide_by_zero,
            c.DUCKDB_ERROR_OBJECT_SIZE => .object_size,
            c.DUCKDB_ERROR_INVALID_TYPE => .invalid_type,
            c.DUCKDB_ERROR_SERIALIZATION => .serialization,
            c.DUCKDB_ERROR_TRANSACTION => .transaction,
            c.DUCKDB_ERROR_NOT_IMPLEMENTED => .not_implemented,
            c.DUCKDB_ERROR_EXPRESSION => .expression,
            c.DUCKDB_ERROR_CATALOG => .catalog,
            c.DUCKDB_ERROR_PARSER => .parser,
            c.DUCKDB_ERROR_PLANNER => .planner,
            c.DUCKDB_ERROR_SCHEDULER => .scheduler,
            c.DUCKDB_ERROR_EXECUTOR => .executor,
            c.DUCKDB_ERROR_CONSTRAINT => .constraint,
            c.DUCKDB_ERROR_INDEX => .index,
            c.DUCKDB_ERROR_STAT => .stat,
            c.DUCKDB_ERROR_CONNECTION => .connection,
            c.DUCKDB_ERROR_SYNTAX => .syntax,
            c.DUCKDB_ERROR_SETTINGS => .settings,
            c.DUCKDB_ERROR_BINDER => .binder,
            c.DUCKDB_ERROR_NETWORK => .network,
            c.DUCKDB_ERROR_OPTIMIZER => .optimizer,
            c.DUCKDB_ERROR_NULL_POINTER => .null_pointer,
            c.DUCKDB_ERROR_IO => .io,
            c.DUCKDB_ERROR_INTERRUPT => .interrupt,
            c.DUCKDB_ERROR_FATAL => .fatal,
            c.DUCKDB_ERROR_INTERNAL => .internal,
            c.DUCKDB_ERROR_INVALID_INPUT => .invalid_input,
            c.DUCKDB_ERROR_OUT_OF_MEMORY => .out_of_memory,
            c.DUCKDB_ERROR_PERMISSION => .permission,
            c.DUCKDB_ERROR_PARAMETER_NOT_RESOLVED => .parameter_not_resolved,
            c.DUCKDB_ERROR_PARAMETER_NOT_ALLOWED => .parameter_not_allowed,
            c.DUCKDB_ERROR_DEPENDENCY => .dependency,
            c.DUCKDB_ERROR_HTTP => .http,
            c.DUCKDB_ERROR_MISSING_EXTENSION => .missing_extension,
            c.DUCKDB_ERROR_AUTOLOAD => .autoload,
            c.DUCKDB_ERROR_SEQUENCE => .sequence,
            c.DUCKDB_INVALID_CONFIGURATION => .invalid_configuration,
            c.DUCKDB_ERROR_DATA_CORRUPTION => .data_corruption,
            c.DUCKDB_ERROR_RESOURCE_IN_USE => .resource_in_use,
            else => .unknown,
        };
    }
};

/// Inline fixed-buffer diagnostic sink passed as an optional out-parameter.
/// Requires no allocator and never fails with OutOfMemory.
pub const ErrorDetail = struct {
    pub const buffer_capacity: usize = 2048;

    buf: [buffer_capacity]u8 = undefined,
    len: usize = 0,
    truncated: bool = false,
    error_type: ErrorType = .invalid,

    pub const empty: ErrorDetail = .{};

    pub fn slice(self: *const ErrorDetail) []const u8 {
        return self.buf[0..self.len];
    }

    pub fn hasError(self: *const ErrorDetail) bool {
        return self.len > 0 or self.error_type != .invalid;
    }

    pub fn reset(self: *ErrorDetail) void {
        self.len = 0;
        self.truncated = false;
        self.error_type = .invalid;
    }

    pub fn set(self: *ErrorDetail, err_type: ErrorType, msg: []const u8) void {
        const copy_len = @min(msg.len, buffer_capacity);
        @memcpy(self.buf[0..copy_len], msg[0..copy_len]);
        self.len = copy_len;
        self.truncated = msg.len > buffer_capacity;
        self.error_type = err_type;
    }

    pub fn setCString(self: *ErrorDetail, err_type: ErrorType, msg: ?[*:0]const u8) void {
        const text: []const u8 = if (msg) |ptr| std.mem.span(ptr) else "";
        self.set(err_type, text);
    }

    pub fn captureResult(diag: ?*ErrorDetail, result: *c.duckdb_result) void {
        const out = diag orelse return;
        const err_type = ErrorType.fromRaw(c.duckdb_result_error_type(result));
        const raw_msg: ?[*:0]const u8 = c.duckdb_result_error(result);
        out.setCString(err_type, raw_msg);
    }

    /// Reads type and message from `err_data` without taking ownership or destroying it.
    pub fn captureErrorData(diag: ?*ErrorDetail, err_data: c.duckdb_error_data) void {
        const out = diag orelse return;
        if (err_data == null or !c.duckdb_error_data_has_error(err_data)) return;
        const err_type = ErrorType.fromRaw(c.duckdb_error_data_error_type(err_data));
        const raw_msg: ?[*:0]const u8 = c.duckdb_error_data_message(err_data);
        out.setCString(err_type, raw_msg);
    }

    /// Captures error details into `diag` when present and always destroys `err_data`.
    /// Returns true if `err_data` carried an error.
    pub fn captureAndDestroyErrorData(diag: ?*ErrorDetail, err_data: *c.duckdb_error_data) bool {
        defer c.duckdb_destroy_error_data(err_data);
        if (err_data.* == null or !c.duckdb_error_data_has_error(err_data.*)) {
            return false;
        }
        captureErrorData(diag, err_data.*);
        return true;
    }
};

test "ErrorDetail empty, set, and reset" {
    var diag: ErrorDetail = .empty;
    try std.testing.expect(!diag.hasError());
    try std.testing.expectEqualStrings("", diag.slice());
    try std.testing.expect(!diag.truncated);
    try std.testing.expectEqual(ErrorType.invalid, diag.error_type);

    diag.set(.syntax, "unexpected token");
    try std.testing.expect(diag.hasError());
    try std.testing.expectEqualStrings("unexpected token", diag.slice());
    try std.testing.expect(!diag.truncated);
    try std.testing.expectEqual(ErrorType.syntax, diag.error_type);

    diag.reset();
    try std.testing.expect(!diag.hasError());
    try std.testing.expectEqualStrings("", diag.slice());
    try std.testing.expect(!diag.truncated);
    try std.testing.expectEqual(ErrorType.invalid, diag.error_type);
}

test "ErrorDetail truncates messages beyond buffer_capacity" {
    var diag: ErrorDetail = .empty;
    const long_msg: [ErrorDetail.buffer_capacity + 17]u8 = @splat('x');
    diag.set(.io, &long_msg);

    try std.testing.expect(diag.hasError());
    try std.testing.expect(diag.truncated);
    try std.testing.expectEqual(ErrorDetail.buffer_capacity, diag.slice().len);
    try std.testing.expectEqualSlices(u8, long_msg[0..ErrorDetail.buffer_capacity], diag.slice());
}

test "ErrorDetail setCString handles null and text" {
    var diag: ErrorDetail = .empty;
    diag.setCString(.binder, null);
    try std.testing.expect(diag.hasError());
    try std.testing.expectEqualStrings("", diag.slice());
    try std.testing.expectEqual(ErrorType.binder, diag.error_type);

    const msg: [:0]const u8 = "missing column";
    diag.setCString(.binder, msg.ptr);
    try std.testing.expectEqualStrings("missing column", diag.slice());
}

test "ErrorType.fromRaw maps non-monotonic tail and unknown fallback" {
    try std.testing.expectEqual(ErrorType.invalid, ErrorType.fromRaw(c.DUCKDB_ERROR_INVALID));
    try std.testing.expectEqual(ErrorType.invalid_configuration, ErrorType.fromRaw(c.DUCKDB_INVALID_CONFIGURATION));
    try std.testing.expectEqual(ErrorType.data_corruption, ErrorType.fromRaw(c.DUCKDB_ERROR_DATA_CORRUPTION));
    try std.testing.expectEqual(ErrorType.resource_in_use, ErrorType.fromRaw(c.DUCKDB_ERROR_RESOURCE_IN_USE));
    try std.testing.expectEqual(ErrorType.unknown, ErrorType.fromRaw(@intCast(999)));
}

test "ErrorDetail.captureAndDestroyErrorData reads and frees C error data" {
    var diag: ErrorDetail = .empty;
    var err_data = c.duckdb_create_error_data(c.DUCKDB_ERROR_CONSTRAINT, "duplicate key");
    const had_err = ErrorDetail.captureAndDestroyErrorData(&diag, &err_data);
    try std.testing.expect(had_err);
    try std.testing.expectEqual(ErrorType.constraint, diag.error_type);
    try std.testing.expectEqualStrings("duplicate key", diag.slice());
}
