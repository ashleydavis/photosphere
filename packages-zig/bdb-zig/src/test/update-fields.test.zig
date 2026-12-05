const std = @import("std");
const bdb = @import("bdb-zig");
const serialization_zig = @import("serialization-zig");
const js_object_builders = @import("js-object-builders.zig");
const bson = serialization_zig.bson;
const BsonValue = bson.BsonValue;
const updateFields = bdb.update_fields.updateFields;
const property = js_object_builders.property;
const stringValue = js_object_builders.stringValue;
const numberValue = js_object_builders.numberValue;
const objectValue = js_object_builders.objectValue;

//
// Asserts that a value deep equals the expected value.
//
fn expectEqualValue(expected: BsonValue, actual: BsonValue) !void {
    try std.testing.expect(actual.eql(expected));
}

//
// Frees the documents a test value holds, through their field lists only: the keys, strings and arrays of a test
// value are borrowed from the test that wrote them.
//
fn deinitValue(allocator: std.mem.Allocator, value: BsonValue) void {
    if (value == .document) {
        js_object_builders.deinitDocumentTree(allocator, value.document);
    }
}

test "should return original fields when no updates provided" {
    const allocator = std.testing.allocator;
    const fields = try objectValue(allocator, &.{ property("name", stringValue("John")), property("age", numberValue(30)) });
    defer deinitValue(allocator, fields);
    const updates = try objectValue(allocator, &.{});
    defer deinitValue(allocator, updates);
    const result = try updateFields(allocator, fields, updates);
    try std.testing.expect(result.document.fields.items.ptr == fields.document.fields.items.ptr); // Returns original when no updates.
}

test "should update simple fields" {
    const allocator = std.testing.allocator;
    const fields = try objectValue(allocator, &.{ property("name", stringValue("John")), property("age", numberValue(30)) });
    defer deinitValue(allocator, fields);
    const updates = try objectValue(allocator, &.{property("name", stringValue("Jane"))});
    defer deinitValue(allocator, updates);
    var result = try updateFields(allocator, fields, updates);
    defer result.deinit(allocator);
    try std.testing.expect(result.document.fields.items.ptr != fields.document.fields.items.ptr); // Returns new object.
    const expected = try objectValue(allocator, &.{ property("name", stringValue("Jane")), property("age", numberValue(30)) });
    defer deinitValue(allocator, expected);
    try expectEqualValue(expected, result);
}

test "should add new fields" {
    const allocator = std.testing.allocator;
    const fields = try objectValue(allocator, &.{property("name", stringValue("John"))});
    defer deinitValue(allocator, fields);
    const updates = try objectValue(allocator, &.{property("age", numberValue(30))});
    defer deinitValue(allocator, updates);
    var result = try updateFields(allocator, fields, updates);
    defer result.deinit(allocator);
    const expected = try objectValue(allocator, &.{ property("name", stringValue("John")), property("age", numberValue(30)) });
    defer deinitValue(allocator, expected);
    try expectEqualValue(expected, result);
}

test "should delete fields set to undefined" {
    const allocator = std.testing.allocator;
    const fields = try objectValue(allocator, &.{ property("name", stringValue("John")), property("age", numberValue(30)) });
    defer deinitValue(allocator, fields);
    const updates = try objectValue(allocator, &.{property("age", .undefined)});
    defer deinitValue(allocator, updates);
    var result = try updateFields(allocator, fields, updates);
    defer result.deinit(allocator);
    const expected = try objectValue(allocator, &.{property("name", stringValue("John"))});
    defer deinitValue(allocator, expected);
    try expectEqualValue(expected, result);
    try std.testing.expect(result.document.get("age") == null);
}

test "should recursively merge nested objects" {
    const allocator = std.testing.allocator;
    const fields = try objectValue(allocator, &.{
        property("name", stringValue("John")),
        property("address", try objectValue(allocator, &.{
            property("street", stringValue("123 Main St")),
            property("city", stringValue("NYC")),
            property("zip", stringValue("10001")),
        })),
    });
    defer deinitValue(allocator, fields);
    const updates = try objectValue(allocator, &.{
        property("address", try objectValue(allocator, &.{
            property("street", stringValue("456 Oak Ave")),
        })),
    });
    defer deinitValue(allocator, updates);
    var result = try updateFields(allocator, fields, updates);
    defer result.deinit(allocator);
    const expected = try objectValue(allocator, &.{
        property("name", stringValue("John")),
        property("address", try objectValue(allocator, &.{
            property("street", stringValue("456 Oak Ave")),
            property("city", stringValue("NYC")),
            property("zip", stringValue("10001")),
        })),
    });
    defer deinitValue(allocator, expected);
    try expectEqualValue(expected, result);
}

