const std = @import("std");
const test_timers = @import("test-timers.zig");
const utils = @import("utils-zig");
const vault_zig = @import("vault-zig");
const node_api = @import("node-api-zig");
const temp_dirs = @import("temp-dirs.zig");
const test_files = @import("test-files.zig");
const test_environment = @import("test-environment.zig");
const fixture_dirs = @import("fixture-dirs.zig");
const recording_task_context = @import("recording-task-context.zig");
const errors = utils.errors;
const setDatabaseOriginHandler = node_api.set_database_origin_worker.setDatabaseOriginHandler;
const createDatabaseHandler = node_api.create_database_worker.createDatabaseHandler;
const addDatabaseEntry = node_api.databases_config.addDatabaseEntry;
const RecordingTaskContext = recording_task_context.RecordingTaskContext;

//
// Runs the handler for a path and an origin (the key is left out of the data when origin is null).
//
fn run(allocator: std.mem.Allocator, io: std.Io, log: utils.log.ILog, context: *RecordingTaskContext, databasePath: []const u8, origin: ?[]const u8) !?std.json.Value {
    var object: std.json.ObjectMap = .empty;
    try object.put(allocator, "databasePath", .{ .string = databasePath });
    if (origin) |text| {
        try object.put(allocator, "origin", .{ .string = text });
    }
    var data: std.json.Value = .{ .object = object };
    defer test_environment.freeBuiltContainers(allocator, &data);
    const resultJson = try setDatabaseOriginHandler(context.services(log), test_timers.timers(), io, allocator, context.context(), data);
    defer if (resultJson) |text| allocator.free(text);
    return null;
}

//
// Reads the config the database keeps on disk, which is a plain file whether or not the database is encrypted.
//
fn readConfigFile(allocator: std.mem.Allocator, io: std.Io, databaseDir: []const u8) !std.json.Parsed(std.json.Value) {
    const config_path = try std.fs.path.join(allocator, &.{ databaseDir, ".db", "config.json" });
    defer allocator.free(config_path);
    const text = try test_files.readFile(allocator, io, config_path);
    defer allocator.free(text);
    return std.json.parseFromSlice(std.json.Value, allocator, text, .{});
}

test "writes the origin into the database's own config" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const test_env = try test_environment.setupEnvironment(io);
    defer test_env.deinit(log);
    var context: RecordingTaskContext = undefined;
    try context.init(allocator, null, null);
    defer context.deinit();
    const databaseDir = try temp_dirs.copyTestDatabase(allocator, io, "1-asset");
    defer allocator.free(databaseDir);
    defer temp_dirs.removeTempDir(io, std.fs.path.dirname(databaseDir).?);

    const output = try run(allocator, io, log, &context, databaseDir, "s3:my-bucket/photos");

    try std.testing.expect(output == null);
    const config_parsed = try readConfigFile(allocator, io, databaseDir);
    defer config_parsed.deinit();
    const config = config_parsed.value.object;
    try std.testing.expectEqualStrings("s3:my-bucket/photos", config.get("origin").?.string);
}

test "an absent origin clears it rather than being ignored" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const test_env = try test_environment.setupEnvironment(io);
    defer test_env.deinit(log);
    var context: RecordingTaskContext = undefined;
    try context.init(allocator, null, null);
    defer context.deinit();
    const databaseDir = try temp_dirs.copyTestDatabase(allocator, io, "1-asset");
    defer allocator.free(databaseDir);
    defer temp_dirs.removeTempDir(io, std.fs.path.dirname(databaseDir).?);
    _ = try run(allocator, io, log, &context, databaseDir, "s3:my-bucket/photos");
    {
        const read = try readConfigFile(allocator, io, databaseDir);
        defer read.deinit();
        try std.testing.expect(read.value.object.get("origin") != null);
    }

    _ = try run(allocator, io, log, &context, databaseDir, null);

    {
        const read = try readConfigFile(allocator, io, databaseDir);
        defer read.deinit();
        try std.testing.expect(read.value.object.get("origin") == null);
    }
}

