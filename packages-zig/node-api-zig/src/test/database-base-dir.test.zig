//
// Tests of the directory a relative database path is resolved against: the `dbs` directory in the app's data directory, which
// PHOTOSPHERE_DATA_DIR overrides when it is set. Each test gives the thread an environment of its own, so a variable set in the shell that runs the tests
// cannot change the answer, and puts the thread's environment back when it ends.
//

const std = @import("std");
const node_utils = @import("node-utils-zig");
const node_api = @import("node-api-zig");
const withTaskDataDir = node_api.database_base_dir.withTaskDataDir;
const TASK_DATA_DIR_KEY = node_api.database_base_dir.TASK_DATA_DIR_KEY;
const databaseBaseDir = node_api.database_base_dir.databaseBaseDir;
const taskDatabaseBaseDir = node_api.database_base_dir.taskDatabaseBaseDir;

//
// Frees the map withTaskDataDir returned. Its keys and string values are the slices it was given, not copies, so only the map itself is freed.
//
fn freeTaskData(allocator: std.mem.Allocator, value: *std.json.Value) void {
    value.object.deinit(allocator);
}

test "databaseBaseDir is the dbs directory in the data directory when PHOTOSPHERE_DATA_DIR is not set" {
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    const previous = node_utils.process_env.getEnvironMap();
    node_utils.process_env.setEnvironMap(&environment);
    defer node_utils.process_env.setEnvironMap(previous);

    const expected = try std.fs.path.join(std.testing.allocator, &.{ "/data/user/0/app/files", "dbs" });
    defer std.testing.allocator.free(expected);
    const actual = try databaseBaseDir(std.testing.allocator, "/data/user/0/app/files");
    defer std.testing.allocator.free(actual);
    try std.testing.expectEqualStrings(expected, actual);
}

test "databaseBaseDir is the dbs directory in the directory PHOTOSPHERE_DATA_DIR names when it is set" {
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    try environment.put("PHOTOSPHERE_DATA_DIR", "/tmp/scenario-7/files");
    const previous = node_utils.process_env.getEnvironMap();
    node_utils.process_env.setEnvironMap(&environment);
    defer node_utils.process_env.setEnvironMap(previous);

    const expected = try std.fs.path.join(std.testing.allocator, &.{ "/tmp/scenario-7/files", "dbs" });
    defer std.testing.allocator.free(expected);
    const actual = try databaseBaseDir(std.testing.allocator, "/data/user/0/app/files");
    defer std.testing.allocator.free(actual);
    try std.testing.expectEqualStrings(expected, actual);
}

test "databaseBaseDir is the working directory, with no dbs added, for an empty data directory" {
    var environment = std.process.Environ.Map.init(std.testing.allocator);
    defer environment.deinit();
    const previous = node_utils.process_env.getEnvironMap();
    node_utils.process_env.setEnvironMap(&environment);
    defer node_utils.process_env.setEnvironMap(previous);

    const actual = try databaseBaseDir(std.testing.allocator, "");
    defer std.testing.allocator.free(actual);
    try std.testing.expectEqualStrings("", actual);
}

test "withTaskDataDir copies an object and adds the data directory, leaving the given data as it was" {
    const allocator = std.testing.allocator;
    var given: std.json.ObjectMap = .empty;
    defer given.deinit(allocator);
    try given.put(allocator, "databasePath", .{
        .string = "my-photos",
    });

    var result = try withTaskDataDir(allocator, .{
        .object = given,
    }, "/data/user/0/app/files");
    defer freeTaskData(allocator, &result);

    try std.testing.expectEqualStrings("my-photos", result.object.get("databasePath").?.string);
    try std.testing.expectEqualStrings("/data/user/0/app/files", result.object.get(TASK_DATA_DIR_KEY).?.string);
    try std.testing.expect(given.get(TASK_DATA_DIR_KEY) == null);
}

test "withTaskDataDir replaces a data directory already in the data" {
    const allocator = std.testing.allocator;
    var given: std.json.ObjectMap = .empty;
    defer given.deinit(allocator);
    try given.put(allocator, TASK_DATA_DIR_KEY, .{
        .string = "/somewhere/else",
    });

    var result = try withTaskDataDir(allocator, .{
        .object = given,
    }, "/data/user/0/app/files");
    defer freeTaskData(allocator, &result);

    try std.testing.expectEqualStrings("/data/user/0/app/files", result.object.get(TASK_DATA_DIR_KEY).?.string);
}

test "withTaskDataDir makes an object holding the data directory of no data" {

    var result = try withTaskDataDir(std.testing.allocator, .null, "/data/user/0/app/files");
    defer freeTaskData(std.testing.allocator, &result);

    try std.testing.expectEqual(@as(usize, 1), result.object.count());
    try std.testing.expectEqualStrings("/data/user/0/app/files", result.object.get(TASK_DATA_DIR_KEY).?.string);
}

test "withTaskDataDir returns data that is not an object as it is" {

    const result = try withTaskDataDir(std.testing.allocator, .{
        .string = "a name",
    }, "/data/user/0/app/files");

    try std.testing.expectEqualStrings("a name", result.string);
}

test "taskDatabaseBaseDir is the dbs directory in the data directory in the task's data when PHOTOSPHERE_DATA_DIR is not set" {
    const allocator = std.testing.allocator;
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    const previous = node_utils.process_env.getEnvironMap();
    node_utils.process_env.setEnvironMap(&environment);
    defer node_utils.process_env.setEnvironMap(previous);

    var data = try withTaskDataDir(allocator, .null, "/data/user/0/app/files");
    defer freeTaskData(allocator, &data);

    const expected = try std.fs.path.join(std.testing.allocator, &.{ "/data/user/0/app/files", "dbs" });
    defer std.testing.allocator.free(expected);
    const actual = try taskDatabaseBaseDir(allocator, data);
    defer allocator.free(actual);
    try std.testing.expectEqualStrings(expected, actual);
}

test "taskDatabaseBaseDir is the dbs directory in the directory PHOTOSPHERE_DATA_DIR names when it is set" {
    const allocator = std.testing.allocator;
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    try environment.put("PHOTOSPHERE_DATA_DIR", "/tmp/scenario-7/files");
    const previous = node_utils.process_env.getEnvironMap();
    node_utils.process_env.setEnvironMap(&environment);
    defer node_utils.process_env.setEnvironMap(previous);

    var data = try withTaskDataDir(allocator, .null, "/data/user/0/app/files");
    defer freeTaskData(allocator, &data);

    const expected = try std.fs.path.join(std.testing.allocator, &.{ "/tmp/scenario-7/files", "dbs" });
    defer std.testing.allocator.free(expected);
    const actual = try taskDatabaseBaseDir(allocator, data);
    defer allocator.free(actual);
    try std.testing.expectEqualStrings(expected, actual);
}

test "taskDatabaseBaseDir is the working directory, an empty base directory, for data with no data directory" {
    const allocator = std.testing.allocator;
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    const previous = node_utils.process_env.getEnvironMap();
    node_utils.process_env.setEnvironMap(&environment);
    defer node_utils.process_env.setEnvironMap(previous);
    var given: std.json.ObjectMap = .empty;
    defer given.deinit(allocator);
    try given.put(allocator, "databasePath", .{
        .string = "my-photos",
    });

    const fromObject = try taskDatabaseBaseDir(allocator, .{
        .object = given,
    });
    defer allocator.free(fromObject);
    try std.testing.expectEqualStrings("", fromObject);
    const fromNull = try taskDatabaseBaseDir(allocator, .null);
    defer allocator.free(fromNull);
    try std.testing.expectEqualStrings("", fromNull);
}

