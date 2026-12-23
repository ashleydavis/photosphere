//
// Tests for the task that creates the default database and records it. Every platform runs this one,
// so what a default database is cannot differ between them.
//
// The three things it does have to happen together: a database recorded as the default but missing
// from the list is one the user cannot open, and a database that exists but is recorded nowhere is
// created again on the next pass, on top of the one that is already there.
//
// It runs against the real filesystem, from a temporary directory standing in for the app's storage
// sandbox, because a real database and the two files are what it is for.
//

const std = @import("std");
const test_timers = @import("test-timers.zig");
const utils = @import("utils-zig");
const node_api = @import("node-api-zig");
const api = @import("api-zig");
const temp_dirs = @import("temp-dirs.zig");
const test_files = @import("test-files.zig");
const test_environment = @import("test-environment.zig");
const recording_task_context = @import("recording-task-context.zig");
const errors = utils.errors;
const DEFAULT_DATABASE_DISPLAY_NAME = api.import.DEFAULT_DATABASE_DISPLAY_NAME;
const createDefaultDatabaseHandler = node_api.create_default_database_worker.createDefaultDatabaseHandler;
const readConfigHandler = node_api.config_worker.readConfigHandler;
const buildConfigYaml = node_api.config_worker.buildConfigYaml;
const getDatabases = node_api.databases_config.getDatabases;
const getRecentDatabaseNames = node_api.databases_config.getRecentDatabaseNames;
const getLastDatabase = node_api.databases_config.getLastDatabase;
const IDatabaseEntry = node_api.databases_config.IDatabaseEntry;
const IDatabasesConfig = node_api.databases_config.IDatabasesConfig;
const deinitDatabasesConfig = node_api.databases_config.deinitDatabasesConfig;
const defaultConfigFile = node_api.config_format.defaultConfigFile;
const checkDatabaseExists = node_api.media_file_database.checkDatabaseExists;
const addDatabaseEntry = node_api.databases_config.addDatabaseEntry;
const markDatabaseOpened = node_api.databases_config.markDatabaseOpened;
const setLastDatabase = node_api.databases_config.setLastDatabase;
const RecordingTaskContext = recording_task_context.RecordingTaskContext;

