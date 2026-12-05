const std = @import("std");
const api_zig = @import("api-zig");
const ISaveAssetItem = api_zig.save_assets_types.ISaveAssetItem;

test "ISaveAssetItem reads the keys the interface names" {
    const allocator = std.testing.allocator;
    const json = "{\"assetId\":\"asset-1\",\"assetType\":\"display\",\"filename\":\"holiday.jpg\"}";
    var value_parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
    defer value_parsed.deinit();
    const value = value_parsed.value;

    const item_parsed = try std.json.parseFromValue(ISaveAssetItem, allocator, value, .{});
    defer item_parsed.deinit();
    const item = item_parsed.value;

    try std.testing.expectEqualStrings("asset-1", item.assetId);
    try std.testing.expectEqualStrings("display", item.assetType);
    try std.testing.expectEqualStrings("holiday.jpg", item.filename);
}

test "ISaveAssetItem refuses an item that leaves out a key" {
    const allocator = std.testing.allocator;
    var value_parsed = try std.json.parseFromSlice(std.json.Value, allocator, "{\"assetId\":\"asset-1\",\"assetType\":\"display\"}", .{});
    defer value_parsed.deinit();
    const value = value_parsed.value;

    try std.testing.expectError(error.MissingField, std.json.parseFromValue(ISaveAssetItem, allocator, value, .{}));
}
