//
// Tests for protocol.zig: the JSON-RPC 2.0 requests and notifications the MCP server answers, the errors it answers for
// what is not a request, and the tools it lists and calls.
//

const std = @import("std");
const serialization_zig = @import("serialization-zig");
const mcp = @import("mcp-zig");
const protocol = mcp.protocol;
const input_schema = mcp.input_schema;
const McpServer = protocol.McpServer;
const ICallToolResult = protocol.ICallToolResult;
const ITextContent = protocol.ITextContent;
const BsonDocument = serialization_zig.bson.BsonDocument;

//
// Echoes the text it is given.
//
fn echoHandler(_: ?*anyopaque, allocator: std.mem.Allocator, _: std.Io, arguments: BsonDocument) anyerror!ICallToolResult {
    const content = try allocator.alloc(ITextContent, 1);
    content[0] = .{ .text = try allocator.dupe(u8, arguments.get("text").?.string) };
    return .{ .content = content };
}

//
// Fails the way a tool that cannot do its work does.
//
fn failingHandler(_: ?*anyopaque, _: std.mem.Allocator, _: std.Io, _: BsonDocument) anyerror!ICallToolResult {
    return error.ToolFailed;
}

//
// The schema of the echo tool's input.
//
const echoInput = [_]input_schema.IField{
    .{
        .name = "text",
        .fieldType = .string,
        .presence = .required,
    },
};

//
// A server with the echo tool and one that fails.
//
fn server(allocator: std.mem.Allocator) !McpServer {
    var instance = McpServer.init(.{
        .name = "test-server",
        .version = "1.2.3",
    }, .{
        .instructions = "Use the tools.",
    });
    try instance.registerTool(allocator, "echo", .{
        .description = "Echoes its text.",
        .inputSchema = &echoInput,
    }, null, echoHandler);
    try instance.registerTool(allocator, "fail", .{
        .description = "Always fails.",
        .inputSchema = &.{},
    }, null, failingHandler);
    return instance;
}

//
// The number a JSON value holds, whole or fractional.
//
fn numberOf(value: std.json.Value) f64 {
    return switch (value) {
        .integer => |whole| @floatFromInt(whole),
        .float => |fractional| fractional,
        else => @panic("the answer is not a number"),
    };
}

//
// A parsed answer, which the caller deinits.
//
fn answer(allocator: std.mem.Allocator, text: []const u8) !std.json.Parsed(std.json.Value) {
    return std.json.parseFromSlice(std.json.Value, allocator, text, .{});
}

//
// Sends a line to the server and returns the answer text, or null when nothing is answered. The caller frees it.
//
fn handle(allocator: std.mem.Allocator, instance: *McpServer, line: []const u8) !?[]const u8 {
    return instance.handleMessage(allocator, std.testing.io, line);
}

test "a line that is not JSON is a parse error" {
    const allocator = std.testing.allocator;
    var instance = try server(allocator);
    defer instance.deinit(allocator);

    const text = (try handle(allocator, &instance, "{not json")) orelse return error.NoAnswer;
    defer allocator.free(text);
    var parsed = try answer(allocator, text);
    defer parsed.deinit();
    try std.testing.expectEqual(@as(f64, protocol.ErrorCode.ParseError), numberOf(parsed.value.object.get("error").?.object.get("code").?));
}

test "a JSON value that is not a request is an invalid request" {
    const allocator = std.testing.allocator;
    var instance = try server(allocator);
    defer instance.deinit(allocator);

    const lines = [_][]const u8{
        "[1,2,3]",
        "{\"method\":\"ping\"}",
        "{\"jsonrpc\":\"1.0\",\"method\":\"ping\",\"id\":1}",
        "{\"jsonrpc\":\"2.0\",\"method\":7,\"id\":1}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"ping\",\"id\":{}}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"ping\",\"id\":1,\"params\":[1]}",
    };
    for (lines) |line| {
        const text = (try handle(allocator, &instance, line)) orelse return error.NoAnswer;
        defer allocator.free(text);
        var parsed = try answer(allocator, text);
        defer parsed.deinit();
        try std.testing.expectEqual(@as(f64, protocol.ErrorCode.InvalidRequest), numberOf(parsed.value.object.get("error").?.object.get("code").?));
    }
}