//
// What each test works in: a temporary directory standing in for the app's storage sandbox, holding the database the task
// creates and the two files it records it in. The config directory is pointed at it too, so the databases.toml the task
// writes is the one the tests read and add to with the databases-config functions.
//
const Sandbox = struct {
    // The environment of the test (see test-environment.zig), freed by deinit.
    test_env: *test_environment.TestEnvironment,

    // Allocates everything the test makes.

    // The temporary directory.
    tempDir: []const u8,

    // The database the task creates.
    databasePath: []const u8,

    // The path of config.toml.
    configPath: []const u8,

    // The task context. The database it creates is stamped with the identifiers from here.
    context: RecordingTaskContext,

    //
    // Makes the temporary directory.
    //
    fn init(self: *Sandbox) !void {
        const allocator = std.testing.allocator;
        const io = std.testing.io;
        self.test_env = try test_environment.setupEnvironment(io);
        self.tempDir = try temp_dirs.makeTempDir(allocator, io, "create-default-database");
        try test_environment.setEnv("PHOTOSPHERE_CONFIG_DIR", self.tempDir);
        self.databasePath = try std.fs.path.join(allocator, &.{ self.tempDir, "photosphere-default" });
        self.configPath = try std.fs.path.join(allocator, &.{ self.tempDir, "config.toml" });
        try self.context.init(allocator, null, null);
    }

    //
    // Removes the temporary directory.
    //
    fn deinit(self: *Sandbox, log: utils.log.ILog) void {
        temp_dirs.removeTempDir(std.testing.io, self.tempDir);
        std.testing.allocator.free(self.tempDir);
        std.testing.allocator.free(self.databasePath);
        std.testing.allocator.free(self.configPath);
        self.context.deinit();
        self.test_env.deinit(log);
    }

    //
    // Runs the task for the sandbox's paths.
    //
    fn run(self: *Sandbox, log: utils.log.ILog, open: bool) !?std.json.Parsed(std.json.Value) {
        const allocator = std.testing.allocator;
        var object: std.json.ObjectMap = .empty;
        try object.put(allocator, "databasePath", .{
            .string = self.databasePath,
        });
        try object.put(allocator, "configPath", .{
            .string = self.configPath,
        });
        try object.put(allocator, "open", .{
            .bool = open,
        });
        var data: std.json.Value = .{ .object = object };
        defer test_environment.freeBuiltContainers(allocator, &data);
        const result = try createDefaultDatabaseHandler(self.context.services(log), test_timers.timers(), std.testing.io, allocator, self.context.context(), data);
        if (result == null) {
            return null;
        }
        defer allocator.free(result.?);
        return try test_environment.parseResult(allocator, result);
    }

    //
    // Reads the settings back through the read-config task.
    //
    fn readSettings(self: *Sandbox, log: utils.log.ILog) !std.json.Parsed(std.json.Value) {
        const allocator = std.testing.allocator;
        var object: std.json.ObjectMap = .empty;
        try object.put(allocator, "configPath", .{
            .string = self.configPath,
        });
        var data: std.json.Value = .{ .object = object };
        defer test_environment.freeBuiltContainers(allocator, &data);
        const resultJson = try readConfigHandler(self.context.services(log), test_timers.timers(), std.testing.io, allocator, self.context.context(), data);
        defer if (resultJson) |text| allocator.free(text);
        return test_environment.parseResult(allocator, resultJson);
    }

    //
    // Reads the database list back from databases.toml.
    //
    fn readDatabases(_: *Sandbox) ![]const IDatabaseEntry {
        return getDatabases(std.testing.allocator, std.testing.io);
    }

    //
    // Writes a config.toml holding the given media import and syncing settings.
    //
    fn writeConfig(self: *Sandbox, albumId: []const u8, mediaImportPauseMs: i64, syncEnabled: bool, syncOnlyOnWifi: bool, syncDatabasePath: ?[]const u8, syncPauseMs: i64) !void {
        const allocator = std.testing.allocator;
        var config = try defaultConfigFile(allocator);
        // defaultConfigFile allocates the empty sources list, which the settings below replace with a literal one.
        const defaultSources = config.mediaImport.settings.sources;
        defer allocator.free(defaultSources);
        config.mediaImport = .{
            .settings = .{
                .enabled = true,
                .sources = &.{.{
                    .@"device-album" = .{
                        .albumId = albumId,
                    },
                }},
            },
            .defaultDatabasePath = null,
            .pauseBetweenRunsMs = .{
                .integer = mediaImportPauseMs,
            },
        };
        config.sync = .{
            .settings = .{
                .enabled = syncEnabled,
                .onlyOnWifi = syncOnlyOnWifi,
            },
            .databasePath = syncDatabasePath,
            .pauseBetweenRunsMs = .{
                .integer = syncPauseMs,
            },
        };
        try node_api.config_file.saveConfigFile(allocator, std.testing.io, self.configPath, config);
    }
};

//
// The paths of the entries of a database list.
//
fn entryPaths(allocator: std.mem.Allocator, databases: []const IDatabaseEntry) ![]const []const u8 {
    var paths: std.ArrayList([]const u8) = .empty;
    errdefer paths.deinit(allocator);
    for (databases) |entry| {
        try paths.append(allocator, entry.path);
    }
    return try paths.toOwnedSlice(allocator);
}

test "creates a real database at the path" {
    const log = utils.mute_log.MuteLog.init();
    var sandbox: Sandbox = undefined;
    try sandbox.init();
    defer sandbox.deinit(log);

    const output = try sandbox.run(log, true);
    defer if (output) |parsed| parsed.deinit();

    try std.testing.expect(output == null);
    try std.testing.expect(try checkDatabaseExists(std.testing.allocator, std.testing.io, log, "", sandbox.databasePath, null));
}

test "records the database as the default and adds it to the database list" {
    const log = utils.mute_log.MuteLog.init();
    var sandbox: Sandbox = undefined;
    try sandbox.init();
    defer sandbox.deinit(log);
    try sandbox.writeConfig("all", 5000, false, true, null, 300000);

    {
        const ignored = try sandbox.run(log, true);
        defer if (ignored) |parsed| parsed.deinit();
    }

    const settings_parsed = try sandbox.readSettings(log);
    defer settings_parsed.deinit();
    const settings = settings_parsed.value.object;
    try std.testing.expectEqualStrings(sandbox.databasePath, settings.get("mediaImport").?.object.get("defaultDatabasePath").?.string);

    const entries = try sandbox.readDatabases();
    defer {
        var databases_config: IDatabasesConfig = .{ .databases = entries };
        deinitDatabasesConfig(std.testing.allocator, &databases_config);
    }
    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqualStrings(DEFAULT_DATABASE_DISPLAY_NAME, entries[0].name);
    try std.testing.expectEqualStrings("", entries[0].description);
    try std.testing.expectEqualStrings(sandbox.databasePath, entries[0].path);
}

