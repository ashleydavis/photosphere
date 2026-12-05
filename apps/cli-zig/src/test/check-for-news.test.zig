const std = @import("std");
const cli = @import("cli-zig");
const node_utils = @import("node-utils-zig");
const node_api = @import("node-api-zig");
const helpers = @import("test-helpers.zig");
const MockLog = @import("mock-log.zig").MockLog;
const checkForNews = cli.check_for_news.checkForNews;
const getAllNews = cli.check_for_news.getAllNews;
const markNewsAsShown = cli.check_for_news.markNewsAsShown;

//
// A feed of three items.
//
const three_item_feed =
    \\items:
    \\  - id: a
    \\    message: first
    \\  - id: b
    \\    message: second
    \\  - id: c
    \\    message: third
    \\
;

//
// Sets up a config dir and a news feed file in the root, and points the process environment at them (the
// feed is read from a real feed file through a file URL).
//
fn setup(allocator: std.mem.Allocator, root: []const u8, feed: []const u8) !*std.process.Environ.Map {
    const map = try allocator.create(std.process.Environ.Map);
    errdefer helpers.freeEnvironment(allocator, map);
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
// Frees the ids getShownNewsIds returned and the list itself.
//
fn freeShownIds(allocator: std.mem.Allocator, ids: []const []const u8) void {
    for (ids) |id| {
        allocator.free(id);
    }
    allocator.free(ids);
}

//
// The path of the state file in the config dir.
//
fn statePath(allocator: std.mem.Allocator, root: []const u8) ![]const u8 {
    return std.fs.path.join(allocator, &.{ root, "config", "state.json" });
}

test "checkForNews returns oldest unseen item and marks it shown" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "check-for-news-oldest");
    defer allocator.free(root);
    const statePathValue = try statePath(allocator, root);
    defer allocator.free(statePathValue);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try setup(allocator, root, three_item_feed);
    defer helpers.freeEnvironment(allocator, environment);
    defer node_utils.process_env.setEnvironMap(null);
    var mock = MockLog.init(allocator);
    defer mock.deinit();
    const log = mock.ilog();

    const result = checkForNews(allocator, std.testing.io, log).?;
    defer cli.check_for_news.deinitNewsItem(allocator, result);

    try std.testing.expectEqualStrings("a", result.id);
    try std.testing.expectEqualStrings("first", result.message);
    const shownIds = try node_api.news_state.getShownNewsIds(allocator, std.testing.io, log, statePathValue);
    defer freeShownIds(allocator, shownIds);
    try std.testing.expectEqual(@as(usize, 1), shownIds.len);
    try std.testing.expectEqualStrings("a", shownIds[0]);
}

test "checkForNews skips items already in the shown set" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "check-for-news-skips");
    defer allocator.free(root);
    const statePathValue = try statePath(allocator, root);
    defer allocator.free(statePathValue);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try setup(allocator, root, three_item_feed);
    defer helpers.freeEnvironment(allocator, environment);
    defer node_utils.process_env.setEnvironMap(null);
    var mock = MockLog.init(allocator);
    defer mock.deinit();
    const log = mock.ilog();
    markNewsAsShown(allocator, std.testing.io, &.{"a"});

    const result = checkForNews(allocator, std.testing.io, log).?;
    defer cli.check_for_news.deinitNewsItem(allocator, result);

    try std.testing.expectEqualStrings("b", result.id);
    try std.testing.expectEqualStrings("second", result.message);
    const shownIds = try node_api.news_state.getShownNewsIds(allocator, std.testing.io, log, statePathValue);
    defer freeShownIds(allocator, shownIds);
    try std.testing.expectEqual(@as(usize, 2), shownIds.len);
    try std.testing.expectEqualStrings("a", shownIds[0]);
    try std.testing.expectEqualStrings("b", shownIds[1]);
}

