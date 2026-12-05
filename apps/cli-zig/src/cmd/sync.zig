const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const encryption = @import("encryption-zig");
const api = @import("api-zig");
const node_api = @import("node-api-zig");
const pc = @import("../lib/picocolors.zig");
const init_cmd = @import("../lib/init-cmd.zig");
const directory_picker = @import("../lib/directory-picker.zig");
const storage_helper = @import("../lib/storage-helper.zig");
const sync_watch = @import("../lib/sync-watch.zig");
const exit = node_utils.termination.exit;
const registerTerminationCallback = node_utils.termination.registerTerminationCallback;
const loadDatabase = init_cmd.loadDatabase;
const IBaseCommandOptions = init_cmd.IBaseCommandOptions;
const ICommandContext = init_cmd.ICommandContext;
const IInitResult = init_cmd.IInitResult;
const selectEncryptionKey = init_cmd.selectEncryptionKey;
const resolveKeyPemsWithPrompt = init_cmd.resolveKeyPemsWithPrompt;
const configureS3IfNeeded = init_cmd.configureS3IfNeeded;
const findSimilarKeyNames = init_cmd.findSimilarKeyNames;
const getDirectoryForCommand = directory_picker.getDirectoryForCommand;
const loadDatabaseConfig = api.database_config.loadDatabaseConfig;
const syncDatabases = node_api.sync.syncDatabases;
const merkleTreeExists = node_api.tree.merkleTreeExists;
const isDatabaseEncrypted = node_api.tree.isDatabaseEncrypted;
const loadEncryptionKeysFromPem = encryption.key_utils.loadEncryptionKeysFromPem;
const createStorageForPath = storage_helper.createStorageForPath;
const parseWatchInterval = sync_watch.parseWatchInterval;
const runSyncWatch = sync_watch.runSyncWatch;

//
// Options for the sync command.
// The base options are in `base`.
//
pub const ISyncCommandOptions = struct {
    // The options shared by every command.
    base: IBaseCommandOptions = .{},

    //
    // Destination database (optional; defaults to origin from config).
    //
    dest: ?[]const u8 = null,

    //
    // Path to destination encryption key file.
    //
    destKey: ?[]const u8 = null,

    //
    // Keep syncing as the database changes, rather than syncing once and exiting.
    //
    watch: ?bool = null,

    //
    // How long to wait between syncs when watching, in seconds.
    //
    interval: ?[]const u8 = null,
};

//
// Whether an optional string is present and not empty.
//
fn isSet(value: ?[]const u8) bool {
    return value != null and value.?.len > 0;
}

//
// Gets `config?.origin` (null when the config or its origin is missing, or the origin is not a string).
//
pub fn configOrigin(config: ?std.json.Value) ?[]const u8 {
    const value = config orelse return null;
    const object = switch (value) {
        .object => |object| object,
        else => return null,
    };
    const origin = object.get("origin") orelse return null;
    return switch (origin) {
        .string => |text| text,
        else => null,
    };
}

//
// Formats the "Did you mean" list of similar key names, one bulleted cyan name per line.
//
fn similarNamesList(allocator: std.mem.Allocator, similarKeyNames: []const []const u8) ![]const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    defer {
        for (lines.items) |line| {
            allocator.free(line);
        }
        lines.deinit(allocator);
    }
    for (similarKeyNames) |similarName| {
        const colored = try pc.cyan(allocator, similarName);
        defer allocator.free(colored);
        const line = try std.fmt.allocPrint(allocator, "  \u{2022} {s}", .{colored});
        errdefer allocator.free(line);
        try lines.append(allocator, line);
    }
    return std.mem.join(allocator, "\n", lines.items);
}

//
// What a sync watch runs.
//
const ISyncWatchState = struct {
    // Allocates what each sync keeps.
    allocator: std.mem.Allocator,

    // The source database.
    source: IInitResult,

    // The target database.
    target: IInitResult,

    // The session id of the write locks.
    sessionId: []const u8,

    // Set once the process is told to terminate (written by the signal watcher thread).
    stopped: std.atomic.Value(bool) = .init(false),

    //
    // Runs one sync.
    //
    fn syncOnce(context: ?*anyopaque, io: std.Io, log: ILog) anyerror!bool {
        const self: *ISyncWatchState = @ptrCast(@alignCast(context.?));
        const result = try syncDatabases(self.allocator, io, log, self.source.assetStorage, self.source.rawAssetStorage, self.source.bsonDatabase, self.target.assetStorage, self.target.rawAssetStorage, self.target.bsonDatabase, self.sessionId, null);
        return result.synced;
    }

    //
    // True once the watch should stop.
    //
    fn isStopped(context: ?*anyopaque) bool {
        const self: *ISyncWatchState = @ptrCast(@alignCast(context.?));
        return self.stopped.load(.acquire);
    }

    //
    // Stops the watch when the process is told to terminate.
    //
    fn stop(context: ?*anyopaque, _: std.mem.Allocator, io: std.Io, _: ILog, exitCode: u8) anyerror!void {
        _ = io;
        _ = exitCode;
        const self: *ISyncWatchState = @ptrCast(@alignCast(context.?));
        self.stopped.store(true, .release);
    }
};