test "records the database when there is no settings file and no database list yet" {
    const log = utils.mute_log.MuteLog.init();
    var sandbox: Sandbox = undefined;
    try sandbox.init();
    defer sandbox.deinit(log);

    {
        const ignored = try sandbox.run(log, true);
        defer if (ignored) |parsed| parsed.deinit();
    }

    const settings_parsed = try sandbox.readSettings(log);
    defer settings_parsed.deinit();
    const settings = settings_parsed.value.object;
    try std.testing.expectEqualStrings(sandbox.databasePath, settings.get("mediaImport").?.object.get("defaultDatabasePath").?.string);
    const entries = try sandbox.readDatabases();
    defer {
        var databases_config: IDatabasesConfig = .{ .databases = entries };
        deinitDatabasesConfig(std.testing.allocator, &databases_config);
    }
    try std.testing.expectEqual(@as(usize, 1), entries.len);
}

test "leaves the rest of the settings exactly as it found them" {
    const log = utils.mute_log.MuteLog.init();
    var sandbox: Sandbox = undefined;
    try sandbox.init();
    defer sandbox.deinit(log);

    // The pass that creates the database runs while the user may be changing the settings, and
    // this write must not undo what they chose.
    try sandbox.writeConfig("holiday-album", 1500, true, false, "a-database-the-user-opened", 90000);

    {
        const ignored = try sandbox.run(log, true);
        defer if (ignored) |parsed| parsed.deinit();
    }

    const settings_parsed = try sandbox.readSettings(log);
    defer settings_parsed.deinit();
    const settings = settings_parsed.value.object;
    const mediaImport = settings.get("mediaImport").?.object;
    try std.testing.expectEqual(true, mediaImport.get("settings").?.object.get("enabled").?.bool);
    const sources = mediaImport.get("settings").?.object.get("sources").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), sources.len);
    try std.testing.expectEqualStrings("device-album", sources[0].object.get("type").?.string);
    try std.testing.expectEqualStrings("holiday-album", sources[0].object.get("albumId").?.string);
    try std.testing.expectEqual(@as(i64, 1500), mediaImport.get("pauseBetweenRunsMs").?.integer);

    // The syncing settings share the file and must survive this write untouched.
    const sync = settings.get("sync").?.object;
    try std.testing.expectEqual(true, sync.get("settings").?.object.get("enabled").?.bool);
    try std.testing.expectEqual(false, sync.get("settings").?.object.get("onlyOnWifi").?.bool);
    try std.testing.expectEqualStrings("a-database-the-user-opened", sync.get("databasePath").?.string);
    try std.testing.expectEqual(@as(i64, 90000), sync.get("pauseBetweenRunsMs").?.integer);
}

test "keeps the databases the user already has" {
    const log = utils.mute_log.MuteLog.init();
    var sandbox: Sandbox = undefined;
    try sandbox.init();
    defer sandbox.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    try addDatabaseEntry(allocator, io, .{
        .name = "Holiday",
        .description = "Trip photos",
        .path = "holiday",
    });
    const openedStatePath = try std.fs.path.join(allocator, &.{ sandbox.tempDir, "state.json" });
    defer allocator.free(openedStatePath);
    try markDatabaseOpened(allocator, io, openedStatePath, "Holiday");

    {
        const ignored = try sandbox.run(log, true);
        defer if (ignored) |parsed| parsed.deinit();
    }

    const databases = try sandbox.readDatabases();
    defer {
        var databases_config: IDatabasesConfig = .{ .databases = databases };
        deinitDatabasesConfig(allocator, &databases_config);
    }
    const paths = try entryPaths(allocator, databases);
    defer allocator.free(paths);
    try std.testing.expectEqual(@as(usize, 2), paths.len);
    try std.testing.expectEqualStrings("holiday", paths[0]);
    try std.testing.expectEqualStrings(sandbox.databasePath, paths[1]);
    const recentStatePath = try std.fs.path.join(allocator, &.{ sandbox.tempDir, "state.json" });
    defer allocator.free(recentStatePath);
    const recentNames = try getRecentDatabaseNames(allocator, io, recentStatePath);
    defer {
        for (recentNames) |recentName| {
            allocator.free(recentName);
        }
        allocator.free(recentNames);
    }
    try std.testing.expectEqual(@as(usize, 1), recentNames.len);
    try std.testing.expectEqualStrings("Holiday", recentNames[0]);
}

