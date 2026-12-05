const std = @import("std");
const ILog = @import("utils-zig").log.ILog;
const test_timers = @import("test-timers.zig");
const utils = @import("utils-zig");
const task_queue_zig = @import("ziggy").task_queue;
const serialization_zig = @import("serialization-zig");
const node_api = @import("node-api-zig");
const temp_dirs = @import("temp-dirs.zig");
const test_environment = @import("test-environment.zig");
const database_fixture = @import("database-fixture.zig");
const recording_task_context = @import("recording-task-context.zig");
const recording_queue_backend = @import("recording-queue-backend.zig");
const errors = utils.errors;
const loadAssetsHandler = node_api.load_assets_worker.loadAssetsHandler;
const replicateDatabaseHandler = node_api.replicate_database_worker.replicateDatabaseHandler;
const DatabaseFixture = database_fixture.DatabaseFixture;
const RecordingTaskContext = recording_task_context.RecordingTaskContext;
const RecordingQueueBackend = recording_queue_backend.RecordingQueueBackend;
const BsonDocument = serialization_zig.bson.BsonDocument;
const TaskPriority = task_queue_zig.types.TaskPriority;

//
// Builds the load-assets task data for a database path, with the job tag when one is given.
//
fn makeData(allocator: std.mem.Allocator, databasePath: []const u8, includeJob: bool) !std.json.Value {
    var data: std.json.ObjectMap = .empty;
    try data.put(allocator, "databasePath", .{ .string = databasePath });
    if (includeJob) {
        var job: std.json.ObjectMap = .empty;
        try job.put(allocator, "id", .{ .string = "load:/test/db" });
        try job.put(allocator, "name", .{ .string = "Loading assets" });
        try job.put(allocator, "cancelSource", .{ .string = "/test/db" });
        try data.put(allocator, "job", .{ .object = job });
    }
    return .{ .object = data };
}

//
// Runs the handler over the database at the path and reads its result.
//
fn run(allocator: std.mem.Allocator, io: std.Io, log: ILog, context: *RecordingTaskContext, databasePath: []const u8, includeJob: bool) !std.json.Parsed(std.json.Value) {
    var data = try makeData(allocator, databasePath, includeJob);
    defer test_environment.freeBuiltContainers(allocator, &data);
    const resultJson = try loadAssetsHandler(context.services(log), test_timers.timers(), io, allocator, context.context(), data) orelse return error.MissingResult;
    defer allocator.free(resultJson);
    return test_environment.parseResult(allocator, resultJson);
}

//
// Runs the handler over the database at the path and frees what it returned.
//
fn runIgnoringResult(allocator: std.mem.Allocator, io: std.Io, log: ILog, context: *RecordingTaskContext, databasePath: []const u8, includeJob: bool) !void {
    var data = try makeData(allocator, databasePath, includeJob);
    defer test_environment.freeBuiltContainers(allocator, &data);
    const resultJson = try loadAssetsHandler(context.services(log), test_timers.timers(), io, allocator, context.context(), data);
    defer if (resultJson) |text| allocator.free(text);
}

//
// The id of the asset at an index (record ids are UUIDs).
//
fn assetIdFor(allocator: std.mem.Allocator, index: usize) ![]const u8 {
    return std.fmt.allocPrint(allocator, "00000000-0000-4000-8000-{x:0>12}", .{index});
}