test "checkForNews returns undefined when there are no unseen items" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "check-for-news-none-unseen");
    defer allocator.free(root);
    const statePathValue = try statePath(allocator, root);
    defer allocator.free(statePathValue);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try setup(allocator, root,
        \\items:
        \\  - id: a
        \\    message: first
        \\
    );
    defer helpers.freeEnvironment(allocator, environment);
    defer node_utils.process_env.setEnvironMap(null);
    var mock = MockLog.init(allocator);
    defer mock.deinit();
    const log = mock.ilog();
    markNewsAsShown(allocator, std.testing.io, &.{"a"});
    const stateBefore = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, statePathValue, allocator, .unlimited);
    defer allocator.free(stateBefore);

    const result = checkForNews(allocator, std.testing.io, log);

    try std.testing.expect(result == null);
    const stateAfter = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, statePathValue, allocator, .unlimited);
    defer allocator.free(stateAfter);
    try std.testing.expectEqualStrings(stateBefore, stateAfter);
}

test "checkForNews returns undefined when the feed is empty" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "check-for-news-empty");
    defer allocator.free(root);
    const statePathValue = try statePath(allocator, root);
    defer allocator.free(statePathValue);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try setup(allocator, root, "items: []\n");
    defer helpers.freeEnvironment(allocator, environment);
    defer node_utils.process_env.setEnvironMap(null);
    var mock = MockLog.init(allocator);
    defer mock.deinit();
    const log = mock.ilog();

    const result = checkForNews(allocator, std.testing.io, log);

    try std.testing.expect(result == null);
    try std.testing.expect(!node_utils.fs.pathExists(std.testing.io, statePathValue));
}

test "checkForNews returns undefined and swallows errors when fetchNews throws" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "check-for-news-throws");
    defer allocator.free(root);
    const statePathValue = try statePath(allocator, root);
    defer allocator.free(statePathValue);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try setup(allocator, root, three_item_feed);
    defer helpers.freeEnvironment(allocator, environment);
    defer node_utils.process_env.setEnvironMap(null);
    var mock = MockLog.init(allocator);
    defer mock.deinit();
    const log = mock.ilog();

    // The feed file is removed, so reading it fails (the network being down).
    const feedPath = try std.fs.path.join(allocator, &.{ root, "news.yaml" });
    defer allocator.free(feedPath);
    try std.Io.Dir.cwd().deleteFile(std.testing.io, feedPath);
    const result = checkForNews(allocator, std.testing.io, log);

    try std.testing.expect(result == null);
    try std.testing.expect(!node_utils.fs.pathExists(std.testing.io, statePathValue));
}

test "getAllNews returns all items with seen state derived from shown ids" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "check-for-news-all");
    defer allocator.free(root);
    const statePathValue = try statePath(allocator, root);
    defer allocator.free(statePathValue);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try setup(allocator, root, three_item_feed);
    defer helpers.freeEnvironment(allocator, environment);
    defer node_utils.process_env.setEnvironMap(null);
    var mock = MockLog.init(allocator);
    defer mock.deinit();
    const log = mock.ilog();
    markNewsAsShown(allocator, std.testing.io, &.{ "a", "c" });

    const result = getAllNews(allocator, std.testing.io, log);
    defer cli.check_for_news.deinitAllNews(allocator, result);

    try std.testing.expectEqual(@as(usize, 3), result.len);
    try std.testing.expectEqualStrings("a", result[0].item.id);
    try std.testing.expectEqualStrings("first", result[0].item.message);
    try std.testing.expect(result[0].seen);
    try std.testing.expectEqualStrings("b", result[1].item.id);
    try std.testing.expectEqualStrings("second", result[1].item.message);
    try std.testing.expect(!result[1].seen);
    try std.testing.expectEqualStrings("c", result[2].item.id);
    try std.testing.expectEqualStrings("third", result[2].item.message);
    try std.testing.expect(result[2].seen);
}

