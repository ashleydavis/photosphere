const std = @import("std");
const cli = @import("cli-zig");
const node_utils = @import("node-utils-zig");
const node_api = @import("node-api-zig");
const helpers = @import("test-helpers.zig");
const MockLog = @import("mock-log.zig").MockLog;
const check_for_updates = cli.check_for_updates;

test "tagName reads the release response as response.json() and the tag_name checks do" {
    const allocator = std.testing.allocator;

    const firstTag = check_for_updates.tagName(allocator, "{\"tag_name\":\"v1.2.3\"}").?;
    defer allocator.free(firstTag);
    try std.testing.expectEqualStrings("v1.2.3", firstTag);

    // The last value of a repeated key is kept.
    const lastTag = check_for_updates.tagName(allocator, "{\"tag_name\":\"v1.2.3\",\"tag_name\":\"v2.0.0\"}").?;
    defer allocator.free(lastTag);
    try std.testing.expectEqualStrings("v2.0.0", lastTag);

    // An empty tag, a tag that is not a string, a body that is not an object and a body that is not JSON give none.
    try std.testing.expect(check_for_updates.tagName(allocator, "{\"tag_name\":\"\"}") == null);
    try std.testing.expect(check_for_updates.tagName(allocator, "{\"tag_name\":5}") == null);
    try std.testing.expect(check_for_updates.tagName(allocator, "null") == null);
    try std.testing.expect(check_for_updates.tagName(allocator, "not json") == null);
}

//
// Points the config dir at a path in the root.
//
fn setConfigDir(allocator: std.mem.Allocator, configDir: []const u8) !*std.process.Environ.Map {
    const map = try allocator.create(std.process.Environ.Map);
    errdefer allocator.destroy(map);
    map.* = std.process.Environ.Map.init(allocator);
    try map.put("PHOTOSPHERE_CONFIG_DIR", configDir);
    try map.put("PHOTOSPHERE_STATE_DIR", configDir);
    node_utils.process_env.setEnvironMap(map);
    return map;
}

test "markUpdateAsShown persists the supplied version" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "mark-update");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const configDir = try std.fs.path.join(allocator, &.{ root, "config" });
    defer allocator.free(configDir);
    const environment = try setConfigDir(allocator, configDir);
    defer helpers.freeEnvironment(allocator, environment);
    defer node_utils.process_env.setEnvironMap(null);
    var mock = MockLog.init(allocator);
    defer mock.deinit();
    const log = mock.ilog();

    check_for_updates.markUpdateAsShown(allocator, std.testing.io, "1.3.0");

    const statePath = try std.fs.path.join(allocator, &.{ root, "config", "state.json" });
    defer allocator.free(statePath);
    const lastShown = try node_api.news_state.getLastShownUpdateVersion(allocator, std.testing.io, log, statePath);
    defer if (lastShown) |version| {
        allocator.free(version);
    };
    try std.testing.expectEqualStrings("1.3.0", lastShown.?);
}

test "markUpdateAsShown swallows persistence errors" {
    const allocator = std.testing.allocator;
    const root = try helpers.makeTempDir(allocator, "mark-update-fails");
    defer allocator.free(root);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, root) catch {};
    const blocker = try std.fs.path.join(allocator, &.{ root, "config" });
    defer allocator.free(blocker);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = blocker, .data = "not a directory" });
    const environment = try setConfigDir(allocator, blocker);
    defer helpers.freeEnvironment(allocator, environment);
    defer node_utils.process_env.setEnvironMap(null);

    // A file where the config dir should be, so the state file cannot be written (as when the disk is full).
    check_for_updates.markUpdateAsShown(allocator, std.testing.io, "1.3.0");

    const statePath = try std.fs.path.join(allocator, &.{ blocker, "state.json" });
    defer allocator.free(statePath);
    try std.testing.expect(!node_utils.fs.pathExists(std.testing.io, statePath));
}
