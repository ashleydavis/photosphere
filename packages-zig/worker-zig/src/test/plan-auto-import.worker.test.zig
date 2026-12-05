//
// Tests for plan-auto-import.worker.zig.
//
// Tests for the task the native background import asks what to do.
//
// The deciding itself (whether to run, which database, what to watch) is planAutoImport and is
// covered in packages/api. What is covered here is the task around it: that it reads the settings
// from the file rather than from anywhere else, and that the steps it hands back are the tasks a pass
// has to run. Native code runs those steps unchanged and builds no payload of its own, so
// getting them wrong here is getting the background import wrong on both platforms at once.
//
// It runs against the real filesystem, from a temporary directory standing in for the app's storage
// sandbox, because reading that file is the part of the task under test.
//

const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const test_timers = @import("test-timers.zig");
const api = @import("api-zig");
const node_api = @import("node-api-zig");
const node_utils = @import("node-utils-zig");
const worker = @import("worker-zig");
const test_environment = @import("../../../node-api-zig/src/test/test-environment.zig");
const expectBool = @import("sandbox.zig").expectBool;
const expectEmptyArray = @import("sandbox.zig").expectEmptyArray;
const expectInteger = @import("sandbox.zig").expectInteger;
const expectKeyStrings = @import("sandbox.zig").expectKeyStrings;
const expectString = @import("sandbox.zig").expectString;
const Sandbox = @import("sandbox.zig").Sandbox;
const MuteLog = @import("utils-zig").mute_log.MuteLog;
const planAutoImportHandler = worker.plan_auto_import_worker.planAutoImportHandler;
const DEFAULT_AUTO_IMPORT_PAUSE_MS = api.auto_import.DEFAULT_AUTO_IMPORT_PAUSE_MS;
const DEFAULT_DATABASE_FOLDER_NAME = api.auto_import.DEFAULT_DATABASE_FOLDER_NAME;
const readConfig = node_api.config_worker.readConfig;
const buildConfigYaml = node_api.config_worker.buildConfigYaml;
const at = @import("sandbox.zig").at;
const stepData = @import("sandbox.zig").stepData;
const json = @import("utils-zig").json;

//
// The automatic import settings as the app stores them.
//
const IStoredAutoImportSettings = struct {
    // True when automatic import is switched on.
    enabled: bool,

    // The list of sources, as the JSON text the test gives.
    sources: json.Raw,
};

//
// Writes the automatic import settings into the temporary sandbox's config.toml, exactly as the app would, leaving every
// other section of the file as it is.
// (Zig: the sources are the JSON text of the list, which the settings are read from.)
//
fn writeSettingsFile(sandbox: *Sandbox, log: ILog, enabled: bool, defaultDatabasePath: ?[]const u8, sourcesJson: []const u8, pauseBetweenRunsMs: i64) !void {
    const allocator = sandbox.arenaAllocator();
    var config = (try readConfig(allocator, sandbox.io, log, "config.toml")).config;
    const settings: IStoredAutoImportSettings = .{
        .enabled = enabled,
        .sources = .{
            .text = sourcesJson,
        },
    };
    const settingsJson = try std.json.Stringify.valueAlloc(allocator, settings, .{ .emit_null_optional_fields = false });
    config.autoImport = .{
        .settings = try api.auto_import_settings.normaliseAutoImportSettings(allocator, try sandbox.json(settingsJson)),
        .defaultDatabasePath = defaultDatabasePath,
        .pauseBetweenRunsMs = .{
            .integer = pauseBetweenRunsMs,
        },
    };
    try node_api.config_file.saveConfigFile(allocator, sandbox.io, "config.toml", config);
}

//
// Runs the handler, telling it this platform has no device photo library (the host a test runs on is a
// desktop), so a pass with no sources chosen watches the machine's photo folders.
//
fn plan(sandbox: *Sandbox, log: ILog) !std.json.Value {
    const allocator = sandbox.arenaAllocator();
    var data: std.json.ObjectMap = .empty;
    try data.put(allocator, "hasDevicePhotoLibrary", .{
        .bool = false,
    });
    return planAutoImportHandler(allocator, sandbox.io, test_timers.timers(), log, .{
        .object = data,
    }, sandbox.context());
}

// A mobile that has never switched automatic import on. Nothing must run, and nothing must be handed back for the service to run
// either.
test "plan-auto-import says not to run when there is no settings file at all" {
    var sandbox: Sandbox = undefined;
    const log = MuteLog.init();
    try sandbox.init();
    defer sandbox.deinit(log);

    const result = try plan(&sandbox, log);

    try expectBool(false, result, "shouldRun");
    try expectEmptyArray(result, "steps");
}

test "plan-auto-import says not to run when the settings say off" {
    var sandbox: Sandbox = undefined;
    try sandbox.init();
    const log = MuteLog.init();
    defer sandbox.deinit(log);
    try writeSettingsFile(&sandbox, log, false, "photosphere-default", "[{\"type\":\"device-album\",\"albumId\":\"all\"}]", 5000);

    const result = try plan(&sandbox, log);

    try expectBool(false, result, "shouldRun");
    try expectEmptyArray(result, "steps");
}

