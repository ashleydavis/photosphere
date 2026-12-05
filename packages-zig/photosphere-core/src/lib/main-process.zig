//
// What the main process does about databases being opened and closed, about syncing and about
// the tasks the worker pool reports on: the `notify-database-opened`, `notify-database-closed` and `notify-database-edited` messages,
// the `main-command` message, and the functions that hear every task end and every task event from the worker pool.
//
// The state these use is in main-state.zig, and only the main thread uses it. A task never reaches it: it gets what it needs in its
// data, and sends back what the main thread should know as its result or as events, which the functions here apply when the task ends
// or sends them.
//

const std = @import("std");
const ziggy = @import("ziggy");
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const node_api = @import("node-api-zig");
const api_zig = @import("api-zig");
const databases = @import("databases.zig");
const events = @import("events.zig");
const main_state = @import("main-state.zig");
const background_work = @import("background-work.zig");
const saving_assets = @import("saving-assets.zig");
const logExceptions = @import("log-exceptions.zig").logExceptions;
const logging = @import("logging.zig");

const TaskContext = ziggy.task_runner.TaskContext;
const TaskServices = ziggy.task_runner.TaskServices;
const HandlerServices = ziggy.core.HandlerServices;
const Timers = ziggy.timers.Timers;
const json = ziggy.json;
const databases_config = node_api.databases_config;
const MainState = main_state.MainState;

//
// The source tag every automatic import task is queued under, so it can be cancelled as a group when the setting is switched off or
// the app quits.
//
const AUTO_IMPORT_TASK_SOURCE = api_zig.auto_import.AUTO_IMPORT_TASK_SOURCE;

//
// notify-database-opened: the payload is the path of the database the page opened. Records the database in the databases list (adding
// an entry for it when it has none, and refreshing its origin when that changed), moves it to the front of the recently opened ones and
// remembers it as the one to reopen at the next start. The main thread resets syncing for it when the task ends (see handleTaskEnd).
//
// Ziggy's menu is written once and the page decides what each item does, so there is no menu to rebuild when a database is opened.
//
fn notifyDatabaseOpened(services: TaskServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, context: TaskContext, data: std.json.Value) anyerror!?[]const u8 {
    const log = services.log;
    _ = timers;
    const arena = allocator;
    if (data != .string) {
        return utils.errors.throwError("The database that was opened needs a path.", .{});
    }
    const database_path = data.string;
    const all_databases = try databases_config.getDatabases(arena, io);
    var all_databases_config: databases_config.IDatabasesConfig = .{
        .databases = all_databases,
    };
    defer databases_config.deinitDatabasesConfig(arena, &all_databases_config);
    var requester_storage: ziggy.task_runner.TaskNativeCaller = undefined;
    const base_dir = try node_api.database_base_dir.databaseBaseDir(arena, context.data_dir);
    defer arena.free(base_dir);

    var opened = try databases.openDatabaseStorage(arena, io, base_dir, all_databases, database_path, services.nativeCaller(&requester_storage));
    defer opened.deinit(arena);
    const database_config = try api_zig.database_config.loadDatabaseConfig(arena, io, log, opened.rawStorage);
    defer {
        if (database_config) |parsed| {
            parsed.deinit();
        }
    }
    const origin: ?[]const u8 = if (database_config) |config| json.getString(config.value, "origin") else null;
    if (opened.entry) |existing| {
        if (!optionalStringsEqual(existing.origin, origin)) {
            var updated_entry = existing;
            updated_entry.origin = origin;
            try databases_config.updateDatabaseEntry(arena, io, context.state_path, existing.name, updated_entry);
        }
        try databases_config.markDatabaseOpened(arena, io, context.state_path, existing.name);
    }
    else {
        const new_entry: databases_config.IDatabaseEntry = .{
            .name = node_utils.path.basename(database_path),
            .description = "",
            .path = database_path,
            .origin = origin,
        };
        try databases_config.addDatabaseEntry(arena, io, new_entry);
        try databases_config.markDatabaseOpened(arena, io, context.state_path, new_entry.name);
    }

    // Recorded beside the recents update above, because it is the same fact written twice: this is the database the user is in, so it
    // is the one to reopen next time the app starts.
    try databases_config.setLastDatabase(arena, io, context.state_path, database_path);
    const event_message = try std.fmt.allocPrint(arena, "Database opened: {s}", .{node_utils.path.basename(database_path)});
    defer arena.free(event_message);
    log.event(event_message);
    return try arena.dupe(u8, "null");
}

