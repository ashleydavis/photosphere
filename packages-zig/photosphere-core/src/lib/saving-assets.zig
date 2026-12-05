//
// The messages that save assets to the user's disk and open a folder: save-asset, save-assets and open-path.
//
// Each is a task type, because they show dialogs, wait for the tasks that write the files, and start the operating system's opener.
//
// What Ziggy's tasks force:
//  - save-assets needs to wait for the tasks that do the writing, so they are children of the task answering the page's request,
//    which take its source, and are cancelled with the request and not with the database. (save-asset does not wait, and queues
//    its task under the database path, so that opening another database cancels it.)
//  - save-asset takes one object, {assetId, assetType, filename, databasePath, destPath}, because a Ziggy request carries one
//    payload. Only the main process's MCP tool calls it (the page calls save-assets).
//

const std = @import("std");
const builtin = @import("builtin");
const ziggy = @import("ziggy");
const utils = @import("utils-zig");
const node_utils = @import("node-utils-zig");
const pickers = @import("pickers.zig");

//
// The type of the task event a save-asset-request task sends the main thread to queue the save-asset task that writes the asset.
// Its data is the save-asset task's input.
//
pub const QUEUE_SAVE_ASSET_EVENT_TYPE = "queue-save-asset";

const TaskContext = ziggy.task_runner.TaskContext;
const TaskServices = ziggy.task_runner.TaskServices;
const HandlerServices = ziggy.core.HandlerServices;
const Timers = ziggy.timers.Timers;
const json = ziggy.json;
const logExceptions = @import("log-exceptions.zig").logExceptions;

//
// What a save-assets task of the page asks for: the assets to save, which one shows a Save As dialog and several show a folder
// dialog, and the database they live in.
//
const ISaveAssetsRequest = struct {
    // The assets to write (ISaveAssetItem).
    items: []const std.json.Value,
    // The database the assets live in.
    databasePath: []const u8,
};

//
// The one asset of a save-assets request that has only one.
//
const ISaveAssetItem = struct {
    // The id of the asset.
    assetId: []const u8,
    // The asset type to fetch (such as "asset").
    assetType: []const u8,
    // The original file name to save as.
    filename: []const u8,
};

//
// What the page is told when it asked for assets to be saved (ISaveAssetsResult).
//
pub const ISaveAssetsReply = struct {
    // "saved", "cancelled" or "failed".
    outcome: []const u8,
    // How many assets were written.
    savedCount: usize,
    // How many could not be written.
    failedCount: usize,
    // The folder the assets were written to, when they were saved.
    savedFolder: ?[]const u8 = null,
    // Why they were not saved, when they failed.
    errorMessage: ?[]const u8 = null,
};

//
// The result a save-assets-batch task gives.
//
const IBatchOutputs = struct {
    // The files that were written.
    succeededFiles: []const []const u8,
    // The files that could not be written.
    failedFiles: []const []const u8,
};

//
// Queues a task as a child of the one answering the request and waits for it to end.
//
fn runChildTask(services: TaskServices, io: std.Io, allocator: std.mem.Allocator, timers: Timers, task_type: []const u8, data: anytype) !ziggy.types.Completion {
    return try services.runChild(io, allocator, timers, task_type, data, null);
}

//
// save-asset: the payload is {assetId, assetType, filename, databasePath, destPath}. When destPath is given (by the MCP save_media_file
// tool, which already has a path from the model) the save dialog is skipped and the asset is written straight to that path. When it is
// not, the user picks a path in a Save As dialog, and nothing is written when they cancel. The write is queued and not waited for.
//
// The five values are read from the payload, because a Ziggy request carries one payload.
//
fn saveAsset(services: TaskServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, context: TaskContext, data: std.json.Value) anyerror!?[]const u8 {

    const asset_id = json.getString(data, "assetId") orelse {
        return utils.errors.throwError("The asset to save needs its id.", .{});
    };
    const asset_type = json.getString(data, "assetType") orelse {
        return utils.errors.throwError("The asset to save needs its type.", .{});
    };
    const database_path = json.getString(data, "databasePath") orelse {
        return utils.errors.throwError("The asset to save needs the path of its database.", .{});
    };
    const given_dest_path: ?[]const u8 = if (json.getString(data, "destPath")) |dest_path| (if (dest_path.len > 0) dest_path else null) else null;
    var picked_dest_path: ?[]const u8 = null;
    const actual_dest_path: []const u8 = given_dest_path orelse blk: {
        // The file name is only the suggestion in the save dialog, so it is needed only when there is no destination.
        const filename = json.getString(data, "filename") orelse {
            return utils.errors.throwError("The asset to save needs a file name to suggest in the save dialog.", .{});
        };
        const picked = (try pickers.showSaveDialog(services, io, allocator, timers, context.state_path, filename)) orelse {
            return try allocator.dupe(u8, "null");
        };
        picked_dest_path = picked;
        break :blk picked;
    };
    defer if (picked_dest_path) |path| allocator.free(path);
    // The write is a task of its own under the database's source, which the main thread queues (see main-process.zig).
    try services.sendEvent(io, allocator, .{
        .type = QUEUE_SAVE_ASSET_EVENT_TYPE,
        .data = .{
            .assetId = asset_id,
            .assetType = asset_type,
            .destPath = actual_dest_path,
            .databasePath = database_path,
        },
    });
    return try allocator.dupe(u8, "null");
}

