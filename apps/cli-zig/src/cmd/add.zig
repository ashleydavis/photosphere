const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const TimerList = @import("ziggy").timers.TimerList;
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const api = @import("api-zig");
const node_api = @import("node-api-zig");
const task_queue_zig = @import("ziggy").task_queue;
const pc = @import("../lib/picocolors.zig");
const init_cmd = @import("../lib/init-cmd.zig");
const terminal_utils = @import("../lib/terminal-utils.zig");
const format = @import("../lib/format.zig");
const sleep = utils.sleep.sleep;
const IUuidGenerator = utils.uuid_generator.IUuidGenerator;
const exit = node_utils.termination.exit;
const pathExists = node_utils.fs.pathExists;
const getDefaultPhotoFolders = node_utils.photo_folders.getDefaultPhotoFolders;
const clearProgressMessage = terminal_utils.clearProgressMessage;
const writeProgress = terminal_utils.writeProgress;
const loadDatabase = init_cmd.loadDatabase;
const resolveGeocodingApiKey = init_cmd.resolveGeocodingApiKey;
const IBaseCommandOptions = init_cmd.IBaseCommandOptions;
const ICommandContext = init_cmd.ICommandContext;
const formatBytes = format.formatBytes;
const defaultFormatBytesOptions = format.defaultFormatBytesOptions;
const IDatabaseDescriptor = api.database_descriptor.IDatabaseDescriptor;
const IAutoImportSettings = api.auto_import_settings.IAutoImportSettings;
const IAutoImportSource = api.auto_import_settings.IAutoImportSource;
const DEFAULT_AUTO_IMPORT_SETTINGS = api.auto_import_settings.DEFAULT_AUTO_IMPORT_SETTINGS;
const autoImportSettingsToJson = api.auto_import_settings.autoImportSettingsToJson;
const addPaths = node_api.import.addPaths;
const AddPathsProgressCallback = node_api.import.AddPathsProgressCallback;
const IAddSummary = node_api.media_file_database.IAddSummary;
const IImportOptions = node_api.import_assets_worker.IImportOptions;
const ICleanupSourcesResult = node_api.cleanup_sources_worker.ICleanupSourcesResult;
const TaskQueue = task_queue_zig.task_queue.TaskQueue;

//
// How long the CLI waits before running the import again under `--watch`. Shorter than the
// desktop and mobile apps wait, because a person is sitting in front of this one watching it.
//
const WATCH_RESTART_INTERVAL_MS = 5000;

//
// Options of the add command.
// The base options are in `base`.
//
pub const IAddCommandOptions = struct {
    // The options shared by every command.
    base: IBaseCommandOptions = .{},

    // Run without making any database changes.
    dryRun: ?bool = null,

    //
    // Keep watching the named folders and import what turns up, rather than walking them once and
    // stopping.
    //
    watch: ?bool = null,

    //
    // Delete the source files the database is confirmed to hold, once the import has finished.
    //
    cleanup: ?bool = null,
};

//
// Writes a count as text padded on the left with spaces to four characters.
//
fn padCount(allocator: std.mem.Allocator, value: f64) ![]const u8 {
    const text = try utils.format.numberToString(allocator, value);
    defer allocator.free(text);
    return utils.format.padStart(allocator, text, 4, ' ');
}