//
// The notify-database-opened message's handler: notifyDatabaseOpened, with its errors logged.
//
pub const notifyDatabaseOpenedHandler = logExceptions(notifyDatabaseOpened, "Error notifying database opened");

//
// notify-database-closed: no payload. Forgets the database to reopen, so a database the user closed is not reopened for them at the
// next start. The main thread records that none is open when the task ends (see handleTaskEnd).
//
// There is no menu to rebuild, see notifyDatabaseOpenedHandler.
//
fn notifyDatabaseClosed(services: TaskServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, context: TaskContext, data: std.json.Value) anyerror!?[]const u8 {
    _ = services;
    _ = timers;
    _ = data;
    try databases_config.setLastDatabase(allocator, io, context.state_path, null);
    return try allocator.dupe(u8, "null");
}

//
// The notify-database-closed message's handler: notifyDatabaseClosed, with its errors logged.
//
pub const notifyDatabaseClosedHandler = logExceptions(notifyDatabaseClosed, "Error notifying database closed");

//
// The data of notify-database-closed and notify-database-edited, which have none.
//
pub const NoRequest = struct {};

//
// notify-database-opened: the data is the path of the database the page opened, which the notify-database-opened task is given. The
// response is null.
//
pub fn notifyDatabaseOpenedMessageHandler(services: HandlerServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, message: ziggy.core.Message, reply: ?ziggy.core.ReplyTarget) anyerror!ziggy.core.HandlerOutcome {
    _ = services;
    _ = timers;
    _ = io;
    _ = reply;
    const parsed = try ziggy.core.parsePayload([]const u8, allocator, message.data);
    defer parsed.deinit();
    const payload = switch (parsed) {
        .parsed => |parsedPayload| parsedPayload.value,
        .invalid => |text| {
            defer allocator.free(text);
            return .{
                .invalid_data = try allocator.dupe(u8, text),
            };
        },
    };
    return .{
        .result = .{
            .task = .{
                .task_type = "notify-database-opened",
                .data = try std.json.Stringify.valueAlloc(allocator, payload, .{ .emit_null_optional_fields = false }),
            },
        },
    };
}

//
// notify-database-closed: the response is the notify-database-closed task's, null.
//
pub fn notifyDatabaseClosedMessageHandler(services: HandlerServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, message: ziggy.core.Message, reply: ?ziggy.core.ReplyTarget) anyerror!ziggy.core.HandlerOutcome {
    _ = services;
    _ = timers;
    _ = io;
    _ = reply;
    const parsed = try ziggy.core.parsePayload(NoRequest, allocator, message.data);
    defer parsed.deinit();
    const payload = switch (parsed) {
        .parsed => |parsedPayload| parsedPayload.value,
        .invalid => |text| {
            defer allocator.free(text);
            return .{
                .invalid_data = try allocator.dupe(u8, text),
            };
        },
    };
    return .{
        .result = .{
            .task = .{
                .task_type = "notify-database-closed",
                .data = try std.json.Stringify.valueAlloc(allocator, payload, .{ .emit_null_optional_fields = false }),
            },
        },
    };
}

//
// notify-database-edited: no payload and no reply. Schedules a debounced sync.
//
pub fn notifyDatabaseEditedHandler(services: HandlerServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, message: ziggy.core.Message, reply: ?ziggy.core.ReplyTarget) anyerror!ziggy.core.HandlerOutcome {
    const log = services.log;
    _ = reply;
    const parsed = try ziggy.core.parsePayload(NoRequest, allocator, message.data);
    defer parsed.deinit();
    const payload = switch (parsed) {
        .parsed => |parsedPayload| parsedPayload.value,
        .invalid => |text| {
            defer allocator.free(text);
            return .{
                .invalid_data = try allocator.dupe(u8, text),
            };
        },
    };
    _ = payload;
    try main_state.current().scheduleSync(timers, io, log);
    return .{
        .result = .none,
    };
}

