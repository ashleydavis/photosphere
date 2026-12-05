//
// Load assets worker handler - loads assets from database in pages
//

const std = @import("std");
const ziggy = @import("ziggy");
const Timers = @import("ziggy").timers.Timers;
const task_queue_zig = @import("ziggy").task_queue;
const utils = @import("utils-zig");
const api = @import("api-zig");
const media_file_database = @import("media-file-database.zig");
const open_storage = @import("open-storage.zig");
const database_base_dir = @import("database-base-dir.zig");
const bson_json = @import("bson-json.zig");
const errors = utils.errors;
const TaskPriority = task_queue_zig.types.TaskPriority;
const getQueueBackend = task_queue_zig.queue_backend.getQueueBackend;
const createLazyDatabaseStorageOwned = media_file_database.createLazyDatabaseStorageOwned;
const createMediaFileDatabase = media_file_database.createMediaFileDatabase;
const isDatabasePartial = media_file_database.isDatabasePartial;
const openStorage = open_storage.openStorage;
const closeStorage = open_storage.closeStorage;
const ILoadAssetsData = api.load_assets_types.ILoadAssetsData;
const ILoadAssetsResult = api.load_assets_types.ILoadAssetsResult;
const IAssetPageEvent = api.load_assets_types.IAssetPageEvent;

//
// The fields of a record that are sent for gallery display, in the order they are sent. The `properties` field (EXIF
// data) is intentionally excluded: structured clone deserialization of large EXIF objects blocks
// the renderer's main thread for hundreds of milliseconds per batch, causing 2-9fps during
// loading. `properties` can be fetched on demand when a detail view opens.
//
const GALLERY_FIELD_NAMES = [_][]const u8{
    "_id",
    "origFileName",
    "origPath",
    "contentType",
    "width",
    "height",
    "hash",
    "location",
    "coordinates",
    "fileDate",
    "photoDate",
    "uploadDate",
    "labels",
    "description",
    "deleted",
    "micro",
    "color",
};

//
// Picks the fields of a record that are sent for gallery display. A field the record does not hold is left out.
// (Zig: the batch is a list of JSON values.)
//
fn galleryRecordToJson(allocator: std.mem.Allocator, record: api.asset_query.IAsset) !std.json.Value {
    var object: std.json.ObjectMap = .empty;
    for (GALLERY_FIELD_NAMES) |fieldName| {
        const value = record.get(fieldName) orelse {
            continue;
        };
        if (value == .undefined) {
            continue;
        }
        try object.put(allocator, fieldName, try bson_json.bsonValueToJson(allocator, value));
    }
    return .{
        .object = object,
    };
}