//
// What the progress callback needs.
//
pub const ProgressState = struct {
    // The command options.
    options: *IAddCommandOptions,

    //
    // Writes the progress line.
    //
    fn onProgress(context: ?*anyopaque, allocator: std.mem.Allocator, log: ILog, currentlyScanning: ?[]const u8, summary: *const IAddSummary) void {
        const self: *ProgressState = @ptrCast(@alignCast(context.?));
        // The arena holds every piece of the progress line and frees them when the callback returns.
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const message = self.buildProgressMessage(arena.allocator(), currentlyScanning, summary) catch |err| {
            log.exception("Failed to write the progress message", err);
            return;
        };
        writeProgress(log, message);
    }

    //
    // Builds the progress line.
    //
    pub fn buildProgressMessage(self: *ProgressState, allocator: std.mem.Allocator, currentlyScanning: ?[]const u8, summary: *const IAddSummary) ![]const u8 {
        const dryRun = self.options.dryRun orelse false;
        var progressMessage: std.ArrayList(u8) = .empty;
        if (dryRun) {
            const count = try padCount(allocator, summary.filesAdded);
            defer allocator.free(count);
            const colored = try pc.green(allocator, count);
            defer allocator.free(colored);
            try progressMessage.print(allocator, "Would add: {s}", .{colored});
        }
        else {
            const count = try padCount(allocator, summary.filesAdded);
            defer allocator.free(count);
            const colored = try pc.green(allocator, count);
            defer allocator.free(colored);
            try progressMessage.print(allocator, "Added: {s}", .{colored});
        }
        if (summary.filesAlreadyAdded > 0) {
            const count = try padCount(allocator, summary.filesAlreadyAdded);
            defer allocator.free(count);
            const colored = try pc.blue(allocator, count);
            defer allocator.free(colored);
            try progressMessage.print(allocator, " | Existing: {s}", .{colored});
        }
        if (summary.filesIgnored > 0) {
            const count = try padCount(allocator, summary.filesIgnored);
            defer allocator.free(count);
            const colored = try pc.yellow(allocator, count);
            defer allocator.free(colored);
            try progressMessage.print(allocator, " | Ignored: {s}", .{colored});
        }
        if (summary.filesFailed > 0) {
            const count = try padCount(allocator, summary.filesFailed);
            defer allocator.free(count);
            const colored = try pc.red(allocator, count);
            defer allocator.free(colored);
            try progressMessage.print(allocator, " | Failed: {s}", .{colored});
        }
        if (currentlyScanning) |scanning| {
            if (scanning.len > 0) {
                const colored = try pc.cyan(allocator, scanning);
                defer allocator.free(colored);
                try progressMessage.print(allocator, " | Scanning {s}", .{colored});
            }
        }
        if (dryRun) {
            const colored = try pc.yellow(allocator, "DRY RUN");
            defer allocator.free(colored);
            try progressMessage.print(allocator, " | {s}", .{colored});
        }

        try progressMessage.appendSlice(allocator, " | Abort with Ctrl-C. It is safe to abort and resume later.");
        return progressMessage.toOwnedSlice(allocator);
    }
};