//
// The data of main-command: the command's name, or an object with the name in `command` and its arguments beside it. The page
// sends both, so the data is taken as it comes.
//
pub const MainCommandRequest = std.json.Value;

//
// main-command: the payload is the name of a command, or an object with the name in `command` and the command's arguments beside it.
// A generic message that lets the page trigger named actions in the main process. The commands are:
//
//  - toggle-devtools: opens the developer tools, or closes them when they are open, which the native app does as it does for the
//    menu item. A native app with no menu actions ignores it.
//  - page-loaded: says the page has loaded and is listening for events, which starts the checks for an update and for news. Only the
//    first one does anything.
//  - set-sync-allowed: records whether the page's decision permits syncing automatically (`allowed`), and schedules a sync at once
//    when it does, to catch up one that was waiting.
//  - cancel-tasks: cancels the tasks of a source (`source`).
//  - set-telemetry-enabled: turns telemetry on or off as `enabled` says.
//
// A payload with no command name is an unknown command called "undefined".
//
pub fn mainCommandHandler(services: HandlerServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, message: ziggy.core.Message, reply: ?ziggy.core.ReplyTarget) anyerror!ziggy.core.HandlerOutcome {
    const log = services.log;
    _ = reply;
    const parsed = try ziggy.core.parsePayload(MainCommandRequest, allocator, message.data);
    defer parsed.deinit();
    const payload = switch (parsed) {
        .parsed => |parsedPayload| parsedPayload.value,
        .invalid => |text| {
            defer allocator.free(text);
            return .{
                .invalid_data = try allocator.dupe(u8, text),
            };
        },
    };
    const command: []const u8 = switch (payload) {
        .string => |text| text,
        else => json.getString(payload, "command") orelse "undefined",
    };
    if (std.mem.eql(u8, command, "toggle-devtools")) {
        services.menuAction(io, allocator, "toggle-devtools");
    }
    else if (std.mem.eql(u8, command, "page-loaded")) {
        try main_state.current().pageLoaded(services, io, main_state.stateAllocator());
    }
    else if (std.mem.eql(u8, command, "set-sync-allowed")) {
        const state = main_state.current();
        const allowed = payload == .object and payload.object.get("allowed") != null and payload.object.get("allowed").? == .bool and payload.object.get("allowed").?.bool;
        state.sync_allowed = allowed;
        // The smoke tests wait for this line, so its wording must not change.
        const gate_message = try std.fmt.allocPrint(allocator, "Sync gate set to {s}", .{if (allowed) "true" else "false"});
        defer allocator.free(gate_message);
        log.info(gate_message);
        // Catch up a pending sync as soon as syncing is allowed.
        if (allowed) {
            try state.scheduleSync(timers, io, log);
        }
    }
    else if (std.mem.eql(u8, command, "set-telemetry-enabled")) {
        const enabled = payload == .object and payload.object.get("enabled") != null and payload.object.get("enabled").? == .bool and payload.object.get("enabled").?.bool;
        logging.setTelemetryEnabled(io, enabled);
        const telemetry_message = try std.fmt.allocPrint(allocator, "Telemetry set to {s}", .{if (enabled) "true" else "false"});
        defer allocator.free(telemetry_message);
        log.info(telemetry_message);
    }
    else if (std.mem.eql(u8, command, "cancel-tasks")) {
        // The page's cancel. Cancelling in the worker pool drops the source's queued tasks, tells the workers running its tasks, and
        // tells the task queues of the source, which stop awaiting them, as the Electron app's worker pool did.
        const source = json.getString(payload, "source") orelse {
            return utils.errors.throwError("main-command cancel-tasks needs the source of the tasks to cancel.", .{});
        };
        services.cancelTasks(io, allocator, source);
    }
    else {
        utils.console.errorFormat("Unknown main-command: {s}", .{command});
    }
    return .{
        .result = .none,
    };
}

