const std = @import("std");
const api_zig = @import("api-zig");
const import = api_zig.import;
const DEFAULT_MEDIA_IMPORT_PAUSE_MS = import.DEFAULT_MEDIA_IMPORT_PAUSE_MS;
const DEFAULT_DATABASE_FOLDER_NAME = import.DEFAULT_DATABASE_FOLDER_NAME;
const WHOLE_LIBRARY_SOURCES = import.WHOLE_LIBRARY_SOURCES;
const planImport = import.planImport;
const resolveImportPauseMs = import.resolveImportPauseMs;
const json = @import("ziggy").json;

//
// The media import settings as they are stored.
//
const IStoredImportSettings = struct {
    // True when media import is switched on.
    enabled: bool,

    // The list of sources, as the JSON text the test gives.
    sources: json.Raw,
};

//
// Settings with media import switched on (or off) and the sources the JSON text gives, as they would be stored.
// (Zig: the settings are the JSON they were stored as.) The caller deinits the parse when it is done with the value.
//
fn settingsWith(allocator: std.mem.Allocator, enabled: bool, sourcesJson: []const u8) !std.json.Parsed(std.json.Value) {
    const settings: IStoredImportSettings = .{
        .enabled = enabled,
        .sources = .{
            .text = sourcesJson,
        },
    };
    const text = try std.json.Stringify.valueAlloc(allocator, settings, .{ .emit_null_optional_fields = false });
    defer allocator.free(text);
    return std.json.parseFromSlice(std.json.Value, allocator, text, .{});
}

test "planImport does not run when nothing has been stored" {
    const allocator = std.testing.allocator;
    const plan = try planImport(allocator, null, null, &WHOLE_LIBRARY_SOURCES);
    defer allocator.free(plan.settings.sources);
    try std.testing.expectEqual(false, plan.shouldRun);
}

test "planImport does not run when media import is switched off" {
    const allocator = std.testing.allocator;
    var settings = try settingsWith(allocator, false, "[]");
    defer settings.deinit();
    const plan = try planImport(allocator, settings.value, null, &WHOLE_LIBRARY_SOURCES);
    defer allocator.free(plan.settings.sources);
    try std.testing.expectEqual(false, plan.shouldRun);
}

test "planImport runs when media import is switched on" {
    const allocator = std.testing.allocator;
    var settings = try settingsWith(allocator, true, "[]");
    defer settings.deinit();
    const plan = try planImport(allocator, settings.value, null, &WHOLE_LIBRARY_SOURCES);
    defer allocator.free(plan.settings.sources);
    try std.testing.expectEqual(true, plan.shouldRun);
}

test "planImport watches the whole library when no albums are chosen" {
    const allocator = std.testing.allocator;
    var settings = try settingsWith(allocator, true, "[]");
    defer settings.deinit();
    const plan = try planImport(allocator, settings.value, null, &WHOLE_LIBRARY_SOURCES);
    defer allocator.free(plan.settings.sources);

    try std.testing.expectEqualDeep(@as([]const import.IImportSource, &WHOLE_LIBRARY_SOURCES), plan.settings.sources);
}

test "planImport watches the given default sources when none are chosen" {
    const allocator = std.testing.allocator;
    const folder_default = [_]import.IImportSource{
        .{
            .folder = .{
                .path = "/photos",
                .recurse = true,
            },
        },
    };
    var settings = try settingsWith(allocator, true, "[]");
    defer settings.deinit();
    const plan = try planImport(allocator, settings.value, null, &folder_default);
    defer allocator.free(plan.settings.sources);

    try std.testing.expectEqualDeep(@as([]const import.IImportSource, &folder_default), plan.settings.sources);
}

test "planImport watches the chosen albums when there are some" {
    const allocator = std.testing.allocator;
    var settings = try settingsWith(allocator, true, "[{\"type\":\"device-album\",\"albumId\":\"camera\"}]");
    defer settings.deinit();
    const plan = try planImport(allocator, settings.value, null, &WHOLE_LIBRARY_SOURCES);
    defer allocator.free(plan.settings.sources);

    try std.testing.expectEqual(@as(usize, 1), plan.settings.sources.len);
    try std.testing.expectEqualStrings("camera", plan.settings.sources[0].@"device-album".albumId);
}

test "planImport drops a malformed stored source rather than failing to start" {
    const allocator = std.testing.allocator;
    var settings = try settingsWith(allocator, true, "[{\"type\":\"device-album\"},{\"type\":\"device-album\",\"albumId\":\"camera\"}]");
    defer settings.deinit();

    const plan = try planImport(allocator, settings.value, null, &WHOLE_LIBRARY_SOURCES);
    defer allocator.free(plan.settings.sources);

    try std.testing.expectEqual(@as(usize, 1), plan.settings.sources.len);
    try std.testing.expectEqualStrings("camera", plan.settings.sources[0].@"device-album".albumId);
}