test "should replace nested object when old value is not an object" {
    const allocator = std.testing.allocator;
    const fields = try objectValue(allocator, &.{
        property("name", stringValue("John")),
        property("address", stringValue("old address")),
    });
    defer deinitValue(allocator, fields);
    const updates = try objectValue(allocator, &.{
        property("address", try objectValue(allocator, &.{
            property("street", stringValue("123 Main St")),
            property("city", stringValue("NYC")),
        })),
    });
    defer deinitValue(allocator, updates);
    var result = try updateFields(allocator, fields, updates);
    defer result.deinit(allocator);
    const expected = try objectValue(allocator, &.{
        property("name", stringValue("John")),
        property("address", try objectValue(allocator, &.{
            property("street", stringValue("123 Main St")),
            property("city", stringValue("NYC")),
        })),
    });
    defer deinitValue(allocator, expected);
    try expectEqualValue(expected, result);
}

test "should replace nested object when new value is not an object" {
    const allocator = std.testing.allocator;
    const fields = try objectValue(allocator, &.{
        property("name", stringValue("John")),
        property("address", try objectValue(allocator, &.{
            property("street", stringValue("123 Main St")),
            property("city", stringValue("NYC")),
        })),
    });
    defer deinitValue(allocator, fields);
    const updates = try objectValue(allocator, &.{
        property("address", stringValue("simple string")),
    });
    defer deinitValue(allocator, updates);
    var result = try updateFields(allocator, fields, updates);
    defer result.deinit(allocator);
    const expected = try objectValue(allocator, &.{
        property("name", stringValue("John")),
        property("address", stringValue("simple string")),
    });
    defer deinitValue(allocator, expected);
    try expectEqualValue(expected, result);
}

test "should handle deeply nested objects" {
    const allocator = std.testing.allocator;
    const fields = try objectValue(allocator, &.{
        property("user", try objectValue(allocator, &.{
            property("name", stringValue("John")),
            property("profile", try objectValue(allocator, &.{
                property("age", numberValue(30)),
                property("contact", try objectValue(allocator, &.{
                    property("email", stringValue("john@example.com")),
                    property("mobile", stringValue("555-1234")),
                })),
            })),
        })),
    });
    defer deinitValue(allocator, fields);
    const updates = try objectValue(allocator, &.{
        property("user", try objectValue(allocator, &.{
            property("profile", try objectValue(allocator, &.{
                property("contact", try objectValue(allocator, &.{
                    property("email", stringValue("john.new@example.com")),
                })),
            })),
        })),
    });
    defer deinitValue(allocator, updates);
    var result = try updateFields(allocator, fields, updates);
    defer result.deinit(allocator);
    const expected = try objectValue(allocator, &.{
        property("user", try objectValue(allocator, &.{
            property("name", stringValue("John")),
            property("profile", try objectValue(allocator, &.{
                property("age", numberValue(30)),
                property("contact", try objectValue(allocator, &.{
                    property("email", stringValue("john.new@example.com")),
                    property("mobile", stringValue("555-1234")),
                })),
            })),
        })),
    });
    defer deinitValue(allocator, expected);
    try expectEqualValue(expected, result);
}

test "should delete nested fields" {
    const allocator = std.testing.allocator;
    const fields = try objectValue(allocator, &.{
        property("name", stringValue("John")),
        property("address", try objectValue(allocator, &.{
            property("street", stringValue("123 Main St")),
            property("city", stringValue("NYC")),
            property("zip", stringValue("10001")),
        })),
    });
    defer deinitValue(allocator, fields);
    const updates = try objectValue(allocator, &.{
        property("address", try objectValue(allocator, &.{
            property("zip", .undefined),
        })),
    });
    defer deinitValue(allocator, updates);
    var result = try updateFields(allocator, fields, updates);
    defer result.deinit(allocator);
    const expected = try objectValue(allocator, &.{
        property("name", stringValue("John")),
        property("address", try objectValue(allocator, &.{
            property("street", stringValue("123 Main St")),
            property("city", stringValue("NYC")),
        })),
    });
    defer deinitValue(allocator, expected);
    try expectEqualValue(expected, result);
    try std.testing.expect(result.document.get("address").?.document.get("zip") == null);
}

