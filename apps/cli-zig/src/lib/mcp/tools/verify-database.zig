const std = @import("std");
const TimerList = @import("ziggy").timers.TimerList;
const serialization_zig = @import("serialization-zig");
const bdb = @import("bdb-zig");
const api = @import("api-zig");
const node_api = @import("node-api-zig");
const mcp_zig = @import("mcp-zig");
const protocol = mcp_zig.protocol;
const result = @import("../result.zig");
const types = @import("../types.zig");
const BsonValue = serialization_zig.bson.BsonValue;
const BsonDocument = serialization_zig.bson.BsonDocument;
const McpServer = protocol.McpServer;
const CallToolResult = protocol.ICallToolResult;
const IDatabaseDescriptor = api.database_descriptor.IDatabaseDescriptor;
const verify = node_api.verify.verify;
const verifyDatabaseFiles = node_api.verify.verifyDatabaseFiles;
const jsonStringifyIndented = bdb.js_value.jsonStringifyIndented;
const requireDatabase = result.requireDatabase;
const textResult = result.textResult;
const toJsValue = result.toJsValue;
const IMcpToolContext = types.IMcpToolContext;

//
// Registers the `verify_database` tool: runs the full database+asset integrity check and
// returns the combined summary as a JSON blob.
//
pub fn registerVerifyDatabaseTool(server: *McpServer, allocator: std.mem.Allocator, toolContext: *IMcpToolContext) !void {
    try server.registerTool(
        allocator,
        "verify_database",
        .{
            .description = "Run a full integrity check over the open database. Returns a summary of any issues.",
            .inputSchema = &.{},
        },
        toolContext,
        verifyDatabase,
    );
}

//
// The handler of `verify_database`. The verification runs
// with the context's allocator, because it hands what it allocates to the tasks of the worker pool.
//
fn verifyDatabase(context: ?*anyopaque, allocator: std.mem.Allocator, io: std.Io, arguments: BsonDocument) !CallToolResult {
    _ = arguments;
    const toolContext: *IMcpToolContext = @ptrCast(@alignCast(context.?));
    const log = toolContext.log;
    const database = switch (try requireDatabase(allocator, toolContext)) {
        .database => |database| database,
        .result => |noDatabase| {
            return noDatabase;
        },
    };
    const storageDescriptor: IDatabaseDescriptor = .{
        .databasePath = database.databasePath,
        .encryptionKey = database.encryptionKey,
    };
    const dbFileResult = try verifyDatabaseFiles(toolContext.allocator, io, log, database.assetStorage, null);
    var timer_list = TimerList.init();
    const verifyResult = try verify(toolContext.allocator, io, log, timer_list.interface(), storageDescriptor, database.assetStorage, toolContext.uuidGenerator, database.metadataCollection, null, null);
    const databaseFilesValue = try toJsValue(allocator, dbFileResult);
    defer freeJsValue(allocator, databaseFilesValue);
    const assetsValue = try toJsValue(allocator, verifyResult);
    defer freeJsValue(allocator, assetsValue);
    var response: BsonDocument = .empty;
    defer response.deinitFields(allocator);
    try response.put(allocator, "databaseFiles", databaseFilesValue);
    try response.put(allocator, "assets", assetsValue);
    const text = try jsonStringifyIndented(allocator, .{ .document = response });
    defer allocator.free(text);
    return textResult(allocator, text);
}

//
// Frees the arrays and documents toJsValue allocated. Its strings are the result's, so they are not freed.
//
fn freeJsValue(allocator: std.mem.Allocator, value: BsonValue) void {
    switch (value) {
        .document => |document| {
            for (document.fields.items) |field| {
                freeJsValue(allocator, field.value);
            }
            var fields = document;
            fields.deinitFields(allocator);
        },
        .array => |elements| {
            const mutable: []BsonValue = @constCast(elements);
            for (mutable) |element| {
                freeJsValue(allocator, element);
            }
            allocator.free(mutable);
        },
        else => {},
    }
}
