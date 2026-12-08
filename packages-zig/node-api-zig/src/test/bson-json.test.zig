const std = @import("std");
const serialization_zig = @import("serialization-zig");
const node_api = @import("node-api-zig");
const bsonValueToJson = node_api.bson_json.bsonValueToJson;
const bsonDocumentToJsonObject = node_api.bson_json.bsonDocumentToJsonObject;
const BsonDocument = serialization_zig.bson.BsonDocument;
const BsonValue = serialization_zig.bson.BsonValue;
const test_environment = @import("test-environment.zig");

test "a whole number becomes a JSON integer" {

    const value = try bsonValueToJson(std.testing.allocator, .{ .number = 640 });

    try std.testing.expectEqual(@as(i64, 640), value.integer);
}

test "a number with a fraction becomes a JSON float" {

    const value = try bsonValueToJson(std.testing.allocator, .{ .number = 1.5 });

    try std.testing.expectEqual(@as(f64, 1.5), value.float);
}

test "a number that is not finite becomes null, as JSON.stringify writes it" {

    const value = try bsonValueToJson(std.testing.allocator, .{ .number = std.math.inf(f64) });

    try std.testing.expect(value == .null);
}

test "strings, booleans, null and undefined convert to their JSON counterparts" {
    const allocator = std.testing.allocator;

    const stringValue = try bsonValueToJson(allocator, .{ .string = "text" });
    defer allocator.free(stringValue.string);
    try std.testing.expectEqualStrings("text", stringValue.string);
    try std.testing.expect((try bsonValueToJson(allocator, .{ .boolean = true })).bool);
    try std.testing.expect((try bsonValueToJson(allocator, .null)) == .null);
    try std.testing.expect((try bsonValueToJson(allocator, .undefined)) == .null);
}

test "an int32 becomes a JSON integer and an int64 becomes the low, high and unsigned fields of its Long, as JSON.stringify writes them" {
    const allocator = std.testing.allocator;

    try std.testing.expectEqual(@as(i64, -7), (try bsonValueToJson(allocator, .{ .int32 = -7 })).integer);
    var long = (try bsonValueToJson(allocator, .{ .int64 = 5000000000 })).object;
    defer long.deinit(allocator);
    try std.testing.expectEqual(@as(i64, 705032704), long.get("low").?.integer);
    try std.testing.expectEqual(@as(i64, 1), long.get("high").?.integer);
    try std.testing.expect(!long.get("unsigned").?.bool);
}

test "a date becomes its ISO string, as JSON.stringify writes it" {

    const value = try bsonValueToJson(std.testing.allocator, .{ .date = 1767225600000 });
    defer std.testing.allocator.free(value.string);

    try std.testing.expectEqualStrings("2026-01-01T00:00:00.000Z", value.string);
}

test "an array converts its elements, and an undefined element becomes null" {
    const allocator = std.testing.allocator;
    var elements = [_]BsonValue{
        .{ .string = "a" },
        .undefined,
        .{ .number = 2 },
    };

    var value = try bsonValueToJson(allocator, .{ .array = &elements });
    defer value.array.deinit();
    defer allocator.free(value.array.items[0].string);

    try std.testing.expectEqual(@as(usize, 3), value.array.items.len);
    try std.testing.expectEqualStrings("a", value.array.items[0].string);
    try std.testing.expect(value.array.items[1] == .null);
    try std.testing.expectEqual(@as(i64, 2), value.array.items[2].integer);
}

test "a document converts its fields in order and leaves out a field whose value is undefined" {
    const allocator = std.testing.allocator;
    var inner = try BsonDocument.fromFields(allocator, &.{
        .{
            .key = "lat",
            .value = .{ .number = 1.5 },
        },
    });
    defer inner.deinitFields(allocator);
    var document = try BsonDocument.fromFields(allocator, &.{
        .{
            .key = "_id",
            .value = .{ .string = "asset-1" },
        },
        .{
            .key = "missing",
            .value = .undefined,
        },
        .{
            .key = "coordinates",
            .value = .{ .document = inner },
        },
    });

    defer document.deinitFields(allocator);
    var value: std.json.Value = .{ .object = try bsonDocumentToJsonObject(allocator, document) };
    defer test_environment.freeBuiltContainers(allocator, &value);
    const object = value.object;
    defer allocator.free(object.get("_id").?.string);

    try std.testing.expectEqual(@as(u32, 2), object.count());
    try std.testing.expectEqualStrings("asset-1", object.get("_id").?.string);
    try std.testing.expect(object.get("missing") == null);
    try std.testing.expectEqual(@as(f64, 1.5), object.get("coordinates").?.object.get("lat").?.float);
    try std.testing.expectEqualStrings("_id", object.keys()[0]);
    try std.testing.expectEqualStrings("coordinates", object.keys()[1]);
}
