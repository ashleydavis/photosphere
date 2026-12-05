//
// Tests for mcp-server.zig: the MCP server, the tools it offers, and the calls it forwards to the page.
//
// Each test runs the real core on a fake native app with the MCP server running on a free loopback port (the test sets test mode
// in the environment the core reads, which is what makes the server not claim its fixed port), and plays the part of the page: it reads
// the `mcp-tool-request` events the fake native app records and answers them with `mcp-tool-response` messages.
//

const std = @import("std");
const ziggy = @import("ziggy");
const support = @import("test-support.zig");
const main_state = @import("photosphere-core").main_state;
const mcp_server = @import("photosphere-core").mcp_server;
const expectServerStopped = @import("../../../utils-zig/src/test/expect-server-stopped.zig").expectServerStopped;

const TestApp = support.TestApp;
const io = std.testing.io;

//
// The Accept header of an MCP client.
//
const MCP_ACCEPT = "application/json, text/event-stream";

//
// A POST to the server that runs on its own thread, because the server does not answer until the page has, and the test is the page. The
// thread makes its own allocator and Io and shares nothing with the test but the queue it posts its outcome to, as JSON text.
//
const Call = struct {
    // The queue the call's thread posts its outcome to, an ICallOutcome as JSON text.
    outcomes: ziggy.message_queue.MessageQueue,

    // The thread that makes the post.
    thread: std.Thread,

    //
    // Starts the post in place. The payload is a constant of the test's, which the thread only reads.
    //
    fn start(self: *Call, port: u16, payload: []const u8) !void {
        self.outcomes = ziggy.message_queue.MessageQueue.init();
        errdefer self.outcomes.deinit();
        self.thread = try std.Thread.spawn(.{}, run, .{ port, payload, &self.outcomes });
    }

    //
    // Waits for the post to end and returns the body of the answer, allocated with the testing allocator. The caller frees it.
    //
    fn finish(self: *Call) ![]u8 {
        self.thread.join();
        defer self.outcomes.deinit();
        const allocator = std.testing.allocator;
        const message = self.outcomes.tryTake(io, allocator) orelse {
            return error.CallPostedNoOutcome;
        };
        defer allocator.free(message.text);
        const parsed = try std.json.parseFromSlice(ICallOutcome, allocator, message.text, .{});
        defer parsed.deinit();
        if (parsed.value.failed) {
            return error.CallFailed;
        }
        return try allocator.dupe(u8, parsed.value.answer);
    }

    //
    // The thread: makes its own allocator and Io, posts the message and posts the outcome to the test's queue.
    //
    fn run(port: u16, payload: []const u8, outcomes: *ziggy.message_queue.MessageQueue) void {
        var thread_allocator: ziggy.utils.thread_allocator.ThreadAllocator = .init;
        defer thread_allocator.deinit();
        var threaded: std.Io.Threaded = .init_single_threaded;
        threaded.allocator = thread_allocator.allocator();
        defer threaded.deinit();
        const thread_io = threaded.io();
        const allocator = std.testing.allocator;
        var outcome: ICallOutcome = .{
            .failed = false,
            .answer = "",
        };
        var answer_owned: ?[]const u8 = null;
        defer if (answer_owned) |answer| allocator.free(answer);
        if (post(allocator, thread_io, port, payload)) |answer| {
            answer_owned = answer;
            outcome.answer = answer;
        }
        else |err| {
            std.debug.print("The call to the MCP server failed: {s}\n", .{@errorName(err)});
            outcome.failed = true;
        }
        const text = std.json.Stringify.valueAlloc(allocator, outcome, .{}) catch @panic("out of memory reporting the call");
        defer allocator.free(text);
        outcomes.post(thread_io, 0, text) catch @panic("out of memory reporting the call");
    }

    //
    // Posts the message the way an MCP client does, with the thread's allocator and Io, and returns the body of the answer.
    //
    fn post(allocator: std.mem.Allocator, thread_io: std.Io, port: u16, payload: []const u8) ![]const u8 {
        var client: std.http.Client = .{
            .allocator = allocator,
            .io = thread_io,
        };
        defer client.deinit();
        var body: std.Io.Writer.Allocating = .init(allocator);
        defer body.deinit();
        const url = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}/mcp", .{port});
        defer allocator.free(url);
        const result = try client.fetch(.{
            .location = .{
                .url = url,
            },
            .method = .POST,
            .payload = payload,
            .headers = .{
                .content_type = .{
                    .override = "application/json",
                },
            },
            .extra_headers = &.{
                .{
                    .name = "Accept",
                    .value = MCP_ACCEPT,
                },
            },
            .response_writer = &body.writer,
            .keep_alive = false,
        });
        if (result.status != .ok) {
            std.debug.print("The MCP server answered {d}\n", .{@intFromEnum(result.status)});
            return error.UnexpectedStatus;
        }
        return try body.toOwnedSlice();
    }
};