//
// Inserts the given number of assets into a database, each with a photo date a day after the one before and with EXIF
// properties (which the handler must not send), and commits them.
//
fn insertAssets(allocator: std.mem.Allocator, io: std.Io, log: ILog, fixture: *DatabaseFixture, assetCount: usize) !void {
    // The database keeps the record ids and file names by reference until the commit writes them, so they outlive the loop.
    var ownedStrings: std.ArrayList([]const u8) = .empty;
    defer {
        for (ownedStrings.items) |text| {
            allocator.free(text);
        }
        ownedStrings.deinit(allocator);
    }
    // The record copied into the database shares the nested properties document, so it outlives the loop too.
    var ownedProperties: std.ArrayList(BsonDocument) = .empty;
    defer {
        for (ownedProperties.items) |*document| {
            document.deinitFields(allocator);
        }
        ownedProperties.deinit(allocator);
    }
    for (0..assetCount) |index| {
        const properties = try BsonDocument.fromFields(allocator, &.{
            .{
                .key = "exif",
                .value = .{ .string = "large exif object" },
            },
        });
        try ownedProperties.append(allocator, properties);
        const assetId = try assetIdFor(allocator, index);
        try ownedStrings.append(allocator, assetId);
        const origFileName = try std.fmt.allocPrint(allocator, "photo-{d}.jpg", .{index});
        try ownedStrings.append(allocator, origFileName);
        const photoDate = try std.fmt.allocPrint(allocator, "2026-01-{d:0>2}T00:00:00.000Z", .{index + 1});
        try ownedStrings.append(allocator, photoDate);
        var record = try BsonDocument.fromFields(allocator, &.{
            .{
                .key = "_id",
                .value = .{ .string = assetId },
            },
            .{
                .key = "origFileName",
                .value = .{ .string = origFileName },
            },
            .{
                .key = "contentType",
                .value = .{ .string = "image/jpeg" },
            },
            .{
                .key = "width",
                .value = .{ .number = 640 },
            },
            .{
                .key = "photoDate",
                .value = .{ .string = photoDate },
            },
            .{
                .key = "properties",
                .value = .{ .document = properties },
            },
        });
        defer record.deinitFields(allocator);
        try fixture.database.metadataCollection.insertOne(io, log, &record, null);
    }
    try fixture.database.bsonDatabase.commit(io, log);
}

//
// Replicates a database as a partial replica, which names the database as its origin, and returns the replica's path.
//
fn makePartialReplica(allocator: std.mem.Allocator, io: std.Io, log: ILog, sourcePath: []const u8, context: *RecordingTaskContext) ![]const u8 {
    const replicaPath = try std.fmt.allocPrint(allocator, "{s}-replica", .{sourcePath});
    var replicateData: std.json.ObjectMap = .empty;
    try replicateData.put(allocator, "sourcePath", .{ .string = sourcePath });
    try replicateData.put(allocator, "destPath", .{ .string = replicaPath });
    try replicateData.put(allocator, "partial", .{ .bool = true });
    try replicateData.put(allocator, "force", .{ .bool = false });
    const resultJson = try replicateDatabaseHandler(context.services(log), test_timers.timers(), io, allocator, context.context(), .{ .object = replicateData });
    defer if (resultJson) |text| {
        allocator.free(text);
    };
    replicateData.deinit(allocator);
    return replicaPath;
}

//
// Installs a backend that records the tasks added to it, for the test to read, and puts the test environment's backend
// back when the test ends.
//
const BackendInstaller = struct {
    // The backend.
    backend: RecordingQueueBackend,

    //
    // Installs the backend.
    //
    fn install(self: *BackendInstaller, allocator: std.mem.Allocator) void {
        self.backend = RecordingQueueBackend.init(allocator);
        task_queue_zig.queue_backend.setQueueBackend(self.backend.queueBackend());
    }

    //
    // Puts the test environment's backend back.
    //
    fn uninstall(self: *BackendInstaller) void {
        test_environment.restoreQueueBackend();
        self.backend.deinit();
    }
};

test "queues the thumbnail prefetch of a partial database as background work" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const test_env = try test_environment.setupEnvironment(io);
    defer test_env.deinit(log);
    var fixture: DatabaseFixture = undefined;
    try fixture.init(allocator, io, log, "load-assets-partial");
    defer fixture.deinit(io, log);
    try insertAssets(allocator, io, log, &fixture, 3);
    var context: RecordingTaskContext = undefined;
    try context.init(allocator, null, null);
    defer context.deinit();
    const replicaPath = try makePartialReplica(allocator, io, log, fixture.dir, &context);
    defer allocator.free(replicaPath);
    defer temp_dirs.removeTempDir(io, replicaPath);
    var installer: BackendInstaller = undefined;
    installer.install(allocator);
    defer installer.uninstall();

    try runIgnoringResult(allocator, io, log, &context, replicaPath, false);

    try std.testing.expectEqual(@as(usize, 1), installer.backend.countOfType("prefetch-database"));
    // Explicitly background: without it the prefetch inherits this task's interactive priority
    // and holds a worker for as long as it takes to pull down every thumbnail.
    try std.testing.expectEqual(TaskPriority.Background, installer.backend.addedTasks.items[0].priority.?);
}