//
// save-assets: the payload is {items, databasePath}. Shows the destination dialog (Save As for one asset, a folder dialog for several),
// writes the assets, and replies with what happened, so a download costs one round trip rather than picking a destination and then
// queueing the write separately.
//
// The tasks that write the files are children of this one, and so take its source and are cancelled with the request and not with
// the database. This handler has to wait for them.
//
fn saveAssets(services: TaskServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, context: TaskContext, data: std.json.Value) anyerror!?[]const u8 {

    const arena = allocator;
    var request_parsed = try std.json.parseFromValue(ISaveAssetsRequest, arena, data, .{
        .ignore_unknown_fields = true,
    });
    defer request_parsed.deinit();
    const request = request_parsed.value;
    if (request.items.len == 1) {
        var item_parsed = try std.json.parseFromValue(ISaveAssetItem, arena, request.items[0], .{
            .ignore_unknown_fields = true,
        });
        defer item_parsed.deinit();
        const item = item_parsed.value;
        const dest_path = (try pickers.pickFile(services, io, allocator, timers, context.state_path, item.filename)) orelse {
            return try json.stringify(arena, ISaveAssetsReply{
                .outcome = "cancelled",
                .savedCount = 0,
                .failedCount = 0,
            });
        };
        defer allocator.free(dest_path);
        const completion = try runChildTask(services, io, arena, timers, "save-asset", .{
            .assetId = item.assetId,
            .assetType = item.assetType,
            .destPath = dest_path,
            .databasePath = request.databasePath,
        });
        defer {
            if (completion.result_json) |text| {
                allocator.free(text);
            }
            if (completion.error_message) |text| {
                allocator.free(text);
            }
        }
        if (completion.status != .succeeded) {
            return try json.stringify(arena, ISaveAssetsReply{
                .outcome = "failed",
                .savedCount = 0,
                .failedCount = 1,
                .errorMessage = completion.error_message,
            });
        }
        return try json.stringify(arena, ISaveAssetsReply{
            .outcome = "saved",
            .savedCount = 1,
            .failedCount = 0,
            .savedFolder = node_utils.path.dirname(dest_path),
        });
    }

    const folder_path = (try pickers.pickFolder(services, io, allocator, timers, context.state_path, "Choose folder to save assets", "lastDownloadFolder")) orelse {
        return try json.stringify(arena, ISaveAssetsReply{
            .outcome = "cancelled",
            .savedCount = 0,
            .failedCount = 0,
        });
    };
    defer allocator.free(folder_path);
    const completion = try runChildTask(services, io, arena, timers, "save-assets-batch", .{
        .assets = request.items,
        .folderPath = folder_path,
        .databasePath = request.databasePath,
    });
    defer {
        if (completion.result_json) |text| {
            allocator.free(text);
        }
        if (completion.error_message) |text| {
            allocator.free(text);
        }
    }
    if (completion.status != .succeeded) {
        return try json.stringify(arena, ISaveAssetsReply{
            .outcome = "failed",
            .savedCount = 0,
            .failedCount = request.items.len,
            .errorMessage = completion.error_message,
        });
    }
    var outputs_parsed = try std.json.parseFromSlice(IBatchOutputs, arena, completion.result_json orelse "null", .{
        .ignore_unknown_fields = true,
    });
    defer outputs_parsed.deinit();
    const outputs = outputs_parsed.value;
    return try json.stringify(arena, ISaveAssetsReply{
        .outcome = "saved",
        .savedCount = outputs.succeededFiles.len,
        .failedCount = outputs.failedFiles.len,
        .savedFolder = folder_path,
    });
}

