const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const utils = @import("utils-zig");
const test_timers = @import("test-timers.zig");
const node_utils = @import("node-utils-zig");
const ziggy = @import("ziggy");
const node_api = @import("node-api-zig");
const task_queue_zig = ziggy.task_queue;
const WorkerPool = ziggy.worker_pool.WorkerPool;
const temp_dirs = @import("temp-dirs.zig");
const lan_share_network = @import("lan-share-network-zig");

//
// The environment of one test: an isolated config dir, vault and temp dir in a directory of its own, an environment that points at
// them, and a WorkerPool installed as the test thread's queue backend, whose workers run the application's task handlers. Each
// test makes its own with setupEnvironment and frees it with deinit, so no test sees another's.
//

//
// Allocator for what an environment holds. Each test thread has its own, and the environment is made and freed on the thread that set
// it up: the pool keeps what it holds with its owning thread's allocator, and each worker makes its own.
//
threadlocal var environment_allocator: ziggy.utils.thread_allocator.ThreadAllocator = .init;

//
// Registers the media source builders the tests serve on the calling thread: folders. A test that builds a device source does so
// through its builder directly.
//
fn registerMediaSources(_: ziggy.task_runner.TaskServices) anyerror!void {
    try node_api.media_source_registry.registerFolderMediaSourceBuilder();
}

//
// The task types of the test environment: every task handler of node-api.
//
pub const task_entries = [_]ziggy.task_runner.TaskHandlerEntry{
    // Does nothing but take a while, so the job manager can be driven from the developer section of the sidebar without staging a
    // database first.
    .{ .name = "verify-file", .handler = node_api.verify_worker.verifyFileHandler },
    .{ .name = "load-assets", .handler = node_api.load_assets_worker.loadAssetsHandler },
    .{ .name = "prefetch-database", .handler = node_api.prefetch_database_worker.prefetchDatabaseHandler },
    .{ .name = "sync-database", .handler = node_api.sync_database_worker.syncDatabaseHandler },
    .{ .name = "replicate-database", .handler = node_api.replicate_database_worker.replicateDatabaseHandler },
    .{ .name = "save-asset", .handler = node_api.save_asset_worker.saveAssetHandler },
    .{ .name = "save-assets-batch", .handler = node_api.save_assets_batch_worker.saveAssetsBatchHandler },
    .{ .name = "create-database", .handler = node_api.create_database_worker.createDatabaseHandler },
    .{ .name = "create-default-database", .handler = node_api.create_default_database_worker.createDefaultDatabaseHandler },
    .{ .name = "import-assets", .handler = node_api.import_assets_worker.importAssetsHandler },
    .{ .name = "get-database-summary", .handler = node_api.get_database_summary_worker.getDatabaseSummaryHandler },
    .{ .name = "get-import-record", .handler = node_api.get_import_record_worker.getImportRecordHandler },
    .{ .name = "set-database-origin", .handler = node_api.set_database_origin_worker.setDatabaseOriginHandler },
    .{ .name = "move-assets", .handler = node_api.move_assets_worker.moveAssetsHandler },
    .{ .name = "receive-share", .handler = node_api.lan_share_worker.receiveShareHandler },
    .{ .name = "find-receiver", .handler = node_api.lan_share_worker.findReceiverHandler },
    .{ .name = "send-payload", .handler = node_api.lan_share_worker.sendPayloadHandler },
    .{ .name = "check-database-exists", .handler = node_api.check_database_exists_worker.checkDatabaseExistsHandler },
    .{ .name = "evict-originals", .handler = node_api.evict_originals_worker.evictOriginalsHandler },
    .{ .name = "cleanup-sources", .handler = node_api.cleanup_sources_worker.cleanupSourcesHandler },
    .{ .name = "consolidate-database", .handler = node_api.consolidate_database_worker.consolidateDatabaseHandler },
    .{ .name = "reset-app-storage", .handler = node_api.reset_app_storage_worker.resetAppStorageHandler },
    .{ .name = "check-file", .handler = node_api.check_worker.checkFileHandler },
    .{ .name = "upload-asset", .handler = node_api.upload_asset_worker.uploadAssetHandler },
    .{ .name = "hash-file", .handler = node_api.hash_file_worker.hashFileHandler },
};

//
// The same list as the pool runs it: each handler registers the media source builders on its thread before it runs, which the
// handlers themselves are not wrapped to do so the list above still names them exactly.
//
const pool_task_entries = blk: {
    var wrapped: [task_entries.len]ziggy.task_runner.TaskHandlerEntry = undefined;
    for (task_entries, 0..) |entry, index| {
        wrapped[index] = .{
            .name = entry.name,
            .handler = node_api.media_source_registry.withMediaSources(registerMediaSources, entry.handler),
            .kind = entry.kind,
        };
    }
    break :blk wrapped;
};