test "should handle empty objects" {
    const allocator = std.testing.allocator;
    const fields = try objectValue(allocator, &.{});
    defer deinitValue(allocator, fields);
    const updates = try objectValue(allocator, &.{property("name", stringValue("John"))});
    defer deinitValue(allocator, updates);
    var result = try updateFields(allocator, fields, updates);
    defer result.deinit(allocator);
    const expected = try objectValue(allocator, &.{property("name", stringValue("John"))});
    defer deinitValue(allocator, expected);
    try expectEqualValue(expected, result);
}

test "should handle null oldFields" {
    const allocator = std.testing.allocator;
    const fields: BsonValue = .null;
    const updates = try objectValue(allocator, &.{property("name", stringValue("John"))});
    defer deinitValue(allocator, updates);
    var result = try updateFields(allocator, fields, updates);
    defer result.deinit(allocator);
    const expected = try objectValue(allocator, &.{property("name", stringValue("John"))});
    defer deinitValue(allocator, expected);
    try expectEqualValue(expected, result);
}

test "should handle undefined oldFields" {
    const allocator = std.testing.allocator;
    const fields: BsonValue = .undefined;
    const updates = try objectValue(allocator, &.{property("name", stringValue("John"))});
    defer deinitValue(allocator, updates);
    var result = try updateFields(allocator, fields, updates);
    defer result.deinit(allocator);
    const expected = try objectValue(allocator, &.{property("name", stringValue("John"))});
    defer deinitValue(allocator, expected);
    try expectEqualValue(expected, result);
}

test "should not treat arrays as nested objects" {
    const allocator = std.testing.allocator;
    var oldTags = [_]BsonValue{ stringValue("a"), stringValue("b"), stringValue("c") };
    var newTags = [_]BsonValue{ stringValue("x"), stringValue("y") };
    var expectedTags = [_]BsonValue{ stringValue("x"), stringValue("y") };
    const fields = try objectValue(allocator, &.{
        property("tags", .{ .array = &oldTags }),
    });
    defer deinitValue(allocator, fields);
    const updates = try objectValue(allocator, &.{
        property("tags", .{ .array = &newTags }),
    });
    defer deinitValue(allocator, updates);
    var result = try updateFields(allocator, fields, updates);
    defer result.deinit(allocator);
    const expected = try objectValue(allocator, &.{
        property("tags", .{ .array = &expectedTags }),
    });
    defer deinitValue(allocator, expected);
    try expectEqualValue(expected, result);
    // Arrays should be replaced, not merged
    try expectEqualValue(.{ .array = &expectedTags }, result.document.get("tags").?);
}

test "should handle multiple updates at once" {
    const allocator = std.testing.allocator;
    const fields = try objectValue(allocator, &.{
        property("name", stringValue("John")),
        property("age", numberValue(30)),
        property("address", try objectValue(allocator, &.{
            property("street", stringValue("123 Main St")),
            property("city", stringValue("NYC")),
        })),
    });
    defer deinitValue(allocator, fields);
    const updates = try objectValue(allocator, &.{
        property("name", stringValue("Jane")),
        property("age", numberValue(31)),
        property("address", try objectValue(allocator, &.{
            property("street", stringValue("456 Oak Ave")),
        })),
        property("email", stringValue("jane@example.com")),
    });
    defer deinitValue(allocator, updates);
    var result = try updateFields(allocator, fields, updates);
    defer result.deinit(allocator);
    const expected = try objectValue(allocator, &.{
        property("name", stringValue("Jane")),
        property("age", numberValue(31)),
        property("address", try objectValue(allocator, &.{
            property("street", stringValue("456 Oak Ave")),
            property("city", stringValue("NYC")),
        })),
        property("email", stringValue("jane@example.com")),
    });
    defer deinitValue(allocator, expected);
    try expectEqualValue(expected, result);
}

test "should handle deleting entire nested object" {
    const allocator = std.testing.allocator;
    const fields = try objectValue(allocator, &.{
        property("name", stringValue("John")),
        property("address", try objectValue(allocator, &.{
            property("street", stringValue("123 Main St")),
            property("city", stringValue("NYC")),
        })),
    });
    defer deinitValue(allocator, fields);
    const updates = try objectValue(allocator, &.{
        property("address", .undefined),
    });
    defer deinitValue(allocator, updates);
    var result = try updateFields(allocator, fields, updates);
    defer result.deinit(allocator);
    const expected = try objectValue(allocator, &.{
        property("name", stringValue("John")),
    });
    defer deinitValue(allocator, expected);
    try expectEqualValue(expected, result);
    try std.testing.expect(result.document.get("address") == null);
}
