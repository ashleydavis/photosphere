const std = @import("std");
const cli = @import("cli-zig");
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const node_api = @import("node-api-zig");
const helpers = @import("test-helpers.zig");
const MockLog = @import("mock-log.zig").MockLog;

//
// A news feed of three items: one with a link, one with an action and one with neither.
//
const three_item_feed =
    \\items:
    \\  - id: first
    \\    message: "Hello there"
    \\    link:
    \\      label: "Docs"
    \\      url: "https://example.com/docs"
    \\  - id: second
    \\    message: Second item
    \\    action:
    \\      label: Go
    \\      url: https://example.com/go
    \\  - id: third
    \\    message: Third
    \\
;

//
// Sets up a config dir and a news feed file in the root, and points the process environment at them.
//
fn setup(allocator: std.mem.Allocator, root: []const u8, feed: []const u8) !*std.process.Environ.Map {
    const map = try allocator.create(std.process.Environ.Map);
    map.* = std.process.Environ.Map.init(allocator);
    const configDir = try std.fs.path.join(allocator, &.{ root, "config" });
    defer allocator.free(configDir);
    try map.put("PHOTOSPHERE_CONFIG_DIR", configDir);
    try map.put("PHOTOSPHERE_STATE_DIR", configDir);
    const feedPath = try std.fs.path.join(allocator, &.{ root, "news.yaml" });
    defer allocator.free(feedPath);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = feedPath, .data = feed });
    const feedUrl = try helpers.fileUrl(allocator, feedPath);
    defer allocator.free(feedUrl);
    try map.put("PHOTOSPHERE_NEWS_URL", feedUrl);
    node_utils.process_env.setEnvironMap(map);
    return map;
}

//
// Reads the state file of the config dir.
//
fn readState(allocator: std.mem.Allocator, root: []const u8) ![]const u8 {
    const statePath = try std.fs.path.join(allocator, &.{ root, "config", "state.json" });
    defer allocator.free(statePath);
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, statePath, allocator, .unlimited);
}

//
// Fails unless the state file's news.shown_news_ids holds exactly the ids, in order.
//
fn expectShownNewsIds(allocator: std.mem.Allocator, root: []const u8, expected: []const []const u8) !void {
    const text = try readState(allocator, root);
    defer allocator.free(text);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, text, .{});
    defer parsed.deinit();
    const ids = parsed.value.object.get("news").?.object.get("shown_news_ids").?.array.items;
    try std.testing.expectEqual(expected.len, ids.len);
    for (expected, ids) |expected_id, id| {
        try std.testing.expectEqualStrings(expected_id, id.string);
    }
}

test "newsCommand prints the whole feed newest first, marks the new items and records them as shown" {
    const allocator = std.testing.allocator;
    const memory = try utils.memory_log.MemoryLog.init(allocator, .{
        .verbose = false,
        .debug = false,
        .tools = false,
    });
    defer memory.deinit();
    const root = try helpers.makeTempDir(allocator, "news-command");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try setup(allocator, root, three_item_feed);
    defer helpers.freeEnvironment(allocator, environment);
    defer node_utils.process_env.setEnvironMap(null);
    cli.picocolors.setColorSupportOverride(false);
    defer cli.picocolors.setColorSupportOverride(null);

    // The first item was already shown by the notifications.
    cli.check_for_news.markNewsAsShown(allocator, std.testing.io, &.{"first"});
    try cli.news.newsCommand(allocator, std.testing.io, memory.log);
    try std.testing.expectEqualStrings(
        \\
        \\📋 Photosphere News
        \\
        \\Running version: vdev
        \\
        \\★ Third (new)
        \\★ Second item (new)
        \\     Go: https://example.com/go
        \\• Hello there
        \\     Docs: https://example.com/docs
        \\
    , memory.stdout());
    try expectShownNewsIds(allocator, root, &.{ "first", "second", "third" });

    try cli.news.newsCommand(allocator, std.testing.io, memory.log);
    try std.testing.expect(std.mem.endsWith(u8, memory.stdout(), "\n• Third\n• Second item\n     Go: https://example.com/go\n• Hello there\n     Docs: https://example.com/docs\n"));
}

