const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const TimerList = @import("ziggy").timers.TimerList;
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const task_queue_zig = @import("ziggy").task_queue;
const api = @import("api-zig");
const node_api = @import("node-api-zig");
const pc = @import("../lib/picocolors.zig");
const init_cmd = @import("../lib/init-cmd.zig");
const storage_helper = @import("../lib/storage-helper.zig");
const sync_cmd = @import("sync.zig");
const exit = node_utils.termination.exit;
const TaskQueue = task_queue_zig.task_queue.TaskQueue;
const TaskStatus = task_queue_zig.types.TaskStatus;
const loadDatabaseConfig = api.database_config.loadDatabaseConfig;
const updateDatabaseConfig = api.database_config.updateDatabaseConfig;
const merkleTreeExists = node_api.tree.merkleTreeExists;
const loadMerkleTree = node_api.tree.loadMerkleTree;
const replicateDatabase = node_api.replicate_database.replicateDatabase;
const ReplicateProgressCallback = node_api.replicate_database.ReplicateProgressCallback;
const IConsolidationResult = node_api.consolidate.IConsolidationResult;
const IConsolidateDatabaseData = node_api.consolidate_database_worker.IConsolidateDatabaseData;
const loadDatabase = init_cmd.loadDatabase;
const IBaseCommandOptions = init_cmd.IBaseCommandOptions;
const ICommandContext = init_cmd.ICommandContext;
const configureS3IfNeeded = init_cmd.configureS3IfNeeded;
const createStorageForPath = storage_helper.createStorageForPath;
const configOrigin = sync_cmd.configOrigin;

//
// Options for the connect command.
// The base options are in `base`.
//
pub const IConsolidateCommandOptions = struct {
    // The options shared by every command.
    base: IBaseCommandOptions = .{},

    //
    // Path to the encryption key for the remote database.
    //
    destKey: ?[]const u8 = null,
};

//
// Logs a replication progress message to the log.
//
fn onReplicateProgress(_: ?*anyopaque, io: std.Io, log: ILog, progress: []const u8) void {
    _ = io;
    log.verbose(progress);
}

//
// Converts the consolidate-database task data to the JSON value that is queued.
//
fn consolidateDatabaseDataToJson(allocator: std.mem.Allocator, data: IConsolidateDatabaseData) !std.json.Value {
    const text = try std.json.Stringify.valueAlloc(allocator, data, .{});
    return std.json.parseFromSliceLeaky(std.json.Value, allocator, text, .{});
}

