//
// Platform-neutral settings for media photo import.
//
// These are read by the import task on every platform (CLI, desktop, mobile), so nothing in
// this file may depend on a platform runtime or the filesystem. The settings arrive from
// a config file that a user may have hand-edited, or that an older version of the app wrote, so
// `normaliseImportSettings` is the only supported way to turn a stored blob into settings.
//

const std = @import("std");

//
// A folder on the local filesystem that is watched for new media. Used by the CLI and the desktop
// app, where the operating system exposes photo locations as ordinary directories.
//
pub const IFolderImportSource = struct {
    // Absolute path of the folder to watch.
    path: []const u8,

    // Whether subfolders of this folder are watched as well.
    recurse: bool,
};

//
// An album in the device's photo library. Used by the mobile apps, where media is reached through
// MediaStore on Android and the Photos framework on iOS rather than through a filesystem path.
//
pub const IDeviceAlbumImportSource = struct {
    // Platform-specific identifier of the album in the device photo library.
    albumId: []const u8,
};

//
// The album identifier that means the whole photo library rather than one album in it.
//
// A device source has to name something, and "everything on this mobile" is the default a user gets
// before they pick albums. Spelling it as a reserved id keeps the settings uniform: there is one
// kind of device source, not a source and a separate "watch everything" flag.
//
pub const ALL_DEVICE_MEDIA_ALBUM_ID = "all";

//
// A place the import task watches for new media.
// (Zig: a tagged union; the tag is the `type` discriminator.)
//
pub const IImportSource = union(enum) {
    // A source with `type: "folder"`.
    folder: IFolderImportSource,

    // A source with `type: "device-album"`.
    @"device-album": IDeviceAlbumImportSource,

    //
    // Gets the `type` discriminator of the source.
    //
    pub fn sourceType(self: IImportSource) []const u8 {
        return @tagName(self);
    }
};

//
// The settings that control media photo import.
//
pub const IImportSettings = struct {
    // Whether media import runs at all. Everything else is ignored while this is off.
    enabled: bool,

    // The places that are watched for new media.
    sources: []const IImportSource,
};

//
// Import off, watching nothing.
//
pub const DEFAULT_MEDIA_IMPORT_SETTINGS: IImportSettings = .{
    .enabled = false,
    .sources = &.{},
};

//
// A source exactly as it was read from storage, before it has been checked. Every field is optional
// because nothing about a stored blob is guaranteed.
// (Zig: an unchecked source or settings blob is the std.json.Value it was read as.)
//
pub const IRawImportSource = std.json.Value;

//
// A settings blob exactly as it was read from storage, before it has been checked.
//
pub const IRawImportSettings = std.json.Value;

//
// True when the value is a boolean, so a stored string or number does not become a setting.
//
fn isBoolean(value: ?std.json.Value) bool {
    const present = value orelse {
        return false;
    };
    return present == .bool;
}

//
// True when the value is a non-empty string.
//
fn isNonEmptyString(value: ?std.json.Value) bool {
    const present = value orelse {
        return false;
    };
    return present == .string and present.string.len > 0;
}

//
// Turns one unchecked source into a usable source, or returns undefined when it is malformed and
// must be dropped.
//
pub fn normaliseImportSource(rawSource: ?IRawImportSource) ?IImportSource {
    const source = rawSource orelse {
        return null;
    };
    if (source != .object) {
        return null;
    }
    const fields = source.object;

    const sourceTypeValue = fields.get("type");
    const isString = sourceTypeValue != null and sourceTypeValue.? == .string;

    if (isString and std.mem.eql(u8, sourceTypeValue.?.string, "folder")) {
        if (!isNonEmptyString(fields.get("path"))) {
            return null;
        }

        return .{
            .folder = .{
                .path = fields.get("path").?.string,
                .recurse = if (isBoolean(fields.get("recurse"))) fields.get("recurse").?.bool else true,
            },
        };
    }

    if (isString and std.mem.eql(u8, sourceTypeValue.?.string, "device-album")) {
        if (!isNonEmptyString(fields.get("albumId"))) {
            return null;
        }

        return .{
            .@"device-album" = .{
                .albumId = fields.get("albumId").?.string,
            },
        };
    }

    return null;
}