test "planImport chooses the default database location when none has been chosen" {
    const allocator = std.testing.allocator;
    var settings = try settingsWith(allocator, true, "[]");
    defer settings.deinit();
    const plan = try planImport(allocator, settings.value, null, &WHOLE_LIBRARY_SOURCES);
    defer allocator.free(plan.settings.sources);

    try std.testing.expectEqual(true, plan.isNewDefault);
    try std.testing.expectEqualStrings(DEFAULT_DATABASE_FOLDER_NAME, plan.databasePath);
}

test "planImport uses the chosen default database when there is one" {
    const allocator = std.testing.allocator;
    var settings = try settingsWith(allocator, true, "[]");
    defer settings.deinit();
    const plan = try planImport(allocator, settings.value, "my-photos", &WHOLE_LIBRARY_SOURCES);
    defer allocator.free(plan.settings.sources);

    try std.testing.expectEqual(false, plan.isNewDefault);
    try std.testing.expectEqualStrings("my-photos", plan.databasePath);
}

test "planImport an empty stored default counts as none chosen" {
    const allocator = std.testing.allocator;
    var settings = try settingsWith(allocator, true, "[]");
    defer settings.deinit();
    const plan = try planImport(allocator, settings.value, "", &WHOLE_LIBRARY_SOURCES);
    defer allocator.free(plan.settings.sources);

    try std.testing.expectEqual(true, plan.isNewDefault);
    try std.testing.expectEqualStrings(DEFAULT_DATABASE_FOLDER_NAME, plan.databasePath);
}

// A user with both should see the same database name, and a support answer about one should apply to the other.
test "planImport the default database has the same name as the desktop one" {
    try std.testing.expectEqualStrings("photosphere-default", DEFAULT_DATABASE_FOLDER_NAME);
}

test "the gap between background import passes: a gap the file asked for is used as it is" {
    try std.testing.expectEqual(@as(i64, 1500), resolveImportPauseMs(.{
        .integer = 1500,
    }).integer);
    try std.testing.expectEqual(@as(f64, 1500.5), resolveImportPauseMs(.{
        .float = 1500.5,
    }).float);
    try std.testing.expectEqualStrings("1500", resolveImportPauseMs(.{
        .number_string = "1500",
    }).number_string);
}

test "the gap between background import passes: no gap at all means the default" {
    try std.testing.expectEqual(@as(i64, DEFAULT_MEDIA_IMPORT_PAUSE_MS), resolveImportPauseMs(null).integer);
}

// Zero is a loop that starts a fresh pass the instant the last one ends, which on a mobile is a flat battery rather
// than a fast backup.
test "the gap between background import passes: a gap of zero falls back to the default rather than spinning" {
    try std.testing.expectEqual(@as(i64, DEFAULT_MEDIA_IMPORT_PAUSE_MS), resolveImportPauseMs(.{
        .integer = 0,
    }).integer);
    try std.testing.expectEqual(@as(i64, DEFAULT_MEDIA_IMPORT_PAUSE_MS), resolveImportPauseMs(.{
        .float = 0.0,
    }).integer);
}

test "the gap between background import passes: a negative gap falls back to the default" {
    try std.testing.expectEqual(@as(i64, DEFAULT_MEDIA_IMPORT_PAUSE_MS), resolveImportPauseMs(.{
        .integer = -1,
    }).integer);
}

// The value comes from a file a person may have edited, so it can be anything at all.
test "the gap between background import passes: a gap that is not a usable number falls back to the default" {
    try std.testing.expectEqual(@as(i64, DEFAULT_MEDIA_IMPORT_PAUSE_MS), resolveImportPauseMs(.{
        .float = std.math.nan(f64),
    }).integer);
    try std.testing.expectEqual(@as(i64, DEFAULT_MEDIA_IMPORT_PAUSE_MS), resolveImportPauseMs(.{
        .float = std.math.inf(f64),
    }).integer);
    try std.testing.expectEqual(@as(i64, DEFAULT_MEDIA_IMPORT_PAUSE_MS), resolveImportPauseMs(.{
        .string = "soon",
    }).integer);
    try std.testing.expectEqual(@as(i64, DEFAULT_MEDIA_IMPORT_PAUSE_MS), resolveImportPauseMs(.{
        .number_string = "soon",
    }).integer);
    try std.testing.expectEqual(@as(i64, DEFAULT_MEDIA_IMPORT_PAUSE_MS), resolveImportPauseMs(.{
        .bool = true,
    }).integer);
    try std.testing.expectEqual(@as(i64, DEFAULT_MEDIA_IMPORT_PAUSE_MS), resolveImportPauseMs(.null).integer);
}

test "the default gap between import passes is thirty seconds" {
    try std.testing.expectEqual(@as(i64, 30000), DEFAULT_MEDIA_IMPORT_PAUSE_MS);
}