//
// What a call's thread posts to the test when its post has ended.
//
const ICallOutcome = struct {
    // Whether the post failed.
    failed: bool,

    // The body of the answer, or "" when the post failed.
    answer: []const u8,
};

//
// Starts the MCP server on a free port and returns the port it bound.
//
fn startServer(app: *TestApp) !u16 {
    const port = try app.onState(@as(u8, 0), struct {
        fn check(_: u8, state: *main_state.MainState, services: ziggy.core.HandlerServices, _: ziggy.timers.Timers, main_io: std.Io) anyerror!u16 {
            try state.startMcpServer(services, main_io, main_state.stateAllocator());
            return if (state.mcp_server) |server| server.port else 0;
        }
    }.check);
    if (port == 0) {
        return error.ServerDidNotStart;
    }
    return port;
}

//
// Waits for the page to be sent a tool call and returns its request id. The caller frees it.
//
fn waitForRequest(app: *TestApp, tool: []const u8) ![]u8 {
    const allocator = std.testing.allocator;
    const marker = try std.fmt.allocPrint(allocator, "\"type\":\"mcp-tool-request\",\"data\":{{\"requestId\":\"", .{});
    defer allocator.free(marker);
    try app.native_app.expectMessageContaining(std.testing.io, std.testing.allocator, marker);
    const text = try app.native_app.messageAt(std.testing.io, allocator, app.native_app.indexOfContaining(std.testing.io, std.testing.allocator, marker).?);
    defer allocator.free(text);
    const parsed = try std.json.parseFromSlice(struct {
        data: struct {
            data: struct {
                requestId: []const u8,
                tool: []const u8,
            },
        },
    }, allocator, text, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();
    try std.testing.expectEqualStrings(tool, parsed.value.data.data.tool);
    return try allocator.dupe(u8, parsed.value.data.data.requestId);
}

//
// The data of a `mcp-tool-response` message: the request it answers and either the result or the error.
//
const IToolResponseData = struct {
    // The id of the request being answered.
    requestId: []const u8,

    // The tool's result, left out when the tool failed.
    result: ?[]const u8 = null,

    // The tool's error message, left out when the tool succeeded.
    @"error": ?[]const u8 = null,
};

//
// A `mcp-tool-response` message as the page sends it.
//
const IToolResponseMessage = struct {
    // Always "app".
    kind: []const u8,

    // Always "mcp-tool-response".
    name: []const u8,

    // The answer.
    data: IToolResponseData,
};

//
// Answers a tool call the way the page does: a `mcp-tool-response` message holding the request id and the result or the error.
//
fn answerRequest(app: *TestApp, request_id: []const u8, result: ?[]const u8, error_message: ?[]const u8) !void {
    const message = try ziggy.json.stringify(std.testing.allocator, IToolResponseMessage{
        .kind = "app",
        .name = "mcp-tool-response",
        .data = .{
            .requestId = request_id,
            .result = result,
            .@"error" = error_message,
        },
    });
    defer std.testing.allocator.free(message);
    app.native_app.sendMessage(std.testing.allocator, message);
}

test "a tool call is forwarded to the page and the page's answer is the result" {
    var app: TestApp = undefined;
    try app.start();
    defer app.stop();
    const port = try startServer(&app);

    var call: Call = undefined;
    try call.start(port, "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/call\",\"params\":{\"name\":\"list_databases\",\"arguments\":{}}}");
    const request_id = try waitForRequest(&app, "list_databases");
    defer std.testing.allocator.free(request_id);
    try answerRequest(&app, request_id, "the-databases", null);
    const answer = try call.finish();
    defer std.testing.allocator.free(answer);

    try std.testing.expectEqualStrings("event: message\ndata: {\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"the-databases\"}]},\"jsonrpc\":\"2.0\",\"id\":7}\n\n", answer);
}

test "the arguments the tool was called with, with the defaults filled in, are sent to the page" {
    var app: TestApp = undefined;
    try app.start();
    defer app.stop();
    const port = try startServer(&app);

    var call: Call = undefined;
    try call.start(port, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"list_media_files\",\"arguments\":{\"pageId\":\"page-2\"}}}");
    const request_id = try waitForRequest(&app, "list_media_files");
    defer std.testing.allocator.free(request_id);
    const text = try app.native_app.messageAt(std.testing.io, std.testing.allocator, app.native_app.indexOfContaining(std.testing.io, std.testing.allocator, "\"type\":\"mcp-tool-request\"").?);
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"tool\":\"list_media_files\",\"args\":{\"limit\":20,\"pageId\":\"page-2\"}") != null);
    try answerRequest(&app, request_id, "ok", null);
    const answer = try call.finish();
    std.testing.allocator.free(answer);
}

