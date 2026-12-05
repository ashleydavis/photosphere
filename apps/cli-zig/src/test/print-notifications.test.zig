const std = @import("std");
const cli = @import("cli-zig");
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const node_api = @import("node-api-zig");
const helpers = @import("test-helpers.zig");
const MockLog = @import("mock-log.zig").MockLog;

//
// Sets up a config dir and a news feed file, and returns the environment.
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

test "checkForUpdates returns nothing for the dev version" {
    const log = utils.mute_log.MuteLog.init();
    try std.testing.expect(cli.check_for_updates.checkForUpdates(std.testing.allocator, std.testing.io, log) == null);
}

test "getLatestVersion returns nothing for the dev version" {
    try std.testing.expect(cli.check_for_updates.getLatestVersion(std.testing.allocator, std.testing.io) == null);
}

test "tagName reads the tag_name of a release response, and nothing from a response without one" {
    const allocator = std.testing.allocator;
    const tagName = cli.check_for_updates.tagName;

    const firstTag = tagName(allocator, "{\"tag_name\":\"v1.2.3\"}").?;
    defer allocator.free(firstTag);
    try std.testing.expectEqualStrings("v1.2.3", firstTag);
    try std.testing.expect(tagName(allocator, "{\"tag_name\":\"\"}") == null);
    try std.testing.expect(tagName(allocator, "{\"tag_name\":3}") == null);
    try std.testing.expect(tagName(allocator, "{\"name\":\"v1.2.3\"}") == null);
    try std.testing.expect(tagName(allocator, "[\"v1.2.3\"]") == null);
    try std.testing.expect(tagName(allocator, "not json") == null);
}

test "printNotifications prints the next unseen news item once" {
    const allocator = std.testing.allocator;
    const memory = try utils.memory_log.MemoryLog.init(allocator, .{
        .verbose = false,
        .debug = false,
        .tools = false,
    });
    defer memory.deinit();
    const root = try helpers.makeTempDir(allocator, "notifications");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try setup(allocator, root,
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
        \\
    );
    defer helpers.freeEnvironment(allocator, environment);
    defer node_utils.process_env.setEnvironMap(null);
    cli.picocolors.setColorSupportOverride(false);
    defer cli.picocolors.setColorSupportOverride(null);
    try cli.print_notifications.printNotifications(allocator, std.testing.io, memory.log, false);
    try std.testing.expectEqualStrings("\n\u{1F4F0} News:\n   Hello there\n   Docs: https://example.com/docs\n", memory.stdout());
    // What each later call writes starts where the previous call's text ends.
    const secondStart = memory.stdout().len;
    try cli.print_notifications.printNotifications(allocator, std.testing.io, memory.log, false);
    try std.testing.expectEqualStrings("\n\u{1F4F0} News:\n   Second item\n   Go: https://example.com/go\n", memory.stdout()[secondStart..]);
    const thirdStart = memory.stdout().len;
    try cli.print_notifications.printNotifications(allocator, std.testing.io, memory.log, false);
    try std.testing.expectEqualStrings("", memory.stdout()[thirdStart..]);
    const statePath = try std.fs.path.join(allocator, &.{ root, "config", "state.json" });
    defer allocator.free(statePath);
    const state = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, statePath, allocator, .unlimited);
    defer allocator.free(state);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, state, .{});
    defer parsed.deinit();
    const ids = parsed.value.object.get("news").?.object.get("shown_news_ids").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), ids.len);
    try std.testing.expectEqualStrings("first", ids[0].string);
    try std.testing.expectEqualStrings("second", ids[1].string);
}

test "checkForNews returns nothing when the feed cannot be read" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "notifications-bad");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try setup(allocator, root, "items: [unclosed");
    defer helpers.freeEnvironment(allocator, environment);
    defer node_utils.process_env.setEnvironMap(null);
    try std.testing.expect(cli.check_for_news.checkForNews(allocator, std.testing.io, log) == null);
}

