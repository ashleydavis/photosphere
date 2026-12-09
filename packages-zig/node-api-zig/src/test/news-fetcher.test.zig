const std = @import("std");
const builtin = @import("builtin");
const node_api = @import("node-api-zig");
const utils = @import("utils-zig");
const temp_dirs = @import("temp-dirs.zig");
const test_files = @import("test-files.zig");
const thread_messages = @import("../../../utils-zig/src/test/thread-messages.zig");
const fetchNews = node_api.news_fetcher.fetchNews;
const MessageQueue = thread_messages.MessageQueue;
const ThreadAllocator = thread_messages.ThreadAllocator;

//
// A local HTTP server that answers every request with one status and body (stands in for the mocked fetch).
//
//
// The server runs on a thread of its own, which makes its own Io and allocator. It shares nothing with the test: it is given the
// status and body as JSON on its queue of orders, and it posts the port it listens on to the test's queue of events.
//
const FeedServer = struct {
    // The thread the server runs on.
    thread: std.Thread,

    // The server's orders, which the test posts and the server's thread takes.
    orders: MessageQueue,

    // What the server's thread tells the test, which the test takes.
    events: MessageQueue,

    // The port, as the server's thread told the test.
    port: u16,

    //
    // What the server's thread is given: the status and body of every response.
    //
    const Order = struct {
        status: u16,
        body: []const u8,
    };

    //
    // What the server's thread tells the test once it listens.
    //
    const Listening = struct {
        port: u16,
    };

    //
    // Starts the server on its thread and waits for the port it listens on.
    //
    fn start(self: *FeedServer, io: std.Io, allocator: std.mem.Allocator, status: std.http.Status, body: []const u8) !void {
        self.orders = MessageQueue.init();
        self.events = MessageQueue.init();
        try thread_messages.post(&self.orders, io, allocator, Order{
            .status = @intFromEnum(status),
            .body = body,
        });
        self.thread = try std.Thread.spawn(.{}, serveOne, .{ &self.orders, &self.events });
        const listening = try thread_messages.take(Listening, &self.events, io, allocator);
        defer listening.deinit();
        self.port = listening.value.port;
    }

    //
    // Stops the server once it has answered its one request. Every test makes exactly one request, so
    // this waits for that answer rather than canceling a blocked accept, which on Windows can miss the
    // cancel and never return.
    //
    fn stop(self: *FeedServer) void {
        self.thread.join();
        self.orders.deinit();
        self.events.deinit();
    }

    //
    // The server's thread: takes its order, listens on a free port of 127.0.0.1, tells the test the port, then accepts one
    // connection and answers its request.
    //
    fn serveOne(orders: *MessageQueue, events: *MessageQueue) void {
        var thread_allocator: ThreadAllocator = .init;
        defer thread_allocator.deinit();
        const allocator = std.testing.allocator;
        var threaded: std.Io.Threaded = .init_single_threaded;
        threaded.allocator = thread_allocator.allocator();
        defer threaded.deinit();
        const io = threaded.io();
        const parsed_order = thread_messages.take(Order, orders, io, allocator) catch |err| {
            std.debug.panic("The feed server got no order: {s}", .{@errorName(err)});
        };
        defer parsed_order.deinit();
        const order = parsed_order.value;
        const address = std.Io.net.IpAddress.parse("127.0.0.1", 0) catch unreachable;
        var server = address.listen(io, .{
            .reuse_address = true,
        }) catch |err| {
            std.debug.panic("The feed server could not listen: {s}", .{@errorName(err)});
        };
        defer server.deinit(io);
        thread_messages.post(events, io, allocator, Listening{
            .port = server.socket.address.getPort(),
        }) catch |err| {
            std.debug.panic("The feed server could not tell the test its port: {s}", .{@errorName(err)});
        };
        const stream = server.accept(io) catch {
            return;
        };
        defer stream.close(io);
        var receiveBuffer: [4096]u8 = undefined;
        var sendBuffer: [4096]u8 = undefined;
        var connectionReader = stream.reader(io, &receiveBuffer);
        var connectionWriter = stream.writer(io, &sendBuffer);
        var httpServer = std.http.Server.init(&connectionReader.interface, &connectionWriter.interface);
        var request = httpServer.receiveHead() catch {
            return;
        };
        request.respond(order.body, .{
            .status = @enumFromInt(order.status),
            .keep_alive = false,
        }) catch |err| {
            std.debug.panic("The feed server could not answer the request: {s}", .{@errorName(err)});
        };
    }

    //
    // The URL of the feed.
    //
    fn url(self: *FeedServer, allocator: std.mem.Allocator) ![]const u8 {
        return std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}/news.yaml", .{self.port});
    }
};

