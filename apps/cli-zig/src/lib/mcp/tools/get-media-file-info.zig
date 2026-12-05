const std = @import("std");
const serialization_zig = @import("serialization-zig");
const bdb = @import("bdb-zig");
const api = @import("api-zig");
const mcp_zig = @import("mcp-zig");
const protocol = mcp_zig.protocol;
const result = @import("../result.zig");
const types = @import("../types.zig");
const BsonDocument = serialization_zig.bson.BsonDocument;
const McpServer = protocol.McpServer;
const CallToolResult = protocol.ICallToolResult;
const getAsset = api.asset_query.getAsset;
const jsonStringifyIndented = bdb.js_value.jsonStringifyIndented;
const requireDatabase = result.requireDatabase;
const textResult = result.textResult;
const IMcpToolContext = types.IMcpToolContext;

//
// Registers the `get_media_file_info` tool: returns the full metadata record for a single
// media file by ID.
//
pub fn registerGetMediaFileInfoTool(server: *McpServer, allocator: std.mem.Allocator, toolContext: *IMcpToolContext) !void {
    try server.registerTool(
        allocator,
        "get_media_file_info",
        .{
            .description = "Return detailed metadata for a single media file (photo or video).",
            .inputSchema = &.{
                .{
                    .name = "assetId",
                    .fieldType = .string,
                    .presence = .required,
                },
            },
        },
        toolContext,
        getMediaFileInfo,
    );
}

//
// The handler of `get_media_file_info`.
//
fn getMediaFileInfo(context: ?*anyopaque, allocator: std.mem.Allocator, io: std.Io, arguments: BsonDocument) !CallToolResult {
    const toolContext: *IMcpToolContext = @ptrCast(@alignCast(context.?));
    const log = toolContext.log;
    const database = switch (try requireDatabase(allocator, toolContext)) {
        .database => |database| database,
        .result => |noDatabase| {
            return noDatabase;
        },
    };
    const assetId = arguments.get("assetId").?.string;
    var asset = try getAsset(io, log, database.bsonDatabase, assetId) orelse {
        const text = try std.fmt.allocPrint(allocator, "Media file {s} not found.", .{assetId});
        defer allocator.free(text);
        return textResult(allocator, text);
    };
    defer asset.deinitFields(toolContext.allocator);
    const text = try jsonStringifyIndented(allocator, .{ .document = asset });
    defer allocator.free(text);
    return textResult(allocator, text);
}