test "refuses to list the default database under a name another database already has" {
    const log = utils.mute_log.MuteLog.init();
    var sandbox: Sandbox = undefined;
    try sandbox.init();
    defer sandbox.deinit(log);
    const allocator = std.testing.allocator;
    try addDatabaseEntry(allocator, std.testing.io, .{
        .name = DEFAULT_DATABASE_DISPLAY_NAME,
        .description = "",
        .path = "elsewhere",
    });

    try std.testing.expectError(error.Thrown, sandbox.run(log, true));

    const expectedMessage = try std.fmt.allocPrint(allocator, "A database named \"{s}\" already exists at elsewhere, so the default database at {s} cannot be listed under that name.", .{ DEFAULT_DATABASE_DISPLAY_NAME, sandbox.databasePath });
    defer allocator.free(expectedMessage);
    try std.testing.expectEqualStrings(expectedMessage, errors.lastErrorMessage());
    const databases = try sandbox.readDatabases();
    defer {
        var databases_config: IDatabasesConfig = .{ .databases = databases };
        deinitDatabasesConfig(allocator, &databases_config);
    }
    const paths = try entryPaths(allocator, databases);
    defer allocator.free(paths);
    try std.testing.expectEqual(@as(usize, 1), paths.len);
    try std.testing.expectEqualStrings("elsewhere", paths[0]);
}

test "keeps the database the user had open" {
    const log = utils.mute_log.MuteLog.init();
    var sandbox: Sandbox = undefined;
    try sandbox.init();
    defer sandbox.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    try addDatabaseEntry(allocator, io, .{
        .name = "Holiday",
        .description = "Trip photos",
        .path = "holiday",
    });
    const openedStatePath = try std.fs.path.join(allocator, &.{ sandbox.tempDir, "state.json" });
    defer allocator.free(openedStatePath);
    try setLastDatabase(allocator, io, openedStatePath, "holiday");

    {
        const ignored = try sandbox.run(log, true);
        defer if (ignored) |parsed| parsed.deinit();
    }

    const lastStatePath = try std.fs.path.join(allocator, &.{ sandbox.tempDir, "state.json" });
    defer allocator.free(lastStatePath);
    const lastDatabase = try getLastDatabase(allocator, io, lastStatePath);
    defer if (lastDatabase) |databasePath| allocator.free(databasePath);
    try std.testing.expectEqualStrings("holiday", lastDatabase.?);
}

test "recording the same database twice does not list it twice" {
    const log = utils.mute_log.MuteLog.init();
    var sandbox: Sandbox = undefined;
    try sandbox.init();
    defer sandbox.deinit(log);

    // A pass can be interrupted after the database is recorded and before the import finishes, so
    // the next pass may record it again.
    {
        const ignored = try sandbox.run(log, true);
        defer if (ignored) |parsed| parsed.deinit();
    }
    {
        const ignored = try sandbox.run(log, true);
        defer if (ignored) |parsed| parsed.deinit();
    }

    const databases = try sandbox.readDatabases();
    defer {
        var databases_config: IDatabasesConfig = .{ .databases = databases };
        deinitDatabasesConfig(std.testing.allocator, &databases_config);
    }
    const paths = try entryPaths(std.testing.allocator, databases);
    defer std.testing.allocator.free(paths);
    try std.testing.expectEqual(@as(usize, 1), paths.len);
    try std.testing.expectEqualStrings(sandbox.databasePath, paths[0]);
}

test "does not create the database again when one is already there" {
    const log = utils.mute_log.MuteLog.init();
    var sandbox: Sandbox = undefined;
    try sandbox.init();
    defer sandbox.deinit(log);
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    // A pass that was killed between making the database and recording it leaves one behind.
    const databaseDir = try temp_dirs.copyTestDatabase(allocator, io, "1-asset");
    defer temp_dirs.removeTempDir(io, std.fs.path.dirname(databaseDir).?);
    // The sandbox frees the database path it is given, so the one init made is freed here as it is replaced.
    allocator.free(sandbox.databasePath);
    sandbox.databasePath = databaseDir;

    {
        const ignored = try sandbox.run(log, true);
        defer if (ignored) |parsed| parsed.deinit();
    }

    const settings_parsed = try sandbox.readSettings(log);
    defer settings_parsed.deinit();
    const settings = settings_parsed.value.object;
    try std.testing.expectEqualStrings(databaseDir, settings.get("mediaImport").?.object.get("defaultDatabasePath").?.string);
    const databases = try sandbox.readDatabases();
    defer {
        var databases_config: IDatabasesConfig = .{ .databases = databases };
        deinitDatabasesConfig(allocator, &databases_config);
    }
    const paths = try entryPaths(allocator, databases);
    defer allocator.free(paths);
    try std.testing.expectEqual(@as(usize, 1), paths.len);
    try std.testing.expectEqualStrings(databaseDir, paths[0]);
}

