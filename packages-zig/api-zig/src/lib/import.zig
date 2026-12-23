const std = @import("std");
const import_settings = @import("import-settings.zig");
const IImportSettings = import_settings.IImportSettings;
pub const IImportSource = import_settings.IImportSource;
const IRawImportSettings = import_settings.IRawImportSettings;
const normaliseImportSettings = import_settings.normaliseImportSettings;

//
// What the app should do about media import on every platform, worked out from its settings alone.
//
// The decisions live here as plain functions so they can be unit tested, and the caller is left with the parts
// that need the app (creating the database, starting the task, asking for a permission the platform has).
//
// It lives in this package rather than in the frontend because the native background import asks for the same
// plan, through a worker task, and the worker cannot reach the frontend's React code. One planner answers both,
// so a background loop and the page cannot decide different things.
//
// (Zig: a number the file holds (the pacing) is a std.json.Value that is a number, so an integer stays an integer when
// it is written back.)
//

//
// Everything the mobile media import settings file holds.
//
// The settings themselves, the database they are imported into, and the pacing of the background
// loop. It is here rather than beside the file's TOML conversion because the WebView holds these
// values and cannot reach the code that opens the file, so the type has to sit in a package with no
// platform of its own.
//
pub const IImportFile = struct {
    // The settings media import runs with.
    settings: IImportSettings,

    // The sandbox-relative path of the database media import writes to, or undefined when no
    // default database has been chosen yet.
    defaultDatabasePath: ?[]const u8,

    // The gap between background import passes, in milliseconds (a number value). Already resolved, so a file asking
    // for zero or a negative gap comes back holding the default.
    pauseBetweenRunsMs: std.json.Value,
};

//
// How long the background import waits between passes when the settings file does not say.
//
// A pass reads its sources to the end and stops, so this is the gap before the next one starts. Long
// enough that a mobile is not scanning its library continuously, short enough that a photo taken now
// is backed up in the next minute or so.
//
pub const DEFAULT_MEDIA_IMPORT_PAUSE_MS = 30000;

//
// The value of a number as a float, or null when it is not a number.
//
fn numberAsFloat(value: std.json.Value) ?f64 {
    return switch (value) {
        .integer => |integer| @floatFromInt(integer),
        .float => |float| float,
        .number_string => |text| std.fmt.parseFloat(f64, text) catch std.math.nan(f64),
        else => null,
    };
}

//
// The gap between background import passes, in milliseconds.
//
// Zero, a negative number, and anything that is not a finite number all fall back to the default.
// The value is read from a file the user may edit, and a gap of zero is a loop that starts a fresh
// pass the instant the last one ends, which on a mobile is a flat battery rather than a fast backup.
//
pub fn resolveImportPauseMs(pauseMs: ?std.json.Value) std.json.Value {
    const value = pauseMs orelse {
        return .{
            .integer = DEFAULT_MEDIA_IMPORT_PAUSE_MS,
        };
    };
    const number = numberAsFloat(value) orelse {
        return .{
            .integer = DEFAULT_MEDIA_IMPORT_PAUSE_MS,
        };
    };
    if (!std.math.isFinite(number) or number <= 0) {
        return .{
            .integer = DEFAULT_MEDIA_IMPORT_PAUSE_MS,
        };
    }
    return value;
}

//
// The folder the default private database is created in, inside the app sandbox.
//
// The same fixed name the desktop app uses, so a user with both sees the same database name and a
// support answer about one applies to the other.
//
pub const DEFAULT_DATABASE_FOLDER_NAME = "photosphere-default";

//
// The name the default private database is listed under.
//
pub const DEFAULT_DATABASE_DISPLAY_NAME = "My Photos";

//
// The source tag every media import task is queued under, so it can be cancelled as a group when
// the setting is switched off.
//
pub const MEDIA_IMPORT_TASK_SOURCE = "import";

//
// The whole device photo library, which is what is watched before the user chooses albums.
//
pub const WHOLE_LIBRARY_SOURCES = [_]IImportSource{
    .{
        .@"device-album" = .{
            .albumId = import_settings.ALL_DEVICE_MEDIA_ALBUM_ID,
        },
    },
};

//
// Turns a list of folder paths into folder sources, the source kind a machine without a device photo
// library watches. Folder is one source type the shared import reads, not a path of its own, so the
// helper lives beside the other default sources.
//
pub fn foldersAsSources(allocator: std.mem.Allocator, folderPaths: []const []const u8) ![]const IImportSource {
    const sources = try allocator.alloc(IImportSource, folderPaths.len);
    for (folderPaths, 0..) |folderPath, index| {
        sources[index] = .{
            .folder = .{
                .path = folderPath,
                .recurse = true,
            },
        };
    }
    return sources;
}

//
// What the app should do about media import right now.
//
pub const IImportPlan = struct {
    // Whether the media import task should be running at all.
    shouldRun: bool,

    // The sandbox-relative path of the database media import writes to.
    databasePath: []const u8,

    // True when no default database has been chosen yet, so the path above is where a new one goes.
    isNewDefault: bool,

    // The settings the task should run with.
    settings: IImportSettings,
};

//
// Decides what the app should do about media import.
//
// When the user has switched media import on but named no sources, the default sources the caller
// gives are watched instead: the whole photo library on a mobile, and the machine's own photo folders
// on a desktop. Running with no sources at all would import nothing while looking like it was working,
// which is the worst of both.
//
// (Zig has no untyped object, so the stored settings are the std.json.Value they were read as. A malformed source in them
// is dropped by normaliseImportSettings, and normalising allocates. The plan owns the sources it returns: the caller
// frees plan.settings.sources with the same allocator.)
//
pub fn planImport(
    allocator: std.mem.Allocator,
    storedSettings: ?IRawImportSettings,
    defaultDatabasePath: ?[]const u8,
    defaultSources: []const IImportSource,
) !IImportPlan {
    var settings = try normaliseImportSettings(allocator, storedSettings);

    if (settings.sources.len == 0) {
        // The plan always owns its sources so the caller frees them by one rule: the empty list normalising made is
        // replaced by a copy of the defaults, which the caller frees with the same allocator.
        allocator.free(settings.sources);
        settings.sources = try allocator.dupe(IImportSource, defaultSources);
    }

    const isNewDefault = defaultDatabasePath == null or defaultDatabasePath.?.len == 0;

    return .{
        .shouldRun = settings.enabled,
        .databasePath = if (isNewDefault) DEFAULT_DATABASE_FOLDER_NAME else defaultDatabasePath.?,
        .isNewDefault = isNewDefault,
        .settings = settings,
    };
}