test "newsCommand says there is no news when the feed is empty or cannot be read" {
    const allocator = std.testing.allocator;
    const memory = try utils.memory_log.MemoryLog.init(allocator, .{
        .verbose = false,
        .debug = false,
        .tools = false,
    });
    defer memory.deinit();
    const root = try helpers.makeTempDir(allocator, "news-command-empty");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    cli.picocolors.setColorSupportOverride(false);
    defer cli.picocolors.setColorSupportOverride(null);
    defer node_utils.process_env.setEnvironMap(null);

    for ([_][]const u8{ "items: []\n", "items: [unclosed" }) |feed| {
        const environment = try setup(allocator, root, feed);
        defer helpers.freeEnvironment(allocator, environment);
        // What this run writes starts where the previous run's text ends.
        const start = memory.stdout().len;
        try cli.news.newsCommand(allocator, std.testing.io, memory.log);
        try std.testing.expectEqualStrings("\n📋 Photosphere News\n\nRunning version: vdev\n\nNo news items available.\n", memory.stdout()[start..]);
    }
}

test "getAllNews pairs every item with whether it was shown, and is empty when the feed cannot be read" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "news-all");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try setup(allocator, root, three_item_feed);
    defer helpers.freeEnvironment(allocator, environment);
    defer node_utils.process_env.setEnvironMap(null);

    cli.check_for_news.markNewsAsShown(allocator, std.testing.io, &.{"second"});
    const allNews = cli.check_for_news.getAllNews(allocator, std.testing.io, log);
    defer cli.check_for_news.deinitAllNews(allocator, allNews);
    try std.testing.expectEqual(@as(usize, 3), allNews.len);
    try std.testing.expectEqualStrings("first", allNews[0].item.id);
    try std.testing.expect(!allNews[0].seen);
    try std.testing.expectEqualStrings("second", allNews[1].item.id);
    try std.testing.expect(allNews[1].seen);
    try std.testing.expectEqualStrings("third", allNews[2].item.id);
    try std.testing.expect(!allNews[2].seen);

    const secondEnvironment = try setup(allocator, root, "items: [unclosed");
    defer helpers.freeEnvironment(allocator, secondEnvironment);
    const noNews = cli.check_for_news.getAllNews(allocator, std.testing.io, log);
    defer cli.check_for_news.deinitAllNews(allocator, noNews);
    try std.testing.expectEqual(@as(usize, 0), noNews.len);
}

test "markNewsAsShown records the ids, and nothing for no ids" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "news-mark");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try setup(allocator, root, three_item_feed);
    defer helpers.freeEnvironment(allocator, environment);
    defer node_utils.process_env.setEnvironMap(null);

    cli.check_for_news.markNewsAsShown(allocator, std.testing.io, &.{});
    const statePath = try std.fs.path.join(allocator, &.{ root, "config", "state.json" });
    defer allocator.free(statePath);
    try std.testing.expect(!node_utils.fs.pathExists(std.testing.io, statePath));
    cli.check_for_news.markNewsAsShown(allocator, std.testing.io, &.{"first"});
    cli.check_for_news.markNewsAsShown(allocator, std.testing.io, &.{ "second", "third" });
    try expectShownNewsIds(allocator, root, &.{ "first", "second", "third" });
}

test "getLatestVersion looks nothing up for the dev version" {
    try std.testing.expect(cli.check_for_updates.getLatestVersion(std.testing.allocator, std.testing.io) == null);
}

test "newsCommand always prints the running version" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "news-command-version");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try setup(allocator, root, "items: []\n");
    defer helpers.freeEnvironment(allocator, environment);
    defer node_utils.process_env.setEnvironMap(null);
    var mock = MockLog.init(allocator);
    defer mock.deinit();
    const log = mock.ilog();

    try cli.news.newsCommand(allocator, std.testing.io, log);

    var found = false;
    for (mock.calls.items) |call| {
        if (call.method == .info and std.mem.indexOf(u8, call.message, "Running version") != null and std.mem.indexOf(u8, call.message, "vdev") != null) {
            found = true;
        }
    }
    try std.testing.expect(found);
}

test "newsCommand omits the latest release line when latest version is unknown" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "news-command-no-latest");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try setup(allocator, root, "items: []\n");
    defer helpers.freeEnvironment(allocator, environment);
    defer node_utils.process_env.setEnvironMap(null);
    var mock = MockLog.init(allocator);
    defer mock.deinit();
    const log = mock.ilog();

    try cli.news.newsCommand(allocator, std.testing.io, log);

    try std.testing.expect(!mock.wasCalledContaining(.info, "Latest release"));
    const statePath = try std.fs.path.join(allocator, &.{ root, "config", "state.json" });
    defer allocator.free(statePath);
    try std.testing.expect(try node_api.news_state.getLastShownUpdateVersion(allocator, std.testing.io, log, statePath) == null);
}