test "prints nothing when quiet is set, and does not even check" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "notifications-quiet");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try setup(allocator, root,
        \\items:
        \\  - id: first
        \\    message: Some news
        \\
    );
    defer helpers.freeEnvironment(allocator, environment);
    defer node_utils.process_env.setEnvironMap(null);
    var capture = std.Io.Writer.Allocating.init(allocator);
    defer capture.deinit();
    utils.console.setCapture(&capture.writer, &capture.writer);
    defer utils.console.setCapture(null, null);
    var mock = MockLog.init(allocator);
    defer mock.deinit();
    const log = mock.ilog();

    try cli.print_notifications.printNotifications(allocator, std.testing.io, log, true);

    try std.testing.expectEqualStrings("", capture.written());
    try std.testing.expectEqual(@as(usize, 0), mock.callCount(.info));

    // The news was not even checked, so it is not recorded as shown.
    const statePath = try std.fs.path.join(allocator, &.{ root, "config", "state.json" });
    defer allocator.free(statePath);
    try std.testing.expect(!node_utils.fs.pathExists(std.testing.io, statePath));
}

test "does not record any update when no update is available" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "notifications-no-update");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try setup(allocator, root, "items: []\n");
    defer helpers.freeEnvironment(allocator, environment);
    defer node_utils.process_env.setEnvironMap(null);
    var mock = MockLog.init(allocator);
    defer mock.deinit();
    const log = mock.ilog();

    try cli.print_notifications.printNotifications(allocator, std.testing.io, log, false);

    const statePath = try std.fs.path.join(allocator, &.{ root, "config", "state.json" });
    defer allocator.free(statePath);
    try std.testing.expect(try node_api.news_state.getLastShownUpdateVersion(allocator, std.testing.io, log, statePath) == null);
}

test "omits update line when checkForUpdates returns undefined" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "notifications-omit-update");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try setup(allocator, root, "items: []\n");
    defer helpers.freeEnvironment(allocator, environment);
    defer node_utils.process_env.setEnvironMap(null);
    var mock = MockLog.init(allocator);
    defer mock.deinit();
    const log = mock.ilog();

    try cli.print_notifications.printNotifications(allocator, std.testing.io, log, false);

    try std.testing.expect(!mock.wasCalledContaining(.info, "A new version is available"));
}

test "prints news heading and message when a news item is available" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "notifications-heading");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try setup(allocator, root,
        \\items:
        \\  - id: a
        \\    message: Hello users
        \\
    );
    defer helpers.freeEnvironment(allocator, environment);
    defer node_utils.process_env.setEnvironMap(null);
    var mock = MockLog.init(allocator);
    defer mock.deinit();
    const log = mock.ilog();

    try cli.print_notifications.printNotifications(allocator, std.testing.io, log, false);

    try std.testing.expect(mock.wasCalledContaining(.info, "\u{1F4F0} News:"));
    try std.testing.expect(mock.wasCalledContaining(.info, "Hello users"));
}

test "renders link and action when present on the news item" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "notifications-link-action");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try setup(allocator, root,
        \\items:
        \\  - id: a
        \\    message: Hello
        \\    link:
        \\      label: Read more
        \\      url: https://example.com/read
        \\    action:
        \\      label: Try it
        \\      url: https://example.com/try
        \\
    );
    defer helpers.freeEnvironment(allocator, environment);
    defer node_utils.process_env.setEnvironMap(null);
    cli.picocolors.setColorSupportOverride(false);
    defer cli.picocolors.setColorSupportOverride(null);
    var mock = MockLog.init(allocator);
    defer mock.deinit();
    const log = mock.ilog();

    try cli.print_notifications.printNotifications(allocator, std.testing.io, log, false);

    try std.testing.expect(mock.wasCalledWith(.info, "   Read more: https://example.com/read"));
    try std.testing.expect(mock.wasCalledWith(.info, "   Try it: https://example.com/try"));
}

test "prints nothing extra when both checks return undefined" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "notifications-nothing");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const environment = try setup(allocator, root, "items: []\n");
    defer helpers.freeEnvironment(allocator, environment);
    defer node_utils.process_env.setEnvironMap(null);
    var mock = MockLog.init(allocator);
    defer mock.deinit();
    const log = mock.ilog();

    try cli.print_notifications.printNotifications(allocator, std.testing.io, log, false);

    try std.testing.expectEqual(@as(usize, 0), mock.callCount(.info));
}

test "printNewsItem prints message body without link or action sections when neither is set" {
    const allocator = std.testing.allocator;
    var mock = MockLog.init(allocator);
    defer mock.deinit();
    const log = mock.ilog();

    try cli.print_notifications.printNewsItem(log, allocator, .{
        .id = "a",
        .message = "Bare message",
    });

    try std.testing.expect(mock.wasCalledContaining(.info, "\u{1F4F0} News:"));
    try std.testing.expect(mock.wasCalledContaining(.info, "Bare message"));
    try std.testing.expectEqual(@as(usize, 3), mock.callCount(.info));
}