//
// Connects a local database to a remote one, whatever is already there.
//
// There are three cases and the command picks between them by looking, rather than making the user
// say which one they are in:
//
//   * Nothing at the remote path: the remote is created as a copy of the local database.
//   * A database that is not related to the local one: the two are consolidated, which pushes the
//     local content the remote does not have and makes the local database a partial replica of it.
//   * A database that is already related: the origin is simply recorded, because ordinary sync
//     already covers them.
//
pub fn consolidateCommand(allocator: std.mem.Allocator, io: std.Io, log: ILog, context: ICommandContext, remotePath: []const u8, options: *IConsolidateCommandOptions) !void {
    const uuidGenerator = context.uuidGenerator;
    const timestampProvider = context.timestampProvider;
    const sessionId = context.sessionId;

    const nonInteractive = options.base.yes orelse false;

    var loaded = try loadDatabase(allocator, io, log, options.base.db, &options.base, uuidGenerator, timestampProvider, sessionId, false);
    defer loaded.deinit(allocator);
    const databaseDir = loaded.databaseDir;
    const localStorage = loaded.assetStorage;
    const localRawStorage = loaded.rawAssetStorage;

    if (std.mem.startsWith(u8, remotePath, "s3:")) {
        _ = try configureS3IfNeeded(allocator, io, log, nonInteractive);
    }

    var remoteStorageCreated = try createStorageForPath(allocator, io, remotePath, null);
    defer remoteStorageCreated.deinit(allocator);
    const remoteStorage = remoteStorageCreated.storage;
    const remoteExists = try merkleTreeExists(allocator, io, remoteStorage);

    const message_92_1 = try pc.bold(allocator, "Connecting to a remote database.");
    defer allocator.free(message_92_1);
    log.info(message_92_1);
    const message_93_1 = try pc.cyan(allocator, databaseDir);
    defer allocator.free(message_93_1);
    const message_93_2 = try std.fmt.allocPrint(allocator, "  Database:  {s}", .{message_93_1});
    defer allocator.free(message_93_2);
    log.info(message_93_2);
    const message_94_1 = try pc.cyan(allocator, remotePath);
    defer allocator.free(message_94_1);
    const message_94_2 = try std.fmt.allocPrint(allocator, "  Remote:    {s}", .{message_94_1});
    defer allocator.free(message_94_2);
    log.info(message_94_2);
    log.info("");

    if (!remoteExists) {
        // Nothing there yet, so the remote becomes a copy of what is here. Replication carries the
        // database id across, which is what makes the two related and lets sync run afterwards.
        log.info("There is no database at the remote path, so it is being created as a copy of this one.");

        const progressCallback: ReplicateProgressCallback = .{
            .context = null,
            .function = onReplicateProgress,
        };
        var replicate_timers = TimerList.init();
        _ = try replicateDatabase(allocator, io, log, replicate_timers.interface(), uuidGenerator, .{
            .sourcePath = databaseDir,
            .destPath = remotePath,
            .sourceEncryptionKey = options.base.key,
            .destEncryptionKey = options.destKey,
            .destS3Key = null,
            .partial = false,
            .force = false,
            .pathFilter = null,
        }, &progressCallback);
        try updateDatabaseConfig(allocator, io, log, localRawStorage, .{
            .origin = remotePath,
        });

        const message_121_1 = try pc.green(allocator, "\u{2713} Created the remote database and set it as this database's origin.");
        defer allocator.free(message_121_1);
        log.info(message_121_1);
        exit(io, allocator, log, 0);
        return;
    }

    const localTree = try loadMerkleTree(allocator, io, log, localStorage);
    const remoteTree = try loadMerkleTree(allocator, io, log, remoteStorage);
    if (localTree == null or remoteTree == null) {
        const message_129_1 = try pc.red(allocator, "\u{2717} Could not read the merkle tree of one of the databases.");
        defer allocator.free(message_129_1);
        log.err(message_129_1);
        exit(io, allocator, log, 1);
        return;
    }

    if (std.mem.eql(u8, localTree.?.id, remoteTree.?.id)) {
        // Already the same database, so nothing has to move: recording the origin is the whole job.
        const existingConfig = try loadDatabaseConfig(allocator, io, log, localRawStorage);
        defer {
            if (existingConfig) |parsed| {
                parsed.deinit();
            }
        }
        var existingOrigin: ?[]const u8 = null;
        if (existingConfig) |parsed| {
            existingOrigin = configOrigin(parsed.value);
        }
        if (existingOrigin != null and std.mem.eql(u8, existingOrigin.?, remotePath)) {
            const message_139_1 = try std.fmt.allocPrint(allocator, "\u{2713} Already joined to {s}.", .{remotePath});
            defer allocator.free(message_139_1);
            const message_139_2 = try pc.green(allocator, message_139_1);
            defer allocator.free(message_139_2);
            log.info(message_139_2);
        }
        else {
            try updateDatabaseConfig(allocator, io, log, localRawStorage, .{
                .origin = remotePath,
            });
            const message_145_1 = try pc.green(allocator, "\u{2713} The remote is the same database, so it has been set as this database's origin.");
            defer allocator.free(message_145_1);
            log.info(message_145_1);
        }
        exit(io, allocator, log, 0);
        return;
    }

    log.info("The remote holds a different database, so the two are being consolidated.");
    log.info("Content the remote already has is not pushed a second time.");
    log.info("");

    // The block's defers shut the queue down before the exit below.
    {
        const queueSource = try std.mem.concat(allocator, u8, &.{ "consolidate-", sessionId });
        defer allocator.free(queueSource);
        const queue = try TaskQueue.init(allocator, uuidGenerator, queueSource);
        var timer_list = TimerList.init();
        defer queue.deinit(io, allocator, log);
        defer queue.shutdown(io, allocator, log);

        const taskId = try queue.addTask(io, allocator, log, "consolidate-database", try consolidateDatabaseDataToJson(allocator, .{
            .databasePath = databaseDir,
            .remotePath = remotePath,
            .sessionId = sessionId,
        }), null, null);
        defer allocator.free(taskId);
        var task_result_parsed = try queue.awaitTask(io, allocator, timer_list.interface(), log, taskId);
        defer {
            if (task_result_parsed) |*parsed| {
                parsed.deinit();
            }
        }
        const taskResult = if (task_result_parsed) |parsed| parsed.value else null;

        if (taskResult == null or taskResult.?.status != TaskStatus.Succeeded) {
            const errorMessage = if (taskResult) |failedResult| failedResult.errorMessage orelse "the task did not finish" else "the task did not finish";
            const message_177_1 = try std.fmt.allocPrint(allocator, "\u{2717} Consolidation failed: {s}", .{errorMessage});
            defer allocator.free(message_177_1);
            const message_177_2 = try pc.red(allocator, message_177_1);
            defer allocator.free(message_177_2);
            log.err(message_177_2);
            exit(io, allocator, log, 1);
            return;
        }

        const result_parsed = try std.json.parseFromValue(IConsolidationResult, allocator, taskResult.?.outputs orelse .null, .{ .ignore_unknown_fields = true });
        defer result_parsed.deinit();
        const result = result_parsed.value;
        const message_185_1 = try std.fmt.allocPrint(allocator, "\u{2713} Connected to {s}.", .{remotePath});
        defer allocator.free(message_185_1);
        const message_185_2 = try pc.green(allocator, message_185_1);
        defer allocator.free(message_185_2);
        log.info(message_185_2);
        const message_186_1 = try std.fmt.allocPrint(allocator, "Assets pushed to the remote:      {d}", .{result.pushedCount});
        defer allocator.free(message_186_1);
        log.info(message_186_1);
        const message_187_1 = try std.fmt.allocPrint(allocator, "Assets the remote already had:    {d}", .{result.alreadyPresentCount});
        defer allocator.free(message_187_1);
        log.info(message_187_1);
        log.info("");
        const message_189_1 = try pc.bold(allocator, "Next steps:");
        defer allocator.free(message_189_1);
        log.info(message_189_1);
        log.info("    # Bring down everything the remote has that this database does not");
        const message_191_1 = try std.fmt.allocPrint(allocator, "    psi sync --db {s}", .{databaseDir});
        defer allocator.free(message_191_1);
        log.info(message_191_1);
    }

    exit(io, allocator, log, 0);
}
