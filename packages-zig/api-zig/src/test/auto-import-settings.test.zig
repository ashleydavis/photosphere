const std = @import("std");
const api_zig = @import("api-zig");
const auto_import_settings = api_zig.auto_import_settings;
const DEFAULT_AUTO_IMPORT_SETTINGS = auto_import_settings.DEFAULT_AUTO_IMPORT_SETTINGS;
const IAutoImportSettings = auto_import_settings.IAutoImportSettings;
const IAutoImportSource = auto_import_settings.IAutoImportSource;
const normaliseAutoImportSettings = auto_import_settings.normaliseAutoImportSettings;
const normaliseAutoImportSource = auto_import_settings.normaliseAutoImportSource;
const autoImportSettingsToJson = auto_import_settings.autoImportSettingsToJson;

//
// Parses a JSON literal. The caller deinits the parse when it is done with the value.
//
fn parseJson(allocator: std.mem.Allocator, text: []const u8) !std.json.Parsed(std.json.Value) {
    return std.json.parseFromSlice(std.json.Value, allocator, text, .{});
}

//
// Frees a JSON value built by autoImportSettingsToJson: the maps and lists it holds. The strings in it belong to the
// settings, not to the value, so they are not freed.
//
fn freeJsonValue(allocator: std.mem.Allocator, value: std.json.Value) void {
    switch (value) {
        .object => |objectValue| {
            var object = objectValue;
            var entries = object.iterator();
            while (entries.next()) |entry| {
                freeJsonValue(allocator, entry.value_ptr.*);
            }
            object.deinit(allocator);
        },
        .array => |arrayValue| {
            var array = arrayValue;
            for (array.items) |item| {
                freeJsonValue(allocator, item);
            }
            array.deinit();
        },
        else => {},
    }
}

//
// Asserts that two sources are equal.
//
fn expectSource(expected: IAutoImportSource, actual: IAutoImportSource) !void {
    try std.testing.expectEqualStrings(expected.sourceType(), actual.sourceType());
    switch (expected) {
        .folder => |folder| {
            try std.testing.expectEqualStrings(folder.path, actual.folder.path);
            try std.testing.expectEqual(folder.recurse, actual.folder.recurse);
        },
        .@"device-album" => |album| {
            try std.testing.expectEqualStrings(album.albumId, actual.@"device-album".albumId);
        },
    }
}

//
// Asserts that two lists of sources are equal.
//
fn expectSources(expected: []const IAutoImportSource, actual: []const IAutoImportSource) !void {
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |expectedSource, actualSource| {
        try expectSource(expectedSource, actualSource);
    }
}

//
// Asserts that two settings are equal.
//
fn expectSettings(expected: IAutoImportSettings, actual: IAutoImportSettings) !void {
    try std.testing.expectEqual(expected.enabled, actual.enabled);
    try expectSources(expected.sources, actual.sources);
}

test "returns the defaults when there is nothing stored" {
    const allocator = std.testing.allocator;

    const fromNull = try normaliseAutoImportSettings(allocator, null);
    defer allocator.free(fromNull.sources);
    try expectSettings(DEFAULT_AUTO_IMPORT_SETTINGS, fromNull);
    const fromJsonNull = try normaliseAutoImportSettings(allocator, .null);
    defer allocator.free(fromJsonNull.sources);
    try expectSettings(DEFAULT_AUTO_IMPORT_SETTINGS, fromJsonNull);
}

test "leaves valid settings untouched" {
    const allocator = std.testing.allocator;
    const stored: IAutoImportSettings = .{
        .enabled = true,
        .sources = &.{
            .{
                .folder = .{
                    .path = "/home/someone/Pictures",
                    .recurse = false,
                },
            },
            .{
                .@"device-album" = .{
                    .albumId = "camera-roll",
                },
            },
        },
    };

    const storedJson = try autoImportSettingsToJson(allocator, stored);
    defer freeJsonValue(allocator, storedJson);
    const normalised = try normaliseAutoImportSettings(allocator, storedJson);
    defer allocator.free(normalised.sources);
    try expectSettings(stored, normalised);
}

test "fills missing fields from the defaults" {
    const allocator = std.testing.allocator;
    var parsed = try parseJson(allocator, "{\"enabled\": true}");
    defer parsed.deinit();
    const normalised = try normaliseAutoImportSettings(allocator, parsed.value);
    defer allocator.free(normalised.sources);

    try expectSettings(.{
        .enabled = true,
        .sources = &.{},
    }, normalised);
}

test "replaces booleans that are not booleans" {
    const allocator = std.testing.allocator;
    var parsed = try parseJson(allocator, "{\"enabled\": \"yes\"}");
    defer parsed.deinit();
    const normalised = try normaliseAutoImportSettings(allocator, parsed.value);
    defer allocator.free(normalised.sources);

    try std.testing.expectEqual(false, normalised.enabled);
}

test "drops malformed sources and keeps the good ones" {
    const allocator = std.testing.allocator;

    // (JSON has no undefined, so the list ends with a null.)
    var parsed = try parseJson(allocator,
        \\{
        \\    "sources": [
        \\        { "type": "folder", "path": "/photos", "recurse": true },
        \\        { "type": "folder" },
        \\        { "type": "folder", "path": "" },
        \\        { "type": "device-album", "albumId": "camera" },
        \\        { "type": "device-album" },
        \\        { "type": "carrier-pigeon", "path": "/photos" },
        \\        null,
        \\        null
        \\    ]
        \\}
    );
    defer parsed.deinit();
    const normalised = try normaliseAutoImportSettings(allocator, parsed.value);
    defer allocator.free(normalised.sources);

    try expectSources(&.{
        .{
            .folder = .{
                .path = "/photos",
                .recurse = true,
            },
        },
        .{
            .@"device-album" = .{
                .albumId = "camera",
            },
        },
    }, normalised.sources);
}

test "drops a sources field that is not a list" {
    const allocator = std.testing.allocator;
    var parsed = try parseJson(allocator, "{\"sources\": \"/photos\"}");
    defer parsed.deinit();
    const normalised = try normaliseAutoImportSettings(allocator, parsed.value);
    defer allocator.free(normalised.sources);

    try expectSources(&.{}, normalised.sources);
}

test "a folder source with no recurse flag recurses" {
    const allocator = std.testing.allocator;
    var parsed = try parseJson(allocator, "{\"type\": \"folder\", \"path\": \"/photos\"}");
    defer parsed.deinit();

    try expectSource(.{
        .folder = .{
            .path = "/photos",
            .recurse = true,
        },
    }, normaliseAutoImportSource(parsed.value).?);
}

test "a folder source keeps an explicit recurse flag" {
    const allocator = std.testing.allocator;
    var parsed = try parseJson(allocator, "{\"type\": \"folder\", \"path\": \"/photos\", \"recurse\": false}");
    defer parsed.deinit();

    try expectSource(.{
        .folder = .{
            .path = "/photos",
            .recurse = false,
        },
    }, normaliseAutoImportSource(parsed.value).?);
}

test "an unrecognised source type is dropped" {
    const allocator = std.testing.allocator;
    var parsed = try parseJson(allocator, "{\"type\": \"album\", \"albumId\": \"camera\"}");
    defer parsed.deinit();

    try std.testing.expect(normaliseAutoImportSource(parsed.value) == null);
    try std.testing.expect(normaliseAutoImportSource(null) == null);
    try std.testing.expect(normaliseAutoImportSource(.null) == null);
}
