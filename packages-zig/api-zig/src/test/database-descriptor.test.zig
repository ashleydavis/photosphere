const std = @import("std");
const api_zig = @import("api-zig");
const IDatabaseDescriptor = api_zig.database_descriptor.IDatabaseDescriptor;

test "IDatabaseDescriptor parses from task data JSON with and without the optional key" {
    const allocator = std.testing.allocator;

    var without_key_parsed = try std.json.parseFromSlice(IDatabaseDescriptor, allocator, "{\"databasePath\":\"fs:/db\"}", .{});
    defer without_key_parsed.deinit();
    const without_key = without_key_parsed.value;
    try std.testing.expectEqualStrings("fs:/db", without_key.databasePath);
    try std.testing.expect(without_key.encryptionKey == null);

    var with_key_parsed = try std.json.parseFromSlice(IDatabaseDescriptor, allocator, "{\"databasePath\":\"s3:b:/db\",\"encryptionKey\":\"my-key\"}", .{});
    defer with_key_parsed.deinit();
    const with_key = with_key_parsed.value;
    try std.testing.expectEqualStrings("my-key", with_key.encryptionKey.?);
}

test "IDatabaseDescriptor serializes with the field names" {
    const descriptor: IDatabaseDescriptor = .{ .databasePath = "fs:/db", .encryptionKey = null };
    const json = try std.json.Stringify.valueAlloc(std.testing.allocator, descriptor, .{ .emit_null_optional_fields = false });
    defer std.testing.allocator.free(json);
    try std.testing.expectEqualStrings("{\"databasePath\":\"fs:/db\"}", json);
}