//
// Handler for loading assets from database
// Note: This handler sends progress messages via a callback mechanism
// The actual streaming is handled by the dev-server which sends messages to the frontend
// (Zig: the task data and output are JSON values holding ILoadAssetsData and ILoadAssetsResult.)
//
pub fn loadAssetsHandler(
    services: ziggy.task_runner.TaskServices,
    timers: Timers,
    io: std.Io,
    allocator: std.mem.Allocator,
    context: ziggy.task_runner.TaskContext,
    taskData: std.json.Value,
) anyerror!?[]const u8 {
    _ = timers;
    const log = services.log;
    var native_caller_storage: ziggy.task_runner.TaskNativeCaller = undefined;
    const native_caller = services.nativeCaller(&native_caller_storage);
    const parsed = try std.json.parseFromValue(ILoadAssetsData, allocator, taskData, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();
    const data = parsed.value;
    const uuidGenerator = services.task.worker.uuid_generator;
    const timestampProvider = services.task.worker.timestamp_provider;

    if (data.databasePath.len == 0) {
        return errors.throwError("databasePath is required", .{});
    }

    const runStartedAt = timestampProvider.now(io);

    const loadingMessage = try std.fmt.allocPrint(allocator, "Loading assets from database \"{s}\"", .{data.databasePath});
    defer allocator.free(loadingMessage);
    log.info(loadingMessage);

    const base_dir = try database_base_dir.databaseBaseDir(allocator, context.data_dir);
    defer allocator.free(base_dir);

    var opened = try openStorage(allocator, io, log, base_dir, data.databasePath, null, null, native_caller);
    // The result owns the storage objects, the encryption keys and the S3 client; deinit releases all of them.
    defer opened.deinit(allocator);
    const plainStorage = opened.storage;
    const isPartial = try isDatabasePartial(allocator, io, log, base_dir, data.databasePath, opened.s3Config, opened.storageOptions);

    // Only wrap in lazy storage for partial databases; plain storage otherwise.
    var ownedStorage: ?media_file_database.ILazyDatabaseStorage = null;
    defer if (ownedStorage) |*owned| {
        owned.deinit(allocator);
    };
    const storage = if (isPartial) blk: {
        ownedStorage = try createLazyDatabaseStorageOwned(allocator, io, log, base_dir, data.databasePath, opened.s3Config, opened.storageOptions, native_caller);
        break :blk ownedStorage.?.storage;
    } else plainStorage;

    // Create database instance
    var database = try createMediaFileDatabase(allocator, storage, uuidGenerator, timestampProvider);
    // The caches the database and its collections hold are on the page allocator and nothing else frees them.
    defer database.deinit();

    const metadataCollection = database.metadataCollection;

    // Iterate through assets in sorted order (by photoDate, descending)
    // Data is already organized into pages, so we send each page as-is
    var nextPageId: ?[]const u8 = null;
    var totalAssets: u64 = 0;
    var batchesSent: u64 = 0;

    while (!services.isCancelled(io, allocator)) {
        //todo: The sort order should be configurable.
        const sortIndex = try metadataCollection.sortIndex("photoDate", .desc);
        const result = try sortIndex.getPage(io, log, nextPageId);
        // The records and each record's field list are the caller's to free. The keys and values in them are borrowed from
        // the leaf entries, so deinitFields frees only the field lists, and the batch built below still points into them
        // until it has been sent.
        defer {
            for (result.records) |*record| {
                record.deinitFields(allocator);
            }
            allocator.free(result.records);
        }

        if (result.records.len == 0) {
            break;
        }

        // Send the entire page
        totalAssets += result.records.len;
        batchesSent += 1;

        // Whitelist only the fields needed for gallery display.
        const batch = try allocator.alloc(std.json.Value, result.records.len);
        var filled: usize = 0;
        // The values borrow the records' strings, so only the objects and arrays they allocate are freed here; the
        // strings go with the leaf entries the records borrow them from. They are serialized into the event below,
        // which copies them, before this runs.
        defer {
            for (batch[0..filled]) |*value| {
                switch (value.*) {
                    .object => |*object| {
                        for (object.values()) |*fieldValue| {
                            switch (fieldValue.*) {
                                .object => |*nestedObject| nestedObject.deinit(allocator),
                                .array => |*nestedArray| nestedArray.deinit(),
                                else => {},
                            }
                        }
                        object.deinit(allocator);
                    },
                    .array => |*array| array.deinit(),
                    else => {},
                }
            }
            allocator.free(batch);
        }
        for (result.records, 0..) |record, index| {
            batch[index] = try galleryRecordToJson(allocator, record);
            filled = index + 1;
        }

        // Send page via message. sendEvent serializes the values, so nothing in the batch outlives this loop.
        const pageMessage: IAssetPageEvent = .{
            .type = "asset-page",
            .databasePath = data.databasePath,
            .batch = batch,
        };
        try services.sendEvent(io, allocator, pageMessage);

        // The same count as the job the interface lists and can cancel. Indeterminate: the pages are
        // walked one at a time and how many there are is not known until the last one comes back.
        if (data.job) |job_tag| {
            const progressMessage = try std.fmt.allocPrint(allocator, "{d} assets loaded", .{totalAssets});
            defer allocator.free(progressMessage);
            try services.sendEvent(io, allocator, .{
                .type = "job-progress",
                .job = .{
                    .id = job_tag.id,
                    .name = job_tag.name,
                    .cancelSource = job_tag.cancelSource,
                },
                .startedAt = runStartedAt,
                .progressMessage = progressMessage,
            });
        }

        if (result.nextPageId == null) {
            break;
        }

        nextPageId = result.nextPageId;
    }

    if (isPartial) {
        // Queue thumb prefetch only for partial databases. Explicitly background, because it would
        // otherwise inherit this task's interactive priority and hold an engine for as long as it
        // takes to pull down every thumbnail, which is exactly the work interactive tasks must not
        // wait behind.
        // Added straight to the backend, with no queue to shut down: shutting one down would cancel the prefetch it just queued.
        // The task belongs to the database path, so Cancel stops this prefetch and nothing else.
        const backend = try getQueueBackend();
        var prefetchData: std.json.ObjectMap = .empty;
        defer prefetchData.deinit(allocator);
        try prefetchData.put(allocator, "databasePath", .{
            .string = data.databasePath,
        });
        const taskId = try backend.addTask(allocator, io, log, "prefetch-database", .{
            .object = prefetchData,
        }, data.databasePath, null, TaskPriority.Background);
        allocator.free(taskId);
    }

    const loadResult: ILoadAssetsResult = .{
        .totalAssets = totalAssets,
        .batchesSent = batchesSent,
    };
    return try std.json.Stringify.valueAlloc(allocator, loadResult, .{ .emit_null_optional_fields = false });
}