test "a failure of the page is the failure of the tool, with the page's reason as its text" {
    var app: TestApp = undefined;
    try app.start();
    defer app.stop();
    const port = try startServer(&app);

    var call: Call = undefined;
    try call.start(port, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"open_database\",\"arguments\":{\"path\":\"/missing\"}}}");
    const request_id = try waitForRequest(&app, "open_database");
    defer std.testing.allocator.free(request_id);
    try answerRequest(&app, request_id, null, "No database at that path");
    const answer = try call.finish();
    defer std.testing.allocator.free(answer);

    try std.testing.expectEqualStrings("event: message\ndata: {\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"No database at that path\"}],\"isError\":true},\"jsonrpc\":\"2.0\",\"id\":3}\n\n", answer);
}

test "a tool call with arguments that do not match the tool's input is refused without asking the page" {
    var app: TestApp = undefined;
    try app.start();
    defer app.stop();
    const port = try startServer(&app);

    var call: Call = undefined;
    try call.start(port, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"get_media_file_info\",\"arguments\":{}}}");
    const answer = try call.finish();
    defer std.testing.allocator.free(answer);

    try std.testing.expect(std.mem.indexOf(u8, answer, "Input validation error") != null);
    try std.testing.expect(app.native_app.indexOfContaining(std.testing.io, std.testing.allocator, "\"type\":\"mcp-tool-request\"") == null);
}

test "every tool of the desktop app is listed, in order" {
    var app: TestApp = undefined;
    try app.start();
    defer app.stop();
    const port = try startServer(&app);

    var call: Call = undefined;
    try call.start(port, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}");
    const answer = try call.finish();
    defer std.testing.allocator.free(answer);

    const names = [_][]const u8{
        "get_database_summary",
        "list_media_files",
        "get_media_file_info",
        "search_media_files",
        "save_media_file",
        "open_media_file",
        "import_media_files",
        "open_database",
        "close_database",
        "list_databases",
        "delete_media_file",
        "update_media_file",
        "verify_database",
    };
    var position: usize = 0;
    for (names) |name| {
        const needle = try std.fmt.allocPrint(std.testing.allocator, "\"name\":\"{s}\"", .{name});
        defer std.testing.allocator.free(needle);
        const found = std.mem.indexOfPos(u8, answer, position, needle) orelse {
            std.debug.print("The tool {s} is not listed after the one before it.\n", .{name});
            return error.ToolNotListed;
        };
        position = found;
    }
}

test "initialize tells the client what Photosphere is" {
    var app: TestApp = undefined;
    try app.start();
    defer app.stop();
    const port = try startServer(&app);

    var call: Call = undefined;
    try call.start(port, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{},\"clientInfo\":{\"name\":\"t\",\"version\":\"1\"}}}");
    const answer = try call.finish();
    defer std.testing.allocator.free(answer);

    try std.testing.expect(std.mem.indexOf(u8, answer, "\"serverInfo\":{\"name\":\"photosphere\",\"version\":\"dev\"}") != null);
    try std.testing.expect(std.mem.indexOf(u8, answer, "Photosphere is a local-first photo and video management app") != null);
}

test "an answer from the page with no request id is refused" {
    var app: TestApp = undefined;
    try app.start();
    defer app.stop();

    const message = try app.requestError("mcp-tool-response", "{\"result\":\"x\"}");
    defer std.testing.allocator.free(message);

    try std.testing.expectEqualStrings("InvalidMessageData: the field \"requestId\" is missing", message);
}

test "an answer from the page to a request nobody is waiting for is ignored" {
    var app: TestApp = undefined;
    try app.start();
    defer app.stop();

    const reply = try app.requestOk("mcp-tool-response", "{\"requestId\":\"nobody-asked\",\"result\":\"x\"}");
    defer std.testing.allocator.free(reply);

    try std.testing.expectEqualStrings("null", reply);
}

test "stopping the server closes its port" {
    var app: TestApp = undefined;
    try app.start();
    defer app.stop();
    const port = try startServer(&app);

    try app.onState(@as(u8, 0), struct {
        fn check(_: u8, state: *main_state.MainState, _: ziggy.core.HandlerServices, _: ziggy.timers.Timers, main_io: std.Io) anyerror!void {
            state.stopMcpServer(main_io, main_state.stateAllocator());
            try std.testing.expect(state.mcp_server == null);
        }
    }.check);
    try expectServerStopped(io, port);
}

test "the MCP server holds no worker of the task runner, so an app with one worker still runs its tasks" {
    var app: TestApp = undefined;
    try app.startWithWorkers(1);
    defer app.stop();
    _ = try startServer(&app);

    app.native_app.sendMessage(std.testing.allocator, "{\"kind\":\"system\",\"name\":\"add-task\",\"data\":{\"taskId\":\"after-mcp-1\",\"taskType\":\"get-databases\",\"source\":\"test\",\"data\":null,\"priority\":\"background\"}}");
    try app.native_app.expectMessageContaining(std.testing.io, std.testing.allocator, "\"taskId\":\"after-mcp-1\",\"result\":{\"taskId\":\"after-mcp-1\",\"status\":\"succeeded\"");
}

test "the fixed port is the one clients are told to use" {
    try std.testing.expectEqual(@as(u16, 3475), mcp_server.MCP_PORT);
}