//
// Fetches a feed served with the status and body.
//
fn fetchServed(allocator: std.mem.Allocator, status: std.http.Status, body: []const u8) ![]const node_api.news_fetcher.INewsItem {
    var server: FeedServer = undefined;
    try server.start(std.testing.io, allocator, status, body);
    defer server.stop();
    const url = try server.url(allocator);
    defer allocator.free(url);
    return fetchNews(allocator, std.testing.io, url);
}

test "returns parsed items when the YAML is valid" {
    const items = try fetchServed(std.testing.allocator, .ok,
        \\items:
        \\  - id: a
        \\    message: Hello
        \\  - id: b
        \\    message: World
        \\    color: warning
        \\    duration: 5000
        \\
    );
    defer node_api.news_fetcher.deinitNewsItems(std.testing.allocator, items);
    try std.testing.expectEqual(@as(usize, 2), items.len);
    try std.testing.expectEqualStrings("a", items[0].id);
    try std.testing.expectEqualStrings("Hello", items[0].message);
    try std.testing.expect(items[0].color == null and items[0].duration == null and items[0].link == null);
    try std.testing.expectEqualStrings("warning", items[1].color.?);
    try std.testing.expectEqual(@as(f64, 5000), items[1].duration.?);
}

test "throws when the YAML is malformed" {
    try std.testing.expectError(error.Thrown, fetchServed(std.testing.allocator, .ok, "::: not yaml :::\n  bad\n - indent"));
}

test "throws when items is missing" {
    try std.testing.expectError(error.Thrown, fetchServed(std.testing.allocator, .ok, "other: stuff\n"));
    try std.testing.expectEqualStrings("Invalid news feed: missing items array", utils.errors.lastErrorMessage());
}

test "throws when an item is missing id" {
    try std.testing.expectError(error.Thrown, fetchServed(std.testing.allocator, .ok, "items:\n  - message: Hello\n"));
    try std.testing.expectEqualStrings("Invalid news item: missing id", utils.errors.lastErrorMessage());
}

test "throws when an item is missing message" {
    try std.testing.expectError(error.Thrown, fetchServed(std.testing.allocator, .ok, "items:\n  - id: a\n"));
    try std.testing.expectEqualStrings("Invalid news item: missing message", utils.errors.lastErrorMessage());
}

test "returns an empty array when items is empty" {
    const items = try fetchServed(std.testing.allocator, .ok, "items: []\n");
    defer node_api.news_fetcher.deinitNewsItems(std.testing.allocator, items);
    try std.testing.expectEqual(@as(usize, 0), items.len);
}

test "throws when the HTTP response is not ok" {
    try std.testing.expectError(error.Thrown, fetchServed(std.testing.allocator, .internal_server_error, ""));
    try std.testing.expectEqualStrings("Failed to fetch news feed: HTTP 500", utils.errors.lastErrorMessage());
}

test "reads from disk for file:// URLs" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const dir = try temp_dirs.makeTempDir(allocator, io, "news-fetcher");
    defer allocator.free(dir);
    defer temp_dirs.removeTempDir(io, dir);
    const filePath = try std.fs.path.join(allocator, &.{ dir, "news feed.yaml" });
    defer allocator.free(filePath);
    try test_files.writeFile(io, filePath,
        \\items:
        \\  - id: a
        \\    message: From file
        \\    link:
        \\      label: Open
        \\      url: https://example.com/open
        \\    action:
        \\      label: Go
        \\      url: https://example.com/go
        \\
    );

    // A file URL has forward slashes and a slash before a Windows drive letter ("file:///C:/dir").
    const forwardSlashDir = try allocator.dupe(u8, dir);
    defer allocator.free(forwardSlashDir);
    std.mem.replaceScalar(u8, forwardSlashDir, '\\', '/');
    const slashBeforeDrive = if (std.mem.startsWith(u8, forwardSlashDir, "/")) "" else "/";
    const url = try std.mem.concat(allocator, u8, &.{ "file://", slashBeforeDrive, forwardSlashDir, "/news%20feed.yaml" });
    defer allocator.free(url);
    const items = try fetchNews(allocator, io, url);
    defer node_api.news_fetcher.deinitNewsItems(allocator, items);
    try std.testing.expectEqual(@as(usize, 1), items.len);
    try std.testing.expectEqualStrings("From file", items[0].message);
    try std.testing.expectEqualStrings("Open", items[0].link.?.label);
    try std.testing.expectEqualStrings("https://example.com/open", items[0].link.?.url);
    try std.testing.expectEqualStrings("Go", items[0].action.?.label);
    try std.testing.expectEqualStrings("https://example.com/go", items[0].action.?.url);
}