//
// Whether two optional strings are both absent or both the same text (the `!==` between two string-or-undefined values).
//
fn optionalStringsEqual(left: ?[]const u8, right: ?[]const u8) bool {
    if (left == null or right == null) {
        return left == null and right == null;
    }
    return std.mem.eql(u8, left.?, right.?);
}

//
// The inputs of a replicate-database task that the main process needs when it ends (IReplicateDatabaseData).
//
const IReplicateInputs = struct {
    // The path the database was replicated to.
    destPath: []const u8,
    // The path it was replicated from.
    sourcePath: ?[]const u8 = null,
    // The vault secret name of the destination's encryption key.
    destEncryptionKey: ?[]const u8 = null,
    // The vault secret name of the destination's S3 credentials.
    destS3Key: ?[]const u8 = null,
};

//
// The inputs of a sync-database task that the main process needs when it ends (ISyncDatabaseData).
//
const ISyncInputs = struct {
    // The path of the database that was synced.
    databasePath: ?[]const u8 = null,
};

//
// Registers the destination of a successful replicate-database task in the databases list (so it shows up on the Manage Databases
// page) and notifies the user.
//
fn handleReplicateSucceeded(services: HandlerServices, io: std.Io, arena: std.mem.Allocator, inputs: IReplicateInputs) !void {
    const log = services.log;
    const existing_databases = try databases_config.getDatabases(arena, io);
    defer databases_config.deinitDatabasesConfig(arena, &.{ .databases = existing_databases });
    var already_registered = false;
    for (existing_databases) |entry| {
        if (std.mem.eql(u8, entry.path, inputs.destPath)) {
            already_registered = true;
            break;
        }
    }
    if (!already_registered) {
        try databases_config.addDatabaseEntry(arena, io, .{
            .name = node_utils.path.basename(inputs.destPath),
            .description = "",
            .path = inputs.destPath,
            .origin = inputs.sourcePath,
            .encryptionKey = inputs.destEncryptionKey,
            .s3Key = inputs.destS3Key,
        });

        // Tell the page the set of configured databases changed so the Manage Databases list refreshes without a manual refresh.
        try events.sendDatabasesChanged(services, io, arena);
    }
    const message = try std.fmt.allocPrint(arena, "Replication completed for \"{s}\"", .{node_utils.path.basename(inputs.destPath)});
    defer arena.free(message);
    log.event(message);
    try events.sendShowNotification(services, io, arena, .{
        .message = message,
        .color = "success",
    });
}

//
// Drops local originals the origin already holds, after the default database has synced. Only the default database is considered: it is
// the one automatic import fills, and the only one the app decides retention for on the user's behalf.
//
fn enqueueEvictOriginals(state: *MainState, services: HandlerServices, io: std.Io, arena: std.mem.Allocator, database_path: []const u8) !void {
    if (state.auto_import_database_path == null or !std.mem.eql(u8, state.auto_import_database_path.?, database_path)) {
        return;
    }
    const session_id = try state.uuid_generator.uuidGenerator().generate(arena, io);
    defer arena.free(session_id);
    const evict_data = try json.stringify(arena, .{
        .databasePath = database_path,
        .sessionId = session_id,
    });
    defer arena.free(evict_data);
    const task_id = try state.uuid_generator.uuidGenerator().generate(arena, io);
    defer arena.free(task_id);
    try services.addTask(io, arena, task_id, "evict-originals", AUTO_IMPORT_TASK_SOURCE, evict_data, .background);
}

//
// Told when any task ends, on the main thread. Records what the database notifications, the background passes and the check of
// automatic import found, resets syncing when a sync ends, starts the eviction of originals after a sync that succeeded, tells the user
// when an import or a replication fails, registers the destination of a replication that worked, and notices when automatic import
// stops. The page is told of every task's end by the core.
//
pub fn onTaskEnd(services: HandlerServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, end: ziggy.types.TaskEnd) void {
    const log = services.log;
    handleTaskEnd(services, timers, io, allocator, end) catch |err| {
        log.exception("Error handling the end of a task", err);
    };
}

//
// The text of a task's error, or "Unknown error" when it has none or it is empty (`result.errorMessage || 'Unknown error'`).
//
fn errorMessageOrUnknown(error_message: ?[]const u8) []const u8 {
    const message = error_message orelse {
        return "Unknown error";
    };
    if (message.len == 0) {
        return "Unknown error";
    }
    return message;
}

