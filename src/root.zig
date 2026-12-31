const c_internal = @import("c.zig");
const err = @import("error.zig");
const types = @import("types.zig");
const chunk = @import("chunk.zig");

pub const libraryVersion = c_internal.libraryVersion;

pub const Error = err.Error;
pub const ErrorType = err.ErrorType;
pub const ErrorDetail = err.ErrorDetail;

pub const TypeId = types.TypeId;
pub const LogicalType = types.LogicalType;
pub const Value = types.Value;
pub const ReturnType = types.ReturnType;
pub const StatementType = types.StatementType;

pub const ValidityMask = chunk.ValidityMask;
pub const Vector = chunk.Vector;
pub const DataChunk = chunk.DataChunk;

test {
    _ = @import("c.zig");
    _ = @import("error.zig");
    _ = @import("types.zig");
    _ = @import("chunk.zig");
}