//
// open-path: the payload is the path of a folder. Opens it in the operating system's file manager.
// A file manager that cannot be started is an error.
//
fn openPath(services: TaskServices, _: Timers, io: std.Io, allocator: std.mem.Allocator, context: TaskContext, data: std.json.Value) anyerror!?[]const u8 {
    _ = context;
    _ = services;

    if (data != .string) {
        return utils.errors.throwError("The folder to open needs a path.", .{});
    }
    const opener: []const u8 = switch (builtin.os.tag) {
        .macos => "open",
        .windows => "explorer.exe",
        else => "xdg-open",
    };
    const argv = [_][]const u8{ opener, data.string };
    var child = std.process.spawn(io, .{
        .argv = &argv,
        .environ_map = node_utils.process_env.getEnvironMap(),
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch |err| {
        return utils.errors.throwError("The folder \"{s}\" could not be opened, because {s} could not be started: {s}", .{ data.string, opener, @errorName(err) });
    };
    // The opener starts the file manager and ends, and its exit code says nothing the user can act on (Explorer exits with 1 after
    // it has opened a folder), so it is waited for only so that it does not stay behind as a zombie.
    _ = try child.wait(io);
    return try allocator.dupe(u8, "null");
}

//
// The save-asset message's handler: saveAsset, with its errors logged.
//
pub const saveAssetHandler = logExceptions(saveAsset, "Error saving asset");

//
// The save-assets message's handler: saveAssets, with its errors logged.
//
pub const saveAssetsHandler = logExceptions(saveAssets, "Error saving assets");

//
// The open-path message's handler: openPath, with its errors logged.
//
pub const openPathHandler = logExceptions(openPath, "Error opening path");

//
// The data of save-asset.
//
pub const SaveAssetRequest = struct {
    // The id of the asset.
    assetId: []const u8,
    // The asset type to fetch (such as "asset").
    assetType: []const u8,
    // The database the asset lives in.
    databasePath: []const u8,
    // The file name to suggest in the save dialog, needed only when there is no destPath.
    filename: ?[]const u8 = null,
    // The path to write to without a dialog, or null to ask the user.
    destPath: ?[]const u8 = null,
};

//
// save-asset: answered by the save-asset-request task. The response is null.
//
pub fn saveAssetMessageHandler(services: HandlerServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, message: ziggy.core.Message, reply: ?ziggy.core.ReplyTarget) anyerror!ziggy.core.HandlerOutcome {
    _ = services;
    _ = timers;
    _ = io;
    _ = reply;
    const parsed = try ziggy.core.parsePayload(SaveAssetRequest, allocator, message.data);
    defer parsed.deinit();
    const request = switch (parsed) {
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
                .task_type = "save-asset-request",
                .data = try std.json.Stringify.valueAlloc(allocator, request, .{ .emit_null_optional_fields = false }),
            },
        },
    };
}

//
// The data of save-assets.
//
pub const SaveAssetsRequest = struct {
    // The assets to write (ISaveAssetItem).
    items: []const std.json.Value,
    // The database the assets live in.
    databasePath: []const u8,
};

//
// save-assets: answered by the save-assets task. The response is what happened to the assets.
//
pub fn saveAssetsMessageHandler(services: HandlerServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, message: ziggy.core.Message, reply: ?ziggy.core.ReplyTarget) anyerror!ziggy.core.HandlerOutcome {
    _ = services;
    _ = timers;
    _ = io;
    _ = reply;
    const parsed = try ziggy.core.parsePayload(SaveAssetsRequest, allocator, message.data);
    defer parsed.deinit();
    const request = switch (parsed) {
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
                .task_type = "save-assets",
                .data = try std.json.Stringify.valueAlloc(allocator, request, .{ .emit_null_optional_fields = false }),
            },
        },
    };
}

//
// open-path: the data is the path of a folder, answered by the open-path task. The response is null.
//
pub fn openPathMessageHandler(services: HandlerServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, message: ziggy.core.Message, reply: ?ziggy.core.ReplyTarget) anyerror!ziggy.core.HandlerOutcome {
    _ = services;
    _ = timers;
    _ = io;
    _ = reply;
    const parsed = try ziggy.core.parsePayload([]const u8, allocator, message.data);
    defer parsed.deinit();
    const path = switch (parsed) {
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
                .task_type = "open-path",
                .data = try std.json.Stringify.valueAlloc(allocator, path, .{ .emit_null_optional_fields = false }),
            },
        },
    };
}