//
// The task services a handler test runs with: no running task, whose place the handler does not use, and the test's log.
//
pub fn testServices(log: ILog) ziggy.task_runner.TaskServices {
    return .{
        .task = undefined,
        .log = log,
    };
}

//
// The task context a handler test runs with: no task or paths, which the handlers these tests run do not use.
//
pub fn testTaskContext() ziggy.task_runner.TaskContext {
    return .{
        .task_id = "",
        .task_type = "",
        .source = "",
        .max_concurrent_child_tasks = 1,
        .data_dir = "",
        .config_path = "",
        .state_path = "",
    };
}

//
// Frees the arrays and objects of a JSON value a test built from string literals. The keys and string values
// belong to the test's source, so they are left alone.
//
pub fn freeBuiltContainers(allocator: std.mem.Allocator, value: *std.json.Value) void {
    switch (value.*) {
        .array => |*array| {
            for (array.items) |*item| {
                freeBuiltContainers(allocator, item);
            }
            array.deinit();
        },
        .object => |*object| {
            for (object.values()) |*item| {
                freeBuiltContainers(allocator, item);
            }
            object.deinit(allocator);
        },
        else => {},
    }
}

//
// Parses the JSON text a handler returned into a value the test can read by field, allocated with the given arena.
//
pub fn parseResult(allocator: std.mem.Allocator, result: ?[]const u8) !std.json.Parsed(std.json.Value) {
    const text = result orelse {
        return utils.errors.throwError("The handler returned no result.", .{});
    };
    return std.json.parseFromSlice(std.json.Value, allocator, text, .{});
}

//
// The environment of the test running on this thread, which setEnv changes, or null when none is set up.
//
threadlocal var current: ?*TestEnvironment = null;

//
// The environment of one test.
//
pub const TestEnvironment = struct {
    // The test's directory, holding the config dir, the vault and TEST_TMP_DIR.
    dir: []const u8,

    // The environment, installed as the test thread's process environment.
    map: *std.process.Environ.Map,

    // The worker pool installed as the test thread's queue backend.
    pool: *WorkerPool,

    // How many setupEnvironment calls share the environment and have not freed it yet (a test and a fixture it uses each set one
    // up).
    uses: u32,

    //
    // Ends one use of the environment. The last waits for the pool's tasks, stops its workers and puts the test thread's environment
    // and queue backend back to none.
    //
    pub fn deinit(self: *TestEnvironment, log: ILog) void {
        self.deinitWith(log, environment_allocator.allocator());
    }

    //
    // Ends one use of an environment set up with setupEnvironmentWith, given the same allocator.
    //
    pub fn deinitWith(self: *TestEnvironment, log: ILog, allocator: std.mem.Allocator) void {
        self.uses -= 1;
        if (self.uses > 0) {
            return;
        }
        self.pool.destroy(std.testing.io, allocator, test_timers.timers(), log);
        task_queue_zig.queue_backend.setQueueBackend(null);
        node_utils.process_env.setEnvironMap(null);
        self.map.deinit();
        allocator.destroy(self.map);
        allocator.free(self.dir);
        if (current == self) {
            current = null;
        }
        allocator.destroy(self);
    }
};

//
// Sets up the environment of a test: the inherited environment plus an isolated config dir (databases.toml), a plaintext vault,
// TEST_TMP_DIR, and a WorkerPool installed as the queue backend. The returned value must be freed with deinit when the test ends
// (`defer test_env.deinit()`), and must not move: setEnv reaches it through its address. A call while the thread already has an
// environment (from a fixture inside a test that set one up) shares that one, and each call frees it once.
//
pub fn setupEnvironment(io: std.Io) !*TestEnvironment {
    return setupEnvironmentWith(io, environment_allocator.allocator());
}

