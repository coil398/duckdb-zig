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
    NullValue,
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

fn utf8SafeTruncateLen(msg: []const u8, max_len: usize) usize {
    if (msg.len <= max_len) return msg.len;
    if (max_len == 0) return 0;

    // Inspect at most 3 trailing continuation bytes before index max_len - 1
    // so a valid 2/3/4-byte UTF-8 sequence straddling max_len is dropped whole.
    var lead = max_len - 1;
    var continuations: usize = 0;
    while (continuations < 3 and lead > 0 and (msg[lead] & 0xC0) == 0x80) {
        lead -= 1;
        continuations += 1;
    }

    const seq_len = std.unicode.utf8ByteSequenceLength(msg[lead]) catch return max_len;
    if (lead + seq_len > max_len) return lead;
    return max_len;
}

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

    /// Copies `msg` into the fixed buffer, avoiding splitting valid UTF-8 codepoints
    /// across `buffer_capacity` (falling back to `buffer_capacity` on malformed bytes).
    pub fn set(self: *ErrorDetail, err_type: ErrorType, msg: []const u8) void {
        const copy_len = utf8SafeTruncateLen(msg, buffer_capacity);
        @memcpy(self.buf[0..copy_len], msg[0..copy_len]);
        self.len = copy_len;
        self.truncated = msg.len > buffer_capacity;
        self.error_type = err_type;
    }

    pub fn setCString(self: *ErrorDetail, err_type: ErrorType, msg: ?[*:0]const u8) void {
        const text: []const u8 = if (msg) |ptr| std.mem.span(ptr) else "";
        self.set(err_type, text);
    }

    /// Overwrites `diag` (when non-null) with `msg` if non-empty, otherwise with `fallback`.
    pub fn setFallback(
        diag: ?*ErrorDetail,
        err_type: ErrorType,
        msg: ?[*:0]const u8,
        fallback: []const u8,
    ) void {
        const out = diag orelse return;
        if (msg) |ptr| {
            const span = std.mem.span(ptr);
            if (span.len > 0) {
                out.set(err_type, span);
                return;
            }
        }
        out.set(err_type, fallback);
    }

    pub fn captureResult(diag: ?*ErrorDetail, result: *c.duckdb_result) void {
        const out = diag orelse return;
        const err_type = ErrorType.fromRaw(c.duckdb_result_error_type(result));
        const raw_msg: ?[*:0]const u8 = c.duckdb_result_error(result);
        out.setCString(err_type, raw_msg);
    }

    /// Reads type and message from `err_data` without taking ownership or destroying it.
    /// Clears `diag` if `err_data` is null or carries no error so stale diagnostics do not persist.
    pub fn captureErrorData(diag: ?*ErrorDetail, err_data: c.duckdb_error_data) void {
        const out = diag orelse return;
        if (err_data == null or !c.duckdb_error_data_has_error(err_data)) {
            out.reset();
            return;
        }
        const err_type = ErrorType.fromRaw(c.duckdb_error_data_error_type(err_data));
        const raw_msg: ?[*:0]const u8 = c.duckdb_error_data_message(err_data);
        out.setCString(err_type, raw_msg);
    }

    /// Captures error details into `diag` when present and always destroys `err_data`.
    /// Returns true if `err_data` carried an error.
    pub fn captureAndDestroyErrorData(diag: ?*ErrorDetail, err_data: *c.duckdb_error_data) bool {
        defer c.duckdb_destroy_error_data(err_data);
        if (err_data.* == null or !c.duckdb_error_data_has_error(err_data.*)) {
            if (diag) |out| out.reset();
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

test "ErrorDetail UTF-8 truncation drops split 2B/3B/4B codepoints and falls back on malformed UTF-8" {
    const cap = ErrorDetail.buffer_capacity;
    var diag: ErrorDetail = .empty;

    // 2-byte UTF-8 ("é" = C3 A9) straddling byte 2048.
    {
        var buf: [cap + 1]u8 = @splat('a');
        buf[cap - 1] = 0xC3;
        buf[cap] = 0xA9;
        diag.set(.io, &buf);
        try std.testing.expect(diag.truncated);
        try std.testing.expectEqual(cap - 1, diag.slice().len);
        try std.testing.expect(std.unicode.utf8ValidateSlice(diag.slice()));
    }

    // 2-byte UTF-8 ending cleanly at byte 2048 is retained in full.
    {
        var buf: [cap + 1]u8 = @splat('a');
        buf[cap - 2] = 0xC3;
        buf[cap - 1] = 0xA9;
        diag.set(.io, &buf);
        try std.testing.expect(diag.truncated);
        try std.testing.expectEqual(cap, diag.slice().len);
        try std.testing.expect(std.unicode.utf8ValidateSlice(diag.slice()));
    }

    // 3-byte UTF-8 ("東" = E6 9D B1) split after 1 byte and after 2 bytes.
    {
        var buf: [cap + 2]u8 = @splat('a');
        buf[cap - 1] = 0xE6;
        buf[cap] = 0x9D;
        buf[cap + 1] = 0xB1;
        diag.set(.io, &buf);
        try std.testing.expect(diag.truncated);
        try std.testing.expectEqual(cap - 1, diag.slice().len);
        try std.testing.expect(std.unicode.utf8ValidateSlice(diag.slice()));
    }
    {
        var buf: [cap + 1]u8 = @splat('a');
        buf[cap - 2] = 0xE6;
        buf[cap - 1] = 0x9D;
        buf[cap] = 0xB1;
        diag.set(.io, &buf);
        try std.testing.expect(diag.truncated);
        try std.testing.expectEqual(cap - 2, diag.slice().len);
        try std.testing.expect(std.unicode.utf8ValidateSlice(diag.slice()));
    }

    // 4-byte UTF-8 ("😀" = F0 9F 98 80) split after 1, 2, and 3 bytes, and exact fit.
    inline for ([_]usize{ 1, 2, 3 }) |prefix_len| {
        var buf: [cap + (4 - prefix_len)]u8 = @splat('a');
        const start = cap - prefix_len;
        @memcpy(buf[start .. start + 4], "\xF0\x9F\x98\x80");
        diag.set(.io, &buf);
        try std.testing.expect(diag.truncated);
        try std.testing.expectEqual(start, diag.slice().len);
        try std.testing.expect(std.unicode.utf8ValidateSlice(diag.slice()));
    }
    {
        var buf: [cap + 1]u8 = @splat('a');
        @memcpy(buf[cap - 4 .. cap], "\xF0\x9F\x98\x80");
        diag.set(.io, &buf);
        try std.testing.expect(diag.truncated);
        try std.testing.expectEqual(cap, diag.slice().len);
        try std.testing.expect(std.unicode.utf8ValidateSlice(diag.slice()));
    }

    // Malformed UTF-8 (4 trailing continuation bytes and invalid lead byte) falls back to cap.
    {
        var buf: [cap + 2]u8 = @splat('a');
        @memset(buf[cap - 4 .. cap], 0x80);
        diag.set(.io, &buf);
        try std.testing.expect(diag.truncated);
        try std.testing.expectEqual(cap, diag.slice().len);
    }
    {
        var buf: [cap + 2]u8 = @splat('a');
        buf[cap - 1] = 0xFF;
        diag.set(.io, &buf);
        try std.testing.expect(diag.truncated);
        try std.testing.expectEqual(cap, diag.slice().len);
    }
}

test "ErrorDetail setCString and setFallback overwrite stale state" {
    var diag: ErrorDetail = .empty;
    diag.set(.constraint, "stale error");

    diag.setCString(.binder, null);
    try std.testing.expect(diag.hasError());
    try std.testing.expectEqualStrings("", diag.slice());
    try std.testing.expectEqual(ErrorType.binder, diag.error_type);

    const msg: [:0]const u8 = "missing column";
    diag.setCString(.binder, msg.ptr);
    try std.testing.expectEqualStrings("missing column", diag.slice());

    ErrorDetail.setFallback(&diag, .settings, null, "fallback text");
    try std.testing.expectEqual(ErrorType.settings, diag.error_type);
    try std.testing.expectEqualStrings("fallback text", diag.slice());

    const empty_z: [:0]const u8 = "";
    ErrorDetail.setFallback(&diag, .parser, empty_z.ptr, "empty fallback");
    try std.testing.expectEqual(ErrorType.parser, diag.error_type);
    try std.testing.expectEqualStrings("empty fallback", diag.slice());

    const non_empty: [:0]const u8 = "primary message";
    ErrorDetail.setFallback(&diag, .catalog, non_empty.ptr, "unused fallback");
    try std.testing.expectEqual(ErrorType.catalog, diag.error_type);
    try std.testing.expectEqualStrings("primary message", diag.slice());
}

test "ErrorType.fromRaw maps non-monotonic tail and unknown fallback" {
    try std.testing.expectEqual(ErrorType.invalid, ErrorType.fromRaw(c.DUCKDB_ERROR_INVALID));
    try std.testing.expectEqual(ErrorType.invalid_configuration, ErrorType.fromRaw(c.DUCKDB_INVALID_CONFIGURATION));
    try std.testing.expectEqual(ErrorType.data_corruption, ErrorType.fromRaw(c.DUCKDB_ERROR_DATA_CORRUPTION));
    try std.testing.expectEqual(ErrorType.resource_in_use, ErrorType.fromRaw(c.DUCKDB_ERROR_RESOURCE_IN_USE));
    try std.testing.expectEqual(ErrorType.unknown, ErrorType.fromRaw(@intCast(999)));
}

test "ErrorDetail.captureAndDestroyErrorData reads, clears stale diag, and frees C error data" {
    var diag: ErrorDetail = .empty;
    var err_data = c.duckdb_create_error_data(c.DUCKDB_ERROR_CONSTRAINT, "duplicate key");
    const had_err = ErrorDetail.captureAndDestroyErrorData(&diag, &err_data);
    try std.testing.expect(had_err);
    try std.testing.expectEqual(ErrorType.constraint, diag.error_type);
    try std.testing.expectEqualStrings("duplicate key", diag.slice());

    var null_err: c.duckdb_error_data = null;
    try std.testing.expect(!ErrorDetail.captureAndDestroyErrorData(&diag, &null_err));
    try std.testing.expect(!diag.hasError());
    try std.testing.expectEqualStrings("", diag.slice());
    try std.testing.expectEqual(ErrorType.invalid, diag.error_type);
}