test "a notification and a response to the server are answered with nothing" {
    const allocator = std.testing.allocator;
    var instance = try server(allocator);
    defer instance.deinit(allocator);

    try std.testing.expect((try handle(allocator, &instance, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}")) == null);
    try std.testing.expect((try handle(allocator, &instance, "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}")) == null);
}

test "an unknown method is method not found" {
    const allocator = std.testing.allocator;
    var instance = try server(allocator);
    defer instance.deinit(allocator);

    const text = (try handle(allocator, &instance, "{\"jsonrpc\":\"2.0\",\"method\":\"tools/frobnicate\",\"id\":1}")) orelse return error.NoAnswer;
    defer allocator.free(text);
    var parsed = try answer(allocator, text);
    defer parsed.deinit();
    try std.testing.expectEqual(@as(f64, protocol.ErrorCode.MethodNotFound), numberOf(parsed.value.object.get("error").?.object.get("code").?));
}

test "ping answers with an empty object" {
    const allocator = std.testing.allocator;
    var instance = try server(allocator);
    defer instance.deinit(allocator);

    const text = (try handle(allocator, &instance, "{\"jsonrpc\":\"2.0\",\"method\":\"ping\",\"id\":3}")) orelse return error.NoAnswer;
    defer allocator.free(text);
    var parsed = try answer(allocator, text);
    defer parsed.deinit();
    try std.testing.expectEqual(@as(f64, 3), numberOf(parsed.value.object.get("id").?));
    try std.testing.expectEqual(@as(usize, 0), parsed.value.object.get("result").?.object.count());
}

test "initialize agrees on the version and reports the server" {
    const allocator = std.testing.allocator;
    var instance = try server(allocator);
    defer instance.deinit(allocator);

    const supported = try std.fmt.allocPrint(allocator,
        "{{\"jsonrpc\":\"2.0\",\"method\":\"initialize\",\"id\":1,\"params\":{{\"protocolVersion\":\"{s}\",\"capabilities\":{{}},\"clientInfo\":{{\"name\":\"test\",\"version\":\"1\"}}}}}}",
        .{"2025-03-26"});
    defer allocator.free(supported);
    const supportedText = (try handle(allocator, &instance, supported)) orelse return error.NoAnswer;
    defer allocator.free(supportedText);
    var supportedParsed = try answer(allocator, supportedText);
    defer supportedParsed.deinit();
    const supportedResult = supportedParsed.value.object.get("result").?.object;
    try std.testing.expectEqualStrings("2025-03-26", supportedResult.get("protocolVersion").?.string);
    try std.testing.expectEqualStrings("test-server", supportedResult.get("serverInfo").?.object.get("name").?.string);
    try std.testing.expectEqualStrings("Use the tools.", supportedResult.get("instructions").?.string);
    try std.testing.expect(supportedResult.get("capabilities").?.object.get("tools") != null);

    const unsupported = try std.fmt.allocPrint(allocator,
        "{{\"jsonrpc\":\"2.0\",\"method\":\"initialize\",\"id\":2,\"params\":{{\"protocolVersion\":\"1999-01-01\",\"capabilities\":{{}},\"clientInfo\":{{\"name\":\"test\",\"version\":\"1\"}}}}}}",
        .{});
    defer allocator.free(unsupported);
    const unsupportedText = (try handle(allocator, &instance, unsupported)) orelse return error.NoAnswer;
    defer allocator.free(unsupportedText);
    var unsupportedParsed = try answer(allocator, unsupportedText);
    defer unsupportedParsed.deinit();
    try std.testing.expectEqualStrings(protocol.LATEST_PROTOCOL_VERSION, unsupportedParsed.value.object.get("result").?.object.get("protocolVersion").?.string);
}

test "initialize without its params reports every issue as an internal error" {
    const allocator = std.testing.allocator;
    var instance = try server(allocator);
    defer instance.deinit(allocator);

    const text = (try handle(allocator, &instance, "{\"jsonrpc\":\"2.0\",\"method\":\"initialize\",\"id\":1}")) orelse return error.NoAnswer;
    defer allocator.free(text);
    var parsed = try answer(allocator, text);
    defer parsed.deinit();
    const failure = parsed.value.object.get("error").?.object;
    try std.testing.expectEqual(@as(f64, protocol.ErrorCode.InternalError), numberOf(failure.get("code").?));
    try std.testing.expect(std.mem.indexOf(u8, failure.get("message").?.string, "params") != null);
}

test "tools/list reports each tool and its input schema" {
    const allocator = std.testing.allocator;
    var instance = try server(allocator);
    defer instance.deinit(allocator);

    const text = (try handle(allocator, &instance, "{\"jsonrpc\":\"2.0\",\"method\":\"tools/list\",\"id\":1}")) orelse return error.NoAnswer;
    defer allocator.free(text);
    var parsed = try answer(allocator, text);
    defer parsed.deinit();
    const tools = parsed.value.object.get("result").?.object.get("tools").?.array;
    try std.testing.expectEqual(@as(usize, 2), tools.items.len);
    try std.testing.expectEqualStrings("echo", tools.items[0].object.get("name").?.string);
    try std.testing.expectEqualStrings("forbidden", tools.items[0].object.get("execution").?.object.get("taskSupport").?.string);
    try std.testing.expectEqualStrings("string", tools.items[0].object.get("inputSchema").?.object.get("properties").?.object.get("text").?.object.get("type").?.string);
}

test "tools/list with a cursor that is not a string reports the issue" {
    const allocator = std.testing.allocator;
    var instance = try server(allocator);
    defer instance.deinit(allocator);

    const text = (try handle(allocator, &instance, "{\"jsonrpc\":\"2.0\",\"method\":\"tools/list\",\"id\":1,\"params\":{\"cursor\":7}}")) orelse return error.NoAnswer;
    defer allocator.free(text);
    var parsed = try answer(allocator, text);
    defer parsed.deinit();
    try std.testing.expectEqual(@as(f64, protocol.ErrorCode.InternalError), numberOf(parsed.value.object.get("error").?.object.get("code").?));
}

test "tools/call returns the tool's content" {
    const allocator = std.testing.allocator;
    var instance = try server(allocator);
    defer instance.deinit(allocator);

    const text = (try handle(allocator, &instance, "{\"jsonrpc\":\"2.0\",\"method\":\"tools/call\",\"id\":1,\"params\":{\"name\":\"echo\",\"arguments\":{\"text\":\"hello\"}}}")) orelse return error.NoAnswer;
    defer allocator.free(text);
    var parsed = try answer(allocator, text);
    defer parsed.deinit();
    const result = parsed.value.object.get("result").?.object;
    try std.testing.expectEqualStrings("hello", result.get("content").?.array.items[0].object.get("text").?.string);
    try std.testing.expect(result.get("isError") == null);
}

test "tools/call of an unknown tool, with invalid arguments, or a failing tool is an error result" {
    const allocator = std.testing.allocator;
    var instance = try server(allocator);
    defer instance.deinit(allocator);

    const lines = [_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"method\":\"tools/call\",\"id\":1,\"params\":{\"name\":\"missing\",\"arguments\":{}}}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"tools/call\",\"id\":2,\"params\":{\"name\":\"echo\",\"arguments\":{}}}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"tools/call\",\"id\":3,\"params\":{\"name\":\"fail\",\"arguments\":{}}}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"tools/call\",\"id\":4}",
    };
    for (lines) |line| {
        const text = (try handle(allocator, &instance, line)) orelse return error.NoAnswer;
        defer allocator.free(text);
        var parsed = try answer(allocator, text);
        defer parsed.deinit();
        if (parsed.value.object.get("result")) |resultValue| {
            const result = resultValue.object;
            try std.testing.expectEqual(true, result.get("isError").?.bool);
            try std.testing.expect(result.get("content").?.array.items.len > 0);
        }
        else {
            try std.testing.expectEqual(@as(f64, protocol.ErrorCode.InternalError), numberOf(parsed.value.object.get("error").?.object.get("code").?));
        }
    }
}

test "registering a tool name twice is an error" {
    const allocator = std.testing.allocator;
    var instance = try server(allocator);
    defer instance.deinit(allocator);

    try std.testing.expectError(error.Thrown, instance.registerTool(allocator, "echo", .{
        .description = "Again.",
        .inputSchema = &.{},
    }, null, echoHandler));
}

test "a string field of the wrong type reports an issue" {
    const allocator = std.testing.allocator;
    var instance = try server(allocator);
    defer instance.deinit(allocator);

    const lines = [_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"method\":\"initialize\",\"id\":1,\"params\":{\"protocolVersion\":7,\"capabilities\":{},\"clientInfo\":{\"name\":\"test\",\"version\":\"1\"}}}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"tools/call\",\"id\":2,\"params\":{\"name\":7,\"arguments\":{}}}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"tools/call\",\"id\":3,\"params\":{\"name\":\"echo\",\"arguments\":7}}",
    };
    for (lines) |line| {
        const text = (try handle(allocator, &instance, line)) orelse return error.NoAnswer;
        defer allocator.free(text);
        var parsed = try answer(allocator, text);
        defer parsed.deinit();
        try std.testing.expectEqual(@as(f64, protocol.ErrorCode.InternalError), numberOf(parsed.value.object.get("error").?.object.get("code").?));
    }
}
