//
// Photosphere's part of the Zig core: its message handlers, its task handlers and the state the main process keeps. The app's backend
// source file (apps/photosphere/core/src/app.zig) imports this module and registers what it exports with Ziggy's core, and the tests
// import it to reach each part.
//

const std = @import("std");
const ziggy = @import("ziggy");
const node_api = @import("node-api-zig");

pub const background_work = @import("lib/background-work.zig");
pub const config = @import("lib/config.zig");
pub const reset_app_storage = @import("lib/reset-app-storage.zig");
pub const databases = @import("lib/databases.zig");
pub const environment = @import("lib/environment.zig");
pub const events = @import("lib/events.zig");
pub const file_logger = @import("lib/file-logger.zig");
pub const logging = @import("lib/logging.zig");
pub const main_process = @import("lib/main-process.zig");
pub const main_state = @import("lib/main-state.zig");
pub const mcp_server = @import("lib/mcp-server.zig");
pub const menu = @import("lib/menu.zig");
pub const actions = @import("lib/actions.zig");
pub const background_planning = @import("lib/background-planning.zig");
pub const mobile_requests = @import("lib/mobile-requests.zig");
pub const page_query = @import("lib/page-query.zig");
pub const pickers = @import("lib/pickers.zig");
pub const recents = @import("lib/recents.zig");
pub const saving_assets = @import("lib/saving-assets.zig");
pub const share_import = @import("lib/share-import.zig");
pub const single_instance = @import("lib/single-instance.zig");
pub const telemetry_metrics = @import("lib/telemetry-metrics.zig");
pub const update_and_news = @import("lib/update-and-news.zig");
pub const vault = @import("lib/vault.zig");

//
// The task handlers of the node-api package, in the form Ziggy's workers take them, which the app adds to the task types it declares.
// Each task that runs ImageMagick or FFmpeg makes the tools built into the program on its own thread, and each registers the media
// sources the platform serves on its thread first.
//
pub const node_api_task_entries = blk: {
    const entries = [_]ziggy.task_runner.TaskHandlerEntry{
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
    var wrapped: [entries.len]ziggy.task_runner.TaskHandlerEntry = undefined;
    for (entries, 0..) |entry, index| {
        wrapped[index] = .{
            .name = entry.name,
            .handler = node_api.media_source_registry.withMediaSources(main_state.registerMediaSources, entry.handler),
            .kind = entry.kind,
        };
    }
    break :blk wrapped;
};

//
// Frees the shared hash caches a Ziggy worker thread loaded from disk, so the thread's allocator does not report them when the thread
// ends. Ziggy calls this as each worker thread ends (the app's `on_worker_end`).
//
pub fn forgetWorkerThreadHashCaches(allocator: std.mem.Allocator) void {
    node_api.hash_cache.forgetSharedHashCaches(allocator);
}