//
// Sets up the environment of a test as setupEnvironment does, with everything it holds allocated with the given allocator, which must
// be the one the test passes to the code under test: the pool keeps the tasks queued on it with the allocator each call is given, so a
// thread's calls on its queue backend all use one allocator. Free it with deinitWith given the same allocator, which must outlive it.
//
pub fn setupEnvironmentWith(io: std.Io, allocator: std.mem.Allocator) !*TestEnvironment {
    if (current) |existing| {
        existing.uses += 1;
        return existing;
    }
    const dir = try temp_dirs.makeTempDir(allocator, io, "test");
    errdefer allocator.free(dir);
    const map = try allocator.create(std.process.Environ.Map);
    errdefer allocator.destroy(map);
    map.* = try std.testing.environ.createMap(allocator);
    errdefer map.deinit();
    try putJoined(allocator, map, "PHOTOSPHERE_CONFIG_DIR", dir, "config");
    try map.put("PHOTOSPHERE_VAULT_TYPE", "plaintext");
    try putJoined(allocator, map, "PHOTOSPHERE_VAULT_DIR", dir, "vault");
    try putJoined(allocator, map, "TEST_TMP_DIR", dir, "test-tmp");
    // The scratch space the code under test writes to (an uploaded asset's resized copies, a session's temporary files) is inside the
    // directory this test owns, so two test programs running at once cannot reach each other's files.
    try map.put("PHOTOSPHERE_TMP_DIR", dir);
    // Discovery broadcasts go to one port for the whole machine, so this test uses a port of its own, or its receivers and senders hear
    // the ones of every other test program running at the same time.
    const discovery_port = try lan_share_network.socket.freeUdpPort();
    var port_buffer: [8]u8 = undefined;
    try map.put("PHOTOSPHERE_LAN_SHARE_PORT", try std.fmt.bufPrint(&port_buffer, "{d}", .{discovery_port}));
    _ = map.orderedRemove("PSI_ENCRYPTION_KEY");
    _ = map.orderedRemove("GOOGLE_API_KEY");
    _ = map.orderedRemove("AWS_ACCESS_KEY_ID");
    _ = map.orderedRemove("AWS_SECRET_ACCESS_KEY");
    _ = map.orderedRemove("AWS_REGION");
    _ = map.orderedRemove("AWS_ENDPOINT_URL");
    node_utils.process_env.setEnvironMap(map);

    // The folder media source builder is per thread, and a test that calls a handler directly runs it on this one.
    try node_api.media_source_registry.registerFolderMediaSourceBuilder();

    const pool = try createPool(allocator, 4, &pool_task_entries);
    task_queue_zig.queue_backend.setQueueBackend(pool.queueBackend());

    const environment = try allocator.create(TestEnvironment);
    environment.* = .{
        .dir = dir,
        .map = map,
        .pool = pool,
        .uses = 1,
    };
    current = environment;
    return environment;
}

//
// Makes the worker pool of a test, run by the test's thread, with the given number of workers and task types, the session every task
// of a test runs with and two child tasks in flight at once, allocated with the allocator, which every call on the pool must be given.
//
pub fn createPool(allocator: std.mem.Allocator, workers: u32, tasks: []const ziggy.task_runner.TaskHandlerEntry) !*WorkerPool {
    return try WorkerPool.create(allocator, .{
        .max_workers = workers,
        .tasks = tasks,
        .on_worker_end = freeWorkerThreadState,
        .worker_options = .{
            .workerId = 0,
            .sessionId = "test-session",
            .maxConcurrentChildTasks = 2,
        },
    });
}

//
// Frees what a handler kept in thread-local state on the worker that is ending, before its allocator reports what is left.
//
fn freeWorkerThreadState(allocator: std.mem.Allocator) void {
    node_api.hash_cache.forgetSharedHashCaches(allocator);
}

//
// Puts into the map the path of a directory inside the test's directory (the map keeps its own copy).
//
fn putJoined(allocator: std.mem.Allocator, map: *std.process.Environ.Map, name: []const u8, dir: []const u8, child: []const u8) !void {
    const path = try std.fs.path.join(allocator, &.{ dir, child });
    defer allocator.free(path);
    try map.put(name, path);
}

//
// Sets or removes an environment variable of the environment of the test running on this thread.
//
pub fn setEnv(name: []const u8, value: ?[]const u8) !void {
    const map = current.?.map;
    if (value) |text| {
        try map.put(name, text);
    }
    else {
        _ = map.orderedRemove(name);
    }
}

//
// Puts PHOTOSPHERE_TMP_DIR back to the test's directory, for a test that pointed it elsewhere.
//
pub fn restoreTmpDir() !void {
    try setEnv("PHOTOSPHERE_TMP_DIR", current.?.dir);
}

//
// Puts the test's worker pool back as the test thread's queue backend, for a test that installed a backend of its own.
//
pub fn restoreQueueBackend() void {
    task_queue_zig.queue_backend.setQueueBackend(current.?.pool.queueBackend());
}

//
// Gets the environment of the test running on this thread (for child processes).
//
pub fn getEnvironment() *std.process.Environ.Map {
    return current.?.map;
}