//
// Command that adds files and directories to the Photosphere media file database.
//
pub fn addCommand(allocator: std.mem.Allocator, io: std.Io, log: ILog, context: ICommandContext, paths: []const []const u8, options: *IAddCommandOptions) !void {
    const sessionId = context.sessionId;
    const uuidGenerator = context.uuidGenerator;
    const timestampProvider = context.timestampProvider;

    // Validate that all paths exist before processing.
    for (paths) |filePath| {
        if (!pathExists(io, filePath)) {
            log.err("");
            const message_169_1 = try pc.cyan(allocator, filePath);
            defer allocator.free(message_169_1);
            const message_169_2 = try std.fmt.allocPrint(allocator, "\u{2717} Path does not exist: {s}", .{message_169_1});
            defer allocator.free(message_169_2);
            const message_169_3 = try pc.red(allocator, message_169_2);
            defer allocator.free(message_169_3);
            log.err(message_169_3);
            const message_170_1 = try pc.red(allocator, "  Please verify the path is correct and try again.");
            defer allocator.free(message_170_1);
            log.err(message_170_1);
            log.err("");
            exit(io, allocator, log, 1);
        }
    }

    const loaded = try loadDatabase(allocator, io, log, options.base.db, &options.base, uuidGenerator, timestampProvider, sessionId, false);
    const databaseDir = loaded.databaseDir;
    const googleApiKey = try resolveGeocodingApiKey(allocator, io, loaded.geocodingKeyName);
    defer {
        if (googleApiKey) |key| {
            allocator.free(key);
        }
    }

    const storageDescriptor: IDatabaseDescriptor = .{
        .databasePath = databaseDir,
        .encryptionKey = options.base.key,
    };

    // With --watch the same import task is fed by a scanner that watches these folders and imports
    // what turns up, instead of walking them once. That is the only difference between the two:
    // everything below is shared, so `psi add` exercises nearly all of what a watch does.
    const watch = options.watch orelse false;
    var watchSettingsValue: ?IAutoImportSettings = null;
    const importOptions: ?IImportOptions = if (watch)
        blk: {
            const settings = try watchSettings(allocator, io, paths);
            watchSettingsValue = settings;
            break :blk .{
                .auto = true,
                .sources = settings.sources,
            };
        }
    else
        null;
    defer {
        if (watchSettingsValue) |settings| {
            deinitWatchSettings(allocator, settings);
        }
    }
    if (watch) {
        const message_197_1 = try pc.bold(allocator, "Watching for new media. Press Ctrl-C to stop.");
        defer allocator.free(message_197_1);
        log.info(message_197_1);
    }

    writeProgress(log, "Searching for files...");

    var progressState: ProgressState = .{
        .options = options,
    };
    const progressCallback: AddPathsProgressCallback = .{
        .context = &progressState,
        .function = ProgressState.onProgress,
    };

    // An import reads its sources to the end and then stops, so a watch is that same import run
    // again and again, exactly as the desktop and mobile apps restart theirs. Ctrl-C ends the
    // process, which is what ends this loop.
    var addSummary: IAddSummary = undefined;
    while (true) {
        // Runs the import once over the paths, reporting progress as it goes.
        var timer_list = TimerList.init();
        addSummary = try addPaths(
            allocator,
            io,
            log,
            timer_list.interface(),
            uuidGenerator,
            storageDescriptor,
            paths,
            googleApiKey,
            sessionId,
            options.dryRun orelse false,
            progressCallback,
            importOptions,
        );
        if (!watch) {
            break;
        }
        try sleep(io, WATCH_RESTART_INTERVAL_MS);
    }

    clearProgressMessage(log); // Flush the progress message.

    if (options.cleanup orelse false) {
        // After the import rather than during it, and as one walk rather than per file. The CLI has
        // no confirmation dialog in front of deleting a file, so unlike mobile it needs no button:
        // only what triggers this differs between the two, and it differs because only a mobile puts
        // a system prompt in front of it.
        const message_244_1 = try pc.dim(allocator, "Looking for source files the database already holds...");
        defer allocator.free(message_244_1);
        log.info(message_244_1);
        const cleanupSettings = try watchSettings(allocator, io, paths);
        defer deinitWatchSettings(allocator, cleanupSettings);
        _ = try cleanUpImportedSources(allocator, io, log, uuidGenerator, storageDescriptor, cleanupSettings, sessionId);
        // The number of source files deleted is not written after "Source files deleted: ".
        log.info("Source files deleted: ");
    }

    if (options.dryRun orelse false) {
        const message_251_1 = try std.fmt.allocPrint(allocator, "[DRY RUN] Would add {d} files to the media database.\n", .{addSummary.filesAdded});
        defer allocator.free(message_251_1);
        const message_251_2 = try pc.yellow(allocator, message_251_1);
        defer allocator.free(message_251_2);
        log.info(message_251_2);
    }
    else {
        const message_254_1 = try std.fmt.allocPrint(allocator, "Added {d} files to the media database.\n", .{addSummary.filesAdded});
        defer allocator.free(message_254_1);
        const message_254_2 = try pc.green(allocator, message_254_1);
        defer allocator.free(message_254_2);
        log.info(message_254_2);
    }

    const message_257_1 = try pc.bold(allocator, "Summary:");
    defer allocator.free(message_257_1);
    log.info(message_257_1);
    const message_258_1 = try std.fmt.allocPrint(allocator, "Files considered: {d}", .{addSummary.filesProcessed});
    defer allocator.free(message_258_1);
    log.info(message_258_1);
    const message_259_1 = try std.fmt.allocPrint(allocator, "Files added:      {d}", .{addSummary.filesAdded});
    defer allocator.free(message_259_1);
    log.info(message_259_1);
    const message_260_1 = try std.fmt.allocPrint(allocator, "Files ignored:    {d}", .{addSummary.filesIgnored});
    defer allocator.free(message_260_1);
    log.info(message_260_1);
    const message_261_1 = try std.fmt.allocPrint(allocator, "Files failed:     {d}", .{addSummary.filesFailed});
    defer allocator.free(message_261_1);
    log.info(message_261_1);
    const message_262_1 = try std.fmt.allocPrint(allocator, "Already added:    {d}", .{addSummary.filesAlreadyAdded});
    defer allocator.free(message_262_1);
    log.info(message_262_1);
    const message_263_1 = try formatBytes(allocator, addSummary.totalSize, defaultFormatBytesOptions);
    defer allocator.free(message_263_1);
    const message_263_2 = try std.fmt.allocPrint(allocator, "Total size:       {s}", .{message_263_1});
    defer allocator.free(message_263_2);
    log.info(message_263_2);
    const message_264_1 = try formatBytes(allocator, addSummary.averageSize, defaultFormatBytesOptions);
    defer allocator.free(message_264_1);
    const message_264_2 = try std.fmt.allocPrint(allocator, "Average size:     {s}", .{message_264_1});
    defer allocator.free(message_264_2);
    log.info(message_264_2);

    // If there were failures, tell the user to check the log file
    if (addSummary.filesFailed > 0) {
        if (log.logFilePath()) |logFilePath| {
            log.info("");
            const message_270_1 = try std.fmt.allocPrint(allocator, "\u{26A0}\u{FE0F}  {d} file{s} failed. Check the log file for details:", .{ addSummary.filesFailed, if (addSummary.filesFailed == 1) "" else "s" });
            defer allocator.free(message_270_1);
            const message_270_2 = try pc.yellow(allocator, message_270_1);
            defer allocator.free(message_270_2);
            log.info(message_270_2);
            const message_271_1 = try pc.cyan(allocator, logFilePath);
            defer allocator.free(message_271_1);
            const message_271_2 = try std.fmt.allocPrint(allocator, "    {s}", .{message_271_1});
            defer allocator.free(message_271_2);
            log.info(message_271_2);
        }
    }

    // Show follow-up commands
    log.info("");
    const message_277_1 = try pc.bold(allocator, "Next steps:");
    defer allocator.free(message_277_1);
    log.info(message_277_1);
    log.info("    # Verify the integrity of all files in the database");
    log.info("    psi verify");
    log.info("");
    log.info("    # View database summary and tree hash");
    log.info("    psi summary");
    log.info("");
    log.info("    # Replicate the database to another location");
    const message_285_1 = try std.fmt.allocPrint(allocator, "    psi replicate --db {s} --dest <path>", .{databaseDir});
    defer allocator.free(message_285_1);
    log.info(message_285_1);
    log.info("");
    log.info("    # Synchronize changes between two databases that have been independently changed");
    const message_288_1 = try std.fmt.allocPrint(allocator, "    psi sync --db {s} --dest <path>", .{databaseDir});
    defer allocator.free(message_288_1);
    log.info(message_288_1);

    // A file that failed to import did not make it into the database, so the command did not do what
    // it was asked. The counts above say so on screen, but a script or a scheduled backup only reads
    // the exit code, and reporting success there is how an incomplete import goes unnoticed.
    if (addSummary.filesFailed > 0) {
        exit(io, allocator, log, 1);
    }
    else {
        exit(io, allocator, log, 0);
    }
}

