const c_internal = @import("c.zig");
const err = @import("error.zig");
const types = @import("types.zig");
const validity = @import("validity.zig");
const vector = @import("vector.zig");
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

pub const ValidityMask = validity.ValidityMask;
pub const Vector = vector.Vector;
pub const DataChunk = chunk.DataChunk;
pub const StringColumn = chunk.StringColumn;
pub const ChunkView = chunk.ChunkView;
pub const Row = chunk.Row;

pub const Result = result.Result;
pub const Statement = statement.Statement;
pub const Appender = appender.Appender;

pub const Config = database.Config;
pub const Database = database.Database;
pub const Connection = database.Connection;

pub const sql = @import("sql.zig");

test {
    _ = @import("c.zig");
    _ = @import("error.zig");
    _ = @import("types.zig");
    _ = @import("validity.zig");
    _ = @import("vector.zig");
    _ = @import("chunk.zig");
    _ = @import("sql.zig");
    _ = @import("test_support.zig");
    _ = @import("result.zig");
    _ = @import("statement.zig");
    _ = @import("appender.zig");
    _ = @import("database.zig");
}
