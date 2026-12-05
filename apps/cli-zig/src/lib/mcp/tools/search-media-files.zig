const std = @import("std");
const serialization_zig = @import("serialization-zig");
const bdb = @import("bdb-zig");
const api = @import("api-zig");
const mcp_zig = @import("mcp-zig");
const protocol = mcp_zig.protocol;
const result = @import("../result.zig");
const types = @import("../types.zig");
const BsonValue = serialization_zig.bson.BsonValue;
const BsonDocument = serialization_zig.bson.BsonDocument;
const McpServer = protocol.McpServer;
const CallToolResult = protocol.ICallToolResult;
const searchAssets = api.asset_query.searchAssets;
const jsonStringifyIndented = bdb.js_value.jsonStringifyIndented;
const requireDatabase = result.requireDatabase;
const textResult = result.textResult;
const toAssetSummary = result.toAssetSummary;
const IMcpToolContext = types.IMcpToolContext;

//
// Registers the `search_media_files` tool: filters media files by filename/location
// substring, content type prefix, and a date range over photoDate.
//
pub fn registerSearchMediaFilesTool(server: *McpServer, allocator: std.mem.Allocator, toolContext: *IMcpToolContext) !void {
    try server.registerTool(
        allocator,
        "search_media_files",
        .{
            .description = "Search photos and videos in the open Photosphere database by filename, location, content type, or photo date range.",
            .inputSchema = &.{
                .{
                    .name = "query",
                    .fieldType = .string,
                    .presence = .{
                        .default = .{ .string = "" },
                    },
                },
                .{
                    .name = "contentType",
                    .fieldType = .string,
                    .presence = .optional,
                },
                .{
                    .name = "dateFrom",
                    .fieldType = .string,
                    .presence = .optional,
                },
                .{
                    .name = "dateTo",
                    .fieldType = .string,
                    .presence = .optional,
                },
                .{
                    .name = "limit",
                    .fieldType = .{
                        .integer = .{
                            .minimum = 1,
                            .maximum = 200,
                        },
                    },
                    .presence = .{
                        .default = .{ .number = 20 },
                    },
                },
            },
        },
        toolContext,
        searchMediaFiles,
    );
}

//
// An optional string argument, null when it was left out.
//
fn optionalString(arguments: BsonDocument, name: []const u8) ?[]const u8 {
    const value = arguments.get(name) orelse {
        return null;
    };
    return value.string;
}

//
// The handler of `search_media_files`.
//
fn searchMediaFiles(context: ?*anyopaque, allocator: std.mem.Allocator, io: std.Io, arguments: BsonDocument) !CallToolResult {
    const toolContext: *IMcpToolContext = @ptrCast(@alignCast(context.?));
    const log = toolContext.log;
    const database = switch (try requireDatabase(allocator, toolContext)) {
        .database => |database| database,
        .result => |noDatabase| {
            return noDatabase;
        },
    };
    const assets = try searchAssets(
        allocator,
        io,
        log,
        database.bsonDatabase,
        arguments.get("query").?.string,
        optionalString(arguments, "contentType"),
        optionalString(arguments, "dateFrom"),
        optionalString(arguments, "dateTo"),
        @intFromFloat(arguments.get("limit").?.number),
    );
    defer {
        for (@constCast(assets)) |*asset| {
            asset.deinitFields(toolContext.allocator);
        }
        allocator.free(assets);
    }
    const summaries = try allocator.alloc(BsonValue, assets.len);
    for (assets, 0..) |asset, assetIndex| {
        summaries[assetIndex] = try toAssetSummary(allocator, asset);
    }
    defer {
        for (summaries) |*summary| {
            summary.document.deinitFields(allocator);
        }
        allocator.free(summaries);
    }
    const text = try jsonStringifyIndented(allocator, .{ .array = summaries });
    defer allocator.free(text);
    return textResult(allocator, text);
}