//
// The places `--watch` watches: the folders named on the command line, or this operating system's
// own photo folders when none were.
//
// The pacing and the poll interval are not offered as options, so they stay at the shared defaults
// rather than being invented here: a watch from the CLI behaves exactly as the app's does.
//
pub fn watchSettings(allocator: std.mem.Allocator, io: std.Io, folders: []const []const u8) !IAutoImportSettings {
    var defaultFolders: ?[]const []const u8 = null;
    const watchedFolders = if (folders.len > 0) folders else blk: {
        const found = try getDefaultPhotoFolders(allocator, io);
        defaultFolders = found;
        break :blk found;
    };
    defer if (defaultFolders) |found| {
        for (found) |folderPath| {
            allocator.free(folderPath);
        }
        allocator.free(found);
    };
    const sources = try allocator.alloc(IAutoImportSource, watchedFolders.len);
    errdefer allocator.free(sources);
    for (watchedFolders, 0..) |folderPath, index| {
        sources[index] = .{
            .folder = .{
                .path = try allocator.dupe(u8, folderPath),
                .recurse = true,
            },
        };
    }
    var settings = DEFAULT_AUTO_IMPORT_SETTINGS;
    settings.enabled = true;
    settings.sources = sources;
    return settings;
}

//
// Frees the sources watchSettings allocated, when the settings were enabled by it.
//
pub fn deinitWatchSettings(allocator: std.mem.Allocator, settings: IAutoImportSettings) void {
    for (settings.sources) |source| {
        allocator.free(source.folder.path);
    }
    allocator.free(settings.sources);
}