test "plan-auto-import creates and records the default database when there is not one yet" {
    var sandbox: Sandbox = undefined;
    try sandbox.init();
    const log = MuteLog.init();
    defer sandbox.deinit(log);
    try writeSettingsFile(&sandbox, log, true, null, "[{\"type\":\"device-album\",\"albumId\":\"all\"}]", 5000);

    const result = try plan(&sandbox, log);

    try expectBool(true, result, "shouldRun");
    try expectBool(true, result, "isNewDefault");
    try expectString(DEFAULT_DATABASE_FOLDER_NAME, result, "databasePath");
    try expectKeyStrings(&.{ "create-default-database", "import-assets" }, "type", result, "steps");
    const created = stepData(at(result, "steps").?, "create-default-database").?;
    try std.testing.expectEqual(@as(usize, 3), created.object.count());
    try expectString(DEFAULT_DATABASE_FOLDER_NAME, created, "databasePath");
    try expectString(sandbox.taskContext.configPath, created, "configPath");

    // Asked for on screen as well as on disk: photos are about to start arriving in it, and a gallery showing nothing while they
    // do is the thing this asks for.
    try expectBool(true, created, "open");
}

// Recorded first rather than last, because an import that fails must not leave the next pass creating the database a second time
// on top of the one that is already there.
test "plan-auto-import records the database before importing into it" {
    var sandbox: Sandbox = undefined;
    try sandbox.init();
    const log = MuteLog.init();
    defer sandbox.deinit(log);
    try writeSettingsFile(&sandbox, log, true, null, "[{\"type\":\"device-album\",\"albumId\":\"all\"}]", 5000);

    const result = try plan(&sandbox, log);

    var recordIndex: ?usize = null;
    var importIndex: ?usize = null;
    for (at(result, "steps").?.array.items, 0..) |step, index| {
        const stepType = step.object.get("type").?.string;
        if (recordIndex == null and std.mem.eql(u8, stepType, "create-default-database")) {
            recordIndex = index;
        }
        if (importIndex == null and std.mem.eql(u8, stepType, "import-assets")) {
            importIndex = index;
        }
    }
    try std.testing.expect(recordIndex != null);
    try std.testing.expect(importIndex != null);
    try std.testing.expect(recordIndex.? < importIndex.?);
}

test "plan-auto-import imports straight into the chosen database once there is one" {
    var sandbox: Sandbox = undefined;
    try sandbox.init();
    const log = MuteLog.init();
    defer sandbox.deinit(log);
    try writeSettingsFile(&sandbox, log, true, "my-photos", "[{\"type\":\"device-album\",\"albumId\":\"all\"}]", 5000);

    const result = try plan(&sandbox, log);

    try expectBool(false, result, "isNewDefault");
    try expectString("my-photos", result, "databasePath");
    try expectKeyStrings(&.{"import-assets"}, "type", result, "steps");
}

test "plan-auto-import passes the configured places to watch through to the import" {
    var sandbox: Sandbox = undefined;
    try sandbox.init();
    const log = MuteLog.init();
    defer sandbox.deinit(log);
    try writeSettingsFile(&sandbox, log, true, "my-photos", "[{\"type\":\"device-album\",\"albumId\":\"holiday-album\"},{\"type\":\"device-album\",\"albumId\":\"pets\"}]", 5000);

    const result = try plan(&sandbox, log);

    const settingsSources = at(result, "settings.sources").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), settingsSources.len);
    try std.testing.expectEqualStrings("holiday-album", settingsSources[0].object.get("albumId").?.string);
    try std.testing.expectEqualStrings("pets", settingsSources[1].object.get("albumId").?.string);
    const importSources = at(stepData(at(result, "steps").?, "import-assets").?, "options.sources").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), importSources.len);
    try std.testing.expectEqualStrings("device-album", importSources[0].object.get("type").?.string);
    try std.testing.expectEqualStrings("holiday-album", importSources[0].object.get("albumId").?.string);
    try std.testing.expectEqualStrings("device-album", importSources[1].object.get("type").?.string);
    try std.testing.expectEqualStrings("pets", importSources[1].object.get("albumId").?.string);
}