test "a link label that is not a string is printed as a JavaScript template string prints it" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const dir = try temp_dirs.makeTempDir(allocator, io, "news-fetcher-labels");
    defer allocator.free(dir);
    defer temp_dirs.removeTempDir(io, dir);
    const filePath = try std.fs.path.join(allocator, &.{ dir, "feed.yaml" });
    defer allocator.free(filePath);
    try test_files.writeFile(io, filePath,
        \\items:
        \\  - id: a
        \\    message: Labels
        \\    link:
        \\      label: 1e21
        \\      url: [1, null, "b"]
        \\
    );
    const forwardSlashPath = try allocator.dupe(u8, filePath);
    defer allocator.free(forwardSlashPath);
    std.mem.replaceScalar(u8, forwardSlashPath, '\\', '/');
    const slashBeforeDrive = if (std.mem.startsWith(u8, forwardSlashPath, "/")) "" else "/";
    const url = try std.mem.concat(allocator, u8, &.{ "file://", slashBeforeDrive, forwardSlashPath });
    defer allocator.free(url);
    const items = try fetchNews(allocator, io, url);
    defer node_api.news_fetcher.deinitNewsItems(allocator, items);

    // `${1e21}` is "1e+21", and `${[1, null, "b"]}` is "1,,b".
    try std.testing.expectEqualStrings("1e+21", items[0].link.?.label);
    try std.testing.expectEqualStrings("1,,b", items[0].link.?.url);
}

test "fileURLToPath parses the URL first, as Bun's fileURLToPath does" {
    const allocator = std.testing.allocator;
    const fileURLToPath = node_api.news_fetcher.fileURLToPath;

    if (builtin.os.tag == .windows) {
        const resolvedPath = try fileURLToPath(allocator, "file:///C:/a/../b/./c?x=1#y");
        defer allocator.free(resolvedPath);
        try std.testing.expectEqualStrings("C:\\b\\c", resolvedPath);
        const uncPath = try fileURLToPath(allocator, "file://server/share/f");
        defer allocator.free(uncPath);
        try std.testing.expectEqualStrings("\\\\server\\share\\f", uncPath);
        // A drive letter where the host would be is the start of the path, written with slashes or backslashes.
        const backslashPath = try fileURLToPath(allocator, "file://C:\\a\\b");
        defer allocator.free(backslashPath);
        try std.testing.expectEqualStrings("C:\\a\\b", backslashPath);
        const slashPath = try fileURLToPath(allocator, "file://C:/a/b");
        defer allocator.free(slashPath);
        try std.testing.expectEqualStrings("C:\\a\\b", slashPath);
        try std.testing.expectError(error.Thrown, fileURLToPath(allocator, "file:///C:/a%2Fb"));
        try std.testing.expectEqualStrings("File URL path must not include encoded \\ or / characters", utils.errors.lastErrorMessage());
        return;
    }

    // The query and fragment are not part of the path, and `.` and `..` segments are resolved.
    const path = try fileURLToPath(allocator, "file:///a/../b/./c?x=1#y");
    defer allocator.free(path);
    try std.testing.expectEqualStrings("/b/c", path);
    // "localhost" is no host at all, and a backslash is a slash.
    const localhostPath = try fileURLToPath(allocator, "file://localhost/a\\b");
    defer allocator.free(localhostPath);
    try std.testing.expectEqualStrings("/a/b", localhostPath);
    // Percent-encoded bytes are decoded, and a % that starts no escape is kept.
    const encodedPath = try fileURLToPath(allocator, "file:///a%20b/%zz/%C3%A9");
    defer allocator.free(encodedPath);
    try std.testing.expectEqualStrings("/a b/%zz/\u{E9}", encodedPath);
    // An empty path is the root.
    const rootPath = try fileURLToPath(allocator, "file://");
    defer allocator.free(rootPath);
    try std.testing.expectEqualStrings("/", rootPath);
    // A drive letter where the host would be is no host but the first segment of the path.
    const drivePath = try fileURLToPath(allocator, "file://C:/a/b");
    defer allocator.free(drivePath);
    try std.testing.expectEqualStrings("/C:/a/b", drivePath);

    try std.testing.expectError(error.Thrown, fileURLToPath(allocator, "file://host/a/b"));
    try std.testing.expectEqualStrings("TypeError", utils.errors.lastErrorName());
    const expectedHostMessage = if (builtin.os.tag == .macos) "File URL host must be \"localhost\" or empty on darwin" else "File URL host must be \"localhost\" or empty on linux";
    try std.testing.expectEqualStrings(expectedHostMessage, utils.errors.lastErrorMessage());

    try std.testing.expectError(error.Thrown, fileURLToPath(allocator, "file:///a/%2Fb"));
    try std.testing.expectEqualStrings("File URL path must not include encoded / characters", utils.errors.lastErrorMessage());
}

