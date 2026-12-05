const std = @import("std");
const api_zig = @import("api-zig");
const op = api_zig.op;

//
// Parses a JSON literal. The caller deinits the parse when it is done with the value.
//
fn parseJson(allocator: std.mem.Allocator, text: []const u8) !std.json.Parsed(std.json.Value) {
    return std.json.parseFromSlice(std.json.Value, allocator, text, .{});
}

//
// Asserts that the JSON is refused as a selection.
//
fn expectInvalidOp(allocator: std.mem.Allocator, text: []const u8) !void {
    var parsed = try parseJson(allocator, text);
    defer parsed.deinit();
    try std.testing.expectError(error.InvalidOp, op.opSelectionFromJson(parsed.value));
}

test "a set operation holds the fields to set" {
    const allocator = std.testing.allocator;

    var parsed = try parseJson(allocator,
        \\{"type":"set","fields":{"description":"a photo","favorite":true}}
    );
    defer parsed.deinit();
    const selection = try op.opSelectionFromJson(parsed.value);

    try std.testing.expectEqual(@as(usize, 2), selection.set.fields.count());
    try std.testing.expectEqualStrings("a photo", selection.set.fields.get("description").?.string);
    try std.testing.expectEqual(true, selection.set.fields.get("favorite").?.bool);
}

test "a push operation holds the field and the value to push" {
    const allocator = std.testing.allocator;

    var parsed = try parseJson(allocator,
        \\{"type":"push","field":"labels","value":"holiday"}
    );
    defer parsed.deinit();
    const selection = try op.opSelectionFromJson(parsed.value);

    try std.testing.expectEqualStrings("labels", selection.push.field);
    try std.testing.expectEqualStrings("holiday", selection.push.value.string);
}

test "a pull operation holds the field and the value to pull" {
    const allocator = std.testing.allocator;

    var parsed = try parseJson(allocator,
        \\{"type":"pull","field":"labels","value":"holiday"}
    );
    defer parsed.deinit();
    const selection = try op.opSelectionFromJson(parsed.value);

    try std.testing.expectEqualStrings("labels", selection.pull.field);
    try std.testing.expectEqualStrings("holiday", selection.pull.value.string);
}

test "a push or pull with no value holds null" {
    const allocator = std.testing.allocator;

    var pushParsed = try parseJson(allocator,
        \\{"type":"push","field":"labels"}
    );
    defer pushParsed.deinit();
    const push = try op.opSelectionFromJson(pushParsed.value);
    var pullParsed = try parseJson(allocator,
        \\{"type":"pull","field":"labels"}
    );
    defer pullParsed.deinit();
    const pull = try op.opSelectionFromJson(pullParsed.value);

    try std.testing.expect(push.push.value == .null);
    try std.testing.expect(pull.pull.value == .null);
}

test "an operation that is not an object is refused" {
    try std.testing.expectError(error.InvalidOp, op.opSelectionFromJson(.null));
    try std.testing.expectError(error.InvalidOp, op.opSelectionFromJson(.{
        .string = "set",
    }));
}

test "an operation with no type, or a type that is not a string, or an unknown type, is refused" {
    const allocator = std.testing.allocator;

    try expectInvalidOp(allocator,
        \\{"field":"labels","value":1}
    );
    try expectInvalidOp(allocator,
        \\{"type":1,"field":"labels","value":1}
    );
    try expectInvalidOp(allocator,
        \\{"type":"delete","field":"labels","value":1}
    );
}

test "a set with no fields, or fields that are not an object, is refused" {
    const allocator = std.testing.allocator;

    try expectInvalidOp(allocator,
        \\{"type":"set"}
    );
    try expectInvalidOp(allocator,
        \\{"type":"set","fields":[1]}
    );
}

test "a push or pull with no field, or a field that is not a string, is refused" {
    const allocator = std.testing.allocator;

    try expectInvalidOp(allocator,
        \\{"type":"push","value":1}
    );
    try expectInvalidOp(allocator,
        \\{"type":"pull","field":5,"value":1}
    );
}
