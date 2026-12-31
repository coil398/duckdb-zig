const c_internal = @import("c.zig");
const err = @import("error.zig");
const types = @import("types.zig");

pub const libraryVersion = c_internal.libraryVersion;

pub const Error = err.Error;
pub const ErrorType = err.ErrorType;
pub const ErrorDetail = err.ErrorDetail;

pub const TypeId = types.TypeId;
pub const LogicalType = types.LogicalType;
pub const Value = types.Value;
pub const ReturnType = types.ReturnType;
pub const StatementType = types.StatementType;

test {
    _ = @import("c.zig");
    _ = @import("error.zig");
    _ = @import("types.zig");
}