//
// What the main process does when a task ends.
//
fn handleTaskEnd(services: HandlerServices, timers: Timers, io: std.Io, arena: std.mem.Allocator, end: ziggy.types.TaskEnd) !void {
    const log = services.log;
    const allocator = main_state.stateAllocator();
    const state = main_state.current();
    if (background_work.Pass.fromTaskType(end.task_type)) |pass| {
        var result_parsed: ?std.json.Parsed(background_work.IPassTaskResult) = null;
        defer if (result_parsed) |parsed| parsed.deinit();
        var result: ?background_work.IPassTaskResult = null;
        if (end.status == .succeeded) {
            if (end.result_json) |text| {
                result_parsed = try std.json.parseFromSlice(background_work.IPassTaskResult, arena, text, .{
                    .ignore_unknown_fields = true,
                });
                result = result_parsed.?.value;
            }
        }
        else if (end.status == .failed) {
            const failure_message = try std.fmt.allocPrint(arena, "The background {s} pass failed: {s}", .{ pass.label(), errorMessageOrUnknown(end.error_message) });
            defer arena.free(failure_message);
            log.err(failure_message);
        }
        state.backgroundPassEnded(services, timers, io, allocator, pass, result);

        // Records the database the import pass writes to, and forgets it when the pass finished because automatic import was
        // switched off, so a sync of that database can drop the originals it pushed (see enqueueEvictOriginals).
        if (pass == .import) {
            if (result) |import_result| {
                if (import_result.finished) {
                    if (state.auto_import_database_path != null) {
                        main_state.freeOwned(allocator, &state.auto_import_database_path);
                    }
                }
                else if (import_result.databasePath.len > 0) {
                    try main_state.setOwned(allocator, &state.auto_import_database_path, import_result.databasePath);
                }
            }
        }
    }
    if (std.mem.eql(u8, end.task_type, "notify-database-opened") and end.status == .succeeded) {
        var database_path_parsed = try std.json.parseFromSlice([]const u8, arena, end.input_json, .{});
        defer database_path_parsed.deinit();
        const database_path = database_path_parsed.value;
        state.is_database_open = true;
        state.resetSyncState(services, timers, io, allocator, database_path);
        try main_state.setOwned(allocator, &state.current_database_path, database_path);
    }
    if (std.mem.eql(u8, end.task_type, "notify-database-closed") and end.status == .succeeded) {
        state.is_database_open = false;
        state.resetSyncState(services, timers, io, allocator, null);
        main_state.freeOwned(allocator, &state.current_database_path);
    }
    if (std.mem.eql(u8, end.task_type, "startBackgroundImport") and end.status == .succeeded) {
        state.startBackgroundWork(services, timers, io, allocator);
        log.info("Started the background automatic import.");
    }
    if (std.mem.eql(u8, end.task_type, "sync-database")) {
        state.syncStopped();
        if (end.status != .succeeded) {
            try events.sendSyncCompleted(services, io, arena);
        }
        else {
            // Only what the origin now holds may be dropped, so eviction waits for a sync that actually succeeded rather than being
            // scheduled alongside it.
            var sync_inputs_parsed = try std.json.parseFromSlice(ISyncInputs, arena, end.input_json, .{
                .ignore_unknown_fields = true,
            });
            defer sync_inputs_parsed.deinit();
            const sync_inputs = sync_inputs_parsed.value;
            // (`syncInputs?.databasePath` is false for an empty path as well as for none.)
            if (sync_inputs.databasePath) |database_path| {
                if (database_path.len > 0) {
                    try enqueueEvictOriginals(state, services, io, arena, database_path);
                }
            }
        }
    }
    if (std.mem.eql(u8, end.task_type, "import-assets")) {
        if (end.status == .succeeded) {
            log.event("Import task completed");
        }
        else {
            const failure_message = try std.fmt.allocPrint(arena, "Import failed: {s}", .{errorMessageOrUnknown(end.error_message)});
            defer arena.free(failure_message);
            try events.sendShowNotification(services, io, arena, .{
                .message = failure_message,
                .color = "danger",
                .duration = 8000,
            });
        }
    }
    if (std.mem.eql(u8, end.task_type, "replicate-database")) {
        if (end.status == .succeeded) {
            var inputs_parsed = try std.json.parseFromSlice(IReplicateInputs, arena, end.input_json, .{
                .ignore_unknown_fields = true,
            });
            defer inputs_parsed.deinit();
            const inputs = inputs_parsed.value;
            handleReplicateSucceeded(services, io, arena, inputs) catch |err| {
                log.exception("Error finalising replicate-database", err);
            };
        }
        else {
            const failure_message = try std.fmt.allocPrint(arena, "Replication failed: {s}", .{errorMessageOrUnknown(end.error_message)});
            defer arena.free(failure_message);
            try events.sendShowNotification(services, io, arena, .{
                .message = failure_message,
                .color = "danger",
                .duration = 8000,
            });
        }
    }
    if (std.mem.eql(u8, end.task_type, "add-paths") and end.status == .succeeded) {
        log.info("Import task completed");
    }
}