//
// Fills missing fields from the defaults and drops malformed sources, so a hand-edited or older
// settings blob cannot crash the import task.
//
pub fn normaliseImportSettings(allocator: std.mem.Allocator, rawSettings: ?IRawImportSettings) !IImportSettings {
    // The sources slice is owned by the caller, who frees it along with the settings, so an empty list is an owned
    // empty slice too rather than a literal the caller would have to tell apart.
    var sources: std.ArrayList(IImportSource) = .empty;
    const settings = rawSettings orelse {
        return .{
            .enabled = DEFAULT_MEDIA_IMPORT_SETTINGS.enabled,
            .sources = try sources.toOwnedSlice(allocator),
        };
    };
    if (settings != .object) {
        // (Zig: a JSON null, which is `!rawSettings`, or a value that is not an object and so has no fields.)
        return .{
            .enabled = DEFAULT_MEDIA_IMPORT_SETTINGS.enabled,
            .sources = try sources.toOwnedSlice(allocator),
        };
    }
    const fields = settings.object;

    const rawSourcesValue = fields.get("sources");
    const rawSources: []const std.json.Value = if (rawSourcesValue != null and rawSourcesValue.? == .array) rawSourcesValue.?.array.items else &.{};
    for (rawSources) |rawSource| {
        if (normaliseImportSource(rawSource)) |source| {
            try sources.append(allocator, source);
        }
    }

    return .{
        .enabled = if (isBoolean(fields.get("enabled"))) fields.get("enabled").?.bool else DEFAULT_MEDIA_IMPORT_SETTINGS.enabled,
        .sources = try sources.toOwnedSlice(allocator),
    };
}

//
// Converts a source to the JSON object it is stored and queued as.
//
pub fn mediaImportSourceToJson(allocator: std.mem.Allocator, source: IImportSource) !std.json.Value {
    var object: std.json.ObjectMap = .empty;
    try object.put(allocator, "type", .{
        .string = source.sourceType(),
    });
    switch (source) {
        .folder => |folder| {
            try object.put(allocator, "path", .{
                .string = folder.path,
            });
            try object.put(allocator, "recurse", .{
                .bool = folder.recurse,
            });
        },
        .@"device-album" => |album| {
            try object.put(allocator, "albumId", .{
                .string = album.albumId,
            });
        },
    }
    return .{
        .object = object,
    };
}

//
// Frees the maps and lists of a JSON value built by mediaImportSourceToJson, mediaImportSourcesToJson or mediaImportSettingsToJson. The
// strings in it belong to the sources, not to the value, so they are not freed.
//
pub fn deinitImportJson(allocator: std.mem.Allocator, value: *std.json.Value) void {
    switch (value.*) {
        .object => |*object| {
            for (object.values()) |*item| {
                deinitImportJson(allocator, item);
            }
            object.deinit(allocator);
        },
        .array => |*array| {
            for (array.items) |*item| {
                deinitImportJson(allocator, item);
            }
            array.deinit();
        },
        else => {},
    }
}

//
// Converts a list of sources to the JSON array they are stored and queued as.
//
pub fn mediaImportSourcesToJson(allocator: std.mem.Allocator, sources: []const IImportSource) !std.json.Value {
    var array = std.json.Array.init(allocator);
    for (sources) |source| {
        try array.append(try mediaImportSourceToJson(allocator, source));
    }
    return .{
        .array = array,
    };
}

//
// Converts settings to the JSON object they are stored and queued as.
//
pub fn mediaImportSettingsToJson(allocator: std.mem.Allocator, settings: IImportSettings) !std.json.Value {
    var object: std.json.ObjectMap = .empty;
    try object.put(allocator, "enabled", .{
        .bool = settings.enabled,
    });
    try object.put(allocator, "sources", try mediaImportSourcesToJson(allocator, settings.sources));
    return .{
        .object = object,
    };
}