test "the config is written through the raw storage, so an encrypted database stays readable" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const test_env = try test_environment.setupEnvironment(io);
    defer test_env.deinit(log);
    var context: RecordingTaskContext = undefined;
    try context.init(allocator, null, null);
    defer context.deinit();

    // An encrypted database: its path is listed with the name of a vault secret that holds the key pair.
    const configDir = try temp_dirs.makeTempDir(allocator, io, "set-origin-config");
    defer allocator.free(configDir);
    defer temp_dirs.removeTempDir(io, configDir);
    try test_environment.setEnv("PHOTOSPHERE_CONFIG_DIR", configDir);
    const rootDir = try temp_dirs.makeTempDir(allocator, io, "set-origin-encrypted");
    defer allocator.free(rootDir);
    defer temp_dirs.removeTempDir(io, rootDir);
    const databaseDir = try std.fs.path.join(allocator, &.{ rootDir, "encrypted-db" });
    defer allocator.free(databaseDir);
    try addDatabaseEntry(allocator, io, .{
        .name = "encrypted-db",
        .description = "",
        .path = databaseDir,
        .encryptionKey = "set-origin-test-key",
    });
    const vault = try vault_zig.get_vault.getVault("plaintext");
    const privateKey = try test_files.readFile(allocator, io, fixture_dirs.KEYS_DIR ++ "/ts-private.pem");
    defer allocator.free(privateKey);
    try vault.set(allocator, io, .{
        .name = "set-origin-test-key",
        .type = "encryption-key",
        .value = privateKey,
    });
    var createData: std.json.ObjectMap = .empty;
    try createData.put(allocator, "databasePath", .{ .string = databaseDir });
    var createDataValue: std.json.Value = .{ .object = createData };
    defer test_environment.freeBuiltContainers(allocator, &createDataValue);
    const createdJson = try createDatabaseHandler(context.services(log), test_timers.timers(), io, allocator, context.context(), createDataValue);
    defer if (createdJson) |text| allocator.free(text);

    _ = try run(allocator, io, log, &context, databaseDir, "s3:my-bucket/photos");

    // The sync loop reads this config before it has any encryption key, so writing it through the
    // encrypting storage would leave an origin only a key holder could read, and a background
    // pass would decide the database has nowhere to sync to.
    const config_parsed = try readConfigFile(allocator, io, databaseDir);
    defer config_parsed.deinit();
    const config = config_parsed.value.object;
    try std.testing.expectEqualStrings("s3:my-bucket/photos", config.get("origin").?.string);
}

test "a missing database path is refused rather than writing to nowhere" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const test_env = try test_environment.setupEnvironment(io);
    defer test_env.deinit(log);
    var context: RecordingTaskContext = undefined;
    try context.init(allocator, null, null);
    defer context.deinit();

    try std.testing.expectError(error.Thrown, run(allocator, io, log, &context, "", "s3:my-bucket/photos"));
    try std.testing.expectEqualStrings("databasePath is required", errors.lastErrorMessage());
}

test "throws when the task data has no database path" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const test_env = try test_environment.setupEnvironment(io);
    defer test_env.deinit(log);
    var context: RecordingTaskContext = undefined;
    try context.init(allocator, null, null);
    defer context.deinit();

    try std.testing.expectError(error.Thrown, setDatabaseOriginHandler(context.services(log), test_timers.timers(), io, allocator, context.context(), .{ .object = .empty }));
    try std.testing.expectEqualStrings("databasePath is required", errors.lastErrorMessage());
}

test "throws a descriptive error when the origin is not a string" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const test_env = try test_environment.setupEnvironment(io);
    defer test_env.deinit(log);
    var context: RecordingTaskContext = undefined;
    try context.init(allocator, null, null);
    defer context.deinit();
    var object: std.json.ObjectMap = .empty;
    try object.put(allocator, "databasePath", .{ .string = "db" });
    try object.put(allocator, "origin", .{ .integer = 5 });
    var data: std.json.Value = .{ .object = object };
    defer test_environment.freeBuiltContainers(allocator, &data);

    try std.testing.expectError(error.Thrown, setDatabaseOriginHandler(context.services(log), test_timers.timers(), io, allocator, context.context(), data));
    try std.testing.expectEqualStrings("The set-database-origin task data is not valid: databasePath and origin must be strings", errors.lastErrorMessage());
}
