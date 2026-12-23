const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const Timers = @import("ziggy").timers.Timers;
const task_queue_zig = @import("ziggy").task_queue;
const api = @import("api-zig");
const node_api = @import("node-api-zig");
const node_utils = @import("node-utils-zig");
const ITaskContext = task_queue_zig.types.ITaskContext;
const IJobTag = task_queue_zig.types.IJobTag;
const planImport = api.import.planImport;
const mediaImportSettingsToJson = api.import_settings.mediaImportSettingsToJson;
const ImportSource = api.import_record.ImportSource;
const readConfig = node_api.config_worker.readConfig;

//
// The task that decides what a background media import pass should do.
//
// The native background import (the Android foreground service, and the iOS driver) has to know
// whether media import is switched on, which database it writes to, and what it watches. It asks
// this task rather than reading the settings file itself, so the file format is defined and parsed in
// exactly one place rather than once per platform in a native language.
//
// It hands back the tasks a pass has to run, ready to queue, rather than the pieces a caller would
// assemble them from. Native code then forwards each one unchanged and never builds a task payload
// of its own, so what a pass does is decided and tested here, and the two platforms cannot drift
// apart by assembling it differently.
//
// The deciding is planImport, which the app itself uses, so the service and the interface
// cannot disagree about whether media import is running.
//
// (Zig: the task data and output are JSON values holding the data and result described below, and the settings and the
// data of a step are std.json.Value, because the settings hold their sources as a tagged union and a step's data is any
// object.)
//

//
// One task a pass runs, in the order it is given.
//
pub const IImportPassStep = struct {
    // The task type to queue.
    @"type": []const u8,

    // The input data to queue it with.
    data: std.json.Value,
};

//
// The outputs of the plan-import task: what a pass should do right now.
//
pub const IPlanImportResult = struct {
    // Whether a pass should run at all. False stops the background import.
    shouldRun: bool,

    // The sandbox-relative path of the database a pass imports into.
    databasePath: []const u8,

    // True when no default database has been chosen yet, so the path above is where a new one goes
    // and the steps below start by creating it.
    isNewDefault: bool,

    // The settings a pass runs with.
    settings: std.json.Value,

    // How long to wait after a pass finishes before starting the next one, in milliseconds (a number value).
    pauseBetweenRunsMs: std.json.Value,

    // The tasks the pass runs, in order. Empty when shouldRun is false.
    steps: []const IImportPassStep,
};

//
// The data of the create-default-database step.
//
const ICreateDefaultDatabaseStepData = struct {
    // The sandbox-relative path of the database to create.
    databasePath: []const u8,

    // The sandbox-relative path of config.toml.
    configPath: []const u8,

    // Whether the database is also opened on screen.
    open: bool,
};

//
// Where the import step imports into.
//
const IImportStepStorageDescriptor = struct {
    // The sandbox-relative path of the database.
    databasePath: []const u8,
};

//
// The data of the import-assets step.
// (The options are a std.json.Value because they spread the settings.)
//
const IImportAssetsStepData = struct {
    // The paths to import, none because the sources are scanned.
    paths: []const []const u8,

    // Where the import goes.
    storageDescriptor: IImportStepStorageDescriptor,

    // The id of the import session.
    sessionId: []const u8,

    // Whether the import only reports what it would do.
    dryRun: bool,
    // Whether this run is recorded as media.
    importSource: ImportSource,

    // The options of the import: that it is media, and the settings.
    options: std.json.Value,

    // The job the import is shown as.
    job: IJobTag,
};

//
// Turns a value std.json can write into the std.json.Value it is written as.
//
fn toJsonValue(allocator: std.mem.Allocator, value: anytype) !std.json.Value {
    const text = try std.json.Stringify.valueAlloc(allocator, value, .{
        .emit_null_optional_fields = false,
    });
    defer allocator.free(text);
    // Numbers are kept as their text, which the caller frees with the rest of the value; reading them would drop the text they are
    // parsed from.
    return std.json.parseFromSliceLeaky(std.json.Value, allocator, text, .{ .parse_numbers = false });
}

//
// A boolean capability the caller names in the task data, or true when it names none. Read here rather
// than sniffing the operating system, so this shared task is told what the platform can do.
//
fn capabilityOf(data: std.json.Value, name: []const u8) bool {
    if (data == .object) {
        if (data.object.get(name)) |value| {
            if (value == .bool) {
                return value.bool;
            }
        }
    }
    return true;
}