//
// Deletes the source files the database is confirmed to hold, and returns how many went.
//
fn cleanUpImportedSources(
    allocator: std.mem.Allocator,
    io: std.Io,
    log: ILog,
    uuidGenerator: IUuidGenerator,
    storageDescriptor: IDatabaseDescriptor,
    settings: IAutoImportSettings,
    sessionId: []const u8,
) !usize {
    const queueSource = try std.mem.concat(allocator, u8, &.{ "cleanup-", sessionId });
    defer allocator.free(queueSource);
    const queue = try TaskQueue.init(allocator, uuidGenerator, queueSource);
    var timer_list = TimerList.init();
    defer queue.deinit(io, allocator, log);
    defer queue.shutdown(io, allocator, log);

    var taskData: std.json.ObjectMap = .empty;
    defer taskData.deinit(allocator);
    var descriptor: std.json.ObjectMap = .empty;
    defer descriptor.deinit(allocator);
    try descriptor.put(allocator, "databasePath", .{ .string = storageDescriptor.databasePath });
    if (storageDescriptor.encryptionKey) |encryptionKey| {
        try descriptor.put(allocator, "encryptionKey", .{ .string = encryptionKey });
    }
    try taskData.put(allocator, "storageDescriptor", .{ .object = descriptor });
    var settingsJson = try autoImportSettingsToJson(allocator, settings);
    defer {
        if (settingsJson == .object) {
            settingsJson.object.deinit(allocator);
        }
    }
    try taskData.put(allocator, "settings", settingsJson);
    try taskData.put(allocator, "dryRun", .{ .bool = false });
    const taskId = try queue.addTask(io, allocator, log, "cleanup-sources", .{ .object = taskData }, null, null);
    defer allocator.free(taskId);
    var task_result_parsed = try queue.awaitTask(io, allocator, timer_list.interface(), log, taskId);
    defer {
        if (task_result_parsed) |*parsed| {
            parsed.deinit();
        }
    }
    const outputs = if (task_result_parsed) |parsed| parsed.value.outputs orelse std.json.Value.null else std.json.Value.null;
    if (outputs == .null) {
        return 0;
    }
    const cleanup_result_parsed = try std.json.parseFromValue(ICleanupSourcesResult, allocator, outputs, .{
        .ignore_unknown_fields = true,
    });
    defer cleanup_result_parsed.deinit();
    const cleanupResult = cleanup_result_parsed.value;

    if (cleanupResult.failedSourceIds.len > 0) {
        const message_391_1 = try std.fmt.allocPrint(allocator, "\u{2717} {d} source file(s) could not be deleted.", .{cleanupResult.failedSourceIds.len});
        defer allocator.free(message_391_1);
        const message_391_2 = try pc.red(allocator, message_391_1);
        defer allocator.free(message_391_2);
        log.err(message_391_2);
    }
    return cleanupResult.deletedSourceIds.len;
}
