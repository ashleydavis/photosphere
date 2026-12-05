const std = @import("std");
const ziggy = @import("ziggy");
const node_api = @import("node-api-zig");
const test_environment = @import("test-environment.zig");

//
// The handler the test environment's task handler list gives for a task type, or null when it lists none.
//
fn findHandler(taskType: []const u8) ?ziggy.task_runner.TaskHandler {
    for (test_environment.task_entries) |entry| {
        if (std.mem.eql(u8, entry.name, taskType)) {
            return entry.handler;
        }
    }
    return null;
}

test "the handler list has the verify-file and replicate-database handlers" {
    try std.testing.expect(findHandler("verify-file") == node_api.verify_worker.verifyFileHandler);
    try std.testing.expect(findHandler("replicate-database") == node_api.replicate_database_worker.replicateDatabaseHandler);
}

test "the handler list has the handlers psi add runs" {
    try std.testing.expect(findHandler("import-assets") == node_api.import_assets_worker.importAssetsHandler);
    try std.testing.expect(findHandler("hash-file") == node_api.hash_file_worker.hashFileHandler);
    try std.testing.expect(findHandler("upload-asset") == node_api.upload_asset_worker.uploadAssetHandler);
    try std.testing.expect(findHandler("cleanup-sources") == node_api.cleanup_sources_worker.cleanupSourcesHandler);
}

test "the handler list has the handlers psi consolidate runs" {
    try std.testing.expect(findHandler("consolidate-database") == node_api.consolidate_database_worker.consolidateDatabaseHandler);
    try std.testing.expect(findHandler("prefetch-database") == node_api.prefetch_database_worker.prefetchDatabaseHandler);
}

test "the handler list has the handler psi check runs" {
    try std.testing.expect(findHandler("check-file") == node_api.check_worker.checkFileHandler);
}

test "the handler list has the check-database-exists handler" {
    try std.testing.expect(findHandler("check-database-exists") == node_api.check_database_exists_worker.checkDatabaseExistsHandler);
}

test "the handler list has a handler for every task type of the application" {
    const taskTypes = [_][]const u8{
        "verify-file",
        "check-file",
        "load-assets",
        "prefetch-database",
        "upload-asset",
        "sync-database",
        "replicate-database",
        "save-asset",
        "save-assets-batch",
        "create-database",
        "create-default-database",
        "import-assets",
        "hash-file",
        "get-database-summary",
        "get-import-record",
        "set-database-origin",
        "move-assets",
        "receive-share",
        "find-receiver",
        "send-payload",
        "check-database-exists",
        "evict-originals",
        "cleanup-sources",
        "consolidate-database",
        "reset-app-storage",
    };

    for (taskTypes) |taskType| {
        try std.testing.expect(findHandler(taskType) != null);
    }
    try std.testing.expect(findHandler("receive-share") == node_api.lan_share_worker.receiveShareHandler);
    try std.testing.expect(findHandler("find-receiver") == node_api.lan_share_worker.findReceiverHandler);
    try std.testing.expect(findHandler("send-payload") == node_api.lan_share_worker.sendPayloadHandler);
    try std.testing.expect(findHandler("reset-app-storage") == node_api.reset_app_storage_worker.resetAppStorageHandler);
}