//
// Sync command implementation - synchronizes databases according to the sync specification.
//
pub fn syncCommand(allocator: std.mem.Allocator, io: std.Io, log: ILog, context: ICommandContext, options: *ISyncCommandOptions) !void {
    const uuidGenerator = context.uuidGenerator;
    const timestampProvider = context.timestampProvider;
    const sessionId = context.sessionId;

    const nonInteractive = options.base.yes orelse false;

    // Load source database first so we can read origin if --dest not provided
    var sourceOptions: IBaseCommandOptions = .{
        .db = options.base.db,
        .key = options.base.key,
        .verbose = options.base.verbose,
        .yes = options.base.yes,
    };
    var source = try loadDatabase(allocator, io, log, options.base.db, &sourceOptions, uuidGenerator, timestampProvider, sessionId, false);
    defer source.deinit(allocator);

    var config: ?std.json.Parsed(std.json.Value) = null;
    defer {
        if (config) |parsed| {
            parsed.deinit();
        }
    }
    var destPathOption = options.dest;
    if (destPathOption == null) {
        config = try loadDatabaseConfig(allocator, io, log, source.rawAssetStorage);
        if (config) |parsed| {
            destPathOption = configOrigin(parsed.value);
        }
        if (destPathOption == null) {
            const cwd = if (isSet(options.base.cwd)) options.base.cwd.? else try std.process.currentPathAlloc(io, allocator);
            destPathOption = try getDirectoryForCommand(allocator, io, log, .existing, nonInteractive, cwd);
        }
    }
    const destPath = destPathOption.?;

    log.info("Starting database sync operation...");
    const message_174_1 = try pc.cyan(allocator, if (isSet(options.base.db)) options.base.db.? else ".");
    defer allocator.free(message_174_1);
    const message_174_2 = try std.fmt.allocPrint(allocator, "  Source:    {s}", .{message_174_1});
    defer allocator.free(message_174_2);
    log.info(message_174_2);
    const message_175_1 = try pc.cyan(allocator, destPath);
    defer allocator.free(message_175_1);
    const message_175_2 = try std.fmt.allocPrint(allocator, "  Target:    {s}", .{message_175_1});
    defer allocator.free(message_175_2);
    log.info(message_175_2);
    log.info("");

    // Check if destination database exists and handle encryption (storage scoped to db root, paths use .db/...)
    if (std.mem.startsWith(u8, destPath, "s3:")) {
        _ = try configureS3IfNeeded(allocator, io, log, nonInteractive);
    }

    var destMetadataCreated = try createStorageForPath(allocator, io, destPath, null);
    defer destMetadataCreated.deinit(allocator);
    const destMetadataStorage = destMetadataCreated.storage;

    // Check if destination database exists (uses .db/files.dat from API)
    const destDbExists = try merkleTreeExists(allocator, io, destMetadataStorage);
    if (destDbExists) {
        // Database exists - check if it's encrypted
        const destDbIsEncrypted = try isDatabaseEncrypted(allocator, io, destMetadataStorage);
        if (destDbIsEncrypted) {
            // Database is encrypted - user must provide a key
            if (!isSet(options.destKey)) {
                if (nonInteractive) {
                    const message_194_1 = try pc.red(allocator, "\u{2717} The destination database is encrypted and requires a private key to access.");
                    defer allocator.free(message_194_1);
                    log.err(message_194_1);
                    const message_195_1 = try pc.red(allocator, "  Please provide the private key using the --dest-key option.");
                    defer allocator.free(message_195_1);
                    log.err(message_195_1);
                    log.err("");
                    log.err("Example:");
                    const message_198_1 = try std.fmt.allocPrint(allocator, "psi sync --dest-key my-photos.key --dest {s}", .{destPath});
                    defer allocator.free(message_198_1);
                    const message_198_2 = try pc.cyan(allocator, message_198_1);
                    defer allocator.free(message_198_2);
                    const message_198_3 = try std.fmt.allocPrint(allocator, "    {s}", .{message_198_2});
                    defer allocator.free(message_198_3);
                    log.err(message_198_3);
                    const message_199_1 = try std.fmt.allocPrint(allocator, "psi sync --dest-key <full or relative path to key> --dest {s}", .{destPath});
                    defer allocator.free(message_199_1);
                    const message_199_2 = try pc.cyan(allocator, message_199_1);
                    defer allocator.free(message_199_2);
                    const message_199_3 = try std.fmt.allocPrint(allocator, "    {s}", .{message_199_2});
                    defer allocator.free(message_199_3);
                    log.err(message_199_3);
                    exit(io, allocator, log, 1);
                }
                else {
                    // Interactive mode - show key selection menu
                    const message_204_1 = try pc.yellow(allocator, "The destination database is encrypted and requires a private key to access.");
                    defer allocator.free(message_204_1);
                    log.info(message_204_1);

                    // Show menu of available keys
                    const selectedKey = try selectEncryptionKey(allocator, io, log, "Select the encryption key for the destination database:");
                    options.destKey = selectedKey;
                }
            }

            // Verify the key works by trying to load encryption keys
            const destKeyPems = try resolveKeyPemsWithPrompt(allocator, io, options.destKey, nonInteractive, false);
            if (destKeyPems.len == 0) {
                const message_215_1 = try std.fmt.allocPrint(allocator, "\u{2717} Encryption key \"{s}\" not found. Use \"psi secrets list\" to see available keys.", .{options.destKey orelse "undefined"});
                defer allocator.free(message_215_1);
                const message_215_2 = try pc.red(allocator, message_215_1);
                defer allocator.free(message_215_2);
                log.err(message_215_2);
                const similarKeyNames = try findSimilarKeyNames(allocator, io, options.destKey.?);
                defer {
                    for (similarKeyNames) |similarKeyName| {
                        allocator.free(similarKeyName);
                    }
                    allocator.free(similarKeyNames);
                }
                if (similarKeyNames.len > 0) {
                    const message_218_1 = try similarNamesList(allocator, similarKeyNames);
                    defer allocator.free(message_218_1);
                    const message_218_2 = try std.fmt.allocPrint(allocator, "Did you mean:\n{s}", .{message_218_1});
                    defer allocator.free(message_218_2);
                    log.info(message_218_2);
                }
                exit(io, allocator, log, 1);
            }
            _ = loadEncryptionKeysFromPem(allocator, destKeyPems) catch |err| {
                const message_223_1 = try std.fmt.allocPrint(allocator, "\u{2717} Failed to load encryption key: {s}", .{utils.errors.errorMessage(err)});
                defer allocator.free(message_223_1);
                const message_223_2 = try pc.red(allocator, message_223_1);
                defer allocator.free(message_223_2);
                log.err(message_223_2);
                const message_224_1 = try pc.red(allocator, "  Please check that the key exists. Use \"psi secrets list\" to see available keys.");
                defer allocator.free(message_224_1);
                log.err(message_224_1);
                exit(io, allocator, log, 1);
            };
        }
        else {
            // Database is not encrypted
            if (isSet(options.destKey)) {
                const message_231_1 = try pc.red(allocator, "\u{2717} You specified an encryption key, but the destination database is not encrypted.");
                defer allocator.free(message_231_1);
                log.err(message_231_1);
                const message_232_1 = try pc.red(allocator, "  Either remove the --dest-key option, or sync to a different location.");
                defer allocator.free(message_232_1);
                log.err(message_232_1);
                exit(io, allocator, log, 1);
            }
        }
    }

    // Load target database with target options (using destKey instead of key)
    var targetOptions: IBaseCommandOptions = options.base;
    targetOptions.db = destPath;
    targetOptions.key = options.destKey; // Use destKey for target database
    var target = try loadDatabase(allocator, io, log, targetOptions.db, &targetOptions, uuidGenerator, timestampProvider, sessionId, false);
    defer target.deinit(allocator);

    if (options.watch orelse false) {
        // Run the same sync over and over as the database changes, rather than once. Paired with
        // `psi add --watch` in another process this is what `psi watch` used to be, except that each
        // half is separately useful and separately testable, where before it was both or neither.
        const state = try allocator.create(ISyncWatchState);
        state.* = .{
            .allocator = allocator,
            .source = source,
            .target = target,
            .sessionId = sessionId,
        };
        try registerTerminationCallback(io, .{
            .context = state,
            .function = ISyncWatchState.stop,
        });

        try runSyncWatch(allocator, io, log, .{
            .intervalSeconds = try parseWatchInterval(options.interval),
            .context = state,
            .syncOnce = ISyncWatchState.syncOnce,
            .isStopped = ISyncWatchState.isStopped,
        });
        return;
    }

    // syncDatabases records lastSyncedAt and the content hash in both state files when it runs.
    const result = try syncDatabases(allocator, io, log, source.assetStorage, source.rawAssetStorage, source.bsonDatabase, target.assetStorage, target.rawAssetStorage, target.bsonDatabase, sessionId, null);

    if (result.synced) {
        log.info("Sync completed successfully!");
    }
    else {
        log.info("Databases already in sync, nothing to do.");
    }

    exit(io, allocator, log, 0);
}
