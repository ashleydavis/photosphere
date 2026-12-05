const std = @import("std");
const api_zig = @import("api-zig");
const database_op = api_zig.database_op;

//
// Parses a JSON literal. The caller deinits the parse when it is done with the value.
//
fn parseJson(allocator: std.mem.Allocator, text: []const u8) !std.json.Parsed(std.json.Value) {
    return std.json.parseFromSlice(std.json.Value, allocator, text, .{});
}

//
// Asserts that the JSON is refused as an operation.
//
fn expectInvalidOp(allocator: std.mem.Allocator, text: []const u8) !void {
    var parsed = try parseJson(allocator, text);
    defer parsed.deinit();
    try std.testing.expectError(error.InvalidOp, database_op.databaseOpFromJson(parsed.value));
}

test "an operation on a record holds the database, the collection, the record and the operation" {
    const allocator = std.testing.allocator;

    var parsed = try parseJson(allocator,
        \\{"databaseId":"db-1","collectionName":"metadata","recordId":"asset-1","op":{"type":"push","field":"labels","value":"holiday"}}
    );
    defer parsed.deinit();
    const databaseOp = try database_op.databaseOpFromJson(parsed.value);

    try std.testing.expectEqualStrings("db-1", databaseOp.databaseId);
    try std.testing.expectEqualStrings("metadata", databaseOp.collectionName);
    try std.testing.expectEqualStrings("asset-1", databaseOp.recordId);
    try std.testing.expectEqualStrings("labels", databaseOp.op.push.field);
}

test "an operation that is not an object is refused" {
    try std.testing.expectError(error.InvalidOp, database_op.databaseOpFromJson(.null));
}

test "an operation missing the database, the collection, the record or the op is refused" {
    const allocator = std.testing.allocator;

    try expectInvalidOp(allocator,
        \\{"collectionName":"metadata","recordId":"asset-1","op":{"type":"set","fields":{}}}
    );
    try expectInvalidOp(allocator,
        \\{"databaseId":"db-1","recordId":"asset-1","op":{"type":"set","fields":{}}}
    );
    try expectInvalidOp(allocator,
        \\{"databaseId":"db-1","collectionName":"metadata","op":{"type":"set","fields":{}}}
    );
    try expectInvalidOp(allocator,
        \\{"databaseId":"db-1","collectionName":"metadata","recordId":"asset-1"}
    );
}

test "an operation whose database, collection or record is not a string is refused" {
    const allocator = std.testing.allocator;

    try expectInvalidOp(allocator,
        \\{"databaseId":1,"collectionName":"metadata","recordId":"asset-1","op":{"type":"set","fields":{}}}
    );
    try expectInvalidOp(allocator,
        \\{"databaseId":"db-1","collectionName":1,"recordId":"asset-1","op":{"type":"set","fields":{}}}
    );
    try expectInvalidOp(allocator,
        \\{"databaseId":"db-1","collectionName":"metadata","recordId":1,"op":{"type":"set","fields":{}}}
    );
}

test "an operation holding an operation that is refused is refused" {
    const allocator = std.testing.allocator;

    try expectInvalidOp(allocator,
        \\{"databaseId":"db-1","collectionName":"metadata","recordId":"asset-1","op":{"type":"delete"}}
    );
}