test "getAllNews does not mark anything as shown" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "check-for-news-all-no-mark");
    defer allocator.free(root);
    const statePathValue = try statePath(allocator, root);
    defer allocator.free(statePathValue);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try setup(allocator, root, "items:\n  - id: a\n    message: first\n");
    defer helpers.freeEnvironment(allocator, environment);
    defer node_utils.process_env.setEnvironMap(null);
    var mock = MockLog.init(allocator);
    defer mock.deinit();
    const log = mock.ilog();

    const noNews = getAllNews(allocator, std.testing.io, log);
    defer cli.check_for_news.deinitAllNews(allocator, noNews);

    try std.testing.expect(!node_utils.fs.pathExists(std.testing.io, statePathValue));
}

test "getAllNews returns empty array on fetch failure" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "check-for-news-all-fails");
    defer allocator.free(root);
    const statePathValue = try statePath(allocator, root);
    defer allocator.free(statePathValue);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try setup(allocator, root, three_item_feed);
    defer helpers.freeEnvironment(allocator, environment);
    defer node_utils.process_env.setEnvironMap(null);
    var mock = MockLog.init(allocator);
    defer mock.deinit();
    const log = mock.ilog();

    const feedPath = try std.fs.path.join(allocator, &.{ root, "news.yaml" });
    defer allocator.free(feedPath);
    try std.Io.Dir.cwd().deleteFile(std.testing.io, feedPath);
    const result = getAllNews(allocator, std.testing.io, log);
    defer cli.check_for_news.deinitAllNews(allocator, result);

    try std.testing.expectEqual(@as(usize, 0), result.len);
}

test "markNewsAsShown records the supplied ids" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "check-for-news-mark");
    defer allocator.free(root);
    const statePathValue = try statePath(allocator, root);
    defer allocator.free(statePathValue);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try setup(allocator, root, three_item_feed);
    defer helpers.freeEnvironment(allocator, environment);
    defer node_utils.process_env.setEnvironMap(null);
    var mock = MockLog.init(allocator);
    defer mock.deinit();
    const log = mock.ilog();

    markNewsAsShown(allocator, std.testing.io, &.{ "a", "b" });

    const shownIds = try node_api.news_state.getShownNewsIds(allocator, std.testing.io, log, statePathValue);
    defer freeShownIds(allocator, shownIds);
    try std.testing.expectEqual(@as(usize, 2), shownIds.len);
    try std.testing.expectEqualStrings("a", shownIds[0]);
    try std.testing.expectEqualStrings("b", shownIds[1]);
}

test "markNewsAsShown is a no-op when given an empty array" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "check-for-news-mark-empty");
    defer allocator.free(root);
    const statePathValue = try statePath(allocator, root);
    defer allocator.free(statePathValue);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try setup(allocator, root, three_item_feed);
    defer helpers.freeEnvironment(allocator, environment);
    defer node_utils.process_env.setEnvironMap(null);

    markNewsAsShown(allocator, std.testing.io, &.{});

    try std.testing.expect(!node_utils.fs.pathExists(std.testing.io, statePathValue));
}

test "markNewsAsShown swallows persistence errors" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "check-for-news-mark-fails");
    defer allocator.free(root);
    const statePathValue = try statePath(allocator, root);
    defer allocator.free(statePathValue);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try setup(allocator, root, three_item_feed);
    defer helpers.freeEnvironment(allocator, environment);
    defer node_utils.process_env.setEnvironMap(null);

    // A file where the config dir should be, so the state file cannot be written (as when the disk is full).
    const configPath = try std.fs.path.join(allocator, &.{ root, "config" });
    defer allocator.free(configPath);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = configPath, .data = "not a directory" });
    markNewsAsShown(allocator, std.testing.io, &.{"a"});

    // Reaching here is the check: markNewsAsShown returned without an error.
    try std.testing.expect(!node_utils.fs.pathExists(std.testing.io, statePathValue));
}