test "writes the label and url of a link as a template string would" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const dir = try temp_dirs.makeTempDir(allocator, io, "news-fetcher-links");
    defer allocator.free(dir);
    defer temp_dirs.removeTempDir(io, dir);
    const filePath = try std.fs.path.join(allocator, &.{ dir, "news.yaml" });
    defer allocator.free(filePath);
    try test_files.writeFile(io, filePath,
        \\items:
        \\  - id: array-and-float
        \\    message: m
        \\    link:
        \\      label: [a, null, 2]
        \\      url: 1.5e-7
        \\  - id: bool-and-null
        \\    message: m
        \\    link:
        \\      label: true
        \\      url: null
        \\  - id: object-and-missing
        \\    message: m
        \\    link:
        \\      label: { x: 1 }
        \\  - id: not-an-object
        \\    message: m
        \\    link: somewhere
        \\  - id: falsy
        \\    message: m
        \\    link: 0
        \\    action: 0.0
        \\
    );

    const forwardSlashPath = try allocator.dupe(u8, filePath);
    defer allocator.free(forwardSlashPath);
    std.mem.replaceScalar(u8, forwardSlashPath, '\\', '/');
    const slashBeforeDrive = if (std.mem.startsWith(u8, forwardSlashPath, "/")) "" else "/";
    const url = try std.mem.concat(allocator, u8, &.{ "file://", slashBeforeDrive, forwardSlashPath });
    defer allocator.free(url);
    const items = try fetchNews(allocator, io, url);
    defer node_api.news_fetcher.deinitNewsItems(allocator, items);

    try std.testing.expectEqual(@as(usize, 5), items.len);
    try std.testing.expectEqualStrings("a,,2", items[0].link.?.label);
    try std.testing.expectEqualStrings("1.5e-7", items[0].link.?.url);
    try std.testing.expectEqualStrings("true", items[1].link.?.label);
    try std.testing.expectEqualStrings("null", items[1].link.?.url);
    try std.testing.expectEqualStrings("[object Object]", items[2].link.?.label);
    try std.testing.expectEqualStrings("undefined", items[2].link.?.url);
    try std.testing.expectEqualStrings("undefined", items[3].link.?.label);
    try std.testing.expect(items[4].link == null);
    try std.testing.expect(items[4].action == null);
}

// The URL parser drops tabs, newlines and carriage returns before it reads the path.
test "fileURLToPath drops tabs, newlines and carriage returns from the URL" {
    const allocator = std.testing.allocator;

    // (The path's own separators are those of the platform, so this runs where they are slashes.)
    if (builtin.os.tag == .windows) {
        return;
    }
    const cleanPath = try node_api.news_fetcher.fileURLToPath(allocator, "file:///a\tb/c\nd\r");
    defer allocator.free(cleanPath);
    try std.testing.expectEqualStrings("/ab/cd", cleanPath);
}