test "queues no prefetch for a database that is not partial" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const test_env = try test_environment.setupEnvironment(io);
    defer test_env.deinit(log);
    var fixture: DatabaseFixture = undefined;
    try fixture.init(allocator, io, log, "load-assets-full");
    defer fixture.deinit(io, log);
    try insertAssets(allocator, io, log, &fixture, 3);
    var context: RecordingTaskContext = undefined;
    try context.init(allocator, null, null);
    defer context.deinit();
    var installer: BackendInstaller = undefined;
    installer.install(allocator);
    defer installer.uninstall();

    try runIgnoringResult(allocator, io, log, &context, fixture.dir, false);

    try std.testing.expectEqual(@as(usize, 0), installer.backend.countOfType("prefetch-database"));
}

test "reports its job as it streams assets, carrying the tag it was queued with" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const test_env = try test_environment.setupEnvironment(io);
    defer test_env.deinit(log);
    var fixture: DatabaseFixture = undefined;
    try fixture.init(allocator, io, log, "load-assets-job");
    defer fixture.deinit(io, log);
    try insertAssets(allocator, io, log, &fixture, 3);
    var context: RecordingTaskContext = undefined;
    try context.init(allocator, null, null);
    defer context.deinit();

    try runIgnoringResult(allocator, io, log, &context, fixture.dir, true);

    const jobMessages = try context.messagesOfType("job-progress");
    defer allocator.free(jobMessages);
    try std.testing.expectEqual(@as(usize, 1), jobMessages.len);
    const job = jobMessages[0].object.get("job").?.object;
    try std.testing.expectEqualStrings("load:/test/db", job.get("id").?.string);
    try std.testing.expectEqualStrings("Loading assets", job.get("name").?.string);
    // The source the load was queued under, so Cancel stops this load and nothing else.
    try std.testing.expectEqualStrings("/test/db", job.get("cancelSource").?.string);
    try std.testing.expectEqualStrings("3 assets loaded", jobMessages[0].object.get("progressMessage").?.string);
}

test "reports no job when the load was queued without a tag" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const test_env = try test_environment.setupEnvironment(io);
    defer test_env.deinit(log);
    var fixture: DatabaseFixture = undefined;
    try fixture.init(allocator, io, log, "load-assets-no-job");
    defer fixture.deinit(io, log);
    try insertAssets(allocator, io, log, &fixture, 3);
    var context: RecordingTaskContext = undefined;
    try context.init(allocator, null, null);
    defer context.deinit();

    try runIgnoringResult(allocator, io, log, &context, fixture.dir, false);

    const jobMessages = try context.messagesOfType("job-progress");
    defer allocator.free(jobMessages);
    try std.testing.expectEqual(@as(usize, 0), jobMessages.len);
}

test "throws when databasePath is empty" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const test_env = try test_environment.setupEnvironment(io);
    defer test_env.deinit(log);
    var context: RecordingTaskContext = undefined;
    try context.init(allocator, null, null);
    defer context.deinit();

    var data = try makeData(allocator, "", false);
    defer test_environment.freeBuiltContainers(allocator, &data);
    try std.testing.expectError(error.Thrown, loadAssetsHandler(context.services(log), test_timers.timers(), io, allocator, context.context(), data));
    try std.testing.expectEqualStrings("databasePath is required", errors.lastErrorMessage());
}

