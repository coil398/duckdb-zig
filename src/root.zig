const c_internal = @import("c.zig");
const err = @import("error.zig");
const types = @import("types.zig");
const chunk = @import("chunk.zig");
const result = @import("result.zig");
const statement = @import("statement.zig");
const appender = @import("appender.zig");
const database = @import("database.zig");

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

pub const Result = result.Result;
pub const Statement = statement.Statement;
pub const Appender = appender.Appender;

pub const Config = database.Config;
pub const Database = database.Database;
pub const Connection = database.Connection;

test {
    _ = @import("c.zig");
    _ = @import("error.zig");
    _ = @import("types.zig");
    _ = @import("chunk.zig");
    _ = @import("result.zig");
    _ = @import("statement.zig");
    _ = @import("appender.zig");
    _ = @import("database.zig");
}
