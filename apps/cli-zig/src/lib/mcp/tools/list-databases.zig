const std = @import("std");
const serialization_zig = @import("serialization-zig");
const node_api = @import("node-api-zig");
const mcp_zig = @import("mcp-zig");
const protocol = mcp_zig.protocol;
const result = @import("../result.zig");
const BsonDocument = serialization_zig.bson.BsonDocument;
const McpServer = protocol.McpServer;
const CallToolResult = protocol.ICallToolResult;
const getDatabases = node_api.databases_config.getDatabases;
const textResult = result.textResult;

//
// Registers the `list_databases` tool: returns every database configured in the local
// databases.toml registry. Available to the model even when no database is open.
//
pub fn registerListDatabasesTool(server: *McpServer, allocator: std.mem.Allocator) !void {
    try server.registerTool(
        allocator,
        "list_databases",
        .{
            .description = "List databases configured in this Photosphere installation (from databases.toml).",
            .inputSchema = &.{},
        },
        null,
        listDatabases,
    );
}

//
// The handler of `list_databases`.
//
fn listDatabases(context: ?*anyopaque, allocator: std.mem.Allocator, io: std.Io, arguments: BsonDocument) !CallToolResult {
    _ = context;
    _ = arguments;
    const databasesConfig: node_api.databases_config.IDatabasesConfig = .{ .databases = try getDatabases(allocator, io) };
    defer node_api.databases_config.deinitDatabasesConfig(allocator, &databasesConfig);
    const databases = databasesConfig.databases;
    if (databases.len == 0) {
        return textResult(allocator, "No databases are configured. Use `psi dbs add <path>` to register one, or `psi init` to create a new one.");
    }
    var lines: std.ArrayList([]const u8) = .empty;
    defer {
        for (lines.items) |line| {
            allocator.free(line);
        }
        lines.deinit(allocator);
    }
    for (databases) |entry| {
        var parts: std.ArrayList([]const u8) = .empty;
        defer {
            for (parts.items) |part| {
                allocator.free(part);
            }
            parts.deinit(allocator);
        }
        try parts.append(allocator, try std.fmt.allocPrint(allocator, "- {s} ({s})", .{ entry.name, entry.path }));
        if (entry.description.len > 0) {
            try parts.append(allocator, try std.fmt.allocPrint(allocator, "  {s}", .{entry.description}));
        }
        try lines.append(allocator, try std.mem.join(allocator, "\n", parts.items));
    }
    const joinedLines = try std.mem.join(allocator, "\n", lines.items);
    defer allocator.free(joinedLines);
    const text = try std.fmt.allocPrint(allocator, "Configured databases:\n{s}", .{joinedLines});
    defer allocator.free(text);
    return textResult(allocator, text);
}