test "sends the assets as an asset-page message holding only the fields the gallery needs, newest first" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const test_env = try test_environment.setupEnvironment(io);
    defer test_env.deinit(log);
    var fixture: DatabaseFixture = undefined;
    try fixture.init(allocator, io, log, "load-assets-page");
    defer fixture.deinit(io, log);
    try insertAssets(allocator, io, log, &fixture, 3);
    var context: RecordingTaskContext = undefined;
    try context.init(allocator, null, null);
    defer context.deinit();

    const result_parsed = try run(allocator, io, log, &context, fixture.dir, false);
    defer result_parsed.deinit();
    const result = result_parsed.value;

    try std.testing.expectEqual(@as(i64, 3), result.object.get("totalAssets").?.integer);
    try std.testing.expectEqual(@as(i64, 1), result.object.get("batchesSent").?.integer);
    const pages = try context.messagesOfType("asset-page");
    defer allocator.free(pages);
    try std.testing.expectEqual(@as(usize, 1), pages.len);
    try std.testing.expectEqualStrings(fixture.dir, pages[0].object.get("databasePath").?.string);
    const batch = pages[0].object.get("batch").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), batch.len);
    const firstAssetId = try assetIdFor(allocator, 2);
    defer allocator.free(firstAssetId);
    const secondAssetId = try assetIdFor(allocator, 1);
    defer allocator.free(secondAssetId);
    const thirdAssetId = try assetIdFor(allocator, 0);
    defer allocator.free(thirdAssetId);
    try std.testing.expectEqualStrings(firstAssetId, batch[0].object.get("_id").?.string);
    try std.testing.expectEqualStrings(secondAssetId, batch[1].object.get("_id").?.string);
    try std.testing.expectEqualStrings(thirdAssetId, batch[2].object.get("_id").?.string);
    try std.testing.expectEqualStrings("photo-2.jpg", batch[0].object.get("origFileName").?.string);
    try std.testing.expectEqual(@as(i64, 640), batch[0].object.get("width").?.integer);
    // The EXIF properties are left out, and so is any field the record does not hold.
    try std.testing.expect(batch[0].object.get("properties") == null);
    try std.testing.expect(batch[0].object.get("micro") == null);
}

test "sends nothing and returns zero counts when the task is already cancelled" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const test_env = try test_environment.setupEnvironment(io);
    defer test_env.deinit(log);
    var fixture: DatabaseFixture = undefined;
    try fixture.init(allocator, io, log, "load-assets-cancelled");
    defer fixture.deinit(io, log);
    try insertAssets(allocator, io, log, &fixture, 3);
    var context: RecordingTaskContext = undefined;
    try context.init(allocator, 0, null);
    defer context.deinit();

    const result_parsed = try run(allocator, io, log, &context, fixture.dir, false);
    defer result_parsed.deinit();
    const result = result_parsed.value;

    try std.testing.expectEqual(@as(i64, 0), result.object.get("totalAssets").?.integer);
    try std.testing.expectEqual(@as(i64, 0), result.object.get("batchesSent").?.integer);
    const pages = try context.messagesOfType("asset-page");
    defer allocator.free(pages);
    try std.testing.expectEqual(@as(usize, 0), pages.len);
}

test "sends no pages for a database with no assets" {
    const log = utils.mute_log.MuteLog.init();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const test_env = try test_environment.setupEnvironment(io);
    defer test_env.deinit(log);
    var fixture: DatabaseFixture = undefined;
    try fixture.init(allocator, io, log, "load-assets-empty");
    defer fixture.deinit(io, log);
    var context: RecordingTaskContext = undefined;
    try context.init(allocator, null, null);
    defer context.deinit();

    const result_parsed = try run(allocator, io, log, &context, fixture.dir, false);
    defer result_parsed.deinit();
    const result = result_parsed.value;

    try std.testing.expectEqual(@as(i64, 0), result.object.get("totalAssets").?.integer);
    try std.testing.expectEqual(@as(i64, 0), result.object.get("batchesSent").?.integer);
    const pages = try context.messagesOfType("asset-page");
    defer allocator.free(pages);
    try std.testing.expectEqual(@as(usize, 0), pages.len);
}