test "tells the interface to open the database it made" {
    const log = utils.mute_log.MuteLog.init();
    var sandbox: Sandbox = undefined;
    try sandbox.init();
    defer sandbox.deinit(log);

    // The one way the task reaches the interface on every platform: the main process
    // forwards a task message to the renderer.
    {
        const ignored = try sandbox.run(log, true);
        defer if (ignored) |parsed| parsed.deinit();
    }

    try std.testing.expectEqual(@as(usize, 1), sandbox.context.events().len);
    const message = sandbox.context.events()[0].object;
    try std.testing.expectEqual(@as(u32, 2), message.count());
    try std.testing.expectEqualStrings("database-opened", message.get("type").?.string);
    try std.testing.expectEqualStrings(sandbox.databasePath, message.get("databasePath").?.string);
}

test "says nothing when the database was not asked for on screen" {
    const log = utils.mute_log.MuteLog.init();
    var sandbox: Sandbox = undefined;
    try sandbox.init();
    defer sandbox.deinit(log);

    // Made on disk and recorded, but the user is not taken to it.
    {
        const ignored = try sandbox.run(log, false);
        defer if (ignored) |parsed| parsed.deinit();
    }

    try std.testing.expectEqual(@as(usize, 0), sandbox.context.events().len);
    const settings_parsed = try sandbox.readSettings(log);
    defer settings_parsed.deinit();
    const settings = settings_parsed.value.object;
    try std.testing.expectEqualStrings(sandbox.databasePath, settings.get("mediaImport").?.object.get("defaultDatabasePath").?.string);
}

test "still says so for a database that was already listed" {
    const log = utils.mute_log.MuteLog.init();
    var sandbox: Sandbox = undefined;
    try sandbox.init();
    defer sandbox.deinit(log);

    // The second pass over a database that exists and is recorded still has to open it: the
    // interface asking for it is a separate thing from the database being new.
    {
        const ignored = try sandbox.run(log, true);
        defer if (ignored) |parsed| parsed.deinit();
    }
    sandbox.context.clearEvents();

    {
        const ignored = try sandbox.run(log, true);
        defer if (ignored) |parsed| parsed.deinit();
    }

    try std.testing.expectEqual(@as(usize, 1), sandbox.context.events().len);
    const message = sandbox.context.events()[0].object;
    try std.testing.expectEqualStrings("database-opened", message.get("type").?.string);
    try std.testing.expectEqualStrings(sandbox.databasePath, message.get("databasePath").?.string);
}

test "a missing database path is refused rather than recorded as nothing" {
    const log = utils.mute_log.MuteLog.init();
    var sandbox: Sandbox = undefined;
    try sandbox.init();
    defer sandbox.deinit(log);
    std.testing.allocator.free(sandbox.databasePath);
    sandbox.databasePath = "";

    try std.testing.expectError(error.Thrown, sandbox.run(log, true));
    try std.testing.expectEqualStrings("databasePath is required", errors.lastErrorMessage());
}

test "a missing config path is refused" {
    const log = utils.mute_log.MuteLog.init();
    var sandbox: Sandbox = undefined;
    try sandbox.init();
    defer sandbox.deinit(log);
    std.testing.allocator.free(sandbox.configPath);
    sandbox.configPath = "";

    try std.testing.expectError(error.Thrown, sandbox.run(log, true));
    try std.testing.expectEqualStrings("configPath is required", errors.lastErrorMessage());
    try std.testing.expect(!try checkDatabaseExists(std.testing.allocator, std.testing.io, log, "", sandbox.databasePath, null));
}

test "throws a descriptive error when the task data is not valid" {
    const log = utils.mute_log.MuteLog.init();
    const console_log = utils.mute_log.MuteLog.init();
    var sandbox: Sandbox = undefined;
    try sandbox.init();
    defer sandbox.deinit(log);
    const allocator = std.testing.allocator;
    var object: std.json.ObjectMap = .empty;
    try object.put(allocator, "databasePath", .{
        .integer = 5,
    });
    var data: std.json.Value = .{ .object = object };
    defer test_environment.freeBuiltContainers(allocator, &data);

    try std.testing.expectError(error.Thrown, createDefaultDatabaseHandler(sandbox.context.services(console_log), test_timers.timers(), std.testing.io, allocator, sandbox.context.context(), data));
    try std.testing.expectEqualStrings("The create-default-database task data is not valid: databasePath and configPath must be strings and open must be a boolean", errors.lastErrorMessage());
}