//
// Told when any task sends an event, on the main thread. Sends the page the events a task sends it (events.APP_EVENT_TYPE), queues the
// save-asset task a save-asset-request task requests, and tells the page when a sync starts and when it completes. The page is told of every task event by the core.
//
pub fn onTaskEvent(services: HandlerServices, _: Timers, io: std.Io, allocator: std.mem.Allocator, sent: ziggy.types.TaskSentEvent) void {
    const log = services.log;
    handleTaskEvent(services, io, allocator, sent) catch |err| {
        log.exception("Error handling a task event", err);
    };
}

fn handleTaskEvent(services: HandlerServices, io: std.Io, arena: std.mem.Allocator, sent: ziggy.types.TaskSentEvent) !void {
    const log = services.log;
    var event_parsed = try std.json.parseFromSlice(std.json.Value, arena, sent.event_json, .{});
    defer event_parsed.deinit();
    const event = event_parsed.value;
    const event_type = json.getString(event, "type") orelse {
        return;
    };
    if (std.mem.eql(u8, event_type, events.APP_EVENT_TYPE)) {
        const page_event = event.object.get("event") orelse {
            return utils.errors.throwError("A task's event for the page has no event.", .{});
        };
        const page_event_json = try std.json.Stringify.valueAlloc(arena, page_event, .{ .emit_null_optional_fields = false });
        defer arena.free(page_event_json);
        try services.sendEvent(io, arena, page_event_json);
    }
    else if (std.mem.eql(u8, event_type, saving_assets.QUEUE_SAVE_ASSET_EVENT_TYPE)) {
        const save_data = event.object.get("data") orelse {
            return utils.errors.throwError("A request to save an asset has no data.", .{});
        };
        const database_path = json.getString(save_data, "databasePath") orelse {
            return utils.errors.throwError("A request to save an asset has no database.", .{});
        };
        const state = main_state.current();
        const task_id = try state.uuid_generator.uuidGenerator().generate(arena, io);
        defer arena.free(task_id);
        const save_asset_json = try std.json.Stringify.valueAlloc(arena, save_data, .{ .emit_null_optional_fields = false });
        defer arena.free(save_asset_json);
        try services.addTask(io, arena, task_id, "save-asset", database_path, save_asset_json, .background);
    }
    else if (std.mem.eql(u8, event_type, "sync-started")) {
        log.event("Sync started");
        try events.sendSyncStarted(services, io, arena);
    }
    else if (std.mem.eql(u8, event_type, "sync-completed")) {
        // The suffix says whether the sync moved anything, which is the only way to tell a sync that ran and found both sides
        // identical from one that pushed changes. "Sync completed" stays the start of the line, so a wait on that text alone still
        // matches.
        const synced_field = if (event == .object) event.object.get("synced") else null;
        const moved_changes = synced_field != null and synced_field.? == .bool and synced_field.?.bool;
        if (moved_changes) {
            log.event("Sync completed: changes synced");
        }
        else {
            log.event("Sync completed: nothing to sync");
        }
        try events.sendSyncCompleted(services, io, arena);
    }
}
