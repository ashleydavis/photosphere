//
// The Photosphere App as it registers itself with Ziggy's core: every message the page sends, each with its handler, every task type,
// the menu, the page and the hooks the main process keeps its state through. The handlers are in the photosphere-core package, one
// file per group of messages. Ziggy's build serves the app declared here.
//

const ziggy = @import("ziggy");
const core = @import("photosphere-core");
const page = @import("ui-files");

//
// Photosphere, registered with Ziggy's core. A message whose work waits on something slow (the keychain, a file, a dialog, the mobile)
// is answered by a task, so it never holds up the thread that handles the page's messages.
//
pub const app = withNodeApiTasks(ziggy.core.App(.{
    .messages = .{
        .@"fps-measurement" = core.logging.fpsMeasurementHandler,
        .@"main-command" = core.main_process.mainCommandHandler,
        .@"notify-database-edited" = core.main_process.notifyDatabaseEditedHandler,
        .@"mcp-tool-response" = core.mcp_server.mcpToolResponseHandler,
        .@"open-database" = core.pickers.openDatabaseMessageHandler,
        .@"remove-database-entry" = core.databases.removeDatabaseEntryMessageHandler,
        .@"find-database" = core.databases.findDatabaseMessageHandler,
        .@"vault-get" = core.vault.vaultGetMessageHandler,
        .@"vault-set" = core.vault.vaultSetMessageHandler,
        .@"vault-delete" = core.vault.vaultDeleteMessageHandler,
        .@"vault-list" = core.vault.vaultListMessageHandler,
        .@"get-databases" = core.databases.getDatabasesMessageHandler,
        .@"add-database" = core.databases.addDatabaseMessageHandler,
        .@"update-database" = core.databases.updateDatabaseMessageHandler,
        .@"set-database-origin" = core.databases.setDatabaseOriginMessageHandler,
        .@"pick-folder" = core.pickers.pickFolderMessageHandler,
        .@"pick-file" = core.pickers.pickFileMessageHandler,
        .@"pick-files" = core.pickers.pickFilesMessageHandler,
        .@"notify-database-opened" = core.main_process.notifyDatabaseOpenedMessageHandler,
        .@"get-recent-databases" = core.recents.getRecentDatabasesMessageHandler,
        .@"get-last-database" = core.recents.getLastDatabaseMessageHandler,
        .@"remove-recent-database-name" = core.recents.removeRecentDatabaseNameMessageHandler,
        .@"list-s3-dirs" = core.databases.listS3DirsMessageHandler,
        .@"notify-database-closed" = core.main_process.notifyDatabaseClosedMessageHandler,
        .@"get-config" = core.config.getConfigMessageHandler,
        .@"set-config" = core.config.setConfigMessageHandler,
        .@"save-asset" = core.saving_assets.saveAssetMessageHandler,
        .@"save-assets" = core.saving_assets.saveAssetsMessageHandler,
        .@"open-path" = core.saving_assets.openPathMessageHandler,
        .@"get-log-details" = core.logging.getLogDetailsMessageHandler,
        .@"import-share-payload" = core.share_import.importSharePayloadMessageHandler,
        .@"mark-update-shown" = core.update_and_news.markUpdateShownMessageHandler,
        .@"mark-news-shown" = core.update_and_news.markNewsShownMessageHandler,
        .requestMediaPermission = core.mobile_requests.requestMediaPermissionMessageHandler,
        .exportFile = core.mobile_requests.exportFileMessageHandler,
        .exportFiles = core.mobile_requests.exportFilesMessageHandler,
        .exportTempFolder = core.mobile_requests.exportTempFolderMessageHandler,
        .startBackgroundImport = core.mobile_requests.startBackgroundImportMessageHandler,
        .stopBackgroundImport = core.mobile_requests.stopBackgroundImportMessageHandler,
        .secureStoreGet = core.mobile_requests.secureStoreGetMessageHandler,
        .secureStoreSet = core.mobile_requests.secureStoreSetMessageHandler,
        .secureStoreDelete = core.mobile_requests.secureStoreDeleteMessageHandler,
        .secureStoreKeys = core.mobile_requests.secureStoreKeysMessageHandler,
    },
    .tasks = .{
        .@"open-database" = core.pickers.openDatabaseHandler,
        .@"remove-database-entry" = core.databases.removeDatabaseEntryHandler,
        .@"find-database" = core.databases.findDatabaseHandler,
        .@"vault-get" = core.vault.vaultGetHandler,
        .@"vault-set" = core.vault.vaultSetHandler,
        .@"vault-delete" = core.vault.vaultDeleteHandler,
        .@"vault-list" = core.vault.vaultListHandler,
        .@"get-databases" = core.databases.getDatabasesHandler,
        .@"add-database" = core.databases.addDatabaseHandler,
        .@"update-database" = core.databases.updateDatabaseHandler,
        .@"set-database-origin" = core.databases.setDatabaseOriginHandler,
        .@"pick-folder" = core.pickers.pickFolderHandler,
        .@"pick-file" = core.pickers.pickFileHandler,
        .@"pick-files" = core.pickers.pickFilesHandler,
        .@"notify-database-opened" = core.main_process.notifyDatabaseOpenedHandler,
        .@"get-recent-databases" = core.recents.getRecentDatabasesHandler,
        .@"get-last-database" = core.recents.getLastDatabaseHandler,
        .@"remove-recent-database-name" = core.recents.removeRecentDatabaseNameHandler,
        .@"list-s3-dirs" = core.databases.listS3DirsHandler,
        .@"notify-database-closed" = core.main_process.notifyDatabaseClosedHandler,
        .@"get-config" = core.config.getConfigHandler,
        .@"set-config" = core.config.setConfigHandler,
        .@"reset-app-storage" = core.reset_app_storage.resetAppStorageHandler,
        .@"save-asset-request" = core.saving_assets.saveAssetHandler,
        .@"save-assets" = core.saving_assets.saveAssetsHandler,
        .@"open-path" = core.saving_assets.openPathHandler,
        .@"get-log-details" = core.logging.getLogDetailsHandler,
        .@"import-share-payload" = core.share_import.importSharePayloadHandler,
        .@"mark-update-shown" = core.update_and_news.markUpdateShownHandler,
        .@"mark-news-shown" = core.update_and_news.markNewsShownHandler,
        .requestMediaPermission = core.mobile_requests.requestMediaPermissionHandler,
        .exportFile = core.mobile_requests.exportFileHandler,
        .exportFiles = core.mobile_requests.exportFilesHandler,
        .exportTempFolder = core.mobile_requests.exportTempFolderHandler,
        .startBackgroundImport = core.mobile_requests.startBackgroundImportHandler,
        .secureStoreGet = core.mobile_requests.secureStoreGetHandler,
        .secureStoreSet = core.mobile_requests.secureStoreSetHandler,
        .secureStoreDelete = core.mobile_requests.secureStoreDeleteHandler,
        .secureStoreKeys = core.mobile_requests.secureStoreKeysHandler,
        .@"check-for-update" = core.update_and_news.checkForUpdateTask,
        .@"check-for-news" = core.update_and_news.checkForNewsTask,
        .@"plan-import" = core.background_planning.planImportTask,
        .@"plan-sync" = core.background_planning.planSyncTask,
        .@"plan-prefetch" = core.background_planning.planPrefetchTask,
        .@"read-config" = core.background_planning.readConfigTask,
        .@"write-config" = core.background_planning.writeConfigTask,
        .@"background-import" = .{
            .handler = core.background_work.mediaImportPassTask,
            .kind = .keep_alive,
        },
        .@"background-sync" = .{
            .handler = core.background_work.syncPassTask,
            .kind = .keep_alive,
        },
        .@"background-prefetch" = .{
            .handler = core.background_work.prefetchPassTask,
            .kind = .keep_alive,
        },
    },
    .menu = core.menu.menu,
    .actions = core.actions.actions,
    // Joy's default background.body: white in the light theme and black in the dark one.
    .backgrounds = .{
        .light = 0xffffff,
        .dark = 0x000000,
    },
    // On desktop it is more than the worker pool of most machines, so workers have tasks waiting for them while an import is busy writing
    // to the database. On mobile it is low, so an import leaves workers free for the rest of the app.
    .child_tasks_max = .{
        .desktop = 100,
        .mobile = 2,
    },
    .ui_files = &page.files,
    .ui_query = core.page_query.pageQuery,
    .on_worker_end = core.forgetWorkerThreadHashCaches,
    .on_create = core.main_state.onCreate,
    .on_destroy = core.main_state.onDestroy,
    .on_task_end = core.main_process.onTaskEnd,
    .on_task_event = core.main_process.onTaskEvent,
    .on_log = core.logging.onLog,
}));

//
// The functions the native apps' samplers call to submit system metrics, exported by name in the core's library.
//
comptime {
    core.telemetry_metrics.exportFunctions();
}

//
// The app with the task types of the node-api package (its task handlers, such as import-assets and sync-database) added to the ones
// it declares, which a worker finds every task's handler in.
//
fn withNodeApiTasks(comptime registered: ziggy.core.RegisteredApp) ziggy.core.RegisteredApp {
    var with_tasks = registered;
    const declared = registered.tasks[0..registered.tasks.len].*;
    const all = declared ++ core.node_api_task_entries;
    with_tasks.tasks = &all;
    return with_tasks;
}