//
// Handler for the plan-import task.
// (Zig: the input data may name the directory the app's databases go in (the dbs directory of its data directory), in appDataPath. The config file and the databases file are named by
// their absolute paths in the app's config directory, because the working directory of the program is not the app's data
// directory.)
//
pub fn planImportHandler(
    allocator: std.mem.Allocator,
    io: std.Io,
    _: Timers,
    log: ILog,
    data: std.json.Value,
    context: ITaskContext,
) anyerror!std.json.Value {
    const read = try readConfig(allocator, io, log, context.configPath);
    defer read.config.deinit(allocator);
    const contents = read.config.mediaImport;
    // Where a pass gets its photos when the user has chosen none: the whole photo library where the
    // platform has a device one, and the machine's own photo folders elsewhere. The caller says which,
    // and the folders are resolved only when the settings name no sources, because reading them costs a
    // few filesystem calls a pass would otherwise pay for.
    const has_device_photo_library = capabilityOf(data, "hasDevicePhotoLibrary");
    var default_sources: []const api.import.IImportSource = &api.import.WHOLE_LIBRARY_SOURCES;
    var owned_default_sources: ?[]const api.import.IImportSource = null;
    var default_folder_paths: ?[]const []const u8 = null;
    defer {
        if (owned_default_sources) |sources| {
            allocator.free(sources);
        }
        if (default_folder_paths) |paths| {
            for (paths) |path| {
                allocator.free(path);
            }
            allocator.free(paths);
        }
    }
    if (!has_device_photo_library and contents.settings.sources.len == 0) {
        default_folder_paths = try node_utils.photo_folders.getDefaultPhotoFolders(allocator, io);
        owned_default_sources = try api.import.foldersAsSources(allocator, default_folder_paths.?);
        default_sources = owned_default_sources.?;
    }
    var stored_settings_json = try mediaImportSettingsToJson(allocator, contents.settings);
    defer api.import_settings.deinitImportJson(allocator, &stored_settings_json);
    var plan = try planImport(allocator, stored_settings_json, contents.defaultDatabasePath, default_sources);
    defer allocator.free(plan.settings.sources);
    // Where the default database is made is a folder of the app's databases directory when the caller names one. A caller whose working
    // directory is not the app's data directory has to, because a relative path would be made wherever that is.
    var owned_database_path: ?[]const u8 = null;
    defer if (owned_database_path) |path| allocator.free(path);
    if (plan.isNewDefault) {
        if (data == .object) {
            if (data.object.get("appDataPath")) |appDataPath| {
                if (appDataPath == .string) {
                    owned_database_path = try node_utils.path.join(allocator, &.{ appDataPath.string, api.import.DEFAULT_DATABASE_FOLDER_NAME });
                    plan.databasePath = owned_database_path.?;
                }
            }
        }
    }

    var steps: std.ArrayList(IImportPassStep) = .empty;
    defer {
        for (steps.items) |*step| {
            node_utils.fs.deinitJsonValue(allocator, &step.data);
        }
        steps.deinit(allocator);
    }

    if (plan.shouldRun) {
        if (plan.isNewDefault) {
            // Made and recorded before the import rather than after, because an import that fails
            // must not leave the next pass creating the database a second time on top of the one
            // that is already there. The same task the desktop app runs to make this database.
            const create_data = try toJsonValue(allocator, ICreateDefaultDatabaseStepData{
                .databasePath = plan.databasePath,
                .configPath = context.configPath,

                // The user switched media import on and photos are about to start arriving
                // in this database, so it is the one they should be looking at.
                .open = true,
            });
            steps.append(allocator, .{
                .@"type" = "create-default-database",
                .data = create_data,
            }) catch |err| {
                var owned = create_data;
                node_utils.fs.deinitJsonValue(allocator, &owned);
                return err;
            };
        }

        // The options of the import: that it is media, then the settings (`{ auto: true, ...plan.settings }`).
        var options: std.json.ObjectMap = .empty;
        defer options.deinit(allocator);
        try options.put(allocator, "watch", .{
            .bool = true,
        });
        var plan_settings_json = try mediaImportSettingsToJson(allocator, plan.settings);
        defer api.import_settings.deinitImportJson(allocator, &plan_settings_json);
        var settingsIterator = plan_settings_json.object.iterator();
        while (settingsIterator.next()) |entry| {
            try options.put(allocator, entry.key_ptr.*, entry.value_ptr.*);
        }

        // One import task per pass, the same kind of task a manual import runs. It reads its sources
        // to the end and finishes, which is what makes a pass a pass: the loop above it decides when
        // the next one starts.
        const session_id = try context.uuidGenerator.generate(allocator, io);
        defer allocator.free(session_id);
        const job_id = try std.fmt.allocPrint(allocator, "import:{s}", .{plan.databasePath});
        defer allocator.free(job_id);
        const import_data = try toJsonValue(allocator, IImportAssetsStepData{
            .paths = &.{},
            .storageDescriptor = .{
                .databasePath = plan.databasePath,
            },
            .sessionId = session_id,
            .dryRun = false,
            .importSource = .media,
            .options = .{
                .object = options,
            },
            // Named here rather than in native code, so a mobile's row reads the same as a
            // desktop's. No cancel source: the pass is queued by the native driver under a
            // source of its own that the WebView never learns, and media import is switched
            // off from Settings.
            .job = .{
                .id = job_id,
                .name = "Media import",
            },
        });
        steps.append(allocator, .{
            .@"type" = "import-assets",
            .data = import_data,
        }) catch |err| {
            var owned = import_data;
            node_utils.fs.deinitJsonValue(allocator, &owned);
            return err;
        };
    }

    var result_settings_json = try mediaImportSettingsToJson(allocator, plan.settings);
    defer api.import_settings.deinitImportJson(allocator, &result_settings_json);
    return toJsonValue(allocator, IPlanImportResult{
        .shouldRun = plan.shouldRun,
        .databasePath = plan.databasePath,
        .isNewDefault = plan.isNewDefault,
        .settings = result_settings_json,
        .pauseBetweenRunsMs = contents.pauseBetweenRunsMs,
        .steps = steps.items,
    });
}