// Running with no sources at all would import nothing while looking like it was working, which is the worst of both.
// On a mobile the default is the whole photo library (covered by the planner's own tests); on a desktop it is the
// machine's own photo folders. This test runs on the host, so it asserts the desktop default.
test "plan-auto-import watches the machine's photo folders when none have been chosen" {
    var sandbox: Sandbox = undefined;
    try sandbox.init();
    const log = MuteLog.init();
    defer sandbox.deinit(log);
    try writeSettingsFile(&sandbox, log, true, "my-photos", "[]", 5000);

    // The machine's photo folders are found under the home directory, so HOME is pointed at the sandbox and a
    // Pictures folder is made there, which keeps the default deterministic rather than the developer's own.
    const home = try std.fs.path.join(sandbox.arenaAllocator(), &.{ sandbox.tempDir, "home" });
    try test_environment.setEnv("HOME", home);
    // Windows reads the home directory from USERPROFILE, which osHomedir does there, so it is pointed at the sandbox too.
    // Without it this test read the runner's own Pictures folder and failed on Windows.
    try test_environment.setEnv("USERPROFILE", home);
    const pictures = try std.fs.path.join(sandbox.arenaAllocator(), &.{ home, "Pictures" });
    try sandbox.writeFile("home/Pictures/.keep", "");

    const result = try plan(&sandbox, log);

    try expectBool(true, result, "shouldRun");
    const importSources = at(stepData(at(result, "steps").?, "import-assets").?, "options.sources").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), importSources.len);
    try std.testing.expectEqualStrings("folder", importSources[0].object.get("type").?.string);
    try std.testing.expectEqualStrings(pictures, importSources[0].object.get("path").?.string);
}

test "plan-auto-import's import step is a real automatic import into the planned database" {
    var sandbox: Sandbox = undefined;
    try sandbox.init();
    const log = MuteLog.init();
    defer sandbox.deinit(log);
    try writeSettingsFile(&sandbox, log, true, "my-photos", "[{\"type\":\"device-album\",\"albumId\":\"all\"}]", 5000);

    const result = try plan(&sandbox, log);
    const importData = stepData(at(result, "steps").?, "import-assets").?;

    try expectEmptyArray(importData, "paths");
    try std.testing.expectEqual(@as(usize, 1), at(importData, "storageDescriptor").?.object.count());
    try expectString("my-photos", importData, "storageDescriptor.databasePath");
    try expectBool(false, importData, "dryRun");
    try expectString("test-session-id", importData, "sessionId");
    try expectBool(true, importData, "options.auto");
    try expectBool(true, importData, "options.enabled");
    try expectString("auto-import:my-photos", importData, "job.id");
    try expectString("Automatic import", importData, "job.name");
    try std.testing.expectEqual(@as(usize, 2), at(importData, "job").?.object.count());
}

test "plan-auto-import carries the gap between passes from the settings file" {
    var sandbox: Sandbox = undefined;
    try sandbox.init();
    const log = MuteLog.init();
    defer sandbox.deinit(log);
    try writeSettingsFile(&sandbox, log, true, "my-photos", "[{\"type\":\"device-album\",\"albumId\":\"all\"}]", 1500);

    const result = try plan(&sandbox, log);

    try expectInteger(1500, result, "pauseBetweenRunsMs");
}

test "plan-auto-import: a gap of zero in the file falls back to the default rather than spinning" {
    var sandbox: Sandbox = undefined;
    const log = MuteLog.init();
    try sandbox.init();
    defer sandbox.deinit(log);
    try sandbox.writeFile("config.toml", "[auto_import]\nenabled = true\ndefault_database_path = \"my-photos\"\npause_between_runs_ms = 0\n");

    const result = try plan(&sandbox, log);

    try expectInteger(DEFAULT_AUTO_IMPORT_PAUSE_MS, result, "pauseBetweenRunsMs");
}

test "plan-auto-import puts a new default database in the app data directory when the request names one" {
    var sandbox: Sandbox = undefined;
    try sandbox.init();
    const log = MuteLog.init();
    defer sandbox.deinit(log);
    try writeSettingsFile(&sandbox, log, true, null, "[{\"type\":\"device-album\",\"albumId\":\"all\"}]", 5000);

    const result = try planAutoImportHandler(sandbox.arenaAllocator(), sandbox.io, test_timers.timers(), log, try sandbox.json("{\"appDataPath\":\"/data/app\"}"), sandbox.context());

    // Joined the way the platform joins paths, as the desktop TypeScript test expects it.
    const expectedPath = try node_utils.path.join(sandbox.arenaAllocator(), &.{ "/data/app", DEFAULT_DATABASE_FOLDER_NAME });
    try expectString(expectedPath, result, "databasePath");
    const created = stepData(at(result, "steps").?, "create-default-database").?;
    try expectString(expectedPath, created, "databasePath");
    const imported = stepData(at(result, "steps").?, "import-assets").?;
    try expectString(expectedPath, at(imported, "storageDescriptor").?, "databasePath");
}

test "plan-auto-import keeps the database the user chose, whatever data directory the request names" {
    var sandbox: Sandbox = undefined;
    try sandbox.init();
    const log = MuteLog.init();
    defer sandbox.deinit(log);
    try writeSettingsFile(&sandbox, log, true, "/elsewhere/my-photos", "[{\"type\":\"device-album\",\"albumId\":\"all\"}]", 5000);

    const result = try planAutoImportHandler(sandbox.arenaAllocator(), sandbox.io, test_timers.timers(), log, try sandbox.json("{\"appDataPath\":\"/data/app\"}"), sandbox.context());

    try expectString("/elsewhere/my-photos", result, "databasePath");
}
