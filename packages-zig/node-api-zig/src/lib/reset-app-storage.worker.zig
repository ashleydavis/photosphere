//
// Reset-app-storage worker handler.
//
// Empties the two directories the app keeps its own files in: the config directory (the databases
// list, the desktop settings, the automatic-import and sync settings, the news state) and the cache
// directory (the hash caches and the import records). The directories themselves are left in place,
// so the app writes into them again exactly as it did on a fresh install.
//
// This is what "reset device" deletes. On desktop those two are the config and cache directories
// under the user's home, which hold only the app's own files, so a database at a path the user chose
// is left exactly where it is.
//
// On a mobile every database the app created sits in the app's data directory, which only the app's
// shell knows. On Android that is the home directory, which getCacheDir() answers there, but on iOS
// it is the app's Application Support directory, which neither getConfigDir() nor getCacheDir()
// answers. So the Photosphere App's core runs resetAppStorage itself on a mobile, naming its data
// directory as the third directory to empty, and that is what takes the databases off the device.
//
// The handler takes no input naming a path, deliberately. A task that accepted "delete this
// directory" would be one bad caller away from deleting somebody's photo library, and nothing in the
// type system would catch it. The only paths it can ever reach are the two it reads for itself, and
// the data directory a mobile's core passes in from its own configuration.
//
// Runs on every platform via the shared task queue: the app's core and the CLI register it through
// task-handlers.zig. On a mobile the deletes go straight to the filesystem, so the directories named
// here are the only boundary.
//

const std = @import("std");
const ziggy = @import("ziggy");
const Timers = @import("ziggy").timers.Timers;
const node_utils = @import("node-utils-zig");
const getConfigDir = node_utils.fs.getConfigDir;
const getCacheDir = node_utils.fs.getCacheDir;
const pathExists = node_utils.fs.pathExists;
const remove = node_utils.fs.remove;
const readdir = node_utils.node_fs.readdir;

//
// Result of the reset-app-storage task.
//
pub const IResetAppStorageResult = struct {
    //
    // The directories that were emptied, each once: the config and the cache directory, and on a
    // mobile the app's data directory, fewer when any of them are the same place.
    //
    directoriesCleared: []const []const u8,

    //
    // How many entries (files and directory trees) were removed across those directories.
    //
    entriesRemoved: u64,

    //
    // Whether the config file was deleted. It can live outside the config directory, on Windows under APPDATA.
    //
    configFileDeleted: bool,

    //
    // Whether the state file was deleted. It can live outside the config directory, on Linux and Windows.
    //
    stateFileDeleted: bool,
};

//
// The two files a reset deletes, each beside the directories it empties.
//
pub const IAppFilePaths = struct {
    // The path of the app's config file.
    configPath: []const u8,
    // The path of the app's state file.
    statePath: []const u8,
};

//
// Empties one directory, returning how many entries it removed. A directory that does not exist has
// nothing to remove and is not an error: an app that has never written a cache still resets.
//
fn clearDirectory(allocator: std.mem.Allocator, io: std.Io, directoryPath: []const u8) !u64 {
    if (!pathExists(io, directoryPath)) {
        return 0;
    }

    const entryNames = try readdir(allocator, io, directoryPath);
    defer node_utils.node_fs.deinitReaddir(allocator, entryNames);
    for (entryNames) |entryName| {
        const entryPath = try node_utils.path.join(allocator, &.{ directoryPath, entryName });
        defer allocator.free(entryPath);
        try remove(io, entryPath);
    }
    return entryNames.len;
}

//
// Empties the app's config and cache directories, and the device's data directory when one is
// given, and reports what it removed. Each directory is emptied once, however many of them name it.
// deviceDataDir is the app's data directory on a mobile, where every database the app made sits, and
// null everywhere else: on desktop the data directory holds the default database, which is the
// user's photos and must survive a reset.
//
pub fn resetAppStorage(allocator: std.mem.Allocator, io: std.Io, deviceDataDir: ?[]const u8, files: IAppFilePaths) !IResetAppStorageResult {
    const config_dir = try getConfigDir(allocator);
    defer allocator.free(config_dir);
    const cache_dir = try getCacheDir(allocator);
    defer allocator.free(cache_dir);
    var candidatePaths: std.ArrayList([]const u8) = .empty;
    defer candidatePaths.deinit(allocator);
    try candidatePaths.append(allocator, config_dir);
    try candidatePaths.append(allocator, cache_dir);
    if (deviceDataDir) |dataDir| {
        try candidatePaths.append(allocator, dataDir);
    }

    // Deduplicated because on Android the config, the cache and the data directory can all be the
    // storage sandbox root. Emptying the same directory twice would count everything in it once and
    // then find nothing, reporting a number that does not match what went.
    var directoryPaths: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (directoryPaths.items) |directoryPath| {
            allocator.free(directoryPath);
        }
        directoryPaths.deinit(allocator);
    }
    for (candidatePaths.items) |directoryPath| {
        const normalized = try node_utils.path.normalize(allocator, directoryPath);
        errdefer allocator.free(normalized);
        var alreadyIncluded = false;
        for (directoryPaths.items) |includedPath| {
            if (std.mem.eql(u8, includedPath, normalized)) {
                alreadyIncluded = true;
            }
        }
        if (!alreadyIncluded) {
            try directoryPaths.append(allocator, normalized);
        }
        else {
            allocator.free(normalized);
        }
    }

    // The two files can live outside the config directory, so the emptied directories do not always take them. They are deleted first,
    // so a file inside a directory about to be emptied counts as deleted rather than as gone with the directory.
    const config_file_deleted = try deleteFileIfPresent(io, files.configPath);
    const state_file_deleted = try deleteFileIfPresent(io, files.statePath);

    var entriesRemoved: u64 = 0;
    for (directoryPaths.items) |directoryPath| {
        entriesRemoved += try clearDirectory(allocator, io, directoryPath);
    }

    const directoriesCleared = try directoryPaths.toOwnedSlice(allocator);
    return .{
        .directoriesCleared = directoriesCleared,
        .entriesRemoved = entriesRemoved,
        .configFileDeleted = config_file_deleted,
        .stateFileDeleted = state_file_deleted,
    };
}

//
// Deletes a file when it exists, reporting whether it was there.
//
fn deleteFileIfPresent(io: std.Io, path: []const u8) !bool {
    if (path.len == 0 or !pathExists(io, path)) {
        return false;
    }
    try remove(io, path);
    return true;
}

//
// Handler for the reset-app-storage task. Empties the app's config and cache directories and reports
// what it removed. It names no data directory, so on desktop and in the CLI the data directory is
// left alone; the Photosphere App's core answers this task type itself on a mobile (see resetAppStorage).
// (Zig: the task data is a JSON value that is ignored, and the output is a JSON value holding IResetAppStorageResult.
// The context is ignored.)
//
pub fn resetAppStorageHandler(
    services: ziggy.task_runner.TaskServices,
    timers: Timers,
    io: std.Io,
    allocator: std.mem.Allocator,
    context: ziggy.task_runner.TaskContext,
    taskData: std.json.Value,
) anyerror!?[]const u8 {
    _ = services;
    _ = timers;
    _ = taskData;

    const result = try resetAppStorage(allocator, io, null, .{ .configPath = context.config_path, .statePath = context.state_path });
    defer {
        for (result.directoriesCleared) |directoryPath| {
            allocator.free(directoryPath);
        }
        allocator.free(result.directoriesCleared);
    }
    return try std.json.Stringify.valueAlloc(allocator, result, .{});
}