test "newsCommand prints \"No news items available\" when the feed is empty" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "news-command-no-news");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try setup(allocator, root, "items: []\n");
    defer helpers.freeEnvironment(allocator, environment);
    defer node_utils.process_env.setEnvironMap(null);
    var mock = MockLog.init(allocator);
    defer mock.deinit();
    const log = mock.ilog();

    try cli.news.newsCommand(allocator, std.testing.io, log);

    try std.testing.expect(mock.wasCalledContaining(.info, "No news items available"));
    const statePath = try std.fs.path.join(allocator, &.{ root, "config", "state.json" });
    defer allocator.free(statePath);
    try std.testing.expect(!node_utils.fs.pathExists(std.testing.io, statePath));
}

test "newsCommand renders both seen and unseen items and marks unseen ones as shown" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "news-command-seen-unseen");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try setup(allocator, root,
        \\items:
        \\  - id: a
        \\    message: older seen item
        \\  - id: b
        \\    message: new item
        \\
    );
    defer helpers.freeEnvironment(allocator, environment);
    defer node_utils.process_env.setEnvironMap(null);
    var mock = MockLog.init(allocator);
    defer mock.deinit();
    const log = mock.ilog();
    cli.check_for_news.markNewsAsShown(allocator, std.testing.io, &.{"a"});

    try cli.news.newsCommand(allocator, std.testing.io, log);

    try std.testing.expect(mock.wasCalledContaining(.info, "older seen item"));
    var newMarked = false;
    for (mock.calls.items) |call| {
        if (call.method == .info and std.mem.indexOf(u8, call.message, "new item") != null and std.mem.indexOf(u8, call.message, "(new)") != null) {
            newMarked = true;
        }
    }
    try std.testing.expect(newMarked);
    try expectShownNewsIds(allocator, root, &.{ "a", "b" });
}

test "newsCommand renders items newest-first (reverse of feed order)" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "news-command-order");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try setup(allocator, root,
        \\items:
        \\  - id: a
        \\    message: oldest
        \\  - id: b
        \\    message: middle
        \\  - id: c
        \\    message: newest
        \\
    );
    defer helpers.freeEnvironment(allocator, environment);
    defer node_utils.process_env.setEnvironMap(null);
    var mock = MockLog.init(allocator);
    defer mock.deinit();
    const log = mock.ilog();
    cli.check_for_news.markNewsAsShown(allocator, std.testing.io, &.{ "a", "b", "c" });

    try cli.news.newsCommand(allocator, std.testing.io, log);

    var newestIndex: ?usize = null;
    var oldestIndex: ?usize = null;
    for (mock.calls.items, 0..) |call, index| {
        if (newestIndex == null and std.mem.indexOf(u8, call.message, "newest") != null) {
            newestIndex = index;
        }
        if (oldestIndex == null and std.mem.indexOf(u8, call.message, "oldest") != null) {
            oldestIndex = index;
        }
    }
    try std.testing.expect(newestIndex != null);
    try std.testing.expect(oldestIndex != null);
    try std.testing.expect(newestIndex.? < oldestIndex.?);
}

test "newsCommand renders link and action lines when present on items" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "news-command-link-action");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try setup(allocator, root,
        \\items:
        \\  - id: a
        \\    message: Body
        \\    link:
        \\      label: Docs
        \\      url: https://example.com/docs
        \\    action:
        \\      label: Open
        \\      url: https://example.com/open
        \\
    );
    defer helpers.freeEnvironment(allocator, environment);
    defer node_utils.process_env.setEnvironMap(null);
    var mock = MockLog.init(allocator);
    defer mock.deinit();
    const log = mock.ilog();

    try cli.news.newsCommand(allocator, std.testing.io, log);

    try std.testing.expect(mock.wasCalledContaining(.info, "Docs: https://example.com/docs"));
    try std.testing.expect(mock.wasCalledContaining(.info, "Open: https://example.com/open"));
}

test "newsCommand records nothing when every item is already seen" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "news-command-all-seen");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try setup(allocator, root,
        \\items:
        \\  - id: a
        \\    message: a
        \\  - id: b
        \\    message: b
        \\
    );
    defer helpers.freeEnvironment(allocator, environment);
    defer node_utils.process_env.setEnvironMap(null);
    var mock = MockLog.init(allocator);
    defer mock.deinit();
    const log = mock.ilog();
    cli.check_for_news.markNewsAsShown(allocator, std.testing.io, &.{ "a", "b" });
    const stateBefore = try readState(allocator, root);
    defer allocator.free(stateBefore);

    try cli.news.newsCommand(allocator, std.testing.io, log);

    const stateAfter = try readState(allocator, root);
    defer allocator.free(stateAfter);
    try std.testing.expectEqualStrings(stateBefore, stateAfter);
}
