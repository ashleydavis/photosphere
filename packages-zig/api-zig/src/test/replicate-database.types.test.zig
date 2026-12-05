const std = @import("std");
const api_zig = @import("api-zig");
const types = api_zig.replicate_database_types;

test "IReplicateDatabaseData round-trips through task data JSON (JSON.stringify drops undefined keys)" {
    const allocator = std.testing.allocator;

    // What is sent for { sourcePath, destPath, destS3Key: undefined, partial, force }.
    const json = "{\"sourcePath\":\"/src\",\"destPath\":\"s3:bucket:/dest\",\"partial\":true,\"force\":false}";
    var value_parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
    defer value_parsed.deinit();
    const data_parsed = try std.json.parseFromValue(types.IReplicateDatabaseData, allocator, value_parsed.value, .{});
    defer data_parsed.deinit();
    const data = data_parsed.value;
    try std.testing.expectEqualStrings("/src", data.sourcePath);
    try std.testing.expectEqualStrings("s3:bucket:/dest", data.destPath);
    try std.testing.expect(data.sourceEncryptionKey == null);
    try std.testing.expect(data.destEncryptionKey == null);
    try std.testing.expect(data.destS3Key == null);
    try std.testing.expect(data.pathFilter == null);
    try std.testing.expect(data.partial);
    try std.testing.expect(!data.force);

    const round_trip = try std.json.Stringify.valueAlloc(allocator, data, .{ .emit_null_optional_fields = false });
    defer allocator.free(round_trip);
    try std.testing.expectEqualStrings(json, round_trip);
}

test "IReplicateDatabaseData reads every optional key" {
    const json = "{\"sourcePath\":\"a\",\"destPath\":\"b\",\"sourceEncryptionKey\":\"sk\",\"destEncryptionKey\":\"dk\",\"destS3Key\":\"s3\",\"partial\":false,\"force\":true,\"pathFilter\":\"asset/x\"}";
    var parsed = try std.json.parseFromSlice(types.IReplicateDatabaseData, std.testing.allocator, json, .{});
    defer parsed.deinit();
    const data = parsed.value;
    try std.testing.expectEqualStrings("sk", data.sourceEncryptionKey.?);
    try std.testing.expectEqualStrings("dk", data.destEncryptionKey.?);
    try std.testing.expectEqualStrings("s3", data.destS3Key.?);
    try std.testing.expectEqualStrings("asset/x", data.pathFilter.?);
    try std.testing.expect(data.force);
}

test "IReplicateProgressEvent serializes like the message" {
    const message: types.IReplicateProgressEvent = .{ .type = "replicate-progress", .databasePath = "/db", .progress = "Copied 1 file" };
    const json = try std.json.Stringify.valueAlloc(std.testing.allocator, message, .{});
    defer std.testing.allocator.free(json);
    try std.testing.expectEqualStrings("{\"type\":\"replicate-progress\",\"databasePath\":\"/db\",\"progress\":\"Copied 1 file\"}", json);
}
